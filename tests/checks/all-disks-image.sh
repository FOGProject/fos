#!/bin/bash
#
# Assertion harness for the All Disks image type (mpa): checkImageDisks() in
# funcs.sh with the real getHardDisk() and the real end of bin/fog.download, and
# the disk that a capture leaves out. The rules are in ADR-0030.
#
#   tests/checks/all-disks-image.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/all-disks-image.sh   # another tree
#
# FOS went by the order of the disks when one size did not match. With an extra
# disk it erased the partition table of that disk, and then failed.
#
# What this harness locks:
#
#   1. Each layout where the target is certain deploys to that disk.
#   2. Each layout where it is not certain stops, and no disk is written to. The
#      error lists all disks and says what to do.
#   3. A file that is missing for one disk stops before the first disk is erased.
#   4. A capture says on the screen and in the task log which disk is not in it.
#
# Mechanism: the layouts are doubles of lsblk and blockdev. The lines have the
# format of util-linux 2.41, and the models are of real disks. The tables in the
# image come from the real sfdisk. clearPartitionTables() and restorePartition()
# log what they would erase or write.

. "$(dirname "${BASH_SOURCE[0]}")/../lib/capture-source.sh"
capture_source sfdisk mke2fs numfmt

# ---- the deploy --------------------------------------------------------------

DEPLOYBIN="$SANDBOX/deploybin"
mkdir "$DEPLOYBIN"
# $SANDBOX/disks has a line for each disk: name, bytes, TRAN, RM, model
cat > "$DEPLOYBIN/lsblk" <<'STUB'
#!/bin/bash
dev="${*: -1}"
human() { numfmt --to=iec --round=nearest --format=%.1f "$1" | sed 's/\.0//; s/^0$/0B/'; }
if [[ $* == *KNAME,SIZE* ]]; then
    while IFS='|' read -r name bytes tran rm model; do
        printf '%-12s %6s\n' "/dev/$name" "$(human "$bytes")"
    done < "$SANDBOX/disks"
    exit 0
fi
IFS='|' read -r name bytes tran rm model < <(grep "^${dev#/dev/}|" "$SANDBOX/disks")
[[ -n $name ]] || exit 32
case $* in
    *TRAN,RM*) echo "TRAN=\"$tran\" RM=\"$rm\"" ;;
    *SIZE,MODEL*) echo "SIZE=\"$(human "$bytes")\" MODEL=\"$model\"" ;;
    *SERIAL,WWN*) echo "SERIAL=\"SN-$name\" WWN=\"\"" ;;
    *) p=""; [[ $name == *[0-9] ]] && p=p
       printf '%s part\n' "$dev${p}1" "$dev${p}2" ;;
esac
STUB
cat > "$DEPLOYBIN/blockdev" <<'STUB'
#!/bin/bash
[[ $1 == --getsize64 ]] && awk -F'|' -v n="${2#/dev/}" '$1 == n {print $2}' "$SANDBOX/disks"
exit 0
STUB
for t in udevadm umount usleep sgdisk blkid flock dd; do
    printf '#!/bin/bash\nexit 0\n' > "$DEPLOYBIN/$t"
done
cp "$(command -v dd)" "$SANDBOX/realdd"
chmod +x "$DEPLOYBIN"/*
sed -e "s#\([ \"=>]\)/tmp/#\1$SANDBOX/tmp/#g" -e "s#/usr/share/fog/lib#$SANDBOX/deploylib#g" \
    -e "s#/usr/share/fog/mbr#$OVERLAY/usr/share/fog/mbr#g" -e "s#/sys/class/block#$SANDBOX/sys#g" \
    -e "s#/sys/block#$SANDBOX/sys#g" "$OVERLAY/usr/share/fog/lib/funcs.sh" > "$SANDBOX/deployfuncs.sh"
mkdir "$SANDBOX/deploylib"
for t in "$OVERLAY"/usr/share/fog/lib/*.sh; do
    sed "s#\([ \"=>]\)/tmp/#\1$SANDBOX/tmp/#g" "$t" > "$SANDBOX/deploylib/${t##*/}"
done
awk '/^preparePartitions\(\) \{$/ { on = 1 } on' "$OVERLAY/bin/fog.download" > "$SANDBOX/download.sh"
grep -q '^findHDDInfo$' "$SANDBOX/download.sh" || { echo "ERROR: cannot read the end of fog.download" >&2; exit 2; }

