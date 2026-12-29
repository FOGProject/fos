#!/bin/bash
#
# Assertion harness for the recovery record of a resizable capture (ADR-0033,
# fos#360): writeSourceRecord(), restoreCutCapture() and what uses them.
#
#   tests/checks/capture-cut-off.sh   # run all cases, exit non-zero on any failure
#
# The disk is an image file, and sfdisk, dd and gzip are the real ones. A cut is a
# new shell: nothing of the first one is left but the disk. The file systems are
# not real here: growSourceBackOnError() only logs which ones it gets.
# Set OVERLAY to a rootfs_overlay folder to test other code.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
LIB="$OVERLAY/usr/share/fog/lib"
[[ -f $LIB/partition-funcs.sh ]] || { echo "ERROR: cannot find partition-funcs.sh under $LIB" >&2; exit 2; }
PATH="$PATH:/usr/sbin:/sbin"
for t in sfdisk gzip sha256sum flock; do
    command -v $t >/dev/null || { echo "ERROR: $t is not installed" >&2; exit 2; }
done
WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT
DISK="$WORK/disk.img"
sed "s#/tmp/#$WORK/tmp/#g; s#/usr/share/fog/lib#$LIB#g" "$LIB/partition-funcs.sh" > "$WORK/partition-funcs.sh"
sed "s#/tmp/#$WORK/tmp/#g" "$LIB/funcs.sh" | awk '/^saveGRUB\(\) \{/,/^\}/' > "$WORK/saveGRUB.sh"

PASS=0
FAIL=0
check() {
    if [[ $2 -eq 0 ]]; then echo "ok    $1"; PASS=$((PASS + 1)); else echo "FAIL  $1"; FAIL=$((FAIL + 1)); fi
}
# fos <commands>: one boot of FOS. The disk stays, the memory does not.
fos() {
    rm -rf "$WORK/tmp" "$WORK/images"
    mkdir -p "$WORK/tmp" "$WORK/images"
    (
        disk="$DISK"
        . "$WORK/partition-funcs.sh"
        . "$WORK/saveGRUB.sh"
        handleError() { echo "ERROR: $1"; exit 1; }
        captureFileFailed() { handleError "$1"; }
        debugPause() { :; }
        udevadm() { :; }
        runPartprobe() { :; }
        isReadOnlyDisk() { [[ -n $FASTSTART ]]; }
        # As after a grow that worked
        growSourceBackOnError() { echo "GROW$shrunkParts" | sed "s#$disk##g"; growBackFailed="$GROWFAIL"; shrunkParts=""; }
        getPartitions() { parts=1; }
        sectorsToBlocks() { echo $(($1 * $2 / 512)); }
        MBRFileName() { mbrfilename="$WORK/images/d1.mbr"; }
        hasGrubFileName() { hasgrubfilename="$WORK/images/d1.has_grub"; }
        # What saveOriginalPartitions leaves
        start() {
            sourceTableFile="$WORK/tmp/original.partitions"
            saveLocalTableCopy "$disk" "$sourceTableFile"
            sourceTableDisk="$disk"
        }
        # change <sed expression>: writes the table with a change, as a shrink or a move does
        change() { sfdisk -d "$disk" 2>/dev/null | sed "$1" > "$WORK/tmp/change"; applySfdiskPartitions "$disk" "$WORK/tmp/change"; }
        # As change, but the power fails before sfdisk writes
        planned() { sfdisk -d "$disk" 2>/dev/null | sed "$1" > "$WORK/tmp/change"; writeSourceRecord "$WORK/tmp/change"; }
        eval "$1"
    ) > "$WORK/out" 2>&1
}
table() { sfdisk -d "$DISK" 2>/dev/null; }
gap() { dd if="$DISK" bs=512 skip=2016 count=32 2>/dev/null | tr -d '\0' | wc -c; }
fresh() {
    rm -f "$DISK"
    truncate -s 4G "$DISK"
    if [[ $1 == dos ]]; then
        printf 'label: dos\nstart=2048, size=204800, type=7, bootable\nstart=206848, size=6000000, type=7\nstart=6209536, size=1000000, type=27\n'
    else
        printf 'label: gpt\nstart=2048, size=204800, type=U, name="EFI: a, b"\nstart=206848, size=6000000, type=L, name="root"\nstart=6209536, size=1000000, type=L\n'
    fi | sfdisk "$DISK" >/dev/null 2>&1
    table > "$WORK/before"
}
restored() { [[ $(table) == "$(cat "$WORK/before")" ]]; }
SHRINK='/img2 /s/size= *[0-9]*/size= 1000000/'
MOVE='/img3 /s/start= *[0-9]*/start= 1206848/'
# What a capture did when its power fails after the shrink
CUT="start; noteShrunkPart \$disk'2:ntfs'; change '$SHRINK'"
AGAIN='restoreCutCapture "$disk"; echo "RC $?"; restoreCutCapture "$disk"; echo "SECOND $?"'

