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
#   2. A computer with fewer disks than the image gets the first disks of the image,
#      as before. A warning names the others, and a USB disk is not written to.
#   3. Each layout where the target is not certain stops, and no disk is written to.
#      The error lists the disks, says what to do, and fits on a small console.
#      A disk that is too small never helps to choose another one.
#   4. A disk that is too small stops, but only when the deploy could not work: the
#      limit for GPT is the one of the real sgdisk.
#   5. A name in Host Primary Disk that is for no disk stops a deploy only when the
#      computer has more disks than the image. If not, and in a capture, it goes on
#      with a warning, as before. A second name for one disk never stops.
#   6. A file that is missing for a disk that is deployed stops before the first
#      disk is erased. A disk with only swap needs none, and a disk without the
#      chosen partition is left alone.
#   7. A disk with another sector size than its disk of the image stops before the
#      first disk is erased. An NVMe drive that can be reformatted does not.
#   8. A disk that is not the same any more just before the first write stops.
#   9. A capture says on the screen and in the task log which disk is not in it, and
#      stops when that is every disk.
#
# Mechanism: the layouts are doubles of lsblk and blockdev. The lines have the
# format of util-linux 2.41, and the models are of real disks. The tables in the
# image come from the real sfdisk. clearPartitionTables() and restorePartition()
# log what they would erase or write. all-disks-rules.sh tries the rules on random
# layouts.

. "$(dirname "${BASH_SOURCE[0]}")/../lib/capture-source.sh"
capture_source sfdisk sgdisk mke2fs numfmt

# ---- the deploy --------------------------------------------------------------

DEPLOYBIN="$SANDBOX/deploybin"
mkdir "$DEPLOYBIN"
# $SANDBOX/disks has a line for each disk: name, bytes, TRAN, RM, model, and the serial
# when it is not SN-<name>, and the logical sector size when it is not 512
cat > "$DEPLOYBIN/lsblk" <<'STUB'
#!/bin/bash
dev="${*: -1}"
human() { numfmt --to=iec --round=nearest --format=%.1f "$1" | sed 's/\.0//; s/^0$/0B/'; }
if [[ $* == *KNAME,SIZE* ]]; then
    while IFS='|' read -r name bytes _; do
        printf '%-12s %6s\n' "/dev/$name" "$(human "$bytes")"
    done < "$SANDBOX/disks"
    exit 0
fi
IFS='|' read -r name bytes tran rm model serial _ < <(grep "^${dev#/dev/}|" "$SANDBOX/disks")
[[ -n $name ]] || exit 32
case $* in
    *TRAN,RM*) echo "TRAN=\"$tran\" RM=\"$rm\"" ;;
    *SIZE,MODEL*) echo "SIZE=\"$(human "$bytes")\" MODEL=\"$model\"" ;;
    *SERIAL,WWN*) echo "SERIAL=\"${serial:-SN-$name}\" WWN=\"\"" ;;
    *WWN,SERIAL*) echo "WWN=\"\" SERIAL=\"${serial:-SN-$name}\"" ;;
    *) p=""; [[ $name == *[0-9] ]] && p=p
       printf '%s part\n' "$dev${p}1" "$dev${p}2" ;;