GB=1000000000
D256=256060514304 D512=512110190592 D500=500107862016 T1=1000204886016 T2=2000398934016
# image <bytes>...: an image of disks of these sizes, each with two partitions
image() {
    local i=0 bytes
    rm -rf "$SANDBOX/image"
    mkdir "$SANDBOX/image"
    why=""
    for bytes in "$@"; do
        i=$((i + 1))
        if [[ ! -f $SANDBOX/table.$bytes ]]; then
            truncate -s "$bytes" "$SANDBOX/disk"
            printf 'label: gpt\nsize=500M\nsize=+\n' | sfdisk -q "$SANDBOX/disk" >/dev/null 2>&1
            sfdisk -d "$SANDBOX/disk" 2>/dev/null | sed "s#$SANDBOX/disk#/dev/sda#" > "$SANDBOX/table.$bytes"
            [[ $(grep -c start= "$SANDBOX/table.$bytes") -eq 2 ]] || { echo "ERROR: sfdisk made no table" >&2; exit 2; }
            head -c 17408 "$SANDBOX/disk" > "$SANDBOX/mbr.$bytes"
            rm "$SANDBOX/disk"
        fi
        cp "$SANDBOX/table.$bytes" "$SANDBOX/image/d$i.partitions"
        cp "$SANDBOX/mbr.$bytes" "$SANDBOX/image/d$i.mbr"
        echo "$i:$bytes" > "$SANDBOX/image/d$i.size"
        touch "$SANDBOX/image/d${i}p1.img" "$SANDBOX/image/d${i}p2.img"
    done
}
# computer <line>...: name|bytes|TRAN|RM|model, in the order of lsblk
computer() {
    printf '%s\n' "$@" > "$SANDBOX/disks"
    rm -rf "$SANDBOX/sys"
    mkdir "$SANDBOX/sys"
    why=""
}
# deploy [name=value]...: $GOT is one line of what it did, in order
deploy() {
    rm -rf "$SANDBOX/tmp"
    mkdir "$SANDBOX/tmp"
    : > "$SANDBOX/calls"
    OUT="$(
        PATH="$DEPLOYBIN:$PATH"
        set +u
        . "$SANDBOX/deployfuncs.sh"
        reportToServer() { :; }
        validateImageSectorSize() { :; }
        clearPartitionTables() { echo "erase ${1#/dev/}" >> "$SANDBOX/calls"; }
        diskHealthCheck() { echo "health $*" >> "$SANDBOX/calls"; }
        restorePartition() { echo "write ${1#/dev/}" >> "$SANDBOX/calls"; restoredParts="$restoredParts $1"; }
        restoreGRUB() { :; }
        getDesiredPartitionTableType() { table_type=GPT; }
        restoreUUIDInformation() { :; }
        makeAllSwapSystems() { :; }
        restoreHybridMBR() { :; }
        restoreHybridSourceOnError() { :; }
        contentCleanup() { :; }
        completeTasking() { echo complete >> "$SANDBOX/calls"; }
        type=down imgType=mpa imgPartitionType=all osid=9 mc=no nombr="" isdebug="" fdrive="" img=Lab
        imagePath="$SANDBOX/image" imgFormat=5 contentDeploy=0 fixed_size_partitions=""
        for setting in "$@"; do declare "$setting"; done
        determineOS "$osid" >/dev/null
        . "$SANDBOX/download.sh" 2>&1
    )"
    RC=$?
    GOT="$(grep -v ^health "$SANDBOX/calls" | tr '\n' ' ')"
}
# to <disk>...: disk 1 of the image went to the first one, and so on
to() {
    local want="" d p
    for d in "$@"; do want+="erase $d "; done
    for d in "$@"; do
        p=""; [[ $d == *[0-9] ]] && p=p
        want+="write $d${p}1 write $d${p}2 "
    done
    [[ $GOT == "${want}complete " ]] || add "did: $GOT, wanted: ${want}complete$(grep -A6 -m1 '^FOS cannot' <<< "$OUT")"
}
# stops <text>...: nothing was touched, and the error has each text
stops() {
    local text
    [[ $RC -eq 1 ]] || add "exit $RC"
    [[ ! -s $SANDBOX/calls ]] || add "did: $(tr '\n' ' ' < "$SANDBOX/calls")"
    for text in "No change was made to any disk." "$@"; do
        [[ $OUT == *"$text"* ]] || add "not in the error: $text"
    done
}
TOOMANY="Disconnect the disks that are not in the image and deploy again."
TOOFEW="This computer has too few disks for the image."
NVME256="nvme0n1|$D256|nvme|0|SAMSUNG MZVLB256HBHQ-000L7"
NVME512="nvme0n1|$D512|nvme|0|PM9A1 NVMe Samsung 512GB"
SATA500="sda|$D500|sata|0|Samsung SSD 860 EVO 500GB"
SATA1T="sda|$T1|sata|0|ST1000DM010-2EP102"
SATA2T="sdb|$T2|sata|0|WDC WD20EZBX-00AYRA0"
STICK="sdc|30765219840|usb|1|Ultra USB 3.0"
USBDISK="sdd|$T2|usb|0|Elements 25A3"