for label in gpt dos; do
    fresh $label
    fos "$CUT"
    ! restored && [[ $(gap) -gt 0 ]]
    check "$label: the cut leaves a small partition and a record" $?
    fos "$AGAIN"
    restored && grep -q '^RC 0' "$WORK/out" && grep -q '^GROW 2:ntfs$' "$WORK/out"
    check "$label: the next capture puts the table back and grows the file system" $?
    [[ $(gap) -eq 0 ]] && grep -q '^SECOND 1' "$WORK/out"
    check "$label: the record is gone, and it happens one time" $?

    fresh $label
    fos "start; noteShrunkPart \$disk'2:ntfs'; planned '$SHRINK'"
    fos "$AGAIN"
    restored && grep -q '^GROW 2:ntfs$' "$WORK/out"
    check "$label: a cut after the file system and before the table" $?

    fresh $label
    fos "$CUT; planned '$MOVE'"
    fos "$AGAIN"
    restored && grep -q '^RC 0' "$WORK/out"
    check "$label: a cut before the next table is written" $?

    fresh $label
    fos "$CUT; noteShrunkPart \$disk'3:extfs'; change '$MOVE'"
    fos "$AGAIN"
    restored && grep -q '^GROW 2:ntfs 3:extfs$' "$WORK/out"
    check "$label: a cut while a partition is moved" $?

    # The write of the record itself is cut: slot 1 has turn 3, slot 0 turn 2
    fresh $label
    fos "$CUT; writeSourceRecord"
    printf 'xxxx' | dd of="$DISK" bs=1 seek=$((2032 * 512 + 200)) conv=notrunc 2>/dev/null
    fos "$AGAIN"
    restored && grep -q '^RC 0' "$WORK/out" && [[ $(gap) -eq 0 ]]
    check "$label: a record that was cut off itself" $?

    fresh $label
    fos "$CUT"
    table | sed '/img2 /s/size= *[0-9]*/size= 2000000/' | sfdisk "$DISK" >/dev/null 2>&1
    table > "$WORK/changed"
    fos "$AGAIN"
    [[ $(table) == "$(cat "$WORK/changed")" && $(gap) -eq 0 ]] && grep -q '^RC 1' "$WORK/out" && ! grep -q GROW "$WORK/out"
    check "$label: a partition that somebody changed after the cut stays" $?

    fresh $label
    fos "$CUT"
    table > "$WORK/changed"
    FASTSTART=1 fos "$AGAIN"
    [[ $(table) == "$(cat "$WORK/changed")" && $(gap) -gt 0 ]] && grep -q '^RC 1' "$WORK/out" && grep -q 'Fast Startup' "$WORK/out"
    check "$label: Windows used Fast Startup: no write, and the record stays" $?

    fresh $label
    fos "$CUT"
    GROWFAIL=1 fos "$AGAIN"
    restored && [[ $(gap) -gt 0 ]]
    check "$label: a file system that does not grow keeps the record" $?

    fresh $label
    fos "$CUT"
    mv "$DISK" "$WORK/other.img"
    DISK="$WORK/other.img" fos "$AGAIN"
    mv "$WORK/other.img" "$DISK"
    restored && grep -q '^GROW 2:ntfs$' "$WORK/out"
    check "$label: the disk has another name now" $?

    fresh $label
    fos "$CUT; saveGRUB \$disk 1 $WORK/images"
    [[ $(gap) -gt 0 && $(stat -c %s "$WORK/images/d1.mbr") -eq 1048576 ]] && ! grep -qa FOGCAPTURE1 "$WORK/images/d1.mbr" && cmp -s -n $((2016 * 512)) "$DISK" "$WORK/images/d1.mbr"
    check "$label: the image does not get the record" $?

    fresh $label
    head -c $((2047 * 512)) "$DISK" | md5sum > "$WORK/md5"
    fos "$CUT; sfdisk \$disk < \$sourceTableFile; dropSourceRecord \$disk"
    [[ $(gap) -eq 0 ]] && restored
    check "$label: the end of a capture empties the place" $?

    fresh $label
    fos "$CUT; sfdisk \$disk < \$sourceTableFile; finishSourceRecordOnError"
    [[ $(gap) -eq 0 ]]
    check "$label: an error that put everything back empties the place" $?
    fos "$CUT; finishSourceRecordOnError"
    [[ $(gap) -gt 0 ]]
    check "$label: an error that did not put the table back keeps the record" $?

    fresh $label
    printf 'boot loader' | dd of="$DISK" bs=512 seek=2040 conv=notrunc 2>/dev/null
    fos "$CUT; saveGRUB \$disk 1 $WORK/images"
    [[ $(gap) -eq 11 ]] && grep -q 'no room' "$WORK/out" && cmp -s -n 1048576 "$DISK" "$WORK/images/d1.mbr"
    check "$label: data before the first partition stays, and the capture goes on" $?
    fos "$AGAIN"
    [[ $(gap) -eq 11 ]] && grep -q '^RC 1' "$WORK/out"
    check "$label: no record: the next capture changes nothing" $?

    # A deploy of the image writes another table
    fresh $label
    fos "$CUT"
    fos 'dropSourceRecord "$disk"'
    [[ $(gap) -eq 0 ]]
    check "$label: a deploy removes the record" $?
