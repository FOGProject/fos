#!/bin/bash
#
# Assertion harness for the hybrid MBR support in partition-funcs.sh and
# funcs.sh: saveHybridMBR, protectiveTableHex, writeMBRTable,
# restoreSourceHybridMBR, and the capture wiring around them.
#
#   tests/checks/hybrid-mbr.sh   # run all cases, exit non-zero on any failure
#
# fos#283: a GPT disk that also carries a hybrid MBR (a Boot Camp Mac, an
# ISO-style boot disk) was captured with its hybrid LBAs in d1.mbr, so a
# deploy to a resized target wrote partition entries that pointed at the
# wrong sectors. A capture now records the hybrid entries in d<N>.hybrid, keeps
# a protective MBR in d<N>.mbr, and a resizable capture puts the source's own
# table bytes back at the end.
#
# What this harness locks (capture side):
#
#   1. A Boot Camp layout (EE, AF, 07 with the boot flag) records an exact
#      d1.hybrid. EE last, an unmatched entry (warned and omitted) and a disk
#      where nothing matches (no file, warned) are covered too.
#   2. savePartitionTablesAndBootLoaders on a hybrid source (mps/mpa) records
#      the file, never writes the source, and leaves a protective table in
#      d1.mbr. An existing d1.hybrid is not rewritten.
#   3. The resizable path writes a protective table to the source, and
#      restoreSourceHybridMBR puts the original LBA0 back byte for byte.
#   4. resizePartition and restoreOriginalPartitions accept a hybrid disk.
#
# What it locks (deploy side, restoreHybridMBR):
#
#   5. d1.hybrid becomes sgdisk --hybrid=2:3 (EE first) or --hybrid=1:2:EE
#      (EE last), and each recorded boot flag and type byte lands in the slot
#      the rebuilt table gives that partition.
#   6. No d1.hybrid (plain GPT, an older image) or nombr=1 makes no call. A
#      malformed file, a failing sgdisk and a disk that does not read hybrid
#      afterward each raise handleError. The call sites in performRestore and
#      fog.download are pinned.
#
# Mechanism: a sandbox copy of the libraries, PATH-shadowed dd, od-free disk
# doubles over $SANDBOX/devs/sda.img (LBA0 only), and sgdisk, gdisk, blockdev,
# sfdisk and flock doubles. The gdisk double reads the MBR state from the
# image bytes, so a write to the "disk" changes what the next check sees.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
export SANDBOX
REAL_DD="$(command -v dd)"
export REAL_DD

sed -e "s#/tmp/hybrid-lba0\.#$SANDBOX/hybrid-lba0.#g" \
    -e "s#/tmp/hybrid-src\.#$SANDBOX/hybrid-src.#g" \
    -e "s#/tmp/original\.partitions#$SANDBOX/original.partitions#g" \
    "$REPO_LIB/partition-funcs.sh" > "$SANDBOX/partition-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#/tmp/gpt\.backup#$SANDBOX/gpt.backup#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

mkdir -p "$SANDBOX/devs"
DISK="$SANDBOX/devs/sda.img"
SECTORS=16777216
export SECTORS

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
cat > "$STUBBIN/flock" <<'STUB'
#!/bin/bash
shift
exec "$@"
STUB
# dd double: /dev/sda reads and writes go to the LBA0 image.
cat > "$STUBBIN/dd" <<'STUB'
#!/bin/bash
args=()
for a in "$@"; do
    case $a in
        if=/dev/sda) echo "read" >> "$SANDBOX/dd.reads"; [[ -n $FAKE_DD_READ_FAIL ]] && exit 1; a="if=$SANDBOX/devs/sda.img" ;;
        of=/dev/sda) echo "write" >> "$SANDBOX/dd.writes"; [[ -n $FAKE_DD_WRITE_FAIL ]] && exit 1; a="of=$SANDBOX/devs/sda.img" ;;
    esac
    args+=("$a")
done
exec "$REAL_DD" "${args[@]}"
STUB
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
case $1 in
    --getsize64) echo $((SECTORS * 512)) ;;
    --getss) echo 512 ;;