esac
STUB
cat > "$DEPLOYBIN/blockdev" <<'STUB'
#!/bin/bash
[[ $1 == --getsize64 ]] && awk -F'|' -v n="${2#/dev/}" '$1 == n {print $2}' "$SANDBOX/disks"
[[ $1 == --getss ]] && awk -F'|' -v n="${2#/dev/}" '$1 == n {print ($7 ? $7 : 512)}' "$SANDBOX/disks"
exit 0
STUB
# An NVMe drive with the format in $LBAF. A format changes its sector size to 4096
cat > "$DEPLOYBIN/nvme" <<'STUB'
#!/bin/bash
[[ $1 == id-ns ]] && printf 'lbaf  0 : ms:0   lbads:9  rp:0x2 (in use)\n%s\n' "$LBAF"
[[ $1 == format ]] || exit 0
echo "format ${2#/dev/}" >> "$SANDBOX/calls"
awk -F'|' -v OFS='|' -v n="${2#/dev/}" '$1 == n {$7 = 4096} {print}' "$SANDBOX/disks" > "$SANDBOX/disks.new"
mv "$SANDBOX/disks.new" "$SANDBOX/disks"
STUB
export LBAF=""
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
# table <disk of the image> <label> <sector size> <start,size>...: other partitions
table() {
    local n=0 part file="$SANDBOX/image/d$1.partitions"
    printf 'label: %s\nlabel-id: 0x1\ndevice: /dev/sda\nunit: sectors\nsector-size: %s\n\n' "$2" "$3" > "$file"
    [[ $2 == gpt ]] && sed -i "/^unit/a first-lba: $((1048576 / $3))" "$file"
    shift 3
    for part in "$@"; do
        n=$((n + 1))
        printf '/dev/sda%s : start=%12s, size=%12s, type=83\n' "$n" "${part%,*}" "${part#*,}" >> "$file"
    done
}
# computer <line>...: name|bytes|TRAN|RM|model, in the order of lsblk
computer() {
    printf '%s\n' "$@" > "$SANDBOX/disks"
    rm -rf "$SANDBOX/sys"
    mkdir "$SANDBOX/sys"
    why=""
}
# deploy [name=value]...: $GOT is one line of what it did, in order. $BETWEEN is the
# list of disks after the decision, when it changes
deploy() {
    rm -rf "$SANDBOX/tmp"
    mkdir "$SANDBOX/tmp"
    : > "$SANDBOX/calls"
    OUT="$(
        PATH="$DEPLOYBIN:$PATH"
        set +u
        . "$SANDBOX/deployfuncs.sh"
        reportToServer() { echo "<$1 reported: $2>"; }
        clearPartitionTables() { echo "erase ${1#/dev/}" >> "$SANDBOX/calls"; }
        # The first step after the decision
        diskHealthCheck() { [[ -z $BETWEEN ]] || printf '%s\n' "$BETWEEN" > "$SANDBOX/disks"; }
        restorePartition() { echo "write ${1#/dev/}" >> "$SANDBOX/calls"; restoredParts="$restoredParts $1"; }
        restoreGRUB() { :; }
        getDesiredPartitionTableType() { table_type=GPT; }
        restoreUUIDInformation() { :; }
        makeAllSwapSystems() { [[ ! -s $3/d$2.original.swapuuids ]] || echo "swap ${1#/dev/}" >> "$SANDBOX/calls"; }
        restoreHybridMBR() { :; }
        restoreHybridSourceOnError() { :; }
        contentCleanup() { [[ -z $AGAIN ]] || bash -c '. "$SANDBOX/deployfuncs.sh"; type=down imgType='"$imgType"' fdrive='"$fdrive"'; getHardDisk; echo "<again: $hd of $disks>"'; }
        completeTasking() { [[ $hd == "${disks%% *}" ]] && echo complete >> "$SANDBOX/calls" || echo "hd is $hd" >> "$SANDBOX/calls"; }
        type=down imgType=mpa imgPartitionType=all osid=9 mc=no nombr="" isdebug="" fdrive="" img=Lab
        imagePath="$SANDBOX/image" imgFormat=5 contentDeploy=0 fixed_size_partitions=""
        for setting in "$@"; do declare "$setting"; done
        determineOS "$osid" >/dev/null
        . "$SANDBOX/download.sh" 2>&1
    )"
    RC=$?
    GOT="$(tr '\n' ' ' < "$SANDBOX/calls")"
}
# to <disk>...: disk 1 of the image went to the first one, and so on
to() {
    local want="" d p
    for d in "$@"; do want+="erase $d "; done
    for d in "$@"; do
        p=""; [[ $d == *[0-9] ]] && p=p
        want+="write $d${p}1 write $d${p}2 "
    done
    [[ $OUT == *"has fewer disks than the image"* ]] && add "said that a disk is not deployed"
    did "${want}complete"
}
# did <what>: the deploy did just this
did() { [[ $GOT == "$1 " ]] || add "did: $GOT, wanted: $1 $(grep -A6 -m1 'No change was made' <<< "$OUT")"; }
# fewer <text> <disk>...: like to, and the screen and the task log have the text
fewer() {
    local text="This computer has fewer disks than the image Lab. Not deployed: $1"
    shift
    [[ $OUT == *" * Warning: $text"* ]] || add "not on the screen: $text"
    [[ $OUT == *"<warning reported: $text"* ]] || add "not in the task log: $text"
    OUT="${OUT//has fewer disks than the image/}"
    to "$@"
}
# stops <text>...: nothing was touched, and the error has each text. NOTHING is the
# sentence that says so, when it is another one
stops() {
    local text
    [[ $RC -eq 1 ]] || add "exit $RC"
    [[ ! -s $SANDBOX/calls ]] || add "did: $(tr '\n' ' ' < "$SANDBOX/calls")"
    for text in "${NOTHING:-No change was made to any disk.}" "$@"; do
        [[ $OUT == *"$text"* ]] || add "not in the error: $text"
    done
}
TOOMANY="Disconnect the disks that are not in the image. Or name the right disks in order, with commas, in the Host Primary Disk field of the host."
TOOSMALL="A disk of this computer is too small for its disk of the image Lab."
NVME256="nvme0n1|$D256|nvme|0|SAMSUNG MZVLB256HBHQ-000L7"
NVME512="nvme0n1|$D512|nvme|0|PM9A1 NVMe Samsung 512GB"
SATA500="sda|$D500|sata|0|Samsung SSD 860 EVO 500GB"
SATA1T="sda|$T1|sata|0|ST1000DM010-2EP102"
SATA2T="sdb|$T2|sata|0|WDC WD20EZBX-00AYRA0"
SATA2T3="sdc|$T2|sata|0|WDC WD20EZBX-00AYRA0"
NVME512B="nvme1n1|$D512|nvme|0|PM9A1 NVMe Samsung 512GB"
OPTANE="nvme0n1|14403239936|nvme|0|INTEL MEMPEK1J016GAL"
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
rm "$SANDBOX/image/"*.size "$SANDBOX/image/"*.partitions
deploy
to mmcblk0
note "the same, and the image does not say how large the disk must be" "$why"
image $D256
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
computer "$SATA1T" "$SATA2T" "$USBDISK"
deploy fdrive=SN-sdd,SN-sdb
to sdd sdb
note "Host Primary Disk names all disks of the image, a USB disk too" "$why"
image $D256 $T1
computer "$SATA500" "$SATA2T"
rm "$SANDBOX/image/"*.size "$SANDBOX/image/"*.partitions
deploy
to sda sdb
note "an old image without the sizes, the same number of disks" "$why"
image $D256
computer "sda|$T2|sata|1|RM without USB" "$NVME512"
deploy
to nvme0n1
note "a removable disk that is not USB" "$why"
image $D500 $D500 $T1
computer "$SATA1T" "$SATA2T" "sdc|$D500|sata|0|MODEL A" "sdd|$D500|sata|0|MODEL B"
deploy
to sdc sdd sda
note "two disks of one size in the image and in the computer: by order" "$why"
# Host Primary Disk names one disk, and the sizes decide for the others
image $D256 $D512 $T1
computer "$SATA1T" "sdb|$D512|sata|0|512 GB" "$SATA2T3" "$NVME512B"
deploy fdrive=/dev/nvme1n1
to nvme1n1 sdb sda
note "Host Primary Disk names disk 1, and the sizes decide for the others, next to a data disk" "$why"
# With this table the order works for the others too: disk 3 fits on sdb
table 3 gpt 512 2048,1000
computer "$SATA1T" "sdb|$D512|sata|0|512 GB" "$NVME512B"
deploy fdrive=/dev/nvme1n1
to nvme1n1 sdb sda
note "the same without a data disk: the sizes, not the order" "$why"
computer "$SATA500" "$SATA2T"
deploy fdrive=/dev/sdb
stops "$TOOSMALL" "/dev/sda (465.8G, Samsung SSD 860 EVO 500GB): too small for disk 2"
note "Host Primary Disk names disk 1, and the next one by order is too small" "$why"
# Two names for one disk of the image
image $D256
for pc in "$NVME512" "$SATA500"; do
    computer "$pc"
    deploy fdrive=/dev/nvme0n1,/dev/sda
    to "${pc%%|*}"
    note "Host Primary Disk names two disks for an image of one, and only ${pc%%|*} is there" "$why"
