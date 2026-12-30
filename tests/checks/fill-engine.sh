#!/bin/bash
#
# Assertion harness for the whole-disk fill engine: processSfdisk() +
# fillSfdiskWithPartitions() in partition-funcs.sh and fill_disk() in
# procsfdisk.awk.
#
#   tests/checks/fill-engine.sh        # run all cases, exit non-zero on any failure
#
# The golden harness (tests/golden/) proves one fixed table stays byte-identical;
# it can't express the invariants that matter when the target geometry differs
# from the captured image. This harness drives the REAL awk through the REAL
# shell entry points to lock three behaviors that have no other in-tree coverage:
#
#   1. Sector-size awareness (processSfdisk, filldisk only). blockdev --getsz
#      always reports 512-byte units; on a 4Kn (getss=4096) target the disk size
#      is rescaled into the image's logical-sector unit and the fill's alignment
#      quantum (SECTOR_SIZE) is rescaled with it. If SECTOR_SIZE were left at 512
#      a 1 MiB partition (256 sectors on 4Kn) aligns to 0 and is silently dropped;
#      if diskSize were not rescaled every resizable partition inflates ~8x and
#      runs off the end. A 512n target must be an exact no-op.
#
#   2. The GPT backup-header clamp (fill_disk). The last partition may not run
#      past diskSize - firstlba, the last-usable LBA that holds the backup GPT
#      header/entry array. A barely-fits image whose partitions all floor back to
#      their captured sizes used to end exactly at diskSize, 34 sectors into that
#      reserved area, while check_overlap still reported "consistent".
#
#      No partition comes out below its size in the minimum table when the disk
#      has room for all of them. The alignment and the clamp both round down, so
#      the fill computes such a table again (fit_minimums). A disk of the
#      original size always has room. When there is no room, or a GPT dump has no
#      lba lines, the table is the one from before fit_minimums, to the byte.
#
#   3. Fail-loud on an unusable table. An inconsistent computed table makes the
#      awk exit non-zero; processSfdisk propagates that exit (the awk is its last
#      command) and fillSfdiskWithPartitions aborts via handleError instead of
#      applying a corrupt table. applySfdiskPartitions likewise aborts when the
#      real sfdisk write fails rather than swallowing it into a debug line.
#
# Mechanism mirrors tests/checks/sector-size.sh: source a sandbox copy of the
# library with the awk path rewritten to the in-tree script, PATH-shadow blockdev
# (and, for the apply path, flock/sfdisk) with deterministic stubs, and override
# the funcs.sh helpers the entry points call. handleError is overridden AFTER
# sourcing so an abort is observable (it still exits the case subshell, as the
# real one exits init).

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"

[[ -f $REPO_LIB/partition-funcs.sh ]] || { echo "ERROR: cannot find partition-funcs.sh under $REPO_LIB" >&2; exit 2; }
[[ -f $REPO_LIB/procsfdisk.awk ]] || { echo "ERROR: cannot find procsfdisk.awk under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

# Sandbox copy of the library with the hardcoded awk path rewritten to the in-tree
# script, invoked via `awk -f` so the test does not depend on the file's mode bit.
REALAWK="$REPO_LIB/procsfdisk.awk"
sed -e "s#/usr/share/fog/lib/procsfdisk\.awk#awk -f $REALAWK#g" \
    "$REPO_LIB/partition-funcs.sh" > "$SANDBOX/partition-funcs.sh"

# --- deterministic stubs for the external tools the entry points shell out to ---
STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"

# blockdev: --getsz is the 512-byte-unit disk size, --getss the logical sector
# size, --getpbsz the physical block size. All three come from the per-case FAKE_*
# globals so a case can model any geometry.
cat > "$STUBBIN/blockdev" <<'EOF'
#!/bin/bash
case "$1" in
    --getsz)   printf '%s\n' "$FAKE_GETSZ" ;;
    --getss)   printf '%s\n' "$FAKE_GETSS" ;;
    --getpbsz) printf '%s\n' "$FAKE_GETPBSZ" ;;
esac
exit 0
EOF
chmod +x "$STUBBIN/blockdev"

# flock <lockpath> <cmd...>: drop the lock argument and run the command, so the
# real applySfdiskPartitions plumbing (flock $disk sfdisk $disk < file) exercises
# the sfdisk stub with the table on stdin.
cat > "$STUBBIN/flock" <<'EOF'
#!/bin/bash
shift
exec "$@"
EOF
chmod +x "$STUBBIN/flock"