# 1. The target is certain
for osid in 9 50; do
    os=Windows; [[ $osid == 50 ]] && os=Linux
    image $D256 $T1
    computer "$SATA1T" "$NVME256"
    deploy osid=$osid
    to nvme0n1 sda
    note "$os: the same disks, listed the other way around" "$why"
    computer "$SATA1T" "$SATA2T" "$NVME256"
    deploy osid=$osid
    to nvme0n1 sda
    note "$os: the same disks and an extra data disk" "$why"
    computer "$SATA500" "$SATA2T"
    deploy osid=$osid
    to sda sdb
    note "$os: other sizes, the same number of disks" "$why"
    computer "$SATA500" "$SATA2T" "$STICK" "$USBDISK"
    deploy osid=$osid
    to sda sdb
    note "$os: other sizes, and a USB stick and a USB disk are connected" "$why"
    image $D256
    computer "$NVME512"
    deploy osid=$osid
    to nvme0n1
    note "$os: one disk of another size" "$why"
    computer "$NVME512" "$STICK"
    deploy osid=$osid
    to nvme0n1
    note "$os: one disk of another size and a USB stick" "$why"
done
image $D256
computer "sdb|0|usb|1|STORAGE DEVICE" "$NVME512"
deploy
to nvme0n1
note "a card reader without a card" "$why"
image 62537072640
computer "mmcblk0|125069950976|mmc|0|" "mmcblk0boot0|4194304|mmc|0|" "mmcblk0boot1|4194304|mmc|0|"
deploy
to mmcblk0
note "the boot areas of an eMMC" "$why"
image $D256
computer "nvme0n1|14403239936|nvme|0|INTEL MEMPEK1J016GAL" "nvme1n1|$D512|nvme|0|PM9A1 NVMe Samsung 512GB"
deploy
to nvme1n1
note "an extra disk that is too small for the image" "$why"
image $D256 $T1
computer "$SATA1T" "nvme0n1|14403239936|nvme|0|INTEL MEMPEK1J016GAL" "nvme1n1|$D512|nvme|0|PM9A1 NVMe Samsung 512GB"
deploy
to nvme1n1 sda
note "one disk has the same size, one another size, and one is too small" "$why"
image $T1
computer "$SATA500" "sdb|$D500|sata|0|Samsung SSD 860 EVO 500GB" "md126|$D500||0|"
mkdir -p "$SANDBOX/sys/sda/holders/md126" "$SANDBOX/sys/sdb/holders/md126"
deploy
to md126
note "a RAID volume: its members are no targets" "$why"
image 30765219840
computer "sda|61530439680|usb|1|Ultra USB 3.0"
deploy
to sda
note "a USB stick is the only disk" "$why"
image $D256
computer "$SATA1T" "$SATA2T"
deploy fdrive=/dev/sdb
to sdb
note "Host Primary Disk names the disk, next to a data disk" "$why"
image $D256 $D512
computer "$SATA1T" "$SATA2T" "$STICK"
deploy fdrive=SN-sdc,SN-sdb
to sdc sdb
note "Host Primary Disk names all disks of the image, a USB stick too" "$why"
image $D256 $T1
computer "$SATA500" "$SATA2T"
rm "$SANDBOX/image/"*.size "$SANDBOX/image/"*.partitions
deploy
to sda sdb
note "an old image without the sizes, the same number of disks" "$why"