done
computer "$NVME512" "$SATA500"
deploy fdrive=/dev/nvme0n1,/dev/sda
to nvme0n1
note "the same, and both are there: the first one" "$why"
deploy fdrive=/dev/nvme0n1,SN-nvme0n1
to nvme0n1
note "two names for one disk, next to a data disk" "$why"
# A post-download script that sources the library and calls getHardDisk again
image $D256 $T1
computer "$SATA1T" "$SATA2T" "$NVME256"
AGAIN=1 deploy
[[ $OUT == *"<again: /dev/nvme0n1 of /dev/nvme0n1 /dev/sda>"* ]] || add "getHardDisk gives other disks: $(grep -o '<again.*' <<< "$OUT")"
to nvme0n1 sda
note "getHardDisk gives the same disks again after the decision, in a child script too" "$why"
AGAIN=1 deploy imgType=n fdrive=/dev/sda imageDisks=/dev/sdb
[[ $OUT == *"<again: /dev/sda of"* ]] || add "$(grep -o '<again.*' <<< "$OUT")"
note "another image type, or a kernel argument imageDisks: no effect" "$why"
image $D256 $D512
computer "$SATA500" "sdb|$D256|sata|0|256 GB" "$STICK"
deploy fdrive=SN-sdb,SN-sda
stops "/dev/sda (465.8G, Samsung SSD 860 EVO 500GB): too small for disk 2"
note "the disks that Host Primary Disk names do not fit: no other way is used" "$why"