# sfdisk double: consume the table on stdin, record that a write was attempted,
# and exit $FAKE_SFDISK_RC so a case can model the write succeeding or failing.
cat > "$STUBBIN/sfdisk" <<'EOF'
#!/bin/bash
cat >/dev/null 2>&1
: > "$SANDBOX/applied"
exit ${FAKE_SFDISK_RC:-0}
EOF
chmod +x "$STUBBIN/sfdisk"

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; [[ -n $2 ]] && echo "      $2"; FAIL=$((FAIL + 1)); }

# --- parse helpers over $OUT (the emitted "sfdisk -d" table) ---
# display_output prints:  <dev> : start=%12d, size=%12d, <type...>
pstart() { printf '%s\n' "$OUT" | sed -n "s#^$1 : start= *\([0-9]\{1,\}\).*#\1#p" | head -1; }
psize()  { printf '%s\n' "$OUT" | sed -n "s#^$1 : .*size= *\([0-9]\{1,\}\).*#\1#p" | head -1; }
pend()   { echo $(( $(pstart "$1") + $(psize "$1") )); }

# run_fill <dumpfile> <getsz> <getss> <fixedList> -- run processSfdisk filldisk on
# a target with the given geometry; leaves the emitted table in $OUT and the awk's
# (== processSfdisk's) exit in $RC. A fifth argument is the minimum table.
run_fill() {
    local dump="$1" getsz="$2" getss="$3" fixed="$4" min="${5:-$1}"
    OUT="$(
        set +u
        export PATH="$STUBBIN:$PATH"
        export FAKE_GETSZ="$getsz" FAKE_GETSS="$getss" FAKE_GETPBSZ="$getss"
        . "$SANDBOX/partition-funcs.sh"
        handleError() { echo "ABORT: $*"; exit 1; }
        handleWarning() { :; }
        getPartBlockSize() { printf -v "$2" '%s' "$FAKE_GETPBSZ"; }
        runPartprobe() { :; }
        majorDebugEcho() { :; }; majorDebugPause() { :; }; majorDebugShowCurrentPartitionTable() { :; }
        ismajordebug=0
        disk="/dev/sdb"                        # processSfdisk reads the global $disk
        processSfdisk "$min" filldisk "/dev/sdb" "$getsz" "$fixed" "$dump"
    )"
    RC=$?
}

# ---------------------------------------------------------------------------
# 1. 512n comfortable GPT fill: exact no-op on the sector-size scaling, valid
#    table, last partition inside the last-usable LBA.
DISK512=83886080                               # 40 GiB in 512-byte units
END512=$(( DISK512 - 34 ))
cat > "$SANDBOX/d.512" <<EOF
label: gpt
device: /dev/sdb
unit: sectors
first-lba: 34
last-lba: $END512
sector-size: 512

/dev/sdb1 : start=        2048, size=      204800, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
/dev/sdb2 : start=      206848, size=     1048576, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
/dev/sdb3 : start=     1255424, size=    10485760, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
EOF
run_fill "$SANDBOX/d.512" "$DISK512" 512 ""
if [[ $RC -eq 0 && $OUT == *"consistent"* && $OUT != *ERROR* \
      && $(psize /dev/sdb1) -gt 0 && $(pend /dev/sdb3) -le $END512 ]]; then
    pass "512n GPT fill: valid table, sdb3 end $(pend /dev/sdb3) <= last-usable $END512"
else
    fail "512n GPT fill" "rc=$RC sdb1=$(psize /dev/sdb1) sdb3_end=$(pend /dev/sdb3) end=$END512
$OUT"
fi

# ---------------------------------------------------------------------------
# 2. 4Kn fill: getsz is 8x the logical size, getss=4096. processSfdisk must
#    rescale diskSize into 4K units and drop SECTOR_SIZE to 64 so the 1 MiB
#    (256-sector) partition survives instead of aligning to 0. All partitions
#    resizable so sdb1 actually goes through the alignment quantum.
DISK4K_512=2097152                             # 1 GiB in 512-byte units
DISK4K=$(( DISK4K_512 / 8 ))                   # 262144, in 4K units
END4K=$(( DISK4K - 6 ))
cat > "$SANDBOX/d.4k" <<EOF
label: gpt
device: /dev/sdb
unit: sectors
first-lba: 6
last-lba: $END4K
sector-size: 4096

