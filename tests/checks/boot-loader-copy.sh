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
#      sectors of 512 and of 4096 bytes. The size comes from the table, or from
#      blockdev when the table does not have it. Without a size the capture stops.
#   2. A disk without partitions saves nothing and is no error.
#   3. A deploy writes every byte of d<N>.mbr up to the first partition (5), and
#      nothing after it, for a file of any size. An empty file writes nothing.
#   4. A deploy of an image from a 4K disk never writes past the first partition.
#   5. A deploy never writes into the first partition of the stored table. An
#      image without a stored table, or with one that has no partition, gets the
#      whole file. When the deploy needs the sector size of the disk and does not
#      get it, it stops before it writes.
#   6. The same with the real sgdisk and sfdisk, for a GPT with a partition at
#      34: the GPT backup in d<N>.mbr has 35 blocks. "MBR only", and "all" with
#      no file for that partition, leave its data alone and restore the table.
#   7. An MBR disk can have a damaged header of an old GPT that fixparts does not
#      remove. d<N>.mbr does not get its "EFI PART": a deploy took that image for
#      a GPT one and stopped after the erase. The disk keeps it. A GPT and a
#      hybrid disk stay GPT.
#   8. An older image that has the text counts as MBR only when its MBR has no EE
#      entry and its stored table says dos. A GPT image can have no EE entry.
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
PATH="$PATH:/usr/sbin:/sbin"
for t in sfdisk sgdisk gdisk; do
    command -v "$t" >/dev/null || { echo "FAIL: $t is not installed (on Debian the check needs fdisk and gdisk)"; exit 1; }
done
REAL_SFDISK="$(command -v sfdisk)"
export REAL_SFDISK
# START is the first sector of the first partition. Empty: no partition table.
# real: the disk has a table that the real sfdisk reads. IN_TABLE is the sector
# size that the table has, SECTOR the one that blockdev prints. Empty: none.
cat > "$WORK/bin/sfdisk" <<'STUB'
#!/bin/bash
[[ $START == real ]] && exec "$REAL_SFDISK" "$@"
[[ $1 == -d && -n $START ]] || exit 1
cat <<DUMP
label: gpt
device: $2
unit: sectors
${IN_TABLE:+sector-size: $IN_TABLE}