# 2. Fewer disks than the image: the first disks of the image, by order, as FOS
# always did, and a warning
USBNOTE="FOS does not write to a USB or removable disk by itself:"
for osid in 9 50; do
    os=Windows; [[ $osid == 50 ]] && os=Linux
    image $D256 $T1
    for pc in "$NVME512" "$NVME256" "$SATA1T"; do
        computer "$pc"
        deploy osid=$osid
        [[ $OUT == *"$USBNOTE"* ]] && add "named a USB disk"
        fewer "disk 2 (931.5G)." "${pc%%|*}"
        note "$os: one disk (${pc##*|}) for an image of two" "$why"
    done
    computer "$NVME512" "$STICK"
    deploy osid=$osid
    fewer "disk 2 (931.5G). $USBNOTE /dev/sdc (28.7G, Ultra USB 3.0). To deploy to it, name the disks in the Host Primary Disk field" nvme0n1
    note "$os: one disk and a USB stick for an image of two: the stick is not written to" "$why"
    image $D256 $D512 $T1
    computer "$SATA1T" "$NVME512"
    deploy osid=$osid
    fewer "disk 3 (931.5G)." sda nvme0n1
    note "$os: two disks for an image of three: by order, not by size" "$why"
    deploy osid=$osid fdrive=/dev/nvme0n1
    fewer "disk 3 (931.5G)." nvme0n1 sda
    note "$os: the same, and Host Primary Disk names the second one" "$why"
    computer "$NVME512|"
    deploy osid=$osid imgPartitionType=mbr
    did "erase nvme0n1 complete"
    [[ $OUT == *"Not deployed: disk 2 (476.9G), disk 3 (931.5G)."* ]] || add "no warning"
    note "$os: only the partition tables, one disk for an image of three" "$why"
done
image $D256 $T1
computer "$NVME512" "sdc|$T1|usb|0|Elements 25A3"
deploy
fewer "disk 2 (931.5G). $USBNOTE /dev/sdc (931.5G, Elements 25A3)." nvme0n1
note "one disk, and a USB disk with the size of disk 2 of the image" "$why"
deploy fdrive=/dev/nvme0n1,/dev/sdc
to nvme0n1 sdc
note "the same, and Host Primary Disk names both" "$why"
image $D256 30765219840 $T1
computer "$NVME512" "$STICK"
deploy
fewer "disk 2 (28.7G), disk 3 (931.5G). $USBNOTE" nvme0n1
note "a USB stick with the size of disk 2 does not fill a gap of two" "$why"
# The image can be of a USB disk. FOS went by the size then, and left sda alone
USB1T="sdc|$T1|usb|0|Elements 25A3"
USBSAME="/dev/sdc (931.5G, Elements 25A3): USB or removable, the same size as disk"
image $T1
computer "sda|$T2|sata|0|WDC WD20EZBX-00AYRA0" "$USB1T"
deploy
stops "disk 1 931.5G (no match)" "$USBSAME 1" "/dev/sda (1.8T, WDC WD20EZBX-00AYRA0): no match" "$TOOMANY"
note "a USB disk has the size of the image, and the only internal disk has not: stops" "$why"
deploy fdrive=/dev/sda
to sda
note "the same, and Host Primary Disk names the internal disk" "$why"
deploy fdrive=SN-sdc
to sdc
note "the same, and Host Primary Disk names the USB disk" "$why"
image $T1 $D512
computer "$NVME512" "$USB1T"
deploy
stops "$USBSAME 1" "$TOOMANY"
note "fewer internal disks, and the USB disk has the size of disk 1, the internal one of disk 2: stops" "$why"
image $D256 $T1
rm "$SANDBOX/image/d2p"* "$SANDBOX/image/d2.mbr"
computer "$NVME512"
deploy osid=50
fewer "disk 2 (931.5G)." nvme0n1
note "the files of a disk that is not deployed can be missing" "$why"