esac
exit 0
STUB
# sgdisk double: -p prints the case's table, -b writes LBA0 plus a GPT header
# in the backup layout, -v passes. --hybrid=<list> records the call and writes
# a table the way sgdisk lays it out: EE first unless the list ends in EE, each
# partition as type 83 with no boot flag. FAKE_HYBRID_FAIL makes it fail with
# that text.
cat > "$STUBBIN/sgdisk" <<'STUB'
#!/bin/bash
case $1 in
    --hybrid=*)
        echo "$1" >> "$SANDBOX/hybrid.calls"
        [[ -n $FAKE_HYBRID_FAIL ]] && { echo "$FAKE_HYBRID_FAIL" >&2; exit 4; }
        IFS=: read -ra items <<< "${1#--hybrid=}"
        ee='00feffffeefeffff01000000ffffff00'
        part='00feffff83feffffe803000064000000'
        zero='00000000000000000000000000000000'
        if [[ ${items[-1]} == EE ]]; then
            unset 'items[-1]'; hex=""
            for p in "${items[@]}"; do hex+=$part; done
            hex+=$ee
        else
            hex=$ee
            for p in "${items[@]}"; do hex+=$part; done
        fi
        while [[ ${#hex} -lt 128 ]]; do hex+=$zero; done
        esc=""
        for ((i = 0; i < 128; i += 2)); do esc+="\\x${hex:i:2}"; done
        printf '%b' "$esc" | "$REAL_DD" of="$SANDBOX/devs/sda.img" bs=1 seek=446 count=64 conv=notrunc 2>/dev/null
        ;;
    -p) cat "$SANDBOX/sgdisk.p" ;;
    -b)
        # The size of a real backup: 128 entries, a number at byte 80 of the header
        { head -c 512 "$SANDBOX/devs/sda.img"; printf 'EFI PART'; head -c 72 /dev/zero; printf '\x80'; head -c 17327 /dev/zero; } > "$2"
        ;;
esac
exit 0
STUB
# gdisk double: the MBR state comes from the image bytes.
cat > "$STUBBIN/gdisk" <<'STUB'
#!/bin/bash
ee=0 other=0
for off in 450 466 482 498; do
    t=$(od -An -v -tx1 -j$off -N1 "$SANDBOX/devs/sda.img" | tr -d ' ')
    [[ $t == 00 ]] && continue
    [[ $t == ee ]] && ee=1 || other=1
done
if [[ $ee -eq 1 && $other -eq 1 ]]; then st="hybrid"
elif [[ $ee -eq 1 ]]; then st="protective"
else st="MBR only"; fi
[[ -n $FAKE_GDISK_MBR ]] && st="$FAKE_GDISK_MBR"
echo "  MBR: $st"
echo "  GPT: present"
STUB
cat > "$STUBBIN/sfdisk" <<'STUB'
#!/bin/bash
echo "label: gpt"
echo "/dev/sda1 : start=        2048, size=      204800"
STUB
# saveImageTable asks the kernel for the partitions of the disk
printf '#!/bin/bash\necho "/dev/sda1 part"\n' > "$STUBBIN/lsblk"
chmod +x "$STUBBIN"/*
export PATH="$STUBBIN:$PATH"

# shellcheck disable=SC1090
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
runPartprobe() { :; }
saveGRUB() { :; }
debugPause() { :; }
dots() { :; }
handleWarning() { echo "$1" >> "$SANDBOX/warnings"; }
# The real handleError, for the test that checks its source put-back hook.
eval "$(declare -f handleError | sed '1s/.*/realHandleError ()/')"
handleError() { echo "handleError: $*" >> "$SANDBOX/errors"; exit 1; }
# Count calls to saveHybridMBR without changing what it does.
eval "$(declare -f saveHybridMBR | sed '1s/.*/origSaveHybridMBR ()/')"
saveHybridMBR() { echo x >> "$SANDBOX/save.calls"; origSaveHybridMBR "$@"; }

# --- fixtures ---------------------------------------------------------------
le32() { printf '\\x%02x\\x%02x\\x%02x\\x%02x' $(($1 & 255)) $((($1 >> 8) & 255)) $((($1 >> 16) & 255)) $((($1 >> 24) & 255)); }
# entry <boot hex> <type hex> <start> <size>: the escape string for one slot
entry() { printf '\\x%02x\\xfe\\xff\\xff\\x%s\\xfe\\xff\\xff%s%s' $((16#$1)) "$2" "$(le32 "$3")" "$(le32 "$4")"; }
EMPTY="$(printf '\\x00%.0s' {1..16})"
mklba0() { { head -c 446 /dev/zero; printf '%b' "$1$2$3$4"; printf '\x55\xaa'; } > "$DISK"; }
tablehex() { od -An -v -tx1 -j446 -N64 "$1" | tr -d ' \n'; }

# GPT table of the Boot Camp style disk (start end size): 2048-206847,
# 206848-821247, 821248-2097118.
cat > "$SANDBOX/sgdisk.p" <<'TXT'
Disk /dev/sda: 16777216 sectors, 8.0 GiB
Sector size (logical): 512 bytes
Partition table holds up to 128 entries
Main partition table begins at sector 2 and ends at sector 33
First usable sector is 34, last usable sector is 16777182

Number  Start (sector)    End (sector)  Size       Code  Name
   1            2048          206847   100.0 MiB   EF00  EFI
   2          206848          821247   300.0 MiB   AF00  Mac
   3          821248         2097118   623.0 MiB   0700  Win
TXT

PROT="00000200eeffffff01000000ffffff00$(printf '%096d' 0)"

fail=0
img=""
newcase() {
    rm -rf "$SANDBOX/img" "$SANDBOX"/warnings "$SANDBOX"/errors "$SANDBOX"/save.calls \
        "$SANDBOX"/dd.reads "$SANDBOX"/dd.writes "$SANDBOX"/fake.calls "$SANDBOX"/hybrid.calls \
        "$SANDBOX"/hybrid-src.* "$SANDBOX"/hybrid-lba0.*
    mkdir -p "$SANDBOX/img"
    img="$SANDBOX/img"
}
verdict() {
    if [[ $2 == ok ]]; then echo "ok    $1"; else echo "FAIL  $1: $3"; fail=1; fi
}
# assert <name> <got> <want>
assert() {
    if [[ "$2" == "$3" ]]; then verdict "$1" ok; else verdict "$1" bad "got '${2//$'\n'/|}' wanted '${3//$'\n'/|}'"; fi
}
nlines() { [[ -f $1 ]] && wc -l < "$1" || echo 0; }

# --- 1. saveHybridMBR -------------------------------------------------------
HDR="# FOS hybrid MBR, disk 1 (fos#283). Read by restoreHybridMBR."
EE="$(entry 00 ee 1 2097151)"

newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$(entry 80 07 821248 1275871)" "$EMPTY"
( type=up; saveHybridMBR /dev/sda "$img" 1 >/dev/null 2>&1 )
want="$HDR
table=00feffffeefeffff01000000ffff1f00""00feffffaffeffff0028030000600900""80feffff07feffff00880c00df771300$(printf '%032d' 0)
slot=1 part=ee type=ee boot=00
slot=2 part=2 type=af boot=00
slot=3 part=3 type=07 boot=80"
assert "Boot Camp (EE, AF, 07 boot) records the exact file" "$(cat "$img/d1.hybrid" 2>/dev/null)" "$want"
assert "Boot Camp: no warning" "$(cat "$SANDBOX/warnings" 2>/dev/null)" ""

newcase
mklba0 "$(entry 80 ef 2048 204800)" "$(entry 00 83 206848 614400)" "$EE" "$EMPTY"
( type=up; saveHybridMBR /dev/sda "$img" 1 >/dev/null 2>&1 )
assert "EE last: slots keep MBR order" "$(grep '^slot' "$img/d1.hybrid" 2>/dev/null)" \
"slot=1 part=1 type=ef boot=80
slot=2 part=2 type=83 boot=00
slot=3 part=ee type=ee boot=00"

newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$(entry 00 83 999 5)" "$EMPTY"
( type=up; saveHybridMBR /dev/sda "$img" 1 >/dev/null 2>&1 )
assert "unmatched slot: omitted from the file" "$(grep '^slot' "$img/d1.hybrid" 2>/dev/null)" \
"slot=1 part=ee type=ee boot=00
slot=2 part=2 type=af boot=00"
assert "unmatched slot: warning text" "$(cat "$SANDBOX/warnings" 2>/dev/null)" \
"MBR entry 3 (type 0x83, start 999, size 5) on /dev/sda matches no GPT partition. It is not recreated on deploy."

newcase
mklba0 "$EE" "$(entry 00 83 999 5)" "$EMPTY" "$EMPTY"
( type=up; saveHybridMBR /dev/sda "$img" 1 >/dev/null 2>&1 )
assert "nothing matches: no file" "$([[ -e $img/d1.hybrid ]] && echo file || echo none)" "none"
assert "nothing matches: warned twice" "$(nlines "$SANDBOX/warnings")" "2"

# capture warnings: EE between other entries, one GPT partition listed twice
newcase
mklba0 "$(entry 00 af 206848 614400)" "$EE" "$(entry 80 07 821248 1275871)" "$EMPTY"
( type=up; saveHybridMBR /dev/sda "$img" 1 >/dev/null 2>&1 )
assert "EE in a middle slot: warning says where deploy puts it" "$(cat "$SANDBOX/warnings" 2>/dev/null)" \
"The EE entry of the MBR of /dev/sda is in slot 2, between other entries. A deploy recreates it last, not in that slot."

newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$(entry 80 af 206848 614400)" "$EMPTY"
( type=up; saveHybridMBR /dev/sda "$img" 1 >/dev/null 2>&1 )
assert "two entries for one GPT partition: only the first is kept" "$(grep '^slot' "$img/d1.hybrid" 2>/dev/null)" \
"slot=1 part=ee type=ee boot=00
slot=2 part=2 type=af boot=00"
assert "two entries for one GPT partition: warning text" "$(cat "$SANDBOX/warnings" 2>/dev/null)" \
"MBR entry 3 (type 0xaf, start 206848, size 614400) on /dev/sda lists GPT partition 2 again. Only the first entry is recorded."

newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$(entry 80 07 821248 1275871)" "$EMPTY"
( type=up; saveHybridMBR /dev/sda "$img" 1 >/dev/null 2>&1 )
assert "EE first, no duplicate: no warning" "$(cat "$SANDBOX/warnings" 2>/dev/null)" ""

# --- 2. protectiveTableHex and getDiskSectorCount ----------------------------
assert "protectiveTableHex of 16777216 sectors" "$(protectiveTableHex 16777216)" "$PROT"
assert "protectiveTableHex caps the size at 0xFFFFFFFF" \
    "$(protectiveTableHex 9999999999 | cut -c25-32)" "ffffffff"
assert "getDiskSectorCount divides bytes by the logical sector size" "$(getDiskSectorCount /dev/sda)" "16777216"

# --- 3. mps/mpa: the hook in savePartitionTablesAndBootLoaders ---------------
newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$(entry 80 07 821248 1275871)" "$EMPTY"
cp "$DISK" "$SANDBOX/lba0.orig"
( type=up; savePartitionTablesAndBootLoaders /dev/sda 1 "$img" 50 all >/dev/null 2>&1 )
assert "mps hybrid source: d1.hybrid recorded" "$(grep -c '^slot' "$img/d1.hybrid" 2>/dev/null)" "3"
assert "mps hybrid source: d1.mbr table is protective" "$(tablehex "$img/d1.mbr")" "$PROT"
assert "mps hybrid source: d1.mbr still has the size of the backup" "$(wc -c < "$img/d1.mbr")" "17920"
assert "mps hybrid source: d1.mbr keeps the EFI PART signature" "$(dd if="$img/d1.mbr" bs=1 skip=512 count=8 2>/dev/null)" "EFI PART"
assert "mps hybrid source: the source disk is never written" "$(nlines "$SANDBOX/dd.writes")" "0"
assert "mps hybrid source: the source bytes are unchanged" "$(cmp "$DISK" "$SANDBOX/lba0.orig" && echo same)" "same"

newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$(entry 80 07 821248 1275871)" "$EMPTY"
printf 'sentinel\n' > "$img/d1.hybrid"
( type=up; savePartitionTablesAndBootLoaders /dev/sda 1 "$img" 50 all >/dev/null 2>&1 )
assert "existing d1.hybrid is not rewritten" "$(cat "$img/d1.hybrid")" "sentinel"
assert "existing d1.hybrid: saveHybridMBR not called" "$(nlines "$SANDBOX/save.calls")" "0"
assert "existing d1.hybrid: d1.mbr table is protective" "$(tablehex "$img/d1.mbr")" "$PROT"

newcase
mklba0 "$EE" "$(entry 00 83 999 5)" "$EMPTY" "$EMPTY"
cp "$DISK" "$SANDBOX/lba0.orig"
( type=up; savePartitionTablesAndBootLoaders /dev/sda 1 "$img" 50 all >/dev/null 2>&1 )
assert "hybrid source, nothing matches: no d1.hybrid" "$([[ -e $img/d1.hybrid ]] && echo file || echo none)" "none"
assert "hybrid source, nothing matches: d1.mbr table is protective" "$(tablehex "$img/d1.mbr")" "$PROT"
assert "hybrid source, nothing matches: the source bytes are unchanged" "$(cmp "$DISK" "$SANDBOX/lba0.orig" && echo same)" "same"

newcase
mklba0 "$EE" "$EMPTY" "$EMPTY" "$EMPTY"
( type=up; savePartitionTablesAndBootLoaders /dev/sda 1 "$img" 50 all >/dev/null 2>&1 )
assert "plain GPT source: no d1.hybrid, saveHybridMBR not called" \
    "$([[ -e $img/d1.hybrid ]] && echo file || echo none)/$(nlines "$SANDBOX/save.calls")" "none/0"
assert "plain GPT source: d1.mbr is the sgdisk -b copy" "$(tablehex "$img/d1.mbr")" "$(tablehex "$DISK")"

# --- 4. resizable path -----------------------------------------------------
newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$(entry 80 07 821248 1275871)" "$EMPTY"
cp "$DISK" "$SANDBOX/lba0.orig"
( type=up; saveOriginalPartitions /dev/sda "$img" 1 >/dev/null 2>&1 )
assert "resizable: d1.hybrid recorded" "$(grep -c '^slot' "$img/d1.hybrid" 2>/dev/null)" "3"
assert "resizable: the source table is protective during the capture" "$(tablehex "$DISK")" "$PROT"
assert "resizable: the source reads protective" "$(mbrState /dev/sda)" "protective"
( type=up; savePartitionTablesAndBootLoaders /dev/sda 1 "$img" 50 all >/dev/null 2>&1 )
assert "resizable: the hook does not record it again" "$(nlines "$SANDBOX/save.calls")" "1"
assert "resizable: d1.mbr table is protective" "$(tablehex "$img/d1.mbr")" "$PROT"
assert "resizable: the RAM record exists before the put-back" "$(ls "$SANDBOX"/hybrid-src.* 2>/dev/null | wc -l)" "1"
( type=up; restoreSourceHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
assert "resizable: the source LBA0 is byte-identical after the put-back" "$(cmp "$DISK" "$SANDBOX/lba0.orig" && echo same)" "same"
assert "resizable: the source reads hybrid again" "$(mbrState /dev/sda)" "hybrid"
assert "resizable: the put-back removes the RAM record" "$(ls "$SANDBOX"/hybrid-src.* 2>/dev/null | wc -l)" "0"

# --- 4b. console output: the fog.upload sequence leaves no bare "Done" -----
# fog.upload opens dots "Saving original partition table", calls
# saveOriginalPartitions and closes the line with echo "Done". Every Done must
# end a line that starts with " * ", and there are four such lines: the disk of this
# test has no room for the recovery record (fos#360), and FOS says so.
newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$(entry 80 07 821248 1275871)" "$EMPTY"
OUTTXT="$(
    type=up
    eval "$(awk '/^dots\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$SANDBOX/funcs.sh")"
    eval "$(awk '/^echo\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$SANDBOX/funcs.sh")"
    dotsOpen=0
    dots "Saving original partition table"
    saveOriginalPartitions /dev/sda "$img" 1 2>&1
    echo "Done"
)"

assert "console: no bare Done line, four ' * ' lines" \
    "$(grep -c '^Done$' <<< "$OUTTXT")/$(grep -c '^ \* ' <<< "$OUTTXT")/$(grep -c '^ \* .*Done$' <<< "$OUTTXT")" "0/4/2"
assert "console: one of them is the missing room for the recovery record" \
    "$(grep -c '^ \* There is no room' <<< "$OUTTXT")" "1"

# The same sequence when saveHybridMBR warns about an unmatched entry. The real
# handleWarning closes the open dots line with "Warning", so the branch must not
# print a Done of its own for it. This handleWarning only keeps that behavior.
newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$(entry 00 83 999 5)" "$EMPTY"
OUTTXT="$(
    type=up
    eval "$(awk '/^dots\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$SANDBOX/funcs.sh")"
    eval "$(awk '/^echo\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$SANDBOX/funcs.sh")"
    handleWarning() { [[ ${dotsOpen:-0} -eq 1 ]] && echo "Warning"; echo "warning: $1"; }
    dotsOpen=0
    dots "Saving original partition table"
    saveOriginalPartitions /dev/sda "$img" 1 2>&1
    echo "Done"
)"
assert "console, unmatched entry: no bare Done line, the record is still written" \
    "$(grep -c '^Done$' <<< "$OUTTXT")/$(grep -c '^slot' "$img/d1.hybrid" 2>/dev/null)" "0/2"