/dev/sdb1 : start=         256, size=         256, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
/dev/sdb2 : start=         512, size=       25600, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
/dev/sdb3 : start=       26112, size=      131072, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
EOF
run_fill "$SANDBOX/d.4k" "$DISK4K_512" 4096 ""
sdb1sz=$(psize /dev/sdb1)
if [[ $RC -eq 0 && $OUT == *"consistent"* && $OUT != *ERROR* \
      && $sdb1sz -gt 0 && $(( sdb1sz % 64 )) -eq 0 && $(pend /dev/sdb3) -le $END4K ]]; then
    pass "4Kn fill: 256-sector partition survived (size=$sdb1sz), sdb3 end $(pend /dev/sdb3) <= $END4K"
else
    fail "4Kn fill (Edit C sector-size scaling)" "rc=$RC sdb1=$sdb1sz sdb3_end=$(pend /dev/sdb3) end=$END4K
$OUT"
fi

# ---------------------------------------------------------------------------
# 3. Barely-fits GPT: every partition floors back to its captured size so the
#    last one would end exactly at diskSize without the clamp. It must instead
#    stop at or before diskSize - firstlba.
DISKBF=20969472
ENDBF=$(( DISKBF - 34 ))
cat > "$SANDBOX/d.bf" <<EOF
label: gpt
device: /dev/sdb
unit: sectors
first-lba: 34
last-lba: $ENDBF
sector-size: 512

/dev/sdb1 : start=        2048, size=        2048, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
/dev/sdb2 : start=        4096, size=      204800, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
/dev/sdb3 : start=      208896, size=    20760576, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
EOF
run_fill "$SANDBOX/d.bf" "$DISKBF" 512 ""
if [[ $RC -eq 0 && $OUT == *"consistent"* && $OUT != *ERROR* \
      && $(pend /dev/sdb3) -le $ENDBF ]]; then
    pass "barely-fits GPT clamp: sdb3 end $(pend /dev/sdb3) <= last-usable $ENDBF (not into backup GPT)"
else
    fail "barely-fits GPT clamp" "rc=$RC sdb3_end=$(pend /dev/sdb3) end=$ENDBF diskSize=$DISKBF
$OUT"
fi

# ---------------------------------------------------------------------------
# 3b. No partition comes out below its minimum size (fogproject#3764). A size
#     that is not a multiple of 512 was rounded down: an unshrunk C: lost 264
#     sectors on a disk of the same size, and partclone refused it.
# floor_case <name> <dump> <min> <getsz> <fixed> <want: a start,size list or empty>
floor_case() {
    local name="$1" dump="$2" min="$3" getsz="$4" fixed="$5" want="$6" part="" least="" why="" list=""
    run_fill "$dump" "$getsz" 512 "$fixed" "$min"
    [[ $RC -eq 0 && $OUT != *ERROR* ]] || why="rc=$RC"
    while read -r part least; do
        list="$list $(pstart $part),$(psize $part)"
        [[ $(psize $part) -ge $least ]] || why="$why $part: $(psize $part) of $least"
    done < <(sed -n '/type=f$/d; s/^\([^ ]*\) : .*size= *\([0-9]*\).*/\1 \2/p' "$min")
    [[ -n $want && $list != " $want" ]] && why="$why got$list"
    if [[ -z $why ]]; then pass "$name"; else fail "$name" "$why"; fi
}
WINDISK=976773168
cat > "$SANDBOX/w.gpt" <<EOF
label: gpt
device: /dev/sdb
unit: sectors
first-lba: 34
last-lba: $(( WINDISK - 34 ))
sector-size: 512

/dev/sdb1 : start=        2048, size=      204800, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
/dev/sdb2 : start=      206848, size=       32768, type=E3C9E316-0B5C-4DB8-817D-F92DF00215AE
/dev/sdb3 : start=      239616, size=   975509256, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7
/dev/sdb4 : start=   975749120, size=     1024000, type=DE94BBA4-06D1-4D40-A16A-BFD50179D6AC
EOF
# The same with an NTFS in front of C: that was shrunk to 41944744 sectors.
sed -e '/sdb3/{h;s/start=.*size= *[0-9]*/start= 239616, size= 400000000/;p;x;s/sdb3/sdb5/;s/start=.*size= *[0-9]*/start= 400239616, size= 575509256/}' \
    "$SANDBOX/w.gpt" > "$SANDBOX/w2.gpt"
