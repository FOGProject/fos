#!/bin/bash
#
# Assertion harness for fos#286: a resizable capture of a ChromeOS disk.
#
#   tests/checks/overlap-and-tiny-partitions.sh   # run all cases, exit non-zero on any failure
#
# Two bugs in procsfdisk.awk, one caller change in funcs.sh:
#
#   1. check_overlap tested one direction only: it caught a partition that
#      starts at or before new_start, and missed one that starts INSIDE the new
#      extent. The movePartition loop moved ROOT-B onto OEM and EFI-SYSTEM with
#      rc 0, then sfdisk refused the table ("Sector 266240 already used") and
#      the capture aborted.
#   2. fill_disk aligned every non-fixed partition down to SECTOR_SIZE (256 KiB
#      at 512-byte sectors). A 1-sector ChromeOS placeholder (KERN-C, ROOT-C,
#      reserved, RWFW) became size 0, was skipped in placement, and the next
#      partition was placed over it.
#   3. movePartition now keeps a partition in place when the awk refuses the
#      move, instead of feeding the awk's ERROR line to sfdisk.
#
# The fixture is a real `sfdisk -d` of a ChromeOS disk (tests/checks/fixtures/
# sfdisk-quoted-commas/chromeos-gpt.sfdisk). When a real sfdisk is present, it
# checks each computed table with --no-act on a sparse file of the disk's size.
#
# A red-proof run points FOS_TEST_AWK and FOS_TEST_FUNCS at older copies.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"
FIX="$HERE/fixtures/sfdisk-quoted-commas/chromeos-gpt.sfdisk"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }
[[ -f $REPO_LIB/procsfdisk.awk ]] || { echo "ERROR: cannot find procsfdisk.awk under $REPO_LIB" >&2; exit 2; }
[[ -f $FIX ]] || { echo "ERROR: cannot find $FIX" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

AWKFILE="${FOS_TEST_AWK:-$REPO_LIB/procsfdisk.awk}"
FUNCSFILE="${FOS_TEST_FUNCS:-$REPO_LIB/funcs.sh}"

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh.orig"
sed -e "s#/usr/share/fog/lib/procsfdisk\.awk#awk -f $AWKFILE#g" \
    "$SANDBOX/partition-funcs.sh.orig" > "$SANDBOX/partition-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    "$FUNCSFILE" > "$SANDBOX/funcs.sh"

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
cat > "$STUBBIN/flock" <<'STUB'
#!/bin/bash
shift
exec "$@"
STUB
# `sfdisk -d` prints the current table; any other call is a write the case did
# not expect.
cat > "$STUBBIN/sfdisk" <<'STUB'
#!/bin/bash
cat "$TABLE"
STUB
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
case "$1" in
    --getsz)   printf '%s\n' "$FAKE_GETSZ" ;;
    --getss)   printf '%s\n' 512 ;;
    --getpbsz) printf '%s\n' 512 ;;
esac
exit 0
STUB
chmod +x "$STUBBIN"/*
export PATH="$STUBBIN:$PATH"
REALSFDISK="$(PATH=/usr/sbin:/usr/bin:/sbin:/bin command -v sfdisk)"

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; [[ -n $2 ]] && echo "      $2"; FAIL=$((FAIL + 1)); }

DISK_A=500118192
DISK_B=1953525168

# awk_run <extra -v args...> -- <files...>: run the awk on a table, as processSfdisk does.
awk_run() {
    local args=()
    while [[ $1 != -- ]]; do args+=("$1"); shift; done
    shift
    awk -f "$AWKFILE" -v SECTOR_SIZE=512 -v CHUNK_SIZE=512 -v MIN_START=64 \
        -v LOGICAL_SECTOR_SIZE=512 "${args[@]}" "$@"
}

# sfdisk_accepts <table> <disk sectors>: real sfdisk --no-act on a sparse file.
sfdisk_accepts() {
    [[ -n $REALSFDISK ]] || return 0
    local img="$SANDBOX/img.$$"
    rm -f "$img"; truncate -s $(( $2 * 512 )) "$img"
    SFDISK_MSG="$("$REALSFDISK" --no-act "$img" < "$1" 2>&1)"
    local rc=$?
    rm -f "$img"
    return $rc
}

# overlaps <table>: print every pair of partitions whose extents intersect.
overlaps() {
    awk '
        /^\/dev\// {
            n++; dev[n] = $1
            s = $0; sub(/.*start= */, "", s); sub(/,.*/, "", s); st[n] = s + 0
            z = $0; sub(/.*size= */, "", z); sub(/,.*/, "", z); sz[n] = z + 0
        }
        END { for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++)
            if (sz[i] > 0 && sz[j] > 0 && st[i] < st[j] + sz[j] && st[j] < st[i] + sz[i])
                print dev[i], "and", dev[j] }' "$1"
}