# No entry matches a GPT partition: saveHybridMBR warns and records nothing, so the
# hybrid block is skipped. The warning closed the open line; the closing line of
# fog.upload (taken from the script itself) must not print a bare Done.
newcase
mklba0 "$EE" "$(entry 00 83 999 5)" "$EMPTY" "$EMPTY"
UPCLOSE="$(awk '/saveOriginalPartitions "\$hd" "\$imagePath" 1/{f=1} f && /echo "Done"/{print; exit}' "$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.upload" | sed 's/^ *//')"
OUTTXT="$(
    type=up
    eval "$(awk '/^dots\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$SANDBOX/funcs.sh")"
    eval "$(awk '/^echo\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$SANDBOX/funcs.sh")"
    handleWarning() { [[ ${dotsOpen:-0} -eq 1 ]] && echo "Warning"; echo "warning: $1"; }
    dotsOpen=0
    dots "Saving original partition table"
    saveOriginalPartitions /dev/sda "$img" 1 2>&1
    eval "$UPCLOSE"
)"
assert "console, no entry matches: no bare Done line" "$(grep -c '^Done$' <<< "$OUTTXT")" "0"

# a failed capture: the conversion happened, then the real handleError runs
newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$(entry 80 07 821248 1275871)" "$EMPTY"
cp "$DISK" "$SANDBOX/lba0.orig"
( type=up; saveOriginalPartitions /dev/sda "$img" 1 >/dev/null 2>&1 )
assert "failed capture: the RAM record exists, outside the image folder" \
    "$(ls "$SANDBOX"/hybrid-src.* 2>/dev/null | wc -l)/$(ls "$img" | grep -c 'hybrid-src')" "1/0"