# 3. The target is not certain
for osid in 9 50; do
    os=Windows; [[ $osid == 50 ]] && os=Linux
    image $D256
    computer "$SATA1T" "$NVME512"
    deploy osid=$osid
    stops "which disk of the image Lab" "Image: disk 1 238.5G (no match)" "/dev/sda (931.5G, ST1000DM010-2EP102): no match" \
        "/dev/nvme0n1 (476.9G, PM9A1 NVMe Samsung 512GB): no match" "$TOOMANY"
    note "$os: a new system disk of another size and an extra data disk" "$why"
done
image $D500
computer "$SATA500" "sdb|$D500|sata|0|Samsung SSD 860 EVO 500GB"
deploy
stops "$TOOMANY"
note "two disks have the size of the one disk in the image" "$why"
image $D256 $T1
computer "$SATA1T" "$SATA2T" "$NVME512"
deploy
stops "Image: disk 1 238.5G (no match), disk 2 931.5G (/dev/sda)" "/dev/sda (931.5G, ST1000DM010-2EP102): for disk 2" "$TOOMANY"
note "one disk has the same size, and two others are left for one" "$why"
image $D256
computer "$SATA1T" "$NVME512"
# Windows 8.1 has a default MBR in FOS, so the extra disk got that one
deploy osid=7 imgPartitionType=mbr
stops "$TOOMANY"
note "Windows 8.1, Image Partition is Partition Table and MBR only: the same rule" "$why"