# psize <table> <dev>
psize() { sed -n "s#^$2 : .*size= *\([0-9]\{1,\}\).*#\1#p" "$1" | head -1; }

# The shrunk table a resizable capture starts from: ChromeOS p1 shrunk to its
# minimum, 2254857830 bytes (4404020 sectors).
awk_run -v action=resize -v target=/dev/vda1 -v sizePos=2254857830 -v diskSize=$DISK_A \
    -- "$FIX" > "$SANDBOX/min.table" 2>/dev/null

# ---------------------------------------------------------------------------
# 1. check_overlap: a new extent that covers the NEXT partition's start.
cat > "$SANDBOX/two.mbr" <<'EOF'
label: dos
label-id: 0x12345678
device: /dev/sda
unit: sectors
sector-size: 512

/dev/sda1 : start=        2048, size=        1000, type=83
/dev/sda2 : start=        4000, size=        1000, type=83
EOF
OUT="$(awk_run -v action=resize -v target=/dev/sda1 -v sizePos=$(( 3000 * 512 )) -v diskSize=100000 -- "$SANDBOX/two.mbr" 2>&1)"
if [[ $OUT == *"ERROR:"* && $(psize <(printf '%s\n' "$OUT") /dev/sda1) -eq 1000 ]]; then
    pass "a new extent that covers the next partition's start is flagged and refused"
else
    fail "overlap into the next partition" "$OUT"
fi
OUT="$(awk_run -v action=resize -v target=/dev/sda1 -v sizePos=$(( 1500 * 512 )) -v diskSize=100000 -- "$SANDBOX/two.mbr" 2>&1)"
if [[ $OUT != *"ERROR:"* && $(psize <(printf '%s\n' "$OUT") /dev/sda1) -eq 1500 ]]; then
    pass "a new extent that fits before the next partition is accepted"
else
    fail "resize that fits" "$OUT"
fi

# 1b. MBR extended containers, type 5 and 85 (Linux extended): a primary may not
#     overlap the container, and the container may be resized over its logicals.
for ext in 5 85; do
cat > "$SANDBOX/ext.$ext" <<EOF
label: dos
label-id: 0x12345678
device: /dev/sda
unit: sectors
sector-size: 512

/dev/sda1 : start=        2048, size=        1000, type=83
/dev/sda2 : start=        4000, size=      400000, type=$ext
/dev/sda5 : start=        4064, size=      150000, type=83
/dev/sda6 : start=      154128, size=      200000, type=83
EOF
    # 2016 sectors ends sda1 in the EBR gap (4000-4064): it overlaps the container
    # but no logical, so only the primary-vs-container test can refuse it.
    OUT="$(awk_run -v action=resize -v target=/dev/sda1 -v sizePos=$(( 2016 * 512 )) -v diskSize=1000000 -- "$SANDBOX/ext.$ext" 2>&1)"
    if [[ $OUT == *"ERROR:"* && $(psize <(printf '%s\n' "$OUT") /dev/sda1) -eq 1000 ]]; then
        pass "type $ext container: a primary resized over the container's start is refused"
    else
        fail "primary over type $ext container" "$OUT"
    fi
    # 1952 sectors ends sda1 exactly at the container's start: adjacent, not overlapping.
    OUT="$(awk_run -v action=resize -v target=/dev/sda1 -v sizePos=$(( 1952 * 512 )) -v diskSize=1000000 -- "$SANDBOX/ext.$ext" 2>&1)"
    if [[ $OUT != *"ERROR:"* && $(psize <(printf '%s\n' "$OUT") /dev/sda1) -eq 1952 ]]; then
        pass "type $ext container: a primary ending at the container's start is accepted"
    else
        fail "primary next to type $ext container" "$OUT"
    fi
    OUT="$(awk_run -v action=resize -v target=/dev/sda2 -v sizePos=$(( 410000 * 512 )) -v diskSize=1000000 -- "$SANDBOX/ext.$ext" 2>&1)"
    if [[ $OUT != *"ERROR:"* && $(psize <(printf '%s\n' "$OUT") /dev/sda2) -eq 410000 ]]; then
        pass "type $ext container resized over its logicals is accepted"
    else
        fail "resize of a type $ext container" "$OUT"
    fi
    FILL="$SANDBOX/fill.ext.$ext"
    awk_run -v action=filldisk -v target=/dev/sda -v sizePos=4000000 -v diskSize=4000000 -v MIN_START=2048 \
        -- "$SANDBOX/ext.$ext" > "$FILL" 2>&1
    RC=$?
    cs=$(sed -n 's#^/dev/sda2 : start= *\([0-9]*\),.*#\1#p' "$FILL"); cz=$(psize "$FILL" /dev/sda2)
    inside=1
    for n in 5 6; do
        ls=$(sed -n "s#^/dev/sda$n : start= *\([0-9]*\),.*#\1#p" "$FILL"); lz=$(psize "$FILL" /dev/sda$n)
        (( ls >= cs && ls + lz <= cs + cz )) || inside=0
    done
    if [[ $RC -eq 0 && $inside -eq 1 ]]; then
        pass "filldisk with a type $ext container keeps the logicals inside it"
    else
        fail "filldisk with a type $ext container" "rc=$RC container=$cs+$cz