assert "failed capture: the source is protective before the error" "$(tablehex "$DISK")" "$PROT"
(
    type=up; isdebug=1
    contentCleanup() { :; }
    reportToServer() { :; }
    removeFosSecrets() { :; }
    realHandleError "capture failed" >/dev/null 2>&1
)
assert "failed capture: handleError puts the source LBA0 back byte for byte" "$(cmp "$DISK" "$SANDBOX/lba0.orig" && echo same)" "same"
assert "failed capture: the record is removed" "$(ls "$SANDBOX"/hybrid-src.* 2>/dev/null | wc -l)" "0"

# no conversion happened: handleError writes nothing
newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$EMPTY" "$EMPTY"
(
    type=up; isdebug=1
    contentCleanup() { :; }
    reportToServer() { :; }
    removeFosSecrets() { :; }
    realHandleError "capture failed" >/dev/null 2>&1
)
assert "handleError without a conversion writes nothing" "$(nlines "$SANDBOX/dd.writes")" "0"

newcase
mklba0 "$EE" "$(entry 00 83 999 5)" "$EMPTY" "$EMPTY"
cp "$DISK" "$SANDBOX/lba0.orig"
( type=up; saveOriginalPartitions /dev/sda "$img" 1 >/dev/null 2>&1 )
assert "resizable, nothing matches: the source is not written" "$(nlines "$SANDBOX/dd.writes")" "0"