# A disk that is too small never helps to choose: the other one can be the data disk
image $D512
computer "$SATA500" "$SATA2T"
deploy
stops "/dev/sda (465.8G, Samsung SSD 860 EVO 500GB): no match" "/dev/sdb (1.8T, WDC WD20EZBX-00AYRA0): no match" "$TOOMANY"
note "a system disk that is too small, and a data disk that is not: the data disk is not erased" "$why"
image $D500
computer "$NVME256" "$SATA2T"
deploy
stops "$TOOMANY"
note "the same with an NVMe drive of 256 GB" "$why"
image $D512 $T1
computer "$SATA500" "sdb|$T1|sata|0|ST1000DM010-2EP102" "$SATA2T3"
deploy
stops "disk 1 476.9G (no match), disk 2 931.5G (/dev/sdb)" "$TOOMANY"
note "the same, and disk 2 has its size" "$why"
image $D256
computer "$OPTANE" "$NVME512B"
deploy
stops "$TOOMANY"
note "an extra disk that is much too small stops too" "$why"
# The order decides, and a disk that is too small stops it. No other way is used
image $D500 $D256
computer "$NVME256" "$SATA1T"
deploy
stops "$TOOSMALL" "Image: disk 1 465.8G (/dev/nvme0n1), disk 2 238.5G (/dev/sda)" "/dev/nvme0n1 (238.5G, SAMSUNG MZVLB256HBHQ-000L7): too small for disk 1" "Connect a larger disk. Or name the right disks in order"
note "the same number of disks, and disk 1 is too small by order" "$why"
image $D256 $D256 $D256 $D256 $T1
computer $(printf "sd%s|$D512|sata|0|512GB " a b c d) "sde|$D500|sata|0|500GB"
deploy
stops "$TOOSMALL" "/dev/sde (465.8G, 500GB): too small for disk 5" "   and 1 more"
note "five disks, and the last one is too small: the error lists it first" "$why"
image 62537072640
computer "mmcblk0|125069950976|mmc|0|" "mmcblk0boot0|4194304|mmc|0|" "$SATA500"
deploy
stops "/dev/mmcblk0 (116.5G): no match" "$TOOMANY"
[[ ${OUT#*No change was made} == *mmcblk0boot0* ]] && add "lists a boot area"
note "the error does not list the boot areas of an eMMC" "$why"
image $D256 $D256 $D256 $D256 $D256 $D256
computer $(printf "sd%s|$D512|sata|0|SAMSUNG_MZVLB256HBHQ-000L7 " a b c d e f g h i j)
deploy
stops ", disk 4 238.5G (no match), and 2 more" "/dev/sdd (476.9G, SAMSUNG_MZVLB256HBHQ-000L7): no match" "   and 6 more" "$TOOMANY"
[[ ${OUT#*No change was made} == *"/dev/sde"* ]] && add "lists more than four disks"
# Below it: an empty line, two for the kernel arguments and one for the address, five
# for the restart, and five lines of kernel arguments
rows=$(sed -n '/^FOS cannot tell/,/field of the host/p' <<< "$OUT" | fold -w 80 | wc -l)
[[ $rows -gt 0 && $rows -le 11 ]] || add "the error has $rows lines"
note "ten disks: the error is short" "$why"

# 4. A disk that is too small
image $D512
computer "$SATA500"
for only in all mbr; do
    deploy imgPartitionType=$only
    stops "$TOOSMALL" "/dev/sda (465.8G, Samsung SSD 860 EVO 500GB): too small for disk 1"
    note "GPT, Image Partition $only: the partitions end behind the disk" "$why"
done
deploy imgPartitionType=1 nombr=1
did "write sda1 complete"
note "one partition is written, and the table on the disk stays" "$why"
image $D512 $D256
deploy
stops "$TOOSMALL" "/dev/sda (465.8G, Samsung SSD 860 EVO 500GB): too small for disk 1"
note "one disk that is too small for disk 1 of an image of two" "$why"
image $D512
table 1 dos 512 2048,1024000 1026048,998000000
deploy
to sda
note "MBR: the last partition ends behind the disk, but its files can fit" "$why"
image $T1
table 1 dos 512 2048,1024000 1000000000,900000000
deploy
stops "$TOOSMALL"
note "MBR: a partition starts behind the end of the disk" "$why"
rm "$SANDBOX/image/d1p2.img"
deploy
did "erase sda write sda1 complete"
note "the same, and the image has no file for that partition" "$why"
image $T1
computer "$SATA500||4096"
table 1 gpt 4096 256,100000000
deploy
to sda
note "sectors of 4096 bytes: 410 GB on a disk of 500 GB" "$why"
table 1 gpt 4096 256,130000000
deploy
stops "$TOOSMALL"
note "sectors of 4096 bytes: 532 GB on a disk of 500 GB" "$why"
# need: what imageDiskNeed says for disk 1
need() {
    (
        set +u
        . "$SANDBOX/deployfuncs.sh"
        imagePath="$SANDBOX/image" imgPartitionType=all nombr=""
        size=("" 1073741824)
        imageDiskNeed 1
    ) 2>/dev/null
}
for first in 34 2048; do
    image $D256
    truncate -s 1G "$SANDBOX/disk"
    printf 'label: gpt\nfirst-lba: %s\nstart=2048,size=1M\nsize=700M\n' "$first" | sfdisk -q "$SANDBOX/disk" >/dev/null 2>&1
    sfdisk -d "$SANDBOX/disk" > "$SANDBOX/image/d1.partitions" 2>/dev/null
    sgdisk -b "$SANDBOX/table" "$SANDBOX/disk" >/dev/null 2>&1
    for less in 512 0; do
        rm "$SANDBOX/disk"
        truncate -s "$(($(need) - less))" "$SANDBOX/disk"
        sgdisk -gl "$SANDBOX/table" "$SANDBOX/disk" >/dev/null 2>&1
        [[ $? -eq 0 ]] && took=0 || took=512
        [[ $took -eq $less ]] || add "$less bytes less than the need: sgdisk took it: $((took == 0))"
    done
    rm "$SANDBOX/disk"
    note "GPT, first usable sector $first: the need is the limit of sgdisk" "$why"
done

# 5. A name for no disk
NAMES="but this computer has no such disk, or another name in the field is for the same disk. FOS does not use that name."
# without <name>: the screen and the task log say that it is for no disk
without() {
    local text="The Host Primary Disk field of the host names $1, $NAMES"
    [[ $OUT == *" * Warning: $text"* && $OUT == *"<warning reported: $text>"* ]] || add "no warning for $1"
}
image $D256 $D512
for case in "/dev/nvme0n1,/dev/sdb|/dev/sdb|nvme0n1 sda" "/dev/nvme0n1,SN-nvme0n1|SN-nvme0n1|nvme0n1 sda" "/dev/nvme0n1,/dev/sda|/dev/nvme0n1|sda sdb"; do
    IFS='|' read -r names gone order <<< "$case"
    [[ $order == nvme* ]] && computer "$NVME512" "$SATA1T" || computer "$SATA1T" "$SATA2T"
    deploy fdrive=$names
    to $order
    without "$gone"
    note "image of two, names $names, computer $order: goes on, with a warning" "$why"
done
computer "$SATA1T"
deploy fdrive=/dev/nvme0n1,/dev/sda
fewer "disk 2 (476.9G)." sda
without /dev/nvme0n1
note "the same, and the computer has only sda" "$why"
EXTRA="but this computer has no such disk. It has more disks than the image Lab, so FOS could erase a disk that is not in the image."
image $D256
computer "$SATA1T" "$NVME512"
deploy fdrive=SN-oldssd,SN-sda
stops "The Host Primary Disk field of the host names SN-oldssd, $EXTRA"
note "the system disk was replaced, and the next name is the data disk: stops" "$why"
computer "$NVME512" "$SATA2T"
deploy fdrive=/dev/nvme0n1,/dev/sda
stops "The Host Primary Disk field of the host names /dev/sda, $EXTRA"
note "a name is for no disk, and the computer has more disks than the image: stops" "$why"
USBBACKUP="sdb|$T2|usb|0|Elements 25A3"
computer "$NVME512" "$USBBACKUP"
deploy fdrive=SN-oldssd,SN-sdb
stops "The Host Primary Disk field of the host names SN-oldssd, $EXTRA"
note "the system disk was replaced, and the next name is a USB disk: stops" "$why"
image $D256 $D512
computer "$NVME512" "$SATA1T" "$USBBACKUP"
deploy fdrive=SN-oldssd,SN-sdb
stops "The Host Primary Disk field of the host names SN-oldssd, $EXTRA"
note "the same with an image of two and two internal disks: stops" "$why"
image $D256 $D500
computer "$SATA1T" "$SATA2T" "$NVME512B"
deploy fdrive=/dev/sdb,SN-sdb
stops "FOS cannot tell which disk"
note "two names for one disk do not hide that the others are not certain" "$why"

# 6. A missing file
image $D256 $T1
computer "$SATA1T" "$NVME256"
rm "$SANDBOX/image/d2p"*
deploy
stops "The image Lab has no file with any partition of disk 2."
note "no partition file for disk 2" "$why"
image $D256 $T1
rm "$SANDBOX/image/d2p1.img"
deploy imgPartitionType=1 nombr=1
did "write nvme0n1p1 complete"
[[ $OUT == *" * Disk 2 of the image has no partition 1. FOS writes nothing to /dev/sda."* ]] || add "does not say it"
note "partition 1 is chosen, and disk 2 has none: only disk 1 is written" "$why"
image $D256 $T1
rm "$SANDBOX/image/d1p1.img"
deploy imgPartitionType=1 nombr=1
did "write sda1 complete"
note "partition 1 is chosen, and disk 1 has none: only disk 2 is written" "$why"
deploy imgPartitionType=3 nombr=1
stops "The image Lab has no file with partition 3 for the disks of this computer."
note "partition 3 is chosen, and no disk has one" "$why"
image $D256 $T1
rm "$SANDBOX/image/d2p"*
echo "1 0f3c2b1a-1111-2222-3333-444455556666" > "$SANDBOX/image/d2.original.swapuuids"
deploy osid=50
did "erase nvme0n1 erase sda write nvme0n1p1 write nvme0n1p2 swap sda complete"
note "disk 2 has only swap: it gets the partitions and the swap" "$why"
image $D256 $T1
rm "$SANDBOX/image/d2.mbr"
deploy osid=50
[[ $RC -eq 1 && ! -s $SANDBOX/calls && $OUT == *"Image store corrupt, unable to locate MBR"* ]] || add "exit $RC, did: $GOT"
note "Linux: no partition table for disk 2" "$why"
image $D256
rm "$SANDBOX/image/"*
for only in all mbr; do
    deploy osid=7 imgPartitionType=$only
    stops "The image Lab has no files of a disk"
    note "an empty image folder, Image Partition $only" "$why"
done
image $D256 $T1
rm "$SANDBOX/image/d2p"*.img
touch "$SANDBOX/image/d2p1.img.000" "$SANDBOX/image/d2p2.img.000"
deploy imgFormat=2
to nvme0n1 sda
note "split files count" "$why"

# 7. The sector size of each disk
image $D256 $T1
table 2 gpt 4096 256,1000
SATA4K="$SATA1T||4096"
computer "$NVME256" "$SATA1T"
for only in all mbr; do
    deploy imgPartitionType=$only
    NOTHING="No disk was erased." stops "Image was captured on a disk with 4096-byte logical sectors, but /dev/sda uses 512-byte logical sectors."
    note "Image Partition $only: disk 2 has another sector size: disk 1 is not erased" "$why"
    why=""
done
deploy imgPartitionType=1 nombr=1
did "write nvme0n1p1 write sda1 complete"
note "one partition: no new table, so the sector size does not count, as before" "$why"
computer "$NVME256" "$SATA4K"
deploy
to nvme0n1 sda
note "disk 2 has the sector size of the image" "$why"
computer "$NVME256"
deploy
fewer "disk 2 (931.5G)." nvme0n1
note "fewer disks: the sector size of a disk that is not deployed does not count" "$why"
table 1 gpt 4096 256,1000
computer "$NVME256" "$SATA1T"
LBAF='lbaf  1 : ms:0   lbads:12 rp:0x1'
deploy
NOTHING="No disk was erased." stops "but /dev/sda uses 512-byte logical sectors."
note "disk 1 can be reformatted, and disk 2 cannot: disk 1 is not reformatted" "$why"
computer "$NVME256" "$SATA4K"
deploy
did "format nvme0n1 erase nvme0n1 erase sda write nvme0n1p1 write nvme0n1p2 write sda1 write sda2 complete"
note "an NVMe drive is reformatted at its own erase, once, as before" "$why"
LBAF=""

# 8. Another disk just before the first write
image $D256 $T1
for case in "another serial" "another size" "gone"; do
    computer "$SATA1T" "$NVME256"
    case $case in
        *serial) BETWEEN="$SATA1T"$'\n'"$NVME256|OTHER" ;;
        *size) BETWEEN="$SATA1T"$'\n'"${NVME256/$D256/$D512}" ;;
        gone) BETWEEN="$SATA1T" ;;
    esac
    for only in all 1; do
        [[ $only == 1 ]] && nombr=1 || nombr=""
        deploy imgPartitionType=$only nombr=$nombr
        stops "The disk /dev/nvme0n1 changed or disappeared before the deploy: expected SN-nvme0n1"
        printf '%s\n' "$SATA1T" "$NVME256" > "$SANDBOX/disks"
    done
    note "a disk has $case after the decision" "$why"
done
BETWEEN=""

# 9. The capture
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
fresh; IMGTYPE=mpa DISKS="sda sdb"
cp "$SANDBOX/ext4" "$SANDBOX/dev/sda"
run_upload withparts=1
[[ $RC -eq 1 && -z $(ls "$SANDBOX/images") ]] || add "exit $RC, stored: $(ls "$SANDBOX/images")"
[[ $OUT == *"No disk of this computer has partitions, so an All Disks image would be empty. FOS stored nothing."* ]] || add "no error"
note "capture: no disk has partitions: stops, and stores nothing" "$why"
fresh; IMGTYPE=mpa DISKS="mmcblk0 mmcblk0boot0"
cp "$SANDBOX/ext4" "$SANDBOX/dev/mmcblk0p1"
run_upload
[[ $RC -eq 0 && $(grep -c '^TABLE' <<< "$CALLS") -eq 1 ]] || add "exit $RC, $(grep '^TABLE' <<< "$CALLS" | tr '\n' ' ')"
[[ $OUT == *"is not in the image"* ]] && add "names the boot area"
note "capture: the boot area of an eMMC is no disk" "$why"
fresh; IMGTYPE=mpa DISKS="sda sdb"
cp "$SANDBOX/ext4" "$SANDBOX/dev/sda1"
cp "$SANDBOX/ext4" "$SANDBOX/dev/sdb1"
run_upload 'fdrive="/dev/nosuch,$SANDBOX/dev/sdb"; matchDiskSpecs "$allDisks"; disks=$(echo $matchedDisks $unmatchedDisks)'
[[ $RC -eq 0 && $(grep '^TABLE' <<< "$CALLS" | tr '\n' ' ') == "TABLE sdb TABLE sda " ]] || add "exit $RC, $(grep '^TABLE' <<< "$CALLS" | tr '\n' ' ')"
without /dev/nosuch
note "capture: a name in Host Primary Disk is for no disk: goes on, with a warning" "$why"

finish