done

# Fast Startup: the capture goes on without a write, and its end keeps the record
fresh gpt
fos "$CUT"
FASTSTART=1 fos "$AGAIN"'; finishSourceRecord "$disk"'
[[ $(gap) -gt 0 ]]
check "Fast Startup: the end of that capture keeps the record" $?
fos "$AGAIN"
restored
check "... and the next one puts the partitions back" $?
fresh gpt
fos "$CUT; finishSourceRecord \"\$disk\""
[[ $(gap) -eq 0 ]]
check "a capture that is done removes its own record" $?

# Data at the moved place: the table is the one of the cut, so only the data can tell
OLDP3=$((6209536 * 512))
NEWP3=$((1206848 * 512))
put() { mke2fs -q -t ext4 -F -E offset=$1 "$DISK" 100M >/dev/null 2>&1; }
for label in gpt dos; do
    cutmove() { fresh $label; fos "$CUT; noteShrunkPart \$disk'3:extfs'; change '$MOVE'"; table > "$WORK/moved"; }
    cutmove; put $OLDP3
    fos "$AGAIN"
    restored && grep -q '^RC 0' "$WORK/out"
    check "$label: data only at the old place: a cut, so it is put back" $?
    cutmove; put $NEWP3
    fos "$AGAIN"
    [[ $(table) == "$(cat "$WORK/moved")" && $(gap) -eq 0 ]] && grep -q 'new data on a partition' "$WORK/out" && ! grep -q GROW "$WORK/out"
    check "$label: data only at the new place stays" $?
    cutmove; put $OLDP3; put $NEWP3
    fos "$AGAIN"
    [[ $(table) == "$(cat "$WORK/moved")" && $(gap) -gt 0 ]] && grep -q '^ERROR: .*cannot tell which is right' "$WORK/out" && ! grep -q GROW "$WORK/out"
    check "$label: data at both places: FOS stops, and changes nothing" $?
    # The two commands of the message, as a person runs them
    cp --sparse=always "$DISK" "$WORK/both"
    grep -o 'sfdisk [^<\]* < [^\ ]*' "$WORK/out" | sed 's/$/ >\/dev\/null 2>\&1/' > "$WORK/cmd"
    sh "$WORK/cmd"
    fos "$AGAIN"
    restored && grep -q '^RC 0' "$WORK/out"
    check "$label: ... the first command puts the partitions back" $?
    cp --sparse=always "$WORK/both" "$DISK"
    fos "$AGAIN"
    sh -c "$(grep -o 'dd if=/dev/zero [^\]*' "$WORK/out" | head -n 1) conv=notrunc" 2>/dev/null
    [[ $(gap) -eq 0 ]]; ok=$?
    fos "$AGAIN"
    [[ $ok -eq 0 && $(table) == "$(cat "$WORK/moved")" ]] && grep -q '^RC 1' "$WORK/out"
    check "$label: ... the second one keeps them as they are" $?
    rm -f "$WORK/both"
done
# Two signatures at one place: blkid alone prints nothing for them. The file systems
# are real ones, because blkid checks more than the magic.
if command -v mkfs.btrfs >/dev/null 2>&1 && command -v mkntfs >/dev/null 2>&1; then
    fresh gpt
    truncate -s 200M "$WORK/two"
    mkfs.btrfs -q "$WORK/two" >/dev/null 2>&1
    mkntfs -q -Q -F -s 512 -p 0 -H 16 -S 63 "$WORK/two" >/dev/null 2>&1
    dd if="$WORK/two" of="$DISK" bs=1M count=64 seek=$NEWP3 oflag=seek_bytes conv=notrunc 2>/dev/null
    [[ -z $(blkid -p -s TYPE -o value -O $NEWP3 "$DISK" 2>/dev/null) ]]
    check "two file systems at one place: blkid alone prints nothing" $?
    bash -c ". '$WORK/partition-funcs.sh'; dataAt '$DISK' $NEWP3"
    check "... and dataAt finds them" $?
    rm -f "$WORK/two"