# the RAM record cannot be written: no conversion, and the capture stops
newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$(entry 80 07 821248 1275871)" "$EMPTY"
cp "$DISK" "$SANDBOX/lba0.orig"
mkdir "$SANDBOX/hybrid-src.1"
( type=up; saveOriginalPartitions /dev/sda "$img" 1 >/dev/null 2>&1 )
assert "record write fails: the capture stops with the save error" \
    "$(grep -c 'Could not save the hybrid MBR of /dev/sda' "$SANDBOX/errors" 2>/dev/null)" "1"
assert "record write fails: the source LBA0 is unchanged" "$(cmp "$DISK" "$SANDBOX/lba0.orig" && echo same)" "same"
rmdir "$SANDBOX/hybrid-src.1"

newcase
mklba0 "$EE" "$EMPTY" "$EMPTY" "$EMPTY"
( type=up; restoreSourceHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
assert "restoreSourceHybridMBR without a file is a no-op" "$(nlines "$SANDBOX/dd.writes")" "0"

newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$EMPTY" "$EMPTY"
( type=up; saveOriginalPartitions /dev/sda "$img" 1 >/dev/null 2>&1 )
# a put-back that cannot make the disk hybrid again warns and does not stop
printf 'disk=/dev/sda\ntable=%s\n' "$PROT" > "$SANDBOX/hybrid-src.1"
( type=up; restoreSourceHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
assert "put-back that does not read hybrid warns" "$(cat "$SANDBOX/warnings")" \
    "The hybrid MBR on /dev/sda could not be restored after the capture. The image is complete."

# --- 5. a hybrid disk is a valid table type for the resize and restore -------
newcase
mklba0 "$EE" "$(entry 00 af 206848 614400)" "$EMPTY" "$EMPTY"
getDiskFromPartition() { disk=/dev/sda; }
# sourceTableWritten: applySfdiskPartitions sets it when the real one writes
resizeSfdiskPartition() { echo "resize $*" >> "$SANDBOX/fake.calls"; sourceTableWritten=1; }
restoreSfdiskPartitions() { echo "restore $*" >> "$SANDBOX/fake.calls"; }
( type=up; saveOriginalPartitions /dev/sda "$img" 1 >/dev/null 2>&1; resizePartition /dev/sda2 1000 "$img" >/dev/null 2>&1; restoreOriginalPartitions /dev/sda "$img" 1 >/dev/null 2>&1 )
assert "resizePartition and restoreOriginalPartitions accept a hybrid disk" \
    "$(cat "$SANDBOX/fake.calls" 2>/dev/null)|$(cat "$SANDBOX/errors" 2>/dev/null)" \
    "resize /dev/sda2 1000 $img
restore /dev/sda $SANDBOX/original.partitions|"

# --- 6. deploy: restoreHybridMBR -------------------------------------------
# "boot type" of MBR slot <n> of the disk image
slotinfo() { echo "$(od -An -v -tx1 -j$((446 + 16 * ($1 - 1))) -N1 "$DISK" | tr -d ' ') $(od -An -v -tx1 -j$((446 + 16 * ($1 - 1) + 4)) -N1 "$DISK" | tr -d ' ')"; }
hybridcalls() { cat "$SANDBOX/hybrid.calls" 2>/dev/null; }
# a target whose MBR is protective, as restorePartitionTablesAndBootLoaders leaves it
target() { mklba0 "$EE" "$EMPTY" "$EMPTY" "$EMPTY"; }
# the file a capture of the Boot Camp layout writes (round trip through saveHybridMBR)
bootcampfile() {
    mklba0 "$EE" "$(entry 00 af 206848 614400)" "$(entry 80 07 821248 1275871)" "$EMPTY"
    ( type=up; saveHybridMBR /dev/sda "$img" "${1:-1}" >/dev/null 2>&1 )
    rm -f "$SANDBOX/warnings" "$SANDBOX/save.calls"
    target
}

newcase
bootcampfile
( type=down; restoreHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
assert "Boot Camp: sgdisk --hybrid=2:3" "$(hybridcalls)" "--hybrid=2:3"
assert "Boot Camp: slot 1 is EE, boot 00" "$(slotinfo 1)" "00 ee"
assert "Boot Camp: slot 2 keeps type af, boot 00" "$(slotinfo 2)" "00 af"
assert "Boot Camp: slot 3 keeps type 07 and the boot flag" "$(slotinfo 3)" "80 07"
assert "Boot Camp: slot 4 stays empty" "$(slotinfo 4)" "00 00"
assert "Boot Camp: the disk reads hybrid" "$(mbrState /dev/sda)" "hybrid"
assert "Boot Camp: no handleError" "$(cat "$SANDBOX/errors" 2>/dev/null)" ""
assert "Boot Camp: the LBA0 scratch copy is removed" "$(ls "$SANDBOX"/hybrid-lba0.* 2>/dev/null | wc -l)" "0"

newcase
{ echo "$HDR"; echo "table=$PROT"
  echo "slot=1 part=1 type=ef boot=80"; echo "slot=2 part=2 type=83 boot=00"; echo "slot=3 part=ee type=ee boot=00"; } > "$img/d1.hybrid"
target
( type=down; restoreHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
assert "EE last: sgdisk --hybrid=1:2:EE" "$(hybridcalls)" "--hybrid=1:2:EE"
assert "EE last: slot 1 is part 1 with type ef and the boot flag" "$(slotinfo 1)" "80 ef"
assert "EE last: slot 2 keeps type 83" "$(slotinfo 2)" "00 83"
assert "EE last: slot 3 is EE" "$(slotinfo 3)" "00 ee"
assert "EE last: the disk reads hybrid" "$(mbrState /dev/sda)" "hybrid"

newcase
{ echo "$HDR"; echo "table=$PROT"
  echo "slot=1 part=ee type=ee boot=80"; echo "slot=2 part=3 type=0c boot=00"; } > "$img/d1.hybrid"
target
( type=down; restoreHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
assert "EE first with a boot flag on EE: slots follow the new layout" "$(hybridcalls)|$(slotinfo 1)|$(slotinfo 2)" "--hybrid=3|80 ee|00 0c"

newcase
bootcampfile 2
( type=down; restoreHybridMBR /dev/sda 2 "$img" >/dev/null 2>&1 )
assert "disk number 2 reads d2.hybrid" "$(hybridcalls)" "--hybrid=2:3"

newcase
target
( type=down; restoreHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
assert "no d1.hybrid (plain GPT or old image): no sgdisk call, no write" "$(hybridcalls)|$(nlines "$SANDBOX/dd.writes")|$(nlines "$SANDBOX/errors")" "|0|0"

newcase
bootcampfile
( type=down; nombr=1; restoreHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
assert "nombr=1: no sgdisk call, no write" "$(hybridcalls)|$(nlines "$SANDBOX/dd.writes")" "|0"

# malformed files: handleError names the file and the line, nothing is written
malformed() {
    local name="$1"
    shift
    newcase
    { echo "$HDR"; echo "table=$PROT"; printf '%s\n' "$@"; } > "$img/d1.hybrid"
    target
    ( type=down; restoreHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
    local e
    e="$(cat "$SANDBOX/errors" 2>/dev/null)"
    if [[ $e == *"Image file $img/d1.hybrid is malformed: "* && -z $(hybridcalls) && $(nlines "$SANDBOX/dd.writes") -eq 0 ]]; then
        verdict "malformed: $name" ok
    else
        verdict "malformed: $name" bad "errors='$e' calls='$(hybridcalls)'"
    fi
}
malformed "four hybrid partitions" "slot=1 part=1 type=83 boot=00" "slot=2 part=2 type=83 boot=00" \
    "slot=3 part=3 type=83 boot=00" "slot=4 part=4 type=83 boot=00"
malformed "type is not hex" "slot=1 part=2 type=zz boot=00"
malformed "part 0" "slot=1 part=0 type=83 boot=00"
malformed "part 129" "slot=1 part=129 type=83 boot=00"
malformed "boot is not 80 or 00" "slot=1 part=2 type=83 boot=7f"
malformed "slot 5" "slot=5 part=2 type=83 boot=00"
malformed "EE with a non-EE type" "slot=1 part=ee type=83 boot=00" "slot=2 part=2 type=83 boot=00"
malformed "no partition line" "slot=1 part=ee type=ee boot=00"

newcase
bootcampfile
( type=down; FAKE_HYBRID_FAIL="Warning: partition 3 ends past 2 TiB" restoreHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
e="$(cat "$SANDBOX/errors" 2>/dev/null)"
if [[ $e == *"Could not rebuild the hybrid MBR on /dev/sda (sgdisk --hybrid=2:3): Warning: partition 3 ends past 2 TiB"* ]]; then
    verdict "sgdisk failure: handleError carries the command and its output" ok
else
    verdict "sgdisk failure: handleError carries the command and its output" bad "errors='$e'"
fi

newcase
bootcampfile
( type=down; FAKE_GDISK_MBR=protective restoreHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
e="$(cat "$SANDBOX/errors" 2>/dev/null)"
if [[ $e == *"The hybrid MBR on /dev/sda was not written (gdisk reports MBR: protective)"* ]]; then
    verdict "a disk that does not read hybrid afterward: handleError" ok
else
    verdict "a disk that does not read hybrid afterward: handleError" bad "errors='$e'"
fi

newcase
bootcampfile
( type=down; FAKE_DD_READ_FAIL=1 restoreHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
e="$(cat "$SANDBOX/errors" 2>/dev/null)"
if [[ $e == *"Could not read the MBR of /dev/sda to set the hybrid entries"* ]]; then
    verdict "LBA0 read failure: handleError names the disk" ok
else
    verdict "LBA0 read failure: handleError names the disk" bad "errors='$e'"
fi

newcase
bootcampfile
( type=down; FAKE_DD_WRITE_FAIL=1 restoreHybridMBR /dev/sda 1 "$img" >/dev/null 2>&1 )
e="$(cat "$SANDBOX/errors" 2>/dev/null)"
if [[ $e == *"Could not write the hybrid MBR to /dev/sda"* ]]; then
    verdict "LBA0 write failure: handleError names the disk" ok
else
    verdict "LBA0 write failure: handleError names the disk" bad "errors='$e'"
fi

# the call sites: where the rebuild runs in a deploy
body="$(awk '/^performRestore\(\)/{f=1} f{print} f&&/^}/{exit}' "$REPO_LIB/funcs.sh")"
assert "performRestore rebuilds after makeAllSwapSystems, once per disk" \
    "$(grep -n 'makeAllSwapSystems \|restoreHybridMBR \|let disk_number' <<< "$body" | sed -e 's/^[0-9]*://' -e 's/^ *//' | tr '\n' '|')" \
    'makeAllSwapSystems "$disk" "$disk_number" "$imagePath" "$imgPartitionType"|restoreHybridMBR "$disk" "$disk_number" "$imagePath"|let disk_number+=1|'
FD="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.download"
assert "fog.download rebuilds in the MBR-only branch, not after putDataBack" \
    "$(awk '/^if \[\[ \$imgPartitionType != mbr \]\]/{f=1} f{print} f&&/^fi/{exit}' "$FD" | sed -e 's/^ *//' | tr '\n' '|')" \
    'if [[ $imgPartitionType != mbr ]]; then|putDataBack|else|echo " * Skipping partition restore (MBR Only)"|restoreHybridMBROnly|fi|'
assert "the MBR-only helper numbers disks like the mpa loop" \
    "$(awk '/^restoreHybridMBROnly\(\)/{f=1} f{print} f&&/^}/{exit}' "$FD" | grep -c 'restoreHybridMBR "\$hybriddisk" "\$hybridnumber" "\$imagePath"\|restoreHybridMBR "\$hd" 1 "\$imagePath"')" "2"

[[ $fail -eq 0 ]] && echo "PASS" || echo "FAIL"
exit $fail