sed '/sdb3/s/size= *[0-9]*/size= 41944744/' "$SANDBOX/w2.gpt" > "$SANDBOX/w2.min.gpt"
for f in w w2 w2.min; do
    sed -e 's/gpt/dos/' -e '/-lba/d' -e '/sdb2/d' -e 's/ 204800/ 237568/' -e 's/sdb5/sdb2/' -e 's/type=.*/type=7/' "$SANDBOX/$f.gpt" > "$SANDBOX/$f.dos"
done
for label in gpt dos; do
    [[ $label == gpt ]] && fx=1:2:4 || fx=1:4
    floor_case "$label: unshrunk C: on a disk of the same size" "$SANDBOX/w.$label" "$SANDBOX/w.$label" "$WINDISK" "$fx"
    floor_case "$label: ... on a larger disk" "$SANDBOX/w.$label" "$SANDBOX/w.$label" "$(( WINDISK * 2 ))" "$fx"
    [[ $(psize /dev/sdb3) -gt 1900000000 ]] && pass "$label: ... it grows" || fail "$label: ... it grows" "$(psize /dev/sdb3)"
    floor_case "$label: C: behind a shrunk NTFS, same size" "$SANDBOX/w2.$label" "$SANDBOX/w2.min.$label" "$WINDISK" "$fx"
    floor_case "$label: C: behind a shrunk NTFS, smallest disk" "$SANDBOX/w2.$label" "$SANDBOX/w2.min.$label" "$(( 2048 + 204800 + 32768 + 41944744 + 575509256 + 1024000 + 34 ))" "$fx"
done
# No free sector anywhere, at the end of the disk included: only the original
# table fits, and it is used as it is.
sed -e 's/975749120/975748872/' -e '/sdb4/s/1024000/1024263/' "$SANDBOX/w.gpt" > "$SANDBOX/full.gpt"
floor_case "gpt: no free sector: the original table" "$SANDBOX/full.gpt" "$SANDBOX/full.gpt" "$WINDISK" "1:2:4" \
    "2048,204800 206848,32768 239616,975509256 975748872,1024263"
printf 'label: dos\ndevice: /dev/sdb\nunit: sectors\n\n/dev/sdb1 : start= 63, size= 100001, type=7\n/dev/sdb2 : start= 100064, size= 299936, type=f\n/dev/sdb5 : start= 100127, size= 100000, type=7\n/dev/sdb6 : start= 200190, size= 199810, type=7\n' > "$SANDBOX/full.dos"
floor_case "dos: no free sector, logical partitions" "$SANDBOX/full.dos" "$SANDBOX/full.dos" 400000 ""
# A first-lba of 2048 keeps 2048 sectors free at the end too. The partitions fit
# when that space is used, up to the 33 sectors of the backup GPT.
g="label: gpt\nlabel-id: X\ndevice: /dev/sdb\nunit: sectors\nfirst-lba: 2048\nlast-lba: 11000924\n\n"
printf "$g/dev/sdb1 : start= 2048, size= 1048576, type=83\n/dev/sdb2 : start= 1050624, size= 9949184, type=83\n" > "$SANDBOX/lba.gpt"
floor_case "gpt: first-lba 2048 on a slightly smaller disk" "$SANDBOX/lba.gpt" "$SANDBOX/lba.gpt" 11000948 "" "2048,1048576 1050624,9949184"
if [[ $OUT == *"last-lba: 11000914"* ]]; then pass "... last-lba is in front of the backup GPT"; else fail "... last-lba" "$OUT"; fi