${2}1 : start=$(printf '%12s' $((START + 100000))), size=        2048, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
${2}2 : start=$(printf '%12s' "$START"), size=        2048, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
DUMP
STUB
cat > "$WORK/bin/blockdev" <<'STUB'
#!/bin/bash
[[ $1 == --getss ]] && echo "$SECTOR"
[[ $1 == --getsize64 ]] && stat -c %s "$2"
STUB
printf '#!/bin/bash\n[[ -n $START ]] && echo "${*: -1}1 part"\n' > "$WORK/bin/lsblk"
chmod +x "$WORK/bin"/*
export PATH="$WORK/bin:$PATH" START SECTOR IN_TABLE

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

# save <sector size> <first start> [sector size in the table]
save() {
    SECTOR=$1 START=$2 IN_TABLE=${3-$1}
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
while read -r intable sector start want; do
    name="capture: sector size $intable in the table, $sector from blockdev, first start $start"
    save "${sector/none/}" "$start" "${intable/none/}"
    why=""
    if [[ $want == stop ]]; then
        [[ $RC -eq 1 && $OUT == *"Could not read the sector size of $SOURCE. Check this disk, or capture with the Raw image type."* ]] || add "exit $RC: $OUT"
        [[ -e $MBR ]] && add "d1.mbr has $(size "$MBR") bytes"
        note "$name: the capture stops" "$why"
        continue
    fi
    [[ $RC -eq 0 && -z $OUT ]] || add "exit $RC: $OUT"
    [[ $(size "$MBR") == "$want" ]] || add "d1.mbr has $(size "$MBR") bytes"
    cmp -s -n "$want" "$SOURCE" "$MBR" || add "d1.mbr is not the start of the disk"
    note "$name: $want bytes" "$why"
done <<'CASES'
4096 4096 256 1048576
4096 4096 6 24576
4096 4096 8 32768
4096 4096 63 258048
4096 4096 512 1048576
512 512 2048 1048576
512 512 34 17408
512 512 63 32256
512 512 8 4096
512 512 4096 1048576
512 none 63 32256
4096 none 6 24576
none 512 63 32256
none 4096 6 24576
none none 63 stop
none unknown 2048 stop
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

# 5. The first partition of the stored table is the end
# table <file> <start>...: a stored table with partitions at these sectors
table() {
    local file="$WORK/image/$1" start
    shift
    echo "label: gpt" > "$file"
    for start in "$@"; do
        echo "/dev/sda1 : start=$(printf '%12s' "$start"), size=        2048, name=\"start=1\"" >> "$file"
    done
}
while IFS='|' read -r name sector tables want; do
    SECTOR=$sector
    rm -f "$WORK/image"/*
    head -c 17920 "$SOURCE" > "$MBR"
    eval "$tables"
    restore
    why=""
    if [[ $want == stop ]]; then
        [[ $RC -eq 1 && $OUT == *"Could not read the sector size of $TARGET, so FOS did not write the boot loader."* ]] || add "exit $RC: $OUT"
        cmp -s "$TARGET" "$WORK/blank" || add "wrote to the disk"
    else
        written "$want"
    fi
    note "deploy of 17920 bytes, $name: $want" "$why"
done <<'CASES'
first partition at 34|512|table d1.partitions 4096 34|17408
only in the minimum table|512|table d1.partitions 40; table d1.minimum.partitions 34|17408
only a legacy table|512|table d1.original.partitions 34|17408
first partition at 2 on a 4K disk|4096|table d1.partitions 2|8192
first partition at 34 on a 4K disk|4096|table d1.partitions 34|17920
first partition at 2048|512|table d1.partitions 2048|17920
an empty entry at 0|512|table d1.partitions 0 2048|17920
no stored table|512|:|17920
a stored table without a partition|512|table d1.partitions|17920
no sector size from blockdev||table d1.partitions 2048|stop
no sector size and no stored table||:|17920
CASES

# 6. The real tools: a GPT with partitions at 34 and 2048
SECTOR=512 START=real
rm -f "$WORK/image"/*
GPTDISK="$WORK/gptdisk"
cp "$SOURCE" "$GPTDISK"
sgdisk -o -a 1 -n 1:34:2000 -n 2:2048:3000 "$GPTDISK" >/dev/null 2>&1
starts() { "$REAL_SFDISK" -d "$1" 2>/dev/null | sed -n 's/^.*start= *\([0-9]*\), size= *\([0-9]*\).*uuid=\([^,]*\).*$/\1+\2 \3/p'; }
type=up
OUT="$(saveGRUB "$GPTDISK" 1 "$WORK/image" true 2>&1; saveGPTBackup "$GPTDISK" "$MBR" 2>&1; saveImageTable "$GPTDISK" "$WORK/image/d1.partitions" 2>&1)"
why=""
[[ -z $OUT && $(size "$MBR") -eq 17920 && $(starts "$GPTDISK" | grep -c .) -eq 2 ]] || add "d1.mbr has $(size "$MBR") bytes: $OUT"
note "a GPT with a partition at 34: d1.mbr has 35 blocks" "$why"
: > "$WORK/image/d1p2.img"
for IMGPART in mbr all; do
    cp "$WORK/blank" "$TARGET"
    OUT="$(
        type=down osid=50 imgType=mps imgFormat=5
        determineOS 50 >/dev/null
        getDiskFromPartition() { disk="$TARGET"; }
        writeImage() { :; }
        resetFlag() { :; }
        restorePartitionTablesAndBootLoaders "$TARGET" 1 "$WORK/image" 50 $IMGPART
        imagePath="$WORK/image" imgPartitionType=$IMGPART
        [[ $IMGPART == mbr ]] || restorePartition "${TARGET}1" 1 "$WORK/image" no
        echo FINISHED
    )" 2>&1
    why=""
    [[ $OUT == *FINISHED ]] || add "stopped: $OUT"
    [[ $IMGPART == mbr || $OUT == *"Partition File Missing"* ]] || add "the partition was not skipped"
    [[ -n $(starts "$TARGET") && $(starts "$TARGET") == "$(starts "$GPTDISK")" ]] || add "the table is: $(starts "$TARGET" | tr '\n' ';')"
    sgdisk -v "$TARGET" 2>/dev/null | grep -q 'No problems found' || add "sgdisk finds a problem in the table"
    cmp -s <(tail -c +$((34 * 512 + 1)) "$TARGET" | head -c 1000000) <(tail -c +$((34 * 512 + 1)) "$WORK/blank" | head -c 1000000) || add "the data of the first partition changed"
    note "the real tools, $IMGPART: the table is back, and the partition at 34 keeps its data" "$why"
done

# 7. The real tools: an old GPT header on an MBR disk
OLD="$WORK/old"
gptText() { command dd if="$1" bs=1 skip=512 count=8 2>/dev/null | tr -d '\0'; }
# oldgpt <start>: $OLD is an MBR disk. Its sector 1 has the header of a GPT, with
# a wrong checksum and no copy at the end of the disk
oldgpt() {
    cp "$SOURCE" "$OLD"
    sgdisk -o "$OLD" >/dev/null 2>&1
    command dd if="$OLD" of="$WORK/header" bs=512 skip=1 count=1 2>/dev/null
    cp "$SOURCE" "$OLD"
    printf 'label: dos\nstart=%s, size=1000, type=83\n' "$1" | "$REAL_SFDISK" -q --wipe never "$OLD" >/dev/null 2>&1
    command dd if="$WORK/header" of="$OLD" bs=512 seek=1 conv=notrunc 2>/dev/null
    printf 'zz' | command dd of="$OLD" bs=1 seek=528 conv=notrunc 2>/dev/null
    # Without this, fixparts removes the header, and the case tests nothing
    [[ $(gptText "$OLD") == "EFI PART" ]] && sgdisk -v "$OLD" >/dev/null 2>&1 && gdisk -l "$OLD" 2>/dev/null </dev/null | grep -q 'GPT: not present' || add "the disk is not as the case needs it"
}
# capture <disk> [bash code run before it]: all of the step that saves the tables
capture() {
    rm -f "$WORK/image"/*
    cp "$1" "$WORK/before"
    OUT="$(type=up osClass=linux; eval "$2"; savePartitionTablesAndBootLoaders "$1" 1 "$WORK/image" 50 all 2>&1; echo FINISHED)"
    cmp -s "$1" "$WORK/before" || add "the source changed"
}
# deployed <label> <start>...: the image goes to a disk, which gets this table
deployed() {
    cp "$WORK/blank" "$TARGET"
    # dd does not empty the files of the last case here
    rm -f "$WORK/tmp"/*
    OUT="$(type=down osClass=linux; restorePartitionTablesAndBootLoaders "$TARGET" 1 "$WORK/image" 50 all 2>&1; echo FINISHED)"
    [[ $OUT == *FINISHED ]] || add "the deploy stopped: $OUT"
    local got="$("$REAL_SFDISK" -d "$TARGET" 2>/dev/null | sed -n 's/^label: //p; s/^.*start= *\([0-9]*\),.*/\1/p' | tr '\n' ' ')"
    [[ $got == "$* " ]] || add "the table of the target is: $got"
}
for start in 8 63 2048; do
    why=""
    oldgpt $start
    capture "$OLD"
    [[ $OUT == *FINISHED ]] || add "the capture stopped: $OUT"
    # The 8 bytes are zero, and all others are those of the disk
    command dd if=/dev/zero of="$WORK/before" bs=1 seek=512 count=8 conv=notrunc 2>/dev/null
    [[ $(size "$MBR") -eq $((start * 512)) ]] && cmp -s -n $((start * 512)) "$WORK/before" "$MBR" || add "d1.mbr is wrong, it has $(size "$MBR") bytes"
    deployed dos $start
    note "an old GPT header on an MBR disk, first partition at $start: d1.mbr has no EFI PART, and the deploy works" "$why"
