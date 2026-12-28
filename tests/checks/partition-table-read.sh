#!/bin/bash
#
# Assertion harness for the reads of the partition table of the source during a
# capture: saveSfdiskPartitions() and saveLocalTableCopy() in partition-funcs.sh,
# their callers, and saveGRUB() and saveImageTable() in funcs.sh.
#
#   tests/checks/partition-table-read.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/partition-table-read.sh   # another tree
#
# A failed sfdisk -d left an empty file. The resize or the move then worked on
# that file, and an image could get an empty table, or no boot loader, without an
# error.
#
# What this harness locks:
#
#   1. The table is read up to three times, one second apart. Good is exit status
#      0 and at least one partition.
#   2. No good read, or a file that does not have all of the table, stops the
#      capture before anything is written to the disk. A read that failed names
#      the disk and says nothing about the image folder. A cut file of the image
#      is named, with the hint about free space.
#   3. A disk on which the kernel has no partitions goes on as before, without a
#      wait: a capture of all disks can have one.
#   4. An error that finds the disk unreadable ends in one run of handleError.
#   5. One read serves the boot loader and the table of the image, and one read
#      serves the local copy and the original table of the image.
#
# Mechanism: PATH doubles of sfdisk, lsblk, flock and sleep. The disk is a file
# for dd, and the sfdisk double logs each write to it.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT
export WORK
mkdir -p "$WORK/bin" "$WORK/lib"
cp "$REPO_LIB"/* "$WORK/lib/" 2>/dev/null
for f in funcs.sh partition-funcs.sh; do
    sed -e "s#\([ \"=>]\)/tmp/#\1$WORK/tmp/#g" -e "s#/usr/share/fog/lib#$WORK/lib#g" "$REPO_LIB/$f" > "$WORK/lib/$f"
done

DISK="$WORK/dev/sda"
export DISK
cat > "$WORK/table" <<DUMP
label: gpt
label-id: 11111111-2222-3333-4444-555555555555
device: $DISK
unit: sectors
first-lba: 34
last-lba: 104857566
sector-size: 512

${DISK}1 : start=        2048, size=    41943040, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7
${DISK}2 : start=    83888128, size=     1024000, type=DE94BBA4-06D1-4D40-A16A-BFD50179D6AC
DUMP
sed '/start=/d' "$WORK/table" > "$WORK/header"

cat > "$WORK/bin/flock" <<'STUB'
#!/bin/bash
shift
exec "$@"
STUB
# The first BAD_READS reads are bad, as BAD says. A write logs how many partitions
# it has.
cat > "$WORK/bin/sfdisk" <<'STUB'
#!/bin/bash
if [[ $1 == -d ]]; then
    echo READ >> "$WORK/calls"
    if [[ $(grep -c READ "$WORK/calls") -le $BAD_READS ]]; then
        case $BAD in
            header) cat "$WORK/header"; exit 0 ;;
            partial) head -n -1 "$WORK/table"; exit 1 ;;
            *) echo "sfdisk: cannot open $2: Input/output error" >&2; exit 1 ;;
        esac
    fi
    # A dump straight into a file on a full share is cut
    [[ -n $CUT && $(readlink /proc/$$/fd/1) == *"$CUT" ]] && { head -n -1 "$WORK/table"; exit 0; }
    cat "$WORK/table"
    exit 0
fi
[[ $1 == -l ]] && exit 0
echo "WRITE $(grep -c start=)" >> "$WORK/calls"
STUB
printf '#!/bin/bash\nfor p in $KERNEL; do echo "$DISK$p part"; done\n' > "$WORK/bin/lsblk"
printf '#!/bin/bash\necho "SLEEP $1" >> "$WORK/calls"\n' > "$WORK/bin/sleep"
for t in usleep udevadm blockdev; do printf '#!/bin/bash\nexit 0\n' > "$WORK/bin/$t"; done
chmod +x "$WORK/bin"/*
export PATH="$WORK/bin:$PATH" BAD BAD_READS CUT KERNEL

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
# setup [bad reads] [how]
setup() {
    BAD_READS=${1:-0} BAD=${2:-fail} CUT="" KERNEL="1 2" why=""
    rm -rf "$WORK/image" "$WORK/tmp"
    mkdir -p "$WORK/image" "$WORK/tmp" "$WORK/dev"
    [[ -f $DISK ]] || head -c 2097152 /dev/urandom | base64 -w0 | tr -c 'A-F' 'A-F' > "$DISK"
    : > "$WORK/calls"
}
# run <bash code>: leaves the output in $OUT, the status in $RC and the log in $CALLS
run() {
    OUT="$(
        set +u
        . "$WORK/lib/funcs.sh"
        reportToServer() { echo REPORT >> "$WORK/calls"; }
        getDiskFromPartition() { disk="$DISK"; }
        # What a full share does to a file that the shell writes
        printf() {
            local pid=$BASHPID
            if [[ -n $CUT && $(readlink /proc/$pid/fd/1) == *"$CUT" ]]; then
                builtin printf "$@" | head -n -1
            else
                builtin printf "$@"
            fi
        }
        type=up
        imagePath="$WORK/image"
        eval "$1" 2>&1
        echo "WENT ON"
    )"
    RC=$?
    CALLS="$(cat "$WORK/calls")"
}
count() { grep -c "^$1" <<< "$CALLS"; }
# saved <file> <content>
saved() {
    [[ $RC -eq 0 && $OUT == "WENT ON" ]] || add "exit $RC: $(grep -m1 'Could not' <<< "$OUT")"
    cmp -s "$1" "$2" || add "the file has $(grep -c start= "$1") partitions"
}
# stopped <text>
stopped() {
    [[ $RC -eq 1 && $OUT != *"WENT ON"* ]] || add "exit $RC, and it went on"
    [[ $OUT == *"$1"* ]] || add "the message is wrong"
    [[ $(count REPORT) -eq 1 ]] || add "handleError ran $(count REPORT) times"
    [[ $(count WRITE) -eq 0 ]] || add "wrote to the disk"
}
# unread: stopped, after one round of three reads, with the message about the disk
unread() {
    stopped "Could not read the partition table of $DISK."
    [[ $OUT == *"free space"* ]] && add "the message speaks of free space"
    [[ $(count READ) -eq 3 && $(count SLEEP) -eq 2 ]] || add "$(count READ) reads, $(count SLEEP) waits"
}
LOCAL="$WORK/tmp/copy"
SHARE="$WORK/image/d1.shrunken.partitions"

# 1. saveSfdiskPartitions: a file in RAM and a file of the image
for file in "$LOCAL" "$SHARE"; do
    text="Could not save the partition table of $DISK to $file"
    [[ $file == "$SHARE" ]] && text="$text. Check the free space"
    name=${file#"$WORK/"}
    setup
    run "saveSfdiskPartitions $DISK $file"
    saved "$file" "$WORK/table"
    [[ $(count READ) -eq 1 && $(count SLEEP) -eq 0 ]] || add "$(count READ) reads, $(count SLEEP) waits"
    note "$name: a good read is saved, without a wait" "$why"

    for bad in 1 2; do
        setup $bad
        run "saveSfdiskPartitions $DISK $file"
        saved "$file" "$WORK/table"
        [[ $(count "SLEEP 1$") -eq $bad ]] || add "$(count SLEEP) waits"
        note "$name: $bad failed reads, then a good one" "$why"
    done

    for how in fail header partial; do
        setup 3 $how
        run "saveSfdiskPartitions $DISK $file"
        unread
        note "$name: three bad reads ($how) stop the capture" "$why"
    done

    setup; CUT="$name"
    run "saveSfdiskPartitions $DISK $file"
    stopped "$text"
    note "$name: a file that is cut stops the capture" "$why"
done

# 2. The callers: nothing goes to the disk after a failed read
setup 99
run "processSfdisk() { cat \"\$1\"; }; resizeSfdiskPartition ${DISK}1 1000000 \$imagePath"
unread
note "resizeSfdiskPartition writes nothing after three failed reads" "$why"
setup 99
run "isReadOnlyPart() { return 1; }; movePartition ${DISK}2 ${DISK}1"
unread
note "movePartition stops after three failed reads" "$why"
setup 99 header
run "saveLocalTableCopy $DISK $LOCAL"
unread
note "saveLocalTableCopy refuses a table without partitions" "$why"
setup
run "saveLocalTableCopy $DISK $LOCAL"
saved "$LOCAL" "$WORK/table"
[[ $(count READ) -eq 1 ]] || add "$(count READ) reads"
note "saveLocalTableCopy reads the disk one time" "$why"
setup; CUT=tmp/copy
run "saveLocalTableCopy $DISK $LOCAL"
stopped "Could not save the partition table of $DISK to $LOCAL, so the capture cannot put it back later."
note "saveLocalTableCopy: a file that is cut stops the capture" "$why"

# 3. saveImageTable
IMAGE="$WORK/image/d1.partitions"
MESSAGE="Could not save the partition table of $DISK to $IMAGE. Check the free space"
setup
run "parts=keep; saveImageTable $DISK $IMAGE; [[ \$parts == keep ]] || echo 'parts changed'"
saved "$IMAGE" "$WORK/table"
note "saveImageTable: a good read is saved, and the list of the caller stays" "$why"
setup 1
run "saveImageTable $DISK $IMAGE"
saved "$IMAGE" "$WORK/table"
note "saveImageTable: one failed read, then a good one" "$why"
for how in fail header partial; do
    setup 99 $how
    run "saveImageTable $DISK $IMAGE"
    unread
    note "saveImageTable: only bad reads ($how) of a disk with partitions stop the capture" "$why"
done
setup; CUT=image/d1.partitions
run "saveImageTable $DISK $IMAGE"
stopped "$MESSAGE"
note "saveImageTable: a file that is cut stops the capture" "$why"
for how in fail header; do
    setup 99 $how; KERNEL=""
    run "saveImageTable $DISK $IMAGE"
    want=/dev/null
    [[ $how == header ]] && want="$WORK/header"
    saved "$IMAGE" "$want"
    [[ $(count SLEEP) -eq 0 ]] || add "$(count SLEEP) waits"
    note "saveImageTable: a disk without partitions ($how) goes on, without a wait" "$why"
done

# 4. The disk stays unreadable while handleError puts the source back. Its own
# writes are the original table, so stopped() does not fit here.
setup 99
cp "$WORK/table" "$WORK/tmp/original.partitions"
run "processSfdisk() { cat \"\$1\"; }
    sourceTableDisk=$DISK; sourceTableFile=$WORK/tmp/original.partitions; sourceTableWritten=1; shrunkParts=' ${DISK}1:ntfs'
    resizeSfdiskPartition ${DISK}1 1000000 \$imagePath"
[[ $RC -eq 1 && $(count REPORT) -eq 1 ]] || add "exit $RC, handleError ran $(count REPORT) times"
[[ $(count WRITE) -eq 1 && $(count "WRITE 2") -eq 1 ]] || add "writes: $(grep WRITE <<< "$CALLS" | tr '\n' ' ')"
[[ $(grep -c 'could not be put back' <<< "$OUT") -eq 1 ]] || add "not one line about the table"
[[ $(grep -c "file system on ${DISK}1 is still smaller" <<< "$OUT") -eq 1 ]] || add "not one line about the file system"
note "an unreadable disk ends in one error, and only the original table is written" "$why"

# 5. saveGRUB, and the steps that read the table for two files
MBR="$WORK/image/d1.mbr"
bootloader() { cmp -s -n 1048576 "$DISK" "$MBR" && [[ $(stat -c %s "$MBR") -eq 1048576 ]] || add "d1.mbr has $(stat -c %s "$MBR" 2>/dev/null) bytes"; }
setup 1
run "saveGRUB $DISK 1 \$imagePath"
[[ $RC -eq 0 && $OUT == "WENT ON" ]] || add "exit $RC: $OUT"
bootloader
note "saveGRUB: one failed read, then a good one" "$why"
for how in fail header partial; do
    setup 99 $how
    run "saveGRUB $DISK 1 \$imagePath"
    unread
    note "saveGRUB: only bad reads ($how) of a disk with partitions stop the capture" "$why"
done
setup 99; KERNEL=""
run "saveGRUB $DISK 1 \$imagePath"
[[ $RC -eq 0 && $OUT == "WENT ON" && $(count SLEEP) -eq 0 ]] || add "exit $RC, $(count SLEEP) waits: $OUT"
[[ -s $MBR ]] && add "d1.mbr is not empty"
note "saveGRUB: a disk without partitions goes on, without a wait" "$why"

STEP="hasGPT() { hasgpt=0; }; runPartprobe() { :; }; savePartitionTablesAndBootLoaders $DISK 1 \$imagePath 50 all $IMAGE"
setup
run "$STEP"
[[ $RC -eq 0 ]] || add "exit $RC"
cmp -s "$IMAGE" "$WORK/table" || add "the table is wrong"
bootloader
[[ $(count READ) -eq 1 ]] || add "$(count READ) reads"
note "one read serves the boot loader and the table of the image" "$why"
setup 99
run "$STEP"
unread
note "... and three failed reads stop that step one time" "$why"
setup 99; KERNEL=""
run "$STEP"
[[ $RC -eq 0 && $OUT == *"WENT ON" && $(count SLEEP) -eq 0 ]] || add "exit $RC, $(count SLEEP) waits"
[[ -f $IMAGE && ! -s $IMAGE ]] || add "the table is not empty"
note "... and a disk without partitions goes on" "$why"
setup
run "getPartitionTableType() { table_type=GPT; }; saveOriginalPartitions $DISK \$imagePath 1"
saved "$WORK/image/d1.partitions" "$WORK/table"
cmp -s "$WORK/tmp/original.partitions" "$WORK/table" || add "the local copy is wrong"
[[ $(count READ) -eq 1 ]] || add "$(count READ) reads"
note "one read serves the local copy and the original table of the image" "$why"

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