# ---------------------------------------------------------------------------
# 3c. No room for the minimum sizes, or a GPT dump that does not say where the
#     backup GPT is: the same table as before fit_minimums. Such a deploy works
#     when the minimum is more than the file system needs (btrfs, swap).
# old_case <name> <dump> <min> <getsz> <want: a start,size list>
old_case() {
    local list=""
    run_fill "$2" "$4" 512 "" "$3"
    list=$(sed -n 's/.*start= *\([0-9]*\), size= *\([0-9]*\).*/\1,\2/p' <<< "$OUT" | xargs)
    if [[ $RC -eq 0 && $OUT == *"consistent"* && $OUT != *ERROR* && $list == "$5" ]]; then pass "$1"; else fail "$1" "rc=$RC got $list"; fi
}
m="label: dos\nlabel-id: 0x1\ndevice: /dev/sdb\nunit: sectors\n\n"
printf "$m/dev/sdb1 : start= 2048, size= 1048576, type=83\n/dev/sdb2 : start= 1050624, size= 60815360, type=83\n" > "$SANDBOX/btrfs"
old_case "dos: btrfs last, no room: not refused" "$SANDBOX/btrfs" "$SANDBOX/btrfs" 60000000 "2048,1048576 1050624,58949120"
printf "$m/dev/sdb1 : start= 2048, size= 44998656, type=83\n/dev/sdb2 : start= 45000704, size= 16777216, type=82\n" > "$SANDBOX/swap"
sed '/sdb1/s/44998656/35651584/' "$SANDBOX/swap" > "$SANDBOX/swap.min"
old_case "dos: swap last, no room: not refused" "$SANDBOX/swap" "$SANDBOX/swap.min" 50000000 "2048,35651584 35653632,14346240"
printf "$m/dev/sdb1 : start= 63, size= 2048, type=83\n/dev/sdb4 : start= 2111, size= 151001, type=f\n/dev/sdb5 : start= 2112, size= 151000, type=83\n" > "$SANDBOX/ebr"
old_case "dos: a logical 1 sector after the extended start: not refused" "$SANDBOX/ebr" "$SANDBOX/ebr" 153112 "63,2048 2172,150530 2174,150528"
grep -v lba: "$SANDBOX/lba.gpt" > "$SANDBOX/nolba.gpt"
old_case "gpt: no lba lines: the table as before" "$SANDBOX/nolba.gpt" "$SANDBOX/nolba.gpt" 11000948 "2048,1048576 1050624,9950208"

# ---------------------------------------------------------------------------
# 4. MBR (dos) fill: no first-lba, so disk_end == diskSize and the clamp is a
#    no-op; the table must still be valid and inside the disk.
cat > "$SANDBOX/d.mbr" <<EOF
label: dos
device: /dev/sdb
unit: sectors

/dev/sdb1 : start=        2048, size=      204800, type=83
/dev/sdb2 : start=      206848, size=     2097152, type=83
/dev/sdb3 : start=     2304000, size=    18665472, type=83
EOF
run_fill "$SANDBOX/d.mbr" "$DISKBF" 512 ""
if [[ $RC -eq 0 && $OUT == *"consistent"* && $OUT != *ERROR* \
      && $(pend /dev/sdb3) -le $DISKBF ]]; then
    pass "MBR fill: valid table, sdb3 end $(pend /dev/sdb3) <= disk $DISKBF"
else
    fail "MBR fill" "rc=$RC sdb3_end=$(pend /dev/sdb3) disk=$DISKBF
$OUT"
fi

# ---------------------------------------------------------------------------
# 5. Inconsistent table -> awk exits non-zero -> processSfdisk propagates it.
#    Three fixed partitions whose cumulative captured sizes march a start past
#    the end of the disk, which check_overlap rejects.
cat > "$SANDBOX/d.bad" <<EOF
label: dos
device: /dev/sdb
unit: sectors

/dev/sdb1 : start=        2048, size=       90000, type=83
/dev/sdb2 : start=       92048, size=       90000, type=83
/dev/sdb3 : start=      182048, size=        2048, type=83
EOF
run_fill "$SANDBOX/d.bad" 100000 512 "1:2:3"
if [[ $RC -ne 0 && $OUT == *ERROR* ]]; then
    pass "inconsistent fill: awk exit $RC (non-zero) and reported an error"
else
    fail "inconsistent fill should exit non-zero" "rc=$RC
$OUT"
fi

# ---------------------------------------------------------------------------
# Fail-loud propagation through the shell entry points.
# ---------------------------------------------------------------------------