done
why=""
oldgpt 63
capture "$OLD" 'dd() { [[ $* == *"of=$MBR bs=1 "* ]] && return 1; command dd "$@" conv=notrunc; }'
[[ $OUT != *FINISHED && $OUT == *"Could not save the boot loader of $OLD to $MBR."* ]] || add "it went on: $OUT"
note "... and a write to d1.mbr that fails stops the capture" "$why"
for kind in normal hybrid; do
    why=""
    cp "$SOURCE" "$OLD"
    sgdisk -o -n 1:2048:2500 -n 2:2600:3000 "$OLD" >/dev/null 2>&1
    [[ $kind == normal ]] || sgdisk -h 1 "$OLD" >/dev/null 2>&1
    capture "$OLD"
    [[ $OUT == *FINISHED && $(gptText "$MBR") == "EFI PART" ]] || add "the image is not GPT: $OUT"
    [[ $kind == normal || -s $WORK/image/d1.hybrid ]] || add "the hybrid MBR is not recorded"
    deployed gpt 2048 2600
    note "a $kind GPT disk: the image stays GPT, and the deploy works" "$why"
done
# A deploy without a sector size stops before the erase
why=""
cp "$WORK/blank" "$TARGET"
OUT="$(type=down osClass=linux SECTOR=""; restorePartitionTablesAndBootLoaders "$TARGET" 1 "$WORK/image" 50 all 2>&1; echo FINISHED)"
[[ $OUT != *FINISHED && $OUT == *"Could not read the sector size of $TARGET, so FOS did not write to it."* ]] || add "it went on: $OUT"
cmp -s "$TARGET" "$WORK/blank" || add "wrote to the disk"
note "a deploy without a sector size stops before the first write" "$why"