$(cat "$FILL")"
    fi
done

# ---------------------------------------------------------------------------
# 2. movePartition: ROOT-B (p5) moved after KERN-B (p4) would land on OEM (p8).
run_moves() {
    # run_moves <table file> <partition list>: the fog.upload move loop, in place.
    (
        export TABLE="$1" FAKE_GETSZ=$DISK_A
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        getDiskFromPartition() { disk=/dev/vda; }
        getPartBlockSize() { printf -v "$2" '%s' 512; }
        applySfdiskPartitions() { cp "$2" "$TABLE"; }
        handleError() { echo "handleError: $*"; exit 1; }
        debugPause() { :; }; majorDebugEcho() { :; }; majorDebugPause() { :; }
        ismajordebug=0
        prev=""
        for part in $2; do
            movePartition "$part" "$prev"
            prev="$part"
        done
    )
}
cp "$SANDBOX/min.table" "$SANDBOX/t.one"
cat "$SANDBOX/t.one" > "$SANDBOX/t.one.before"
MOVEOUT="$(run_moves "$SANDBOX/t.one" "/dev/vda4 /dev/vda5")"
MOVERC=$?
if [[ $MOVERC -eq 0 && $MOVEOUT != *handleError* ]] && cmp -s "$SANDBOX/t.one" "$SANDBOX/t.one.before"; then
    pass "moving p5 after p4's end is refused: table unchanged, capture continues"
else
    fail "refused move" "rc=$MOVERC $MOVEOUT"
fi

# The whole loop over p1..p12, as fog.upload runs it.
cp "$SANDBOX/min.table" "$SANDBOX/t.all"
MOVEOUT="$(run_moves "$SANDBOX/t.all" "$(seq -f '/dev/vda%g' 1 12 | tr '\n' ' ')")"
MOVERC=$?
OV="$(overlaps "$SANDBOX/t.all")"
if [[ $MOVERC -eq 0 && -z $OV ]] && sfdisk_accepts "$SANDBOX/t.all" $DISK_A; then
    pass "the p1..p12 move loop yields a table with no overlap that sfdisk accepts"
else
    fail "move loop" "rc=$MOVERC overlaps='${OV//$'\n'/; }' sfdisk: $SFDISK_MSG $MOVEOUT"
fi

# ---------------------------------------------------------------------------
# 3. fill_disk with no fixedList: 1-sector partitions keep their size.
for disk in $DISK_A $DISK_B; do
    FILL="$SANDBOX/fill.$disk"
    awk_run -v action=filldisk -v target=/dev/vda -v sizePos=$disk -v diskSize=$disk \
        -- "$SANDBOX/min.table" "$FIX" > "$FILL" 2>&1
    RC=$?
    zeros="$(awk '/^\/dev\// { z = $0; sub(/.*size= */, "", z); sub(/,.*/, "", z); if (z + 0 == 0) print $1 }' "$FILL")"
    OV="$(overlaps "$FILL")"
    ones=0
    for n in 6 7 9 10 11; do [[ $(psize "$FILL" /dev/vda$n) -eq 1 ]] && ones=$((ones + 1)); done
    if [[ $RC -eq 0 && -z $zeros && -z $OV && $ones -eq 5 ]] && sfdisk_accepts "$FILL" "$disk"; then
        pass "filldisk, no fixedList, $disk sectors: rc 0, no size 0, 1-sector partitions kept, no overlap, sfdisk accepts"
    else
        fail "filldisk at $disk sectors" "rc=$RC zero='${zeros//$'\n'/ }' ones=$ones overlaps='${OV//$'\n'/; }' sfdisk: $SFDISK_MSG"
    fi
done

echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] && echo "PASS" || echo "FAIL"
[[ $FAIL -eq 0 ]]