# apply_case <name> <sfdisk_rc> <expect: abort|noabort> -- run applySfdiskPartitions
# against a stub sfdisk that exits $sfdisk_rc.
apply_case() {
    local name="$1" rc="$2" expect="$3" got
    printf 'label: dos\n/dev/sdb1 : start=2048, size=2048, type=83\n' > "$SANDBOX/table"
    local out
    out="$(
        set +u
        export PATH="$STUBBIN:$PATH"
        export SANDBOX="$SANDBOX" FAKE_SFDISK_RC="$rc"
        . "$SANDBOX/partition-funcs.sh"
        handleError() { echo "ABORT: $*"; exit 1; }
        majorDebugEcho() { :; }
        applySfdiskPartitions "/dev/sdb" "$SANDBOX/table"
        echo "RETURNED"
    )"
    [[ $out == *"ABORT:"* ]] && got="abort" || got="noabort"
    if [[ $got == "$expect" ]]; then
        pass "$name (expected $expect)"
    else
        fail "$name" "expected $expect, got $got: $(printf '%s' "$out" | tr '\n' '|')"
    fi
}

# 6. sfdisk write fails -> hard abort instead of a swallowed debug line.
apply_case "applySfdiskPartitions aborts when sfdisk write fails" 1 abort
# 7. sfdisk write succeeds -> no spurious abort.
apply_case "applySfdiskPartitions succeeds silently on a good write" 0 noabort

# fill_case <name> <dumpfile> <getsz> <fixed> <expect: abort|noabort> -- run the
# full fillSfdiskWithPartitions; a computed table that is inconsistent must abort
# before any sfdisk write, a good one must reach the write.
fill_case() {
    local name="$1" dump="$2" getsz="$3" fixed="$4" expect="$5" got
    rm -f "$SANDBOX/applied"
    local out
    out="$(
        set +u
        export PATH="$STUBBIN:$PATH"
        export SANDBOX="$SANDBOX" FAKE_GETSZ="$getsz" FAKE_GETSS=512 FAKE_GETPBSZ=512 FAKE_SFDISK_RC=0
        . "$SANDBOX/partition-funcs.sh"
        handleError() { echo "ABORT: $*"; exit 1; }
        handleWarning() { :; }
        getPartBlockSize() { printf -v "$2" '%s' 512; }
        runPartprobe() { :; }
        majorDebugEcho() { :; }; majorDebugPause() { :; }; majorDebugShowCurrentPartitionTable() { :; }
        ismajordebug=0
        fillSfdiskWithPartitions "/dev/sdb" "$dump" "$dump" "$fixed" "$dump"
        echo "RETURNED"
    )"
    [[ $out == *"ABORT:"* ]] && got="abort" || got="noabort"
    local applied="no"; [[ -f "$SANDBOX/applied" ]] && applied="yes"
    if [[ $got == "$expect" ]]; then
        # An abort must happen before the write; a non-abort must reach the write.
        if { [[ $expect == abort && $applied == no ]] || [[ $expect == noabort && $applied == yes ]]; }; then
            pass "$name (expected $expect, applied=$applied)"
        else
            fail "$name" "abort/apply mismatch: got $got applied=$applied"
        fi
    else
        fail "$name" "expected $expect, got $got applied=$applied: $(printf '%s' "$out" | tr '\n' '|')"
    fi
}

# An extended partition with no logical partition keeps its captured size. The
# partition that grows must leave that room, or the table ends past the disk.
cat > "$SANDBOX/emptyext" <<EOF
label: dos
label-id: 0x1234abcd
device: /dev/sdb
unit: sectors
sector-size: 512

/dev/sdb1 : start=        2048, size=      204800, type=7, bootable
/dev/sdb2 : start=      206848, size=   100000301, type=7
/dev/sdb3 : start=   100208640, size=    40000000, type=f
EOF
for target in 140209300 160000000 280000000 1000000000; do
    run_fill "$SANDBOX/emptyext" "$target" 512 "1"
    if [[ $RC -eq 0 && $(psize /dev/sdb2) -ge 100000301 && $(psize /dev/sdb3) -ge 39997952 \
        && $(pend /dev/sdb2) -le $(pstart /dev/sdb3) && $(pend /dev/sdb3) -le $target ]]; then
        pass "dos: empty extended partition, disk of $target sectors: the full partition keeps at least its size and the table fits"
    else
        fail "dos: empty extended partition, disk of $target sectors" "rc=$RC $(printf '%s' "$OUT" | tr '\n' '|')"
    fi
done

# 8. Unusable computed table -> abort before writing anything.
fill_case "fillSfdiskWithPartitions aborts on an unusable layout" "$SANDBOX/d.bad" 100000 "1:2:3" abort
# 9. Valid computed table -> proceed to the sfdisk write.
fill_case "fillSfdiskWithPartitions applies a valid layout" "$SANDBOX/d.512" "$DISK512" "" noabort

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