# 8. An image from before the text was cleared
# isType <GPT or MBR>: what a deploy takes the image for
isType() {
    rm -f "$WORK/tmp"/*
    local got="$(type=down; getDesiredPartitionTableType "$WORK/image" 1; echo $table_type)"
    [[ $(gptText "$MBR") == "EFI PART" && $got == "$1" ]] || add "the image counts as $got"
}
types() { od -An -v -tx1 -w16 -j446 -N64 "$MBR" | awk '{printf "%s ", $5}'; }
why=""
oldgpt 2048
capture "$OLD" 'clearOldGPTText() { :; }'
isType MBR
deployed dos 2048
note "an old image with that text, first partition at 2048: the deploy works" "$why"
why=""
mv "$WORK/image/d1.partitions" "$WORK/image/d1.original.partitions"
isType MBR
note "... also with only a legacy table" "$why"
why=""
sed -i '/^label:/d' "$WORK/image/d1.original.partitions"
isType GPT
note "... without a label line it counts as GPT, as before" "$why"
# The image of an older FOS: the backup of sgdisk, and the table
# entries "<type> <start, 2 bytes> <size, 2 bytes>"...: writes them to the MBR of $OLD
entries() {
    local entry
    for entry in "$@"; do
        set -- $entry
        printf "\\x00\\xfe\\xff\\xff\\x$1\\xfe\\xff\\xff\\x$2\\x$3\\x00\\x00\\x$4\\x$5\\x00\\x00"
    done | command dd of="$OLD" bs=1 seek=446 conv=notrunc
}
while IFS='|' read -r name how want; do
    why=""
    cp "$SOURCE" "$OLD"
    sgdisk -o -n 1:2048:2500 -n 2:2600:3000 "$OLD" >/dev/null 2>&1
    eval "$how" >/dev/null 2>&1
    rm -f "$WORK/image"/*
    (type=up; saveGPTBackup "$OLD" "$MBR"; saveImageTable "$OLD" "$WORK/image/d1.partitions") >/dev/null 2>&1
    [[ $(types) == "$want " ]] || add "the types in d1.mbr are $(types)"
    isType GPT
    note "a GPT image, $name: it stays GPT" "$why"
done <<'CASES'
normal|:|ee 00 00 00
hybrid|sgdisk -h 1 "$OLD"|ee 83 00 00
two EE entries that overlap|entries "ee 01 00 ff 0f" "ee 01 00 ff 0f"|00 00 00 00
hybrid, EE over the whole disk|entries "ee 01 00 ff 0f" "07 28 0a 91 01"|00 00 00 00
CASES

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