else
    echo "SKIP  two file systems at one place: needs mkfs.btrfs and mkntfs"
fi
# A type that blkid does not know, or an option that it refuses, would read as "no data"
types=$(sed -n '/^dataAt() {/,/^}/ s/.*for type in \(.*\); do/\1/p' "$LIB/partition-funcs.sh")
for t in $types; do blkid -k | grep -qx "$t" || { echo "      unknown type: $t"; types=""; }; done
[[ -n $types ]]
check "blkid knows each type that dataAt asks for" $?
fresh gpt; put $NEWP3
blkid -p -n ext4 -s TYPE -o value -O $NEWP3 "$DISK" 2>&1 | grep -qx ext4
check "blkid takes the options of dataAt" $?
bash -c ". '$WORK/partition-funcs.sh'; ! dataAt '$DISK' $OLDP3"
check "an empty place does not" $?
bash -c ". '$WORK/partition-funcs.sh'; dataAt /nonexistent 0"
check "a place that cannot be read counts as data" $?

# A slot whose write or removal was cut off still has its first sector
for keep in "0 1" "0 9"; do
    fresh gpt
    fos "$CUT"
    for slot in 2016 2032; do
        dd if=/dev/zero of="$DISK" bs=512 seek=$((slot + ${keep#* })) count=$((16 - ${keep#* })) conv=notrunc 2>/dev/null
    done
    printf 'rest' | dd of="$DISK" bs=512 seek=2020 conv=notrunc 2>/dev/null
    fos "start; noteShrunkPart \$disk'2:ntfs'"
    ! grep -q 'no room' "$WORK/out" && [[ $(gap) -gt 0 ]]
    check "a torn slot (${keep#* } sectors) does not block the next record" $?
done
# The order of the writes: the first sector is the first of a new slot, and the last to go
fos 'echo x > "$WORK/tmp/one"
    dd() { [[ " $* " == *" of=$disk "* ]] && echo "$*" | sed "s/.*seek=\([0-9]*\).*/\1/" >> "$WORK/order"; command dd "$@"; }
    rm -f "$WORK/order"; writeSourceSlot "$disk" 2016 "$WORK/tmp/one"; writeSourceSlot "$disk" 2016'
[[ $(tr '\n' ' ' < "$WORK/order") == "2016 2017 2017 2016 " ]]
check "the first sector is written first and removed last" $?

# GPT entries that are not at sector 2
if command -v sgdisk >/dev/null 2>&1; then
    fresh gpt
    sgdisk -j 2008 "$DISK" >/dev/null 2>&1
    fos "$CUT"
    grep -q 'no room' "$WORK/out" && sgdisk -v "$DISK" 2>&1 | grep -q 'No problems found'
    check "GPT entries at another sector: no record, and the table stays good" $?
fi

# A disk that starts at sector 34 or 63, with sectors of 4096 bytes, or without partitions
place() { bash -c ". '$WORK/partition-funcs.sh'; sourceRecordPlace"; }
[[ -z $(printf 'label: gpt\nfirst-lba: 34\nsector-size: 512\n/dev/sda1 : start= 64, size= 9\n' | place) ]]
check "GPT with a partition at sector 64: no place" $?
[[ $(printf 'label: dos\nsector-size: 512\n/dev/sda1 : start= 63, size= 9\n' | place) == 15872 ]]
check "MBR with a partition at sector 63: right before it" $?
[[ $(printf 'label: gpt\nfirst-lba: 6\nsector-size: 4096\n/dev/sda1 : start= 256, size= 9\n' | place) == 1032192 ]]
check "sectors of 4096 bytes" $?
[[ $(printf 'label: gpt\nfirst-lba: 34\nsector-size: 512\n/dev/sda1 : start= 999999, size= 9\n/dev/sda2 : start= 500000, size= 9\n' | place) == 1032192 ]]
check "a first partition far away: before 1 MiB" $?
[[ -z $(printf 'label: gpt\n' | place) ]]
check "no partitions: no place" $?

# The hybrid MBR
fresh gpt
HEX=$(printf 'ab%.0s' {1..64})
fos "start; printf 'disk=%s\ntable=%s\n' \$disk $HEX > \$(hybridSourceRecordFile 1); writeSourceRecord; noteShrunkPart \$disk'2:ntfs'; change '$SHRINK'"
fos "$AGAIN"
[[ $(dd if="$DISK" bs=1 skip=446 count=64 2>/dev/null | od -An -v -tx1 | tr -d ' \n') == "$HEX" ]] && grep -q '^GROW 2:ntfs$' "$WORK/out"
check "a hybrid MBR is put back" $?

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