# 2. The target is not certain
for osid in 9 50; do
    os=Windows; [[ $osid == 50 ]] && os=Linux
    image $D256
    computer "$SATA1T" "$NVME512"
    deploy osid=$osid
    stops "which disk of the image Lab" "Disk 1 (238.5G): no match" "/dev/sda (931.5G, ST1000DM010-2EP102): no match" \
        "/dev/nvme0n1 (476.9G, PM9A1 NVMe Samsung 512GB): no match" "$TOOMANY" "Host Primary Disk"
    note "$os: a new system disk of another size and an extra data disk" "$why"
    image $D256 $T1
    computer "$NVME512"
    deploy osid=$osid
    stops "Disk 2 (931.5G): no match" "$TOOFEW"
    note "$os: fewer disks than the image" "$why"
    computer "$NVME256"
    deploy osid=$osid
    stops "Disk 1 (238.5G): /dev/nvme0n1" "Disk 2 (931.5G): no match" ": for disk 1 of the image" "$TOOFEW"
    note "$os: fewer disks, and the first one is the same" "$why"
    computer "$NVME512" "$STICK"
    deploy osid=$osid
    stops "Ultra USB 3.0): USB or removable, so FOS does not choose it" "$TOOFEW"
    note "$os: one disk and a USB stick, for an image of two disks" "$why"
done
image $D500
computer "$SATA500" "sdb|$D500|sata|0|Samsung SSD 860 EVO 500GB"
deploy
stops "$TOOMANY"
note "two disks have the size of the one disk in the image" "$why"
image $D256 $T1
computer "$SATA1T" "$SATA2T" "$NVME512"
deploy
stops "Disk 1 (238.5G): no match" "Disk 2 (931.5G): /dev/sda" "$TOOMANY"
note "one disk has the same size, and two others are left for one" "$why"
image $D256
computer "$SATA1T" "$NVME512"
# Windows 8.1 has a default MBR in FOS, so the extra disk got that one
deploy osid=7 imgPartitionType=mbr
stops "$TOOMANY"
note "Windows 8.1, Image Partition is Partition Table and MBR only: the same rule" "$why"

# 3. A missing file
image $D256 $T1
computer "$SATA1T" "$NVME256"
rm "$SANDBOX/image/d2p"*
deploy
stops "The image Lab has no file with any partition of disk 2."
note "no partition file for disk 2" "$why"
image $D256 $T1
rm "$SANDBOX/image/d2p1.img"
deploy imgPartitionType=1
stops "The image Lab has no file with partition 1 of disk 2."
note "one partition is chosen, and disk 2 has no file for it" "$why"
image $D256 $T1
rm "$SANDBOX/image/d2.mbr"
deploy osid=50
[[ $RC -eq 1 && ! -s $SANDBOX/calls && $OUT == *"Image store corrupt, unable to locate MBR"* ]] || add "exit $RC, did: $GOT"
note "Linux: no partition table for disk 2" "$why"
image $D256
rm "$SANDBOX/image/"*
deploy
stops "The image Lab has no files of a disk"
note "an empty image folder" "$why"
image $D256 $T1
rm "$SANDBOX/image/d2p"*.img
touch "$SANDBOX/image/d2p1.img.000" "$SANDBOX/image/d2p2.img.000"
deploy imgFormat=2
to nvme0n1 sda
note "split files count" "$why"

# 4. The capture
truncate -s 8M "$SANDBOX/ext4"
mke2fs -q -t ext4 "$SANDBOX/ext4"
fresh; IMGTYPE=mpa DISKS="sda sdb sdc"
cp "$SANDBOX/ext4" "$SANDBOX/dev/sda1"
cp "$SANDBOX/ext4" "$SANDBOX/dev/sdc1"
run_upload
[[ $RC -eq 0 ]] || add "exit $RC"
text="$SANDBOX/dev/sdb (100G, Disk Model) has no partitions, so it is not in the image."
[[ $OUT == *" * $text"* ]] || add "not on the screen"
[[ $OUT == *"<warning reported: $text>"* ]] || add "not in the task log"
[[ -f $SANDBOX/images/d2p1.img && $(grep -c '^TABLE' <<< "$CALLS") -eq 2 ]] || add "sdc is not disk 2 of the image"
note "capture: a disk without partitions is named, and the others are captured" "$why"

finish
