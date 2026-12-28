#!/bin/bash
#
# Assertion harness for saveGRUB() and restoreGRUB() in funcs.sh: the copy of
# the sectors before the first partition, d<N>.mbr.
#
#   tests/checks/boot-loader-copy.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/boot-loader-copy.sh   # another tree
#
# sfdisk counts in logical sectors and dd in blocks of 512 bytes. On a disk with
# sectors of 4096 bytes the image got one eighth of the area. A deploy counted
# the blocks that d<N>.mbr uses on the share, so the end of a sparse file was not
# written.
#
# What this harness locks:
#
#   1. A capture saves everything before the first partition, 1 MiB at most, for
#      sectors of 512 and of 4096 bytes. A start at 8 or 63 on a disk with
#      sectors of 512 bytes still saves one sector.
#   2. A disk without partitions saves nothing and is no error.
#   3. A deploy writes every byte of d<N>.mbr, and nothing after it, for a file
#      of any size. An empty file writes nothing.
#   4. A deploy of an image from a 4K disk never writes past the first partition.
#
# Mechanism: the disks are files. PATH doubles of sfdisk, lsblk, blockdev and
# flock give the geometry. dd is the real one, with conv=notrunc: a disk does not get
# shorter when dd writes to it.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT
export WORK
mkdir -p "$WORK/bin" "$WORK/lib" "$WORK/tmp" "$WORK/image"
cp "$REPO_LIB"/* "$WORK/lib/" 2>/dev/null
for f in funcs.sh partition-funcs.sh; do
    sed -e "s#\([ \"=>]\)/tmp/#\1$WORK/tmp/#g" -e "s#/usr/share/fog/lib#$WORK/lib#g" "$REPO_LIB/$f" > "$WORK/lib/$f"
done

cat > "$WORK/bin/flock" <<'STUB'
#!/bin/bash
shift
exec "$@"
STUB
# START is the first sector of the first partition. Empty: no partition table.
cat > "$WORK/bin/sfdisk" <<'STUB'
#!/bin/bash
[[ $1 == -d && -n $START ]] || exit 1
cat <<DUMP
label: gpt
device: $2
unit: sectors
sector-size: ${SECTOR:-512}

${2}1 : start=$(printf '%12s' $((START + 100000))), size=        2048, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
${2}2 : start=$(printf '%12s' "$START"), size=        2048, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
DUMP
STUB
cat > "$WORK/bin/blockdev" <<'STUB'
#!/bin/bash
[[ $1 == --getss ]] && echo "$SECTOR"
STUB
printf '#!/bin/bash\n[[ -n $START ]] && echo "${*: -1}1 part"\n' > "$WORK/bin/lsblk"
chmod +x "$WORK/bin"/*
export PATH="$WORK/bin:$PATH" START SECTOR

# shellcheck disable=SC1091
. "$WORK/lib/funcs.sh" >/dev/null 2>&1
dd() { command dd "$@" conv=notrunc; }
runPartprobe() { :; }
handleError() { echo "handleError: $1"; exit 1; }

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"; PASS=$((PASS + 1))
    else
        echo "FAIL: $1"; echo "      $2"; FAIL=$((FAIL + 1))
    fi
}
add() { why="${why:+$why; }$1"; }
size() { stat -c %s "$1" 2>/dev/null || echo none; }

SOURCE="$WORK/source"
TARGET="$WORK/target"
MBR="$WORK/image/d1.mbr"
# Letters only, so no block of the source can look like GRUB or like the target
head -c 3145728 /dev/urandom | base64 -w0 | tr -c 'A-F' 'A-F' | head -c 2097152 > "$SOURCE"
head -c 2097152 /dev/zero | tr '\0' 'z' > "$WORK/blank"

# save <sector size> <first start>
save() {
    SECTOR=$1 START=$2
    rm -f "$WORK/image"/*
    type=up
    OUT="$(saveGRUB "$SOURCE" 1 "$WORK/image" 2>&1)"
    RC=$?
}
# restore: deploys d1.mbr to a disk that is full of z
restore() {
    cp "$WORK/blank" "$TARGET"
    type=down
    OUT="$(restoreGRUB "$TARGET" 1 "$WORK/image" 2>&1)"
    RC=$?
}
# written <bytes>: the target has these first bytes of d1.mbr, and no other change
written() {
    [[ $RC -eq 0 && -z $OUT ]] || add "exit $RC: $OUT"
    [[ $(size "$TARGET") -eq 2097152 ]] || add "the target has $(size "$TARGET") bytes"
    cmp -s -n "$1" "$MBR" "$TARGET" || add "the first $1 bytes are not those of d1.mbr"
    cmp -s <(tail -c +$(($1 + 1)) "$TARGET") <(tail -c +$(($1 + 1)) "$WORK/blank") || add "wrote after byte $1"
}

# 1. What a capture saves
while read -r sector start want; do
    [[ $sector == none ]] && sector=""
    save "$sector" "$start"
    why=""
    [[ $RC -eq 0 && -z $OUT ]] || add "exit $RC: $OUT"
    [[ $(size "$MBR") == "$want" ]] || add "d1.mbr has $(size "$MBR") bytes"
    cmp -s -n "$want" "$SOURCE" "$MBR" || add "d1.mbr is not the start of the disk"
    note "capture: sector size '$sector', first start $start: $want bytes" "$why"
done <<'CASES'
4096 256 1048576
4096 6 24576
4096 8 32768
4096 63 258048
4096 512 1048576
512 2048 1048576
512 34 17408
512 63 512
512 8 512
512 4096 1048576
none 2048 1048576
none 63 512
unknown 2048 1048576
CASES

# 2. No partitions
save 4096 ""
why=""
[[ $RC -eq 0 && -z $OUT ]] || add "exit $RC: $OUT"
[[ -s $MBR ]] && add "d1.mbr has $(size "$MBR") bytes"
note "capture: a disk without partitions saves nothing and is no error" "$why"

# 3. What a deploy writes
rm -f "$MBR"
truncate -s 1048576 "$MBR"
for at in 0 255; do command dd if="$SOURCE" of="$MBR" bs=4096 count=1 seek=$at conv=notrunc 2>/dev/null; done
restore
why=""
written 1048576
note "deploy: every byte of a sparse d1.mbr" "$why"

while read -r bytes want; do
    head -c "$bytes" "$SOURCE" > "$MBR"
    restore
    why=""
    written "$want"
    note "deploy: a file of $bytes bytes writes $want" "$why"
done <<'CASES'
1048576 1048576
32256 32256
4096 4096
1000 1000
512 512
0 0
CASES

# 4. From a 4K disk to a 4K disk
for start in 1 6 8 256; do
    save 4096 $start
    restore
    why=""
    written $((start * 4096))
    note "4K disk: a deploy writes up to the first partition at $start, and not past it" "$why"
done

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
