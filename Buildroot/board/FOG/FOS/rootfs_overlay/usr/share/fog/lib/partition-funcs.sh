#!/bin/bash
#
# These functions are for dealing with resizing of partitions.
# They currently work for MBR and Extended partition tables.
# THE DO NOT WORK FOR GPT.
# It is assumed that at most 1 extended partition will exist,
# with any number of logical partitions.
# Requires the sfdisk tool.
# Assumes that sfdisk's "unit: sectors" means 512 byte sectors.
#
# Reads the partition table of a disk that has partitions into $sfdiskTable. One
# read can fail on a disk that is busy, so there are three tries. A good read
# exits 0 and has a partition. Without one the capture stops here.
#
# $1 is the name of the disk drive
readSfdiskTable() {
    local try=0
    for try in 1 2 3; do
        [[ $try -gt 1 ]] && sleep 1
        sfdiskTable=$(flock $1 sfdisk -d $1 2>/dev/null) && [[ $sfdiskTable == *start=* ]] && return 0
    done
    sfdiskTable=""
    echo "Failed"
    debugPause
    handleError "Could not read the partition table of $1. Check this disk, or capture with the Raw image type. (${FUNCNAME[1]})"
}
# Writes $sfdiskTable to a file and reads the file back: on a full share it is
# empty or cut. Returns 1 when the file does not have all of the table.
#
# $1 is name of file to save to.
writeSfdiskTable() {
    printf '%s\n' "$sfdiskTable" 2>/dev/null > $1 && [[ $(cat $1 2>/dev/null) == "$sfdiskTable" ]]
}
# Saves the table that a resize or a move works on. Without all of it, the
# capture stops here, before this step writes to the disk.
#
# $1 is the name of the disk drive
# $2 is name of file to save to.
saveSfdiskPartitions() {
    local disk="$1"
    local file="$2"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $file ]] && handleError "No file to save to (${FUNCNAME[0]})\n   Args Passed: $*"
    local sfdiskTable=""
    readSfdiskTable "$disk"
    writeSfdiskTable "$file" && return 0
    [[ -n $imagePath && $file == "$imagePath"/* ]] && captureFileFailed "the partition table" "$disk" "$file"
    handleError "Could not save the partition table of $disk to $file (${FUNCNAME[0]})\n   Args Passed: $*"
}
# $1 is the name of the disk drive
# $2 is name of file to restore from
# $3 is the disk number
# $4 is the image path
restoreUUIDInformation() {
    local disk="$1"
    local file="$2"
    local disk_number="$3"
    local imagePath="$4"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $file ]] && handleError "No file to load from passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local diskuuid=""
    local partuuid=""
    local is_swap=0
    local part_number=""
    local hasgpt=0
    hasGPT "$disk"
    [[ $hasgpt -eq 0 ]] && return
    diskuuid=$(awk '/^label-id: / {print tolower($2)}' $file)
    dots "Disk UUID being set to"
    echo $diskuuid
    debugPause
    if [[ -n $diskuuid ]]; then
        sgdisk -U $diskuuid $disk >/dev/null 2>&1
        [[ ! $? -eq 0 ]] && handleWarning "Failed to set disk guid (sgdisk -U) (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    getPartitions "$disk"
    for part in $parts; do
        partitionIsSwap "$part"
        getPartitionNumber "$part"
        [[ $is_swap -gt 0 ]] && continue
        partuuid=$(awk -F[,\ ] "match(\$0, /[^0-9]${part_number} : start=.*uuid=([A-Za-z0-9-]+)[,]?.*$/, type){printf(\"%s:%s\", $part_number, tolower(type[1]))}" $file)
        parttype=$(awk -F[,\ ] "match(\$0, /[^0-9]${part_number} : start=.*type=([A-Za-z0-9-]+)[,]?.*$/, type){printf(\"%s:%s\", $part_number, tolower(type[1]))}" $file)
        dots "Partition type being set to"
        echo $parttype
        debugPause
        if [[ -n $parttype ]]; then
            sgdisk -t $parttype $disk >/dev/null 2>&1 
        else 
            true
        fi
        [[ ! $? -eq 0 ]] && handleWarning " Failed to set partition type (sgdisk -t) (${FUNCNAME[0]})\n   Args Passed: $*"
        dots "Partition uuid being set to"
        echo $partuuid
        debugPause
        if [[ -n $partuuid ]]; then
            sgdisk -u $partuuid $disk >/dev/null 2>&1 
        else 
            true
        fi
        [[ ! $? -eq 0 ]] && handleWarning "Failed to set partition guid (sgdisk -u) (${FUNCNAME[0]})\n   Args Passed: $*"
    done
}
# $1 is the name of the disk drive
# $2 is name of file to load from.
applySfdiskPartitions() {
    local disk="$1"
    local file="$2"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $file ]] && handleError "No file to receive from passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local sfdiskout
    local sfdiskrc
    sourceTableWritten=1
    # Only during a resizable capture
    [[ -n $sourceRecordDisk ]] && writeSourceRecord "$file"
    sfdiskout=$(flock $disk sfdisk $disk < $file 2>&1)
    sfdiskrc=$?
    [[ ! $sfdiskrc -eq 0 ]] && handleError "sfdisk failed to apply the partition table to $disk (${FUNCNAME[0]})\n$sfdiskout"
}
# $1 is the name of the disk drive
# $2 is name of file to load from.
restoreSfdiskPartitions() {
    local disk="$1"
    local file="$2"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $file ]] && handleError "No file to receive from passed (${FUNCNAME[0]})\n   Args Passed: $*"
    applySfdiskPartitions "$disk" "$file"
    flock $disk fdisk $disk < /usr/share/fog/lib/EOFRESTOREPART >/dev/null 2>&1
    [[ ! $? -eq 0 ]] && majorDebugEcho "fdisk failed in (${FUNCNAME[0]})"
}
# $1 is the name of the disk drive
hasExtendedPartition() {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    flock $disk sfdisk -d $disk 2>/dev/null | grep -E '(Id|type)=\ *[5f]' | wc -l
    [[ ! $? -eq 0 ]] && majorDebugEcho "sfdisk failed in (${FUNCNAME[0]})"
}
# $1 is the name of the partition device (e.g. /dev/sda3)
partitionHasEBR() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local part_number=0
    local disk=""
    local parttype=""
    getDiskFromPartition "$part"
    getPartitionNumber "$part"
    getPartType "$part"
    hasEBR=0
    [[ $part_number -ge 5 ]] && hasEBR=1
    [[ $parttype == +(0x5|0xf) ]] && hasEBR=1
}
# $1 is the name of the partition device (e.g. /dev/sda3)
# $2 is the name of the file to save to (e.g. /net/dev/foo/d1p4.ebr)
saveEBR() {
    local part="$1"
    local file="$2"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $file ]] && handleError "No file to receive from passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk=""
    getDiskFromPartition "$part"
    local table_type=""
    getPartitionTableType "$disk"
    [[ $table_type != MBR ]] && return
    local hasEBR=0
    partitionHasEBR "$part"
    [[ ! $hasEBR -gt 0 ]] && return
    dots "Saving EBR for ($part)"
    dd if=$part of=$file bs=512 count=1 >/dev/null 2>&1
    checkStatus $? "done-pause" "Could not backup EBR (${FUNCNAME[0]})\n   Args Passed: $*"
}
# $1 = DriveName  (e.g. /dev/sdb)
# $2 = DriveNumber  (e.g. 1)
# $3 = ImagePath  (e.g. /net/foo)
saveAllEBRs() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local parts=""
    local part=""
    local part_number=0
    local ebrfilename=""
    getPartitions "$disk"
    for part in $parts; do
        getPartitionNumber "$part"
        EBRFileName "$imagePath" "$disk_number" "$part_number"
        saveEBR "$part" "$ebrfilename"
    done
}
# $1 is the name of the partition device (e.g. /dev/sda3)
# $2 is the name of the file to restore from (e.g. /net/foo/d1p4.ebr)
restoreEBR() {
    local part="$1"
    local file="$2"
    [[ -z $part ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $file ]] && handleError "No file to restore from passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk=""
    local table_type=""
    getDiskFromPartition "$part"
    getPartitionTableType "$disk"
    [[ $table_type != MBR ]] && return
    local hasEBR=0
    partitionHasEBR "$part"
    [[ ! $hasEBR -gt 0 ]] && return
    [[ ! -e $file ]] && return
    dots "Restoring EBR for ($part)"
    dd of=$part if=$file bs=512 count=1 >/dev/null 2>&1
    checkStatus $? "done-pause" "Could not reload EBR data (${FUNCNAME[0]})\n   Args Passed: $*"
}
# $1 = DriveName  (e.g. /dev/sdb)
# $2 = DriveNumber  (e.g. 1)
# $3 = ImagePath  (e.g. /net/foo)
# $4 = ImagePartitionType  (e.g. all, mbr, 1, 2, 3, etc.)
restoreAllEBRs() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local imgPartitionType="$4"
    local ebffilename=""
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imgPartitionType ]] && handleError "No partition type passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local parts=""
    local part=""
    local part_number=0
    local ebrfilename=""
    getPartitions "$disk"
    for part in $parts; do
        getPartitionNumber "$part"
        [[ $imgPartitionType != all && $imgPartitionType -ne $part_number ]] && continue
        EBRFileName "$imagePath" "$disk_number" "$part_number"
        restoreEBR "$part" "$ebrfilename"
    done
    runPartprobe "$disk"
}
# $1 is the name of the partition device (e.g. /dev/sda3)
partitionIsSwap() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local fstype=""
    fsTypeSetting "$part"
    is_swap=0
    [[ $fstype == swap ]] && is_swap=1
}
# $1 is the location of the file to store uuids in
# $2 is the partition device name
saveSwapUUID() {
    local file="$1"
    local part="$2"
    [[ -z $file ]] && handleError "No file to receive from passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local is_swap=0
    local part_number=""
    partitionIsSwap "$part"
    [[ $is_swap -eq 0 ]] && return
    local uuid=$(blkid -s UUID $2 | cut -d\" -f2)
    [[ -z $uuid ]] && return
    getPartitionNumber "$part"
    echo " * Saving UUID ($uuid) for ($part)"
    echo "${part_number} $uuid" >> $file
}
# Linux swap partition strategy:
#
# Upload:
#
# In "n" mode, the empty swapUUIDFileName is created first.  Then as each
# partition is saved, if it is swap then saveSwapUUID is called.
# In "mps" and "mpa" mode, savePartition is called for each partition.
# savePartition then calles saveSwapUUID if the partition is swap.
#
# When uploading an image, the swapUUIDFileName (e.g. /images/foo/d1.original.swapuuids)
# is created.  For $imgPartitionType == "all", all swap partition UUIDs are saved.
# For $imgPartitionType == "$partnum", the partition's UUID is saved, if it is a swap partition.
# For all others, the swapUUIDFileName will not exist, or will be empty.
#
#
# Download:
#
# When downloading an image, makeAllSwapSystems will be called.
# In "n" mode this is done for those images without special configurations,
#   after normal partition restoration.
# In "mps" mode this is always done
# In "mpa" mode this is always done, for all disks.
# makeAllSwapSystems will determine using
# $imagePartitionType == "all" or == "$partnum" whether to
# process the swapUUIDFileName contents.  For each matching partition,
# mkswap is used, and the UUID is set appropriately.
#
# Relevant functions:
# swapUUIDFileName ImagePath DriveNumber
#   echos the standardized name for the UUID filename
# partitionIsSwap PartitionName
#   echos 1 or 0 if fsTypeSetting says partition is or is not a swap partition.
# makeSwapSystem SwapUUIDFileName PartitionName
#   if it finds partition in UUID file, then calls mkswap
# makeAllSwapSystems DriveName DriveNumber ImagePath ImagePartitionType
#   checks ImagePartitionType for a match before calling makeSwapSystem
# saveSwapUUID SwapUUIDFileName PartitionName
#   checks if paritionIsSwap, if so, obtains UUID and saves it
# saveAllSwapUUIDs DriveName DriveNumber ImagePath
#   checks all partitions if partitionIsSwap, calles saveSwapUUID
# savePartition:
#   calls saveSwapUUID for swap partitions
#
#
# $1 = DriveName  (e.g. /dev/sdb)
# $2 = DriveNumber  (e.g. 1)
# $3 = ImagePath  (e.g. /net/foo)
saveAllSwapUUIDs() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local swapuuidfilename=""
    swapUUIDFileName "$imagePath" "$disk_number"
    local parts=""
    local part=""
    local is_swap=0
    getPartitions "$disk"
    for part in $parts; do
        partitionIsSwap "$part"
        [[ $is_swap -eq 0 ]] && continue
        saveSwapUUID "$swapuuidfilename" "$part"
    done
}
# $1 is the location of the file uuids are stored in
# $2 is the partition device name
makeSwapSystem() {
    local file="$1"
    local part="$2"
    [[ -z $file ]] && handleError "No file passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local option=""
    local disk=""
    getDiskFromPartition "$part"
    local parttype=0
    local part_number=""
    getPartitionNumber "$part"
    local uuid=$(awk "/([a-z]${part_number}|^${part_number}) /{print \$2}" $file)
    local hasgpt=0
    hasGPT "$disk"
    case $hasgpt in
        1)
            [[ -n $uuid ]] && parttype=82
            ;;
        0)
            parttype=$(flock $disk sfdisk -d $disk 2>/dev/null | awk -F[,=] "/[a-z]${part_number} : /{print \$6}")
            ;;
    esac
    [[ ! $parttype -eq 82 ]] && return
    # The type of a partition is not proof: a LUKS partition can have 82 too. Only for
    # what this deploy wrote: sgdisk -Z leaves the signatures of the old system in place,
    # and a new swap partition can start on one of them.
    if [[ " $restoredParts " == *" $part "* ]]; then
        local holds=""
        holds=$(blkid -p -s TYPE -o value "$part" 2>/dev/null)
        # 8: more than one signature
        [[ $? -eq 8 ]] && holds="more than one signature"
        if [[ $holds != @(""|swap|swsuspend) ]]; then
            echo " * $part has the partition type of swap, but it holds data ($holds). FOS keeps the data."
            debugPause
            return
        fi
    fi
    [[ -n $uuid ]] && option="-U $uuid"
    dots "Restoring swap partition"
    mkswap $option $part >/dev/null 2>&1
    checkStatus $? "done" "Could not create swap on $part (${FUNCNAME[0]})\n   Args Passed: $*"
    debugPause
}
# $1 is the partition device (e.g. /dev/sda1)
# $2 is the new desired size in BYTES (funcs.sh passes the shrunk filesystem
#    size; procsfdisk.awk divides it by the disk's logical sector size)
# $3 is the image path (e.g. /net/dev/foo)
resizeSfdiskPartition() {
    local part="$1"
    local size="$2"
    local imagePath="$3"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $size ]] && handleError "No desired size passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk=""
    getDiskFromPartition "$part"
    local tmp_file="/tmp/sfdisk.$$"
    local tmp_file2="/tmp/sfdisk2.$$"
    rm -rf /tmp/sfdisk{,2}.*
    saveSfdiskPartitions "$disk" "$tmp_file"
    processSfdisk "$tmp_file" resize "$part" "$size" > "$tmp_file2"
    if [[ $ismajordebug -gt 0 ]]; then
        echo "Debug"
        majorDebugEcho "Trying to fill the disk with these partitions:"
        cat $tmp_file2
        majorDebugPause
    fi
    # The filesystem is already shrunk: if the write fails, handleError grows it
    # back (growSourceBackOnError).
    applySfdiskPartitions "$disk" "$tmp_file2"
}
# $1 is the disk device (e.g. /dev/sda)
# $2 is the name of the original sfdisk -d output file used as a template
# $3 is the name of the minimum sfdisk -d output file used as a template
# $4 is the : separated list of fixed size partitions (e.g. 1:2)
#	 swap partitions are automatically added.  Empty string is
#	 ok.
fillSfdiskWithPartitions() {
    local disk="$1"
    local file="$2"
    local minf="$3"
    local fixed="$4"
    local orig="$5"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $file ]] && handleError "No file to use passed (${FUNCNAME[0]})\n   Args Passed: $*"
    rm -rf /tmp/sfdisk{1,2}.*
    local disk_size=$(blockdev --getsz $disk)
    #local tmp_file1="/tmp/sfdisk1.$$"
    local tmp_file2="/tmp/sfdisk2.$$"
    #processSfdisk "$minf" move "$disk" "$disk_size" "$fixed" > "$tmp_file1"
    #status=$?
    #if [[ $ismajordebug -gt 0 ]]; then
    #    echo "Debug"
    #    majorDebugEcho "Trying to fill with the disk with these partititions:"
    #    cat $tmp_file1
    #    majorDebugPause
    #fi
    #[[ $status -eq 0 ]] && applySfdiskPartitions "$disk" "$tmp_file1" "$tmp_file2"
    processSfdisk "$minf" filldisk "$disk" "$disk_size" "$fixed" "$orig" > "$tmp_file2"
    status=$?
    if [[ $ismajordebug -gt 0 ]]; then
        echo "Debug"
        majorDebugEcho "Trying to fill with the disk with these partititions:"
        cat $tmp_file2
        majorDebugPause
    fi
    [[ $status -ne 0 ]] && handleError "Could not compute a valid partition layout for $disk; the image may not fit the target disk (${FUNCNAME[0]})"
    applySfdiskPartitions "$disk" "$tmp_file2"
    runPartprobe "$disk"
    rm -f $tmp_file2
    majorDebugEcho "Applied the preceding table."
    majorDebugShowCurrentPartitionTable "$disk" 1
    majorDebugPause
}
#
#  processSfdisk() processes the output of sfdisk -d
#  and creates a new sfdisk -d like output, applying
#  the requested action.  Read below to see the actions
#
# $1 the name of a file that is the output of sfdisk -d
# $2 is the action "resize|other?"
# $3 is the first parameter
# $4 is the second parameter
# ...
#
# actions:
# processSfdisk foo.sfdisk resize /dev/sda1 100000
#	foo.sfdisk = sfdisk -d output
#	resize = action
#	/dev/sda1 = partition to modify
#	100000 = size in BYTES to make it
#	output: new sfdisk -d like output
#
# processSfdisk foo.sfdisk move /dev/sda1 100000
#	foo.sfdisk = sfdisk -d output
#	move = action
#	/dev/sda1 = partition to modify
#	100000 = 1024 byte blocks size to move it to
#	output: new sfdisk -d like output
#
# processSfdisk foo.sfdisk filldisk /dev/sda 100000 1:3:6
#	foo.sfdisk = sfdisk -d output
#	filldisk = action
#	/dev/sda = disk to modify
#	100000 = 1024 byte blocks size of disk
#	1:3:6 = partition numbers that are fixed in size, : separated
#	output: new sfdisk -d like output
#
# example file data
# /dev/sda1 : start=	 2048, size=   204800, Id= 7, bootable
# /dev/sda2 : start=   206848, size= 50573312, Id= 7
# /dev/sda3 : start= 50780160, size=	 2048, Id=83
# /dev/sda4 : start= 50784254, size= 16322562, Id= 5
# /dev/sda5 : start= 50784256, size=  7811072, Id=83
# /dev/sda6 : start= 58597376, size=  8509440, Id=82
#
processSfdisk() {
    local data="$1"
    local action="$2"
    local target="$3"
    local size="$4"
    local fixed="$5"
    local orig="$6"
    local sectorsize=512
    [[ -z $data ]] && handleError "No data passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $action ]] && handleError "No action passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $target ]] && handleError "Device (disk or partition) not passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $size ]] && handleError "No desired size passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk_size=$(blockdev --getsz ${disk})
    # Every action here computes against a partition table whose offsets and sizes are
    # expressed in the disk's LOGICAL sector unit, so three awk inputs have to track that
    # unit or the arithmetic quietly means something else on a non-512 (e.g. 4Kn) disk:
    #   diskSize            - blockdev --getsz always reports 512-byte units; convert it
    #                         into the disk's logical-sector unit, else filldisk inflates
    #                         every resizable partition (~8x on 4Kn) off the end of the
    #                         disk, and resize's own bounds checks compare against a
    #                         number 8x too large to ever catch anything.
    #   SECTOR_SIZE         - the fill engine uses this ONLY as a size-alignment quantum
    #                         (p_size -= p_size % SECTOR_SIZE). 512 sectors = 256 KiB at
    #                         512-byte sectors; feed that same 256 KiB granularity in the
    #                         disk's unit so a small resizable partition isn't rounded to 0
    #                         (a 1 MiB bios_grub is 256 sectors on 4Kn; a 4096-sector
    #                         quantum would zero it and corrupt the table).
    #   LOGICAL_SECTOR_SIZE - the raw logical sector size, which is what the resize action
    #                         divides its byte-count argument by to get a sector count.
    #                         Deliberately NOT SECTOR_SIZE: overloading one variable with
    #                         an alignment quantum and a unit divisor is what hid the 4Kn
    #                         resize bug for years, because on a 512-byte disk the two
    #                         values are equal. See ADR-0016.
    # This whole block ran for filldisk only until ADR-0016, so resize got 512-byte units
    # on a 4Kn disk and emitted a last-lba past the end of it.
    # No-op on 512-byte-sector disks: getss=512 makes all three identities
    # (disk_size*512/512 = disk_size; 512*512/512 = 512; the divisor is 512).
    local logsectorsize=$(blockdev --getss ${disk} 2>/dev/null)
    [[ -n $logsectorsize && $logsectorsize -gt 0 ]] || logsectorsize=512
    disk_size=$(( disk_size * 512 / logsectorsize ))
    sectorsize=$(( 512 * 512 / logsectorsize ))
    local minstart=$(awk -F'[ ,]+' '/start/{if ($4) print $4}' $data | sort -n | head -1)
    local chunksize=""
    getPartBlockSize "$disk" "chunksize"
    case $osClass in
        xp|vista)
            [[ -z $minstart ]] && {
                minstart=63
                chunksize=$sectorsize
            }
            ;;
    esac
    local awkArgs="-v SECTOR_SIZE=$sectorsize -v CHUNK_SIZE=$chunksize -v MIN_START=$minstart"
    #local awkArgs="-v SECTOR_SIZE=$chunksize -v CHUNK_SIZE=$chunksize -v MIN_START=$minstart"
    awkArgs="$awkArgs -v action=$action -v target=$target -v sizePos=$size"
    awkArgs="$awkArgs -v diskSize=$disk_size"
    awkArgs="$awkArgs -v LOGICAL_SECTOR_SIZE=$logsectorsize"
    [[ -n $fixed ]] && awkArgs="$awkArgs -v fixedList=$fixed"
    # process with external awk script
    if [[ -r $data ]]; then
        /usr/share/fog/lib/procsfdisk.awk $awkArgs $data $orig 
    else 
        /usr/share/fog/lib/procsfdisk.awk $awkArgs $orig
    fi
}
#
# GPT Functions below
#
# Prints the MBR state that gdisk reports (hybrid, protective, present, ...).
# Only reads the disk. It never runs sgdisk -v or fixparts.
# The input is empty: on an MBR disk with leftover GPT data, gdisk prints the
# state and then asks which table to use. It must not wait for a key.
#
# $1 : device name of drive
mbrState() {
    gdisk -l "$1" </dev/null | awk '/^[ ]*MBR:/{print $2}'
}
# $1 : device name of drive
getPartitionTableType() {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    #local mbr=$(yes '' | gdisk -l $disk | awk '/^[ ]*MBR:/{print $2}')
    #local gpt=$(yes '' | gdisk -l $disk | awk '/^[ ]*GPT:/{print $5}')
    sgdisk -v $disk >/dev/null 2>&1
    status="$?"
    [[ ! $status -eq 0 ]] && runFixparts "$disk"
    local mbr=$(mbrState "$disk")
    local gpt=$(gdisk -l $disk </dev/null | awk '/^[ ]*GPT:/{print $2}')
    local type=""
    local mbrtype=""
    local gpttype=""
    case $mbr in
        present|MBR)
            mbrtype="MBR"
            ;;
        hybrid)
            mbrtype="HYBRID"
            ;;
        protective|not)
            mbrtype=""
            ;;
    esac
    case $gpt in
        present|damaged)
            gpttype="GPT"
            ;;
        not)
            gpttype=""
            ;;
    esac
    [[ -z $gpttype && -z $mbrtype ]] && handleError "Cannot determine partition type (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -n $gpttype && -n $mbrtype ]] && table_type="$gpttype-$mbrtype"
    [[ -n $gpttype && -z $mbrtype ]] && table_type="$gpttype"
    [[ -z $gpttype && -n $mbrtype ]] && table_type="$mbrtype"
}
#
# Detect the desired partition table type,
# using the available files in imagePath, don't rely
# on the actual disk.
#
# Assumes GPT or MBR.  Uses first 8 bytes of second block
# which should hold "EFI PART", and for an old GPT header on an MBR disk also the
# MBR entries and the label of the stored table.  (https://en.wikipedia.org/wiki/GUID_Partition_Table#Partition_table_header_.28LBA_1.29)
#
# $1 : imagePath   (e.g. /images/foo)
# $2 : disk number (e.g. 1)
getDesiredPartitionTableType() {
    local imagePath="$1"
    local disk_number="$2"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    table_type="MBR"
    local mbrfilename=""
    MBRFileName "$imagePath" "$disk_number" "mbrfilename"
    [[ ! -r $mbrfilename ]] && return
    local tmpfile="/tmp/gptsig"
    dd skip=512 bs=1 if=$mbrfilename of=$tmpfile count=8 >/dev/null 2>&1
    touch $tmpfile
    local gptsig=$(cat $tmpfile | tr -d \\0)
    [[ $gptsig == "EFI PART" ]] || return
    table_type="GPT"
    # An older FOS put the text of an old GPT into the image of an MBR disk
    # (clearOldGPTText). Then the MBR has no entry of type EE and the stored table
    # says dos. No EE alone is not enough: sgdisk -b leaves the table empty when
    # the EE entry of a GPT disk overlaps another one.
    od -An -v -tx1 -w16 -j446 -N64 $mbrfilename | awk '$5 == "ee" {found = 1} END {exit !found}' && return
    [[ $(storedTables "$imagePath" "$disk_number" | awk '$1 == "label:" {print $2}' | sort -u) == dos ]] && table_type="MBR"
}
# $1 : device name of drive
hasHybridMBR() {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    #local mbr=$(yes '' | gdisk -l $disk | awk '/^[ ]*MBR:/{print $2}')
    sgdisk -v $disk >/dev/null 2>&1
    status="$?"
    [[ ! $status -eq 0 ]] && runFixparts "$disk"
    local mbr=$(mbrState "$disk")
    [[ $mbr == hybrid ]] && echo 1 || echo 0
}
# $1 : device name of drive
hasGPT() {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    #local gpt=$(yes '' | gdisk -l $disk | awk -F'[(: )]' '/GPT:/ {print $5}')
    sgdisk -v $disk >/dev/null 2>&1
    status="$?"
    [[ ! $status -eq 0 ]] && runFixparts "$disk"
    local gpt=$(gdisk -l $disk </dev/null | awk -F'[(: )]' '/GPT:/ {print $5}')
    [[ $gpt == present ]] && hasgpt=1
    [[ $gpt == not ]] && hasgpt=0
}
#
# Hybrid MBR support (fos#283). A hybrid disk is a GPT disk whose MBR also
# lists up to three of the GPT partitions, so a BIOS machine can boot it.
# A capture records the hybrid entries in d<N>.hybrid and stores a
# protective MBR in d<N>.mbr. A deploy rebuilds the hybrid on the target.
#
# Prints the number of logical sectors on the disk.
# $1 : device name of drive
getDiskSectorCount() {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    echo $(( $(blockdev --getsize64 $disk) / $(blockdev --getss $disk) ))
}
#
# Prints the 64 bytes of a protective MBR partition table as 128 hex
# characters: one EE entry from LBA 1 across the disk, three empty entries.
#
# $1 : number of logical sectors on the disk
protectiveTableHex() {
    local sectors="$1"
    [[ -z $sectors ]] && handleError "No sector count passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local protsize=$((sectors - 1))
    [[ $protsize -gt 4294967295 ]] && protsize=4294967295
    printf '00000200eeffffff01000000%02x%02x%02x%02x%096d' \
        $((protsize & 255)) $(((protsize >> 8) & 255)) \
        $(((protsize >> 16) & 255)) $(((protsize >> 24) & 255)) 0
}
#
# Writes a 64 byte partition table (128 hex characters) at byte 446 of a
# device or of an image file. Never truncates the target.
#
# $1 : device or file
# $2 : the table as 128 hex characters
writeMBRTable() {
    local target="$1"
    local tablehex="$2"
    [[ -z $target ]] && handleError "No target passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ ${#tablehex} -eq 128 ]] || handleError "Partition table is not 64 bytes (${FUNCNAME[0]})\n   Args Passed: $*"
    local escaped=""
    local hexpos=0
    for ((hexpos = 0; hexpos < 128; hexpos += 2)); do
        escaped+="\\x${tablehex:hexpos:2}"
    done
    printf '%b' "$escaped" | dd of="$target" bs=1 seek=446 count=64 conv=notrunc >/dev/null 2>&1
}
#
# Writes one byte at an offset of a device or of a file. Never truncates it.
#
# $1 : device or file
# $2 : byte offset
# $3 : the byte as 2 hex characters
writeMBRByte() {
    printf '%b' "\\x$3" | dd of="$1" bs=1 seek="$2" count=1 conv=notrunc >/dev/null 2>&1
    # the status of dd, not of printf, so a failed write is seen
    return ${PIPESTATUS[1]}
}
#
# The RAM file that holds the original table of a hybrid source disk while a
# resizable capture keeps it protective. It lives in /tmp, never in the image.
# With no disk number it prints the prefix every record shares.
#
# $1 : disk number
hybridSourceRecordFile() {
    echo "/tmp/hybrid-src.$1"
}
#
# Checks that a record file holds a disk and the 64 table bytes as hex.
#
# $1 : the record file
hybridSourceRecordValid() {
    local rec="$1"
    local disk=$(awk -F= '$1 == "disk" {print $2; exit}' "$rec" 2>/dev/null)
    local table=$(awk -F= '$1 == "table" {print $2; exit}' "$rec" 2>/dev/null)
    [[ -n $disk && $table =~ ^[0-9a-f]{128}$ ]]
}
#
# Writes the table bytes of a record file back on its disk and removes the
# record. It also runs from handleError, so it must not reach handleError: the
# hybridSourceRecordValid check keeps writeMBRTable from calling it.
#
# $1 : the record file
putBackHybridSource() {
    local rec="$1"
    if ! hybridSourceRecordValid "$rec"; then
        echo "The saved hybrid MBR file $rec is unreadable. Put the original table back by hand."
        return 1
    fi
    local disk=$(awk -F= '$1 == "disk" {print $2; exit}' "$rec")
    local table=$(awk -F= '$1 == "table" {print $2; exit}' "$rec")
    writeMBRTable "$disk" "$table"
    if [[ ! $? -eq 0 ]]; then
        # /tmp is RAM and FOS reboots after an error, so print the bytes
        echo "The hybrid MBR on $disk could not be put back. Write these 64 bytes at offset 446 of $disk to restore it: $table"
        return 1
    fi
    rm -f "$rec"
}
#
# Runs from handleError. Puts back every source hybrid MBR that a capture left
# protective. Does nothing when no capture converted a disk.
#
restoreHybridSourceOnError() {
    local rec=""
    for rec in "$(hybridSourceRecordFile)"*; do
        [[ -f $rec ]] || continue
        putBackHybridSource "$rec"
    done
    return 0
}
#
# A dump from sfdisk -d without the partition names: sfdisk drops a name that is
# not valid UTF-16 when it writes the table, and a name does not place any data.
#
# $1 : file (standard input without it)
withoutNames() {
    sed 's/, name="[^"]*"//' "$@"
}
#
# True when the table on the disk has the partitions of the file, names aside.
# sfdisk exits 0 when it gets an empty or a cut file, and can exit 1 after a
# write that worked, so only this read tells.
#
# $1 : disk
# $2 : file from sfdisk -d
sameSfdiskPartitions() {
    local disk="$1"
    local file="$2"
    local table=""
    table=$(flock $disk sfdisk -d $disk 2>/dev/null) || return 1
    [[ $table == *start=* ]] || return 1
    [[ $(withoutNames <<< "$table") == "$(withoutNames $file 2>/dev/null)" ]]
}
#
# Saves the table of the source to a local file that the capture writes back
# later. Stops when the file does not have all of the table. Leaves the table in
# $sfdiskTable, for a caller that saves it to the image too.
#
# $1 : disk
# $2 : file
saveLocalTableCopy() {
    local disk="$1"
    local file="$2"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $file ]] && handleError "No file to save to (${FUNCNAME[0]})\n   Args Passed: $*"
    readSfdiskTable "$disk"
    writeSfdiskTable "$file" || handleError "Could not save the partition table of $disk to $file, so the capture cannot put it back later. (${FUNCNAME[0]})\n   Args Passed: $*"
}
#
# Succeeds when Windows on the source used Fast Startup (ADR-0029) and no step
# wrote the table. Then nothing may write it either, also when sfdisk cannot read it.
#
onlyReadSourceTable() {
    [[ -n $cachedParts && -z $sourceTableWritten ]]
}
#
# Runs from handleError. A resizable capture shrinks the partitions of the
# source and moves them together in the table. saveOriginalPartitions sets
# sourceTableDisk for that time, and an error in it puts the original table
# back. That is safe at each step: no data moves, no start changes in the
# shrink, and each file system only gets smaller, so it fits its original entry.
# The table comes from the local copy, because the share may be what failed.
# Nothing here may call handleError.
#
restoreSourceTableOnError() {
    [[ -z $sourceTableDisk ]] && return 0
    local disk="$sourceTableDisk"
    # Clear it first: a second handleError must not do this again.
    sourceTableDisk=""
    sameSfdiskPartitions "$disk" "$sourceTableFile" && return 0
    if onlyReadSourceTable; then
        echo " * FOS could not check the partition table of $disk again. It did not write to the table."
        return 0
    fi
    if grep -q 'start=' $sourceTableFile 2>/dev/null; then
        # --no-reread: a disk that is still busy must get its table back too
        flock $disk sfdisk --no-reread $disk < $sourceTableFile >/tmp/sfdisk-restore.txt 2>&1
        udevadm settle
        if sameSfdiskPartitions "$disk" "$sourceTableFile"; then
            echo " * Put the original partition table of $disk back"
            return 0
        fi
    fi
    # /tmp is RAM and FOS reboots after an error, so print the table
    sourceTablePrinted=1
    echo "The original partition table of $disk could not be put back. Write these lines to $disk with sfdisk before you start this computer:"
    cat $sourceTableFile 2>/dev/null
    return 0
}
#
# The partition entries of a dump from sfdisk -d, without the header:
# correctVistaMBR changes the disk ID in it, and that moves no partition.
#
sourceTableEntries() {
    grep 'start=' | withoutNames
}
#
# Prints the start and the size of a partition as the kernel has them, both in
# units of 512 bytes, also on a disk with sectors of 4096 bytes
#
# $1 : partition
#
kernelPartition() {
    echo "$(cat /sys/class/block/${1##*/}/start 2>/dev/null) $(blockdev --getsz $1 2>/dev/null)"
}
#
# Returns when the disk has the original partitions of the source again and the
# kernel sees this one at its original place and size. If not, it calls the
# handleError of growSourceBackOnError. restoreSourceTableOnError writes the
# table with --no-reread, and the kernel refuses to read it again while a
# program, a mount or a volume group holds the disk. partprobe then changes each
# partition alone, also one that is in use.
#
# $1 : partition
#
waitForSourcePartition() {
    local part="$1"
    local disk=""
    local want=""
    getDiskFromPartition "$part"
    want=$(sourceTableEntries < $sourceTableFile 2>/dev/null)
    if [[ -z $want || $(flock $disk sfdisk -d $disk 2>/dev/null | sourceTableEntries) != "$want" ]]; then
        [[ -n $sourceTablePrinted ]] && handleError "the original partition table is not back. First write it back with the lines above"
        # The table was right a moment ago, so FOS cannot read the disk now
        handleError "the disk does not answer. First restart this computer"
    fi
    # The dump counts logical sectors, the kernel counts 512 bytes
    want=$(awk -v p="$part" '$1 == "sector-size:" {ss = $2 / 512} $1 == p {s = z = $0; sub(/^[^=]*= */, "", s); sub(/^[^,]*, size= */, "", z); printf("%.0f %.0f", s * (ss ? ss : 1), z * (ss ? ss : 1))}' $sourceTableFile)
    udevadm settle
    [[ $(kernelPartition "$part") == "$want" ]] && return 0
    blockdev --rereadpt $disk >/dev/null 2>&1 || partprobe $disk >/dev/null 2>&1
    udevadm settle
    [[ $(kernelPartition "$part") == "$want" ]] || handleError "the disk is still in use. First restart this computer"
}
#
# Prints the one line about a file system that stays smaller than its partition
#
# $1 : partition
# $2 : its type, as in $shrunkParts
# $3 : the reason
#
growBackHelp() {
    local how=""
    case $2 in
        ntfs)
            # Disk Management cannot do it: there is no free space after the partition
            how="In Windows, start diskpart as administrator, select the volume and run: extend filesystem"
            ;;
        extfs)
            how="In a debug task, run: e2fsck -f $1 && resize2fs $1"
            ;;
        btrfs)
            how="Mount it and run: btrfs filesystem resize max <mount point>"
            ;;
        lvm)
            how="In a debug task, run vgchange -ay, then e2fsck -f and resize2fs on each ext volume"
            ;;
    esac
    echo " * The file system on $1 is still smaller than its partition: ${3%%\\n*}. $how"
}
#
# Runs from handleError, after the error is shown and reported, because it can
# take minutes. Grows each file system that this capture shrank back to its
# partition. $shrunkParts has them as " <partition>:<type>". shrinkPartition
# adds one before it changes it, so a shrink that stopped half way counts, and
# expandPartition removes it. So nothing happens on a deploy, on a capture that
# does not shrink, or before the first shrink.
#
growSourceBackOnError() {
    [[ -z $shrunkParts ]] && return 0
    local todo="$shrunkParts"
    local entry=""
    shrunkParts=""
    echo " * Growing the file systems that the capture shrank. Do not turn off this computer."
    # What the failed step left mounted. A mounted ext or NTFS partition cannot grow.
    umount /ntfs /bcdstore /tmp/btrfs >/dev/null 2>&1
    for entry in $todo; do
        # expandPartition calls handleError. In this subshell that prints one
        # line and ends the subshell, so the next partition still gets its turn
        # and the first error stays the only one.
        (
            shrunkParts=" $entry"
            handleError() {
                growBackHelp "${entry%:*}" "${entry##*:}" "$1"
                exit 1
            }
            # The kernel has the right table here, and a disk that is still busy
            # must not make a resize that worked look like a failure
            runPartprobe() { :; }
            waitForSourcePartition "${entry%:*}"
            expandPartition "${entry%:*}"
            [[ -z $shrunkParts ]] || handleError "FOS could not read it"
        ) || growBackFailed=1
    done
    return 0
}
#
# The recovery record (ADR-0033, fos#360). A resizable capture makes the
# partitions of the source smaller for a while, and /tmp is RAM. So a capture that
# loses its power left them small. The record is on the source disk: the 16 KiB
# before the first partition, or before 1 MiB when that comes first. FOS writes
# there only when the place is empty, and empties it again at the end.
#
# It has two slots, and each write goes to the older one, so a write that is cut
# off leaves the other. A slot is one line "FOGCAPTURE1 <number> <bytes> <sha256>"
# and then, packed with gzip:
#
#   [original]  the original table
#   [next]      the entries of the table that FOS writes next, or wrote last
#   [shrunk]    the partitions with a file system that FOS shrinks
#   [hybrid]    the 64 bytes of a hybrid MBR
#
# Partitions have numbers there, because a disk can get another name.
#
# sourceRecordDisk: the disk with the record of this capture, empty for none
# sourceRecordByte: where the record starts
# sourceRecordTurn: the number of the next write
sourceRecordMagic="FOGCAPTURE1"
sourceRecordSlot=8192
sourceRecordDisk=""
sourceRecordByte=""
sourceRecordTurn=0
#
# Prints where the record of a disk starts, in bytes. Prints nothing when there
# is no room between the partition table and the first partition. Not from
# "first-lba": sfdisk sets that to the first partition on a disk that it makes.
#
# stdin : the table, from sfdisk -d
#
sourceRecordPlace() {
    awk -v need=$((sourceRecordSlot * 2)) '
        $1 == "sector-size:" {ss = $2}
        $1 == "label:" {gpt = ($2 == "gpt")}
        $1 == "table-length:" {entries = $2}
        /start=/ {s = $0; sub(/^[^=]*= */, "", s); s += 0; if (!low || s < low) low = s}
        END {
            if (!low) exit
            if (!ss) ss = 512
            # The MBR, and on GPT the header and entries of 128 bytes
            first = ss
            if (gpt) first = 2 * ss + (entries > 128 ? entries : 128) * 128
            end = low * ss
            if (end > 1048576) end = 1048576
            if (end - need >= first) printf("%.0f", end - need)
        }'
}
#
# sourceRecordPlace counts from entries at sector 2. A GPT can have them elsewhere,
# and the record would then be in the entries.
#
# $1 : disk
# $2 : file with its table, from sfdisk -d
#
gptEntriesAtUsualPlace() {
    local ss=$(awk '$1 == "sector-size:" {print $2}' "$2")
    grep -q '^label: gpt' "$2" || return 0
    [[ $(od -An -tu8 -j $((${ss:-512} + 72)) -N 8 "$1" 2>/dev/null | tr -d ' ') == 2 ]]
}
#
# Is there a file system, a volume group or an encrypted volume at a place of a disk?
# A place that cannot be read counts as yes. blkid prints nothing when it finds two
# signatures, for example a new NTFS over an old btrfs, so each type is asked alone.
#
# $1 : disk
# $2 : byte
#
dataAt() {
    local type=""
    dd if=$1 of=/dev/null bs=512 skip=$(($2 / 512)) count=256 >/dev/null 2>&1 || return 0
    [[ -z $(blkid -p -u filesystem,raid,crypto,other -s TYPE -o value -O $2 "$1" 2>/dev/null) ]] || return 0
    # blkid does not take -n and -u together
    for type in ntfs exfat vfat ext2 ext3 ext4 xfs btrfs f2fs swap crypto_LUKS LVM2_member BitLocker apfs hfsplus; do
        [[ -z $(blkid -p -n $type -s TYPE -o value -O $2 "$1" 2>/dev/null) ]] || return 0
    done
    return 1
}
#
# Prints the partitions of a disk that are not where the original table has them, and
# that have data there: the number, and "new" or "both". A capture moves only the
# entry, so with a real cut the data is still at the original place, and nothing is
# at the new one. "both" means that nobody can tell which data is the right one.
#
# $1 : disk
# $2 : file with its table now, from sfdisk -d
# $3 : file with the original table
#
movedPartsWithData() {
    local number=""
    local start=""
    local was=""
    local ss=$(awk '$1 == "sector-size:" {print $2}' "$2")
    ss=${ss:-512}
    while read -r number start was; do
        dataAt "$1" $((start * ss)) || continue
        dataAt "$1" $((was * ss)) && echo "$number both" || echo "$number new"
    done < <(awk '
        $2 != ":" {next}
        {n = $1; sub(/^.*[^0-9]/, "", n); s = $0; sub(/^[^=]*= */, "", s); s += 0}
        FNR == NR {was[n] = s; next}
        (n in was) && was[n] != s {print n, s, was[n]}' "$3" "$2")
}
#
# Turns the partition names of a table into numbers
#
# stdin : the table, from sfdisk -d
#
tableWithNumbers() {
    awk '$1 == "device:" {print "device: -"; next}
        $2 == ":" {n = $1; sub(/^.*[^0-9]/, "", n); $0 = n substr($0, length($1) + 1)}
        {print}'
}
#
# Prints the name of a partition
#
# $1 : disk
# $2 : number
#
partitionName() {
    [[ $1 == *[0-9] ]] && echo "$1p$2" || echo "$1$2"
}
#
# The entries of a table, in a form that can be compared
#
tableEntriesOnly() {
    tableWithNumbers | sourceTableEntries | tr -d ' '
}
#
# Prints one part of an unpacked record
#
# $1 : file
# $2 : original, next, shrunk or hybrid
#
sourceRecordPart() {
    awk -v s="[$2]" '/^\[/ {p = ($0 == s); next} p' "$1"
}
#
# Runs a command that writes to a disk, and keeps udev from its table until udev
# has seen the write. Without the lock, udev reads the table again after a write
# to the whole disk, and the partitions are gone for a moment.
#
# $1 : disk, or a file, which needs no lock
# $2 : the command and its arguments
#
writeLocked() {
    local disk="$1"
    shift
    if [[ ! -b $disk ]]; then
        "$@"
        return
    fi
    (
        flock 8
        "$@"
        rc=$?
        udevadm settle
        exit $rc
    ) 8<"$disk"
}
#
# Writes one slot of the record. The first sector shows that the slot is in use, so
# it is the first one of a new slot, and the last one that is emptied. A write that
# is cut off then leaves a slot that clearSourceRecord finds.
#
# $1 : disk or file
# $2 : sector of the slot
# $3 : file with the slot, empty to clear it
#
writeSourceSlot() {
    local new="/tmp/source-record.new"
    local part=""
    { [[ -z $3 ]] || cat "$3"; cat /dev/zero; } 2>/dev/null | head -c $sourceRecordSlot > $new
    for part in $([[ -n $3 ]] && echo 0 1 || echo 1 0); do
        # Sector 0, or all other sectors
        if [[ $part -eq 0 ]]; then
            dd if=$new of=$1 bs=512 seek=$2 count=1 conv=notrunc,fsync || return 1
        else
            dd if=$new of=$1 bs=512 skip=1 seek=$(($2 + 1)) conv=notrunc,fsync || return 1
        fi
    done >/dev/null 2>&1
}
#
# Empties each slot of a disk, or of a copy of its first sectors, that has a record.
# Any other data stays.
#
# $1 : disk or file
# $2 : where the record starts
#
clearSourceRecord() {
    local slot=0
    local at=0
    for slot in 0 1; do
        at=$((($2 + slot * sourceRecordSlot) / 512))
        [[ $(dd if=$1 bs=512 skip=$at count=1 2>/dev/null | head -c ${#sourceRecordMagic} | tr -d '\0') == "$sourceRecordMagic" ]] || continue
        writeLocked "$1" writeSourceSlot "$1" $at || return 1
    done
    return 0
}
#
# Removes the record that this capture wrote. An older one stays: a capture that
# must not write (Fast Startup) needs it later.
#
# $1 : disk
#
finishSourceRecord() {
    [[ $1 == "$sourceRecordDisk" ]] || return 0
    dropSourceRecord "$1"
}
#
# Removes a record from a disk that gets another image, or whose capture is done
#
# $1 : disk
#
dropSourceRecord() {
    local at=$(flock $1 sfdisk -d $1 2>/dev/null | sourceRecordPlace)
    [[ $1 == "$sourceRecordDisk" ]] && at="$sourceRecordByte"
    sourceRecordDisk=""
    [[ -z $at ]] || clearSourceRecord "$1" "$at"
}
#
# Writes the record of this capture. The first call finds the place. Without a
# place, or when the write fails, the capture goes on as it did before.
#
# $1 : optional: the file with the table that FOS writes next
#
writeSourceRecord() {
    local next="/tmp/source-record.next"
    local body="/tmp/source-record.body"
    local entry=""
    local at=0
    if [[ -z $sourceRecordDisk ]]; then
        # Not a resizable capture, or no place
        [[ -z $sourceTableDisk || $sourceRecordByte == none ]] && return 0
        sourceRecordByte=$(sourceRecordPlace < $sourceTableFile)
        gptEntriesAtUsualPlace "$sourceTableDisk" "$sourceTableFile" || sourceRecordByte=""
        if [[ -n $sourceRecordByte ]]; then
            clearSourceRecord "$sourceTableDisk" "$sourceRecordByte"
            # Something else can be there, a boot loader for example
            [[ $(dd if=$sourceTableDisk bs=512 skip=$((sourceRecordByte / 512)) count=$((sourceRecordSlot / 256)) 2>/dev/null | tr '\0' 0 | tr -d -c 0 | wc -c) -eq $((sourceRecordSlot * 2)) ]] || sourceRecordByte=""
        fi
        if [[ -z $sourceRecordByte ]]; then
            sourceRecordByte=none
            [[ ${dotsOpen:-0} -eq 1 ]] && echo
            echo " * There is no room before the first partition for a recovery record. Do not turn off this computer: its partitions could stay smaller."
            return 0
        fi
        sourceRecordDisk="$sourceTableDisk"
        sourceRecordTurn=1
        tableEntriesOnly < $sourceTableFile > $next
    fi
    [[ -n $1 ]] && tableEntriesOnly < $1 > $next
    {
        echo "[original]"
        tableWithNumbers < $sourceTableFile
        echo "[next]"
        cat $next
        echo "[shrunk]"
        for entry in $shrunkParts; do
            echo "$(sed 's/^.*[^0-9]//' <<< "${entry%:*}"):${entry##*:}"
        done
        echo "[hybrid]"
        awk -F= '$1 == "table" {print $2; exit}' "$(hybridSourceRecordFile 1)" 2>/dev/null
    } | gzip -9 > $body
    {
        echo "$sourceRecordMagic $sourceRecordTurn $(wc -c < $body) $(sha256sum < $body | cut -d' ' -f1)"
        cat $body
    } > $body.slot
    at=$(((sourceRecordByte + sourceRecordTurn % 2 * sourceRecordSlot) / 512))
    if [[ $(wc -c < $body.slot) -gt $sourceRecordSlot ]] || ! writeLocked "$sourceRecordDisk" writeSourceSlot "$sourceRecordDisk" $at "$body.slot"; then
        [[ ${dotsOpen:-0} -eq 1 ]] && echo
        echo " * FOS could not write the recovery record. Do not turn off this computer: its partitions could stay smaller."
        dropSourceRecord "$sourceRecordDisk"
        sourceRecordByte=none
        return 0
    fi
    let sourceRecordTurn+=1
}
#
# Notes a file system before FOS makes it smaller: for growSourceBackOnError, and
# in the recovery record
#
# $1 : <partition>:<type>
#
noteShrunkPart() {
    [[ "$shrunkParts " == *" $1 "* ]] && return 0
    shrunkParts="$shrunkParts $1"
    writeSourceRecord
}
#
# Unpacks the good slots of a disk to /tmp/source-record.0 and .1, and sets
# newest to the file of the last write. Fails when there is no good slot.
#
# $1 : disk
# $2 : where the record starts
#
readSourceRecord() {
    local slot=0
    local raw="/tmp/source-record.raw"
    local file=""
    local magic=""
    local turn=0
    local bytes=0
    local sum=""
    local last=0
    newest=""
    for slot in 0 1; do
        file="/tmp/source-record.$slot"
        rm -f $file
        dd if=$1 of=$raw bs=512 skip=$((($2 + slot * sourceRecordSlot) / 512)) count=$((sourceRecordSlot / 512)) >/dev/null 2>&1 || continue
        [[ $(head -c ${#sourceRecordMagic} $raw | tr -d '\0') == "$sourceRecordMagic" ]] || continue
        read -r magic turn bytes sum < <(head -n 1 $raw | tr -d '\0')
        [[ $turn =~ ^[0-9]+$ && $bytes =~ ^[0-9]+$ ]] || continue
        tail -n +2 $raw | head -c $bytes > $raw.body
        [[ $(sha256sum < $raw.body | cut -d' ' -f1) == "$sum" ]] || continue
        gzip -dc < $raw.body > $file 2>/dev/null || { rm -f $file; continue; }
        [[ $turn -gt $last ]] && last=$turn && newest="$file"
    done
    [[ -n $newest ]]
}
#
# Puts the source back when an earlier capture was cut off: first the table, then
# a hybrid MBR, then the size of each file system. It writes only when the disk
# has exactly a table that the capture knew. The caller did its checks before: a
# Windows with Fast Startup must not get a change.
#
# Returns 0 when the disk was put back. The caller then starts again, because its
# checks saw the smaller partitions. That happens one time in a task.
#
# $1 : disk
#
restoreCutCapture() {
    local disk="$1"
    local newest=""
    local at=""
    local now=""
    local file=""
    local known=""
    local entry=""
    local hybrid=""
    local moved=""
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -n $cutCaptureDone ]] && return 1
    cutCaptureDone=1
    now=$(flock $disk sfdisk -d $disk 2>/dev/null)
    echo "$now" > /tmp/source-record.now
    at=$(sourceRecordPlace <<< "$now")
    [[ -n $at ]] && readSourceRecord "$disk" "$at" || return 1
    now=$(tableEntriesOnly <<< "$now")
    [[ $now == "$(sourceRecordPart $newest original | tableEntriesOnly)" ]] && known=1
    for file in /tmp/source-record.0 /tmp/source-record.1; do
        [[ -s $file && $now == "$(sourceRecordPart $file next)" ]] && known=1
    done
    if [[ -z $known ]]; then
        echo " * An earlier capture of $disk was cut off, but its partitions were changed after that. FOS leaves their sizes as they are."
        clearSourceRecord "$disk" "$at"
        return 1
    fi
    sourceRecordPart $newest original | awk -v d="$disk" -v p="$(partitionName "$disk" "")" '
        $1 == "device:" {print "device: " d; next}
        $2 == ":" {print p $0; next}
        {print}' > /tmp/source-record.table
    # The entries are the same, but a moved partition got new data: a deploy of only
    # that partition, or a format
    moved=$(movedPartsWithData "$disk" /tmp/source-record.now /tmp/source-record.table)
    if [[ $moved == *both* ]]; then
        entry=$(partitionName "$disk" "$(awk '$2 == "both" {print $1; exit}' <<< "$moved")")
        handleError "An earlier capture of $disk was cut off while $entry was moved, and there is data at the old and at the new place of $entry. FOS cannot tell which is right, so it changed nothing.\n   Start a debug capture task and run this fog command once: fog\n   After this message, for the partitions as they were before that capture: sfdisk $disk < /tmp/source-record.table\n   Or, to keep the partitions as they are now: dd if=/dev/zero of=$disk bs=512 seek=$((at / 512)) count=$((sourceRecordSlot / 256))\n   Then capture again. (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    if [[ -n $moved ]]; then
        echo " * An earlier capture of $disk was cut off, but there is new data on a partition after that. FOS leaves the partitions as they are."
        clearSourceRecord "$disk" "$at"
        return 1
    fi
    # A clear key BitLocker partition is never in the record, and stays as it is
    if ( clearKeyParts=""; isReadOnlyDisk "$disk" ); then
        echo " * An earlier capture of $disk was cut off, so a partition can be smaller than before. FOS cannot change it now, because Windows was shut down with Fast Startup. To get the size back, restart Windows, shut it down with: shutdown /s /t 0, then capture again."
        return 1
    fi
    echo " * An earlier capture of $disk was cut off. FOS first puts the partitions back to their full size. Do not turn off this computer."
    sourceTableFile="/tmp/original.partitions"
    cp /tmp/source-record.table $sourceTableFile
    sourceTableDisk="$disk"
    sourceTableWritten=1
    restoreSourceTableOnError
    if ! sameSfdiskPartitions "$disk" "$sourceTableFile"; then
        [[ $(flock $disk sfdisk -d $disk 2>/dev/null | tableEntriesOnly) == "$now" ]] || handleError "The original partition table of $disk is not back after a capture that was cut off (${FUNCNAME[0]})\n   Args Passed: $*"
        # Nothing changed, so the capture can go on with the sizes as they are
        sourceTableWritten=""
        return 1
    fi
    hybrid=$(sourceRecordPart $newest hybrid)
    if [[ -n $hybrid ]]; then
        printf 'disk=%s\ntable=%s\n' "$disk" "$hybrid" > "$(hybridSourceRecordFile 1)"
        putBackHybridSource "$(hybridSourceRecordFile 1)"
    fi
    runPartprobe "$disk"
    shrunkParts=""
    for entry in $(sourceRecordPart $newest shrunk); do
        shrunkParts="$shrunkParts $(partitionName "$disk" "${entry%%:*}"):${entry##*:}"
    done
    growBackFailed=""
    growSourceBackOnError
    [[ -z $growBackFailed && ! -e $(hybridSourceRecordFile 1) ]] && clearSourceRecord "$disk" "$at"
    rm -f "$(hybridSourceRecordFile 1)"
    sourceTableWritten=""
    return 0
}
#
# Runs from handleError, last. When the source is back as it was, the record has
# no use any more. If not, it stays, and the next capture tries again.
#
finishSourceRecordOnError() {
    [[ -z $sourceRecordDisk || -n $growBackFailed || -e $(hybridSourceRecordFile 1) ]] && return 0
    sameSfdiskPartitions "$sourceRecordDisk" "$sourceTableFile" && dropSourceRecord "$sourceRecordDisk"
    return 0
}
#
# Records the hybrid entries of the MBR of a GPT disk in d<N>.hybrid. Only
# reads the disk. Each MBR entry is matched to the GPT partition with the same
# start and size. An entry that matches none is warned about and left out.
#
# $1 : device name of drive
# $2 : imagePath
# $3 : disk number
saveHybridMBR() {
    local disk="$1"
    local imagePath="$2"
    local disk_number="$3"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local hybridmbrfilename=""
    hybridMBRFileName "$imagePath" "$disk_number"
    rm -f "$hybridmbrfilename"
    local -a lba0=( $(dd if=$disk bs=512 count=1 2>/dev/null | od -An -v -tx1) )
    if [[ ${#lba0[@]} -lt 512 ]]; then
        handleWarning "Could not read the MBR of $disk. The hybrid MBR is not recorded."
        return 1
    fi
    # "<number> <start> <size>" for each GPT partition
    local gptparts=$(sgdisk -p $disk 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {print $1, $2, $3 - $2 + 1}')
    local hslot=0
    local hoff=0
    local htype=""
    local hboot=""
    local hstart=0
    local hsize=0
    local hpart=""
    local hmatched=0
    local hlines=""
    local hused=" "
    local hnonempty=0
    local heeindex=0
    local hfirstpart=0
    local heeslot=0
    for ((hslot = 1; hslot <= 4; hslot++)); do
        hoff=$((446 + 16 * (hslot - 1)))
        htype="${lba0[hoff + 4]}"
        [[ $htype == 00 ]] && continue
        let hnonempty+=1
        hboot=00
        [[ ${lba0[hoff]} == 80 ]] && hboot=80
        if [[ $htype == ee ]]; then
            hlines+="slot=$hslot part=ee type=ee boot=$hboot"$'\n'
            heeindex=$hnonempty
            heeslot=$hslot
            continue
        fi
        hstart=$((16#${lba0[hoff + 11]}${lba0[hoff + 10]}${lba0[hoff + 9]}${lba0[hoff + 8]}))
        hsize=$((16#${lba0[hoff + 15]}${lba0[hoff + 14]}${lba0[hoff + 13]}${lba0[hoff + 12]}))
        hpart=$(awk -v s=$hstart -v z=$hsize '$2 == s && $3 == z {print $1; exit}' <<< "$gptparts")
        if [[ -z $hpart ]]; then
            handleWarning "MBR entry $hslot (type 0x$htype, start $hstart, size $hsize) on $disk matches no GPT partition. It is not recreated on deploy."
            continue
        fi
        if [[ $hused == *" $hpart "* ]]; then
            handleWarning "MBR entry $hslot (type 0x$htype, start $hstart, size $hsize) on $disk lists GPT partition $hpart again. Only the first entry is recorded."
            continue
        fi
        if [[ $hmatched -ge 3 ]]; then
            handleWarning "MBR entry $hslot (type 0x$htype, start $hstart, size $hsize) on $disk is a fourth hybrid partition. It is not recreated on deploy."
            continue
        fi
        let hmatched+=1
        hused+="$hpart "
        [[ $hfirstpart -eq 0 ]] && hfirstpart=$hslot
        hlines+="slot=$hslot part=$hpart type=$htype boot=$hboot"$'\n'
    done
    # a deploy puts EE first, or last when it follows the first recorded partition
    if [[ $hmatched -gt 0 && $heeindex -gt 1 && $heeindex -lt $hnonempty ]]; then
        local hwhere=first
        [[ $hmatched -gt 0 && $heeslot -gt $hfirstpart ]] && hwhere=last
        handleWarning "The EE entry of the MBR of $disk is in slot $heeslot, between other entries. A deploy recreates it $hwhere, not in that slot."
    fi
    if [[ $hmatched -eq 0 ]]; then
        handleWarning "The MBR of $disk lists no partition that matches a GPT partition. The image deploys as plain GPT."
        return 1
    fi
    {
        echo "# FOS hybrid MBR, disk $disk_number (fos#283). Read by restoreHybridMBR."
        printf 'table=%s\n' "$(printf '%s' "${lba0[@]:446:64}")"
        printf '%s' "$hlines"
    } > "$hybridmbrfilename"
}
#
# Puts the hybrid MBR table that a resizable capture recorded back on the
# source disk, byte for byte. The capture changed it to a protective table.
#
# $1 : device name of drive
# $2 : disk number
restoreSourceHybridMBR() {
    local disk="$1"
    local disk_number="$2"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    # the conversion in saveOriginalPartitions saved the original bytes here
    local hybridsrcfile=$(hybridSourceRecordFile "$disk_number")
    [[ -f $hybridsrcfile ]] || return 0
    dots "Restoring the hybrid MBR on $disk"
    local mbrstate=""
    if putBackHybridSource "$hybridsrcfile"; then
        runPartprobe "$disk"
        mbrstate=$(mbrState "$disk")
    fi
    if [[ $mbrstate != hybrid ]]; then
        echo "Failed"
        handleWarning "The hybrid MBR on $disk could not be restored after the capture. The image is complete."
        return 1
    fi
    echo "Done"
    debugPause
}
#
# Deploy: rebuilds the hybrid MBR that d<N>.hybrid records on a target whose
# GPT is already written. sgdisk --hybrid sets each entry's start and size from
# the target's own GPT. Then the recorded boot flag and type byte of each
# entry are put back. An image with no d<N>.hybrid deploys as plain GPT.
#
# $1 : device name of drive
# $2 : disk number
# $3 : imagePath
restoreHybridMBR() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ $nombr -eq 1 ]] && return 0
    local hybridmbrfilename=""
    hybridMBRFileName "$imagePath" "$disk_number"
    [[ -f $hybridmbrfilename ]] || return 0
    local hline=""
    local hpart=""
    local -a hparts=()
    local -a hpartTypes=()
    local -a hpartBoots=()
    local hasee=0
    local eeslot=0
    local eeboot=00
    local hbytefail=0
    local hslotno=0
    local hcount=0
    local hlist=""
    local hfirstpart=0
    # Not on stdin: the pause of handleError in a debug task reads the keyboard
    while read -r -u 3 hline; do
        [[ $hline == slot=* ]] || continue
        if [[ ! $hline =~ ^slot=([1-4])\ part=([0-9]+|ee)\ type=([0-9a-f]{2})\ boot=(80|00)$ ]]; then
            handleError "Image file $hybridmbrfilename is malformed: $hline (${FUNCNAME[0]})\n   Args Passed: $*"
        fi
        hslotno="${BASH_REMATCH[1]}"
        hpart="${BASH_REMATCH[2]}"
        if [[ $hpart == ee ]]; then
            [[ ${BASH_REMATCH[3]} == ee ]] || handleError "Image file $hybridmbrfilename is malformed: $hline (${FUNCNAME[0]})\n   Args Passed: $*"
            hasee=1
            eeslot=$hslotno
            eeboot="${BASH_REMATCH[4]}"
            continue
        fi
        if [[ $((10#$hpart)) -lt 1 || $((10#$hpart)) -gt 128 ]]; then
            handleError "Image file $hybridmbrfilename is malformed: $hline (${FUNCNAME[0]})\n   Args Passed: $*"
        fi
        # the first non-EE entry decides whether EE sits before or after it
        [[ ${#hparts[@]} -eq 0 ]] && hfirstpart=$hslotno
        hparts+=("$((10#$hpart))")
        hpartTypes+=("${BASH_REMATCH[3]}")
        hpartBoots+=("${BASH_REMATCH[4]}")
    done 3< "$hybridmbrfilename"
    hcount=${#hparts[@]}
    if [[ $hcount -lt 1 || $hcount -gt 3 ]]; then
        handleError "Image file $hybridmbrfilename is malformed: $hcount hybrid partitions, 1 to 3 are allowed (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    hlist=$(IFS=:; echo "${hparts[*]}")
    # sgdisk puts EE first unless it is the last item of the list
    local eelast=0
    if [[ $hasee -eq 1 && $eeslot -gt $hfirstpart ]]; then
        eelast=1
        hlist="$hlist:EE"
    fi
    dots "Rebuilding the hybrid MBR on $disk"
    local hout=""
    hout=$(sgdisk --hybrid=$hlist $disk 2>&1)
    if [[ ! $? -eq 0 ]]; then
        echo "Failed"
        debugPause
        handleError "Could not rebuild the hybrid MBR on $disk (sgdisk --hybrid=$hlist): $hout (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    # put the recorded boot flag and type byte at the slot each entry now has
    local hlba0="/tmp/hybrid-lba0.$$.$disk_number"
    dd if=$disk of=$hlba0 bs=512 count=1 >/dev/null 2>&1
    if [[ ! $? -eq 0 || $(wc -c < "$hlba0" 2>/dev/null) -ne 512 ]]; then
        rm -f "$hlba0"
        echo "Failed"
        debugPause
        handleError "Could not read the MBR of $disk to set the hybrid entries (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    local hidx=0
    local hnewslot=0
    for ((hidx = 0; hidx < hcount; hidx++)); do
        hnewslot=$((hidx + 1))
        [[ $eelast -eq 0 ]] && hnewslot=$((hidx + 2))
        writeMBRByte "$hlba0" $((446 + 16 * (hnewslot - 1))) "${hpartBoots[hidx]}" || hbytefail=1
        writeMBRByte "$hlba0" $((446 + 16 * (hnewslot - 1) + 4)) "${hpartTypes[hidx]}" || hbytefail=1
    done
    if [[ $hasee -eq 1 ]]; then
        hnewslot=1
        [[ $eelast -eq 1 ]] && hnewslot=$((hcount + 1))
        writeMBRByte "$hlba0" $((446 + 16 * (hnewslot - 1))) "$eeboot" || hbytefail=1
    fi
    # a missed boot flag is not visible to mbrState, so check every byte write
    if [[ $hbytefail -eq 1 ]]; then
        rm -f "$hlba0"
        echo "Failed"
        debugPause
        handleError "Could not set the boot flags and types of the hybrid MBR of $disk. (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    dd if=$hlba0 of=$disk bs=512 count=1 conv=notrunc,fsync >/dev/null 2>&1
    if [[ ! $? -eq 0 ]]; then
        rm -f "$hlba0"
        echo "Failed"
        debugPause
        handleError "Could not write the hybrid MBR to $disk (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    rm -f "$hlba0"
    runPartprobe "$disk"
    local mbrstate=$(mbrState "$disk")
    if [[ $mbrstate != hybrid ]]; then
        echo "Failed"
        debugPause
        handleError "The hybrid MBR on $disk was not written (gdisk reports MBR: $mbrstate) (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    echo "Done"
    debugPause
}
#
# Detect the partition table type, then call the correct
# resizePartition function
#
# $1 is the partition device (e.g. /dev/sda1)
# $2 is the new desired size in BYTES
# $3 is the image path (e.g. /net/dev/foo)
resizePartition() {
    local part="$1"
    local size="$2"
    local imagePath="$3"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $size ]] && handleError "No size passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk=""
    local table_type=""
    getDiskFromPartition "$part"
    getPartitionTableType "$disk"
    case $table_type in
        MBR|GPT|GPT-HYBRID)
            local sfdiskoriginalpartitionfilename=""
            local sfdisklegacyoriginalpartitionfilename=""
            resizeSfdiskPartition "$part" "$size" "$imagePath"
            ;;
        *)
            handleError "Unexpected partition table type: $table_type (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    # make sure kernel knows about the changes
    runPartprobe "$disk"
}
#
# Detect the partition table type, then save all relevant
# partition information
#
# $1 : device name of the drive
# $2 : imagePath
# $3 : disk number
# $4 : "repaired" when called again after one fixparts run (internal)
saveOriginalPartitions() {
    local disk="$1"
    local imagePath="$2"
    local disk_number="$3"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local table_type=""
    local sfdiskTable=""
    getPartitionTableType "$disk"
    case $table_type in
        MBR|GPT|GPT-HYBRID)
            # restoreOriginalPartitions and handleError write this copy back,
            # not the file on the share, which a full share leaves empty or cut
            sourceTableFile="/tmp/original.partitions"
            saveLocalTableCopy "$disk" "$sourceTableFile"
            sourceTableDisk="$disk"
            # applySfdiskPartitions sets it. While it is empty, no step of this
            # capture wrote the table, so nothing has to be put back.
            sourceTableWritten=""
            ;;
    esac
    case $table_type in
        MBR|GPT)
            local sfdiskoriginalpartitionfilename=""
            sfdiskOriginalPartitionFileName "$imagePath" "$disk_number"
            saveImageTable "$disk" "$sfdiskoriginalpartitionfilename" "$sfdiskTable"
            ;;
        GPT-HYBRID)
            # fos#283: record the hybrid MBR, then give the source a
            # protective one for the rest of the capture. A resizable capture
            # puts the original bytes back at the end (restoreSourceHybridMBR).
            local sfdiskoriginalpartitionfilename=""
            local hybridmbrfilename=""
            sfdiskOriginalPartitionFileName "$imagePath" "$disk_number"
            saveImageTable "$disk" "$sfdiskoriginalpartitionfilename" "$sfdiskTable"
            saveHybridMBR "$disk" "$imagePath" "$disk_number"
            hybridMBRFileName "$imagePath" "$disk_number"
            if [[ -f $hybridmbrfilename ]]; then
                # keep the original 64 bytes in RAM so handleError can put them back
                local hybridsrcfile=$(hybridSourceRecordFile "$disk_number")
                {
                    echo "disk=$disk"
                    awk -F= '$1 == "table" {print; exit}' "$hybridmbrfilename"
                } > "$hybridsrcfile"
                # no conversion without a record to put back from
                if ! hybridSourceRecordValid "$hybridsrcfile"; then
                    rm -f "$hybridsrcfile"
                    echo "Failed"
                    debugPause
                    handleError "Could not save the hybrid MBR of $disk to $hybridsrcfile. The source disk is unchanged. (${FUNCNAME[0]})\n   Args Passed: $*"
                fi
                # The caller (fog.upload) opened a "Saving original partition
                # table" dots line. Close it here, before the notice, so the
                # notice starts on its own line. A saveHybridMBR warning has
                # already closed it ("Warning"), so close it only if open.
                [[ ${dotsOpen:-0} -eq 1 ]] && echo "Done"
                writeSourceRecord
                echo " * The source MBR of $disk is protective for the capture. The original is put back at the end or on an error."
                # No echo "Done" after this dots: the caller closes the line.
                dots "Converting hybrid MBR to protective for the capture"
                writeMBRTable "$disk" "$(protectiveTableHex "$(getDiskSectorCount "$disk")")"
                runPartprobe "$disk"
            fi
            ;;
        GPT-MBR)
            echo "Failed"
            debugPause
            # fos#283 follow-up: repair once (default), re-read the type once.
            # $4 = repaired, so a table that stays GPT-MBR ends in handleError
            # and never loops. On a disk that FOS only reads, runFixparts stops.
            if [[ $4 != repaired ]] && { captureAutoRepairEnabled || isReadOnlyDisk "$disk"; }; then
                runFixparts "$disk" "MBR with leftover GPT data"
                saveOriginalPartitions "$disk" "$imagePath" "$disk_number" repaired
                return
            fi
            handleError "Disk $disk has an MBR partition table and leftover GPT data (GPT-MBR). FOS does not change the source disk during a capture. Remove the stale GPT with fixparts (keeps the MBR) or the stale MBR with gdisk (keeps the GPT), or capture with the Raw image type. (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "Unexpected partition table type: $table_type (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    runPartprobe "$disk"
}
#
# Puts the original table of the source back at the end of a resizable capture,
# from the local copy that saveOriginalPartitions made
#
# $1 : device name of the drive
# $2 : imagePath
# $3 : disk number
restoreOriginalPartitions() {
    local disk="$1"
    local imagePath="$2"
    local disk_number="$3"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local table_type=""
    getPartitionTableType "$disk"
    case $table_type in
        MBR|GPT|GPT-HYBRID)
            local sfdiskoriginalpartitionfilename=""
            local sfdisklegacyoriginalpartitionfilename=""
            sfdiskOriginalPartitionFileName "$imagePath" "$disk_number"
            sfdiskLegacyOriginalPartitionFileName "$imagePath" "$disk_number"
            # The image needs this file, so without it the capture failed
            [[ ! -r $sfdiskoriginalpartitionfilename && ! -r $sfdisklegacyoriginalpartitionfilename ]] && handleError "Failed to find a restore file (${FUNCNAME[0]})\n   Args Passed: $*"
            # A write of the same table is not free of changes: sfdisk writes its
            # own protective MBR. So a disk that no step wrote is left alone.
            if onlyReadSourceTable; then
                sameSfdiskPartitions "$disk" "$sourceTableFile" || handleWarning "FOS could not check the partition table of $disk at the end of the capture. It did not write to the table. (${FUNCNAME[0]})"
                sourceTableDisk=""
                return
            fi
            if [[ -n $sourceTableWritten ]] || ! sameSfdiskPartitions "$disk" "$sourceTableFile"; then
                restoreSfdiskPartitions "$disk" "$sourceTableFile"
            fi
            sameSfdiskPartitions "$disk" "$sourceTableFile" || handleError "The original partition table of $disk is not back (${FUNCNAME[0]})\n   Args Passed: $*"
            sourceTableDisk=""
            ;;
        *)
            handleError "Unexpected partition table type: $table_type (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    # make sure kernel knows about the changes
    runPartprobe "$disk"
}
#
# Detect the partition table type, the fill the disk with
# the partitions, using the correct routine.
#
# $1 : the disk device (e.g. /dev/sda)
# $2 : imagePath   (e.g. /images/foo)
# $3 : disk number (e.g. 1)
fillDiskWithPartitions() {
    local disk="$1"
    local imagePath="$2"
    local disk_number="$3"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local fixed_size_file=""
    fixedSizePartitionsFileName "$imagePath" "$disk_number"
    [[ -r $fixed_size_file ]] && fixed_size_partitions=$(cat $fixed_size_file | tr -d \\0)
    local table_type=""
    getDesiredPartitionTableType "$imagePath" "$disk_number"
    local sfdiskminimumpartitionfilename=""
    local sfdiskoriginalpartitionfilename=""
    local sfdisklegacyoriginalpartitionfilename=""
    local sgdiskoriginalpartitionfilename=""
    case $table_type in
        MBR|GPT)
            sfdiskMinimumPartitionFileName "$imagePath" "$disk_number"
            sfdiskOriginalPartitionFileName "$imagePath" "$disk_number"
            sfdiskLegacyOriginalPartitionFileName "$imagePath" "$disk_number"
            # deployTable makes the same choice of files before the erase. Change both
            local filename="$sfdiskminimumpartitionfilename"
            local origname="$sfdiskoriginalpartitionfilename"
            local cmdtorun='fillSfdiskWithPartitions'
            [[ ! -r $filename ]] && filename="$origname"
            [[ ! -r $filename ]] && filename="$sfdisklegacyoriginalpartitionfilename"
            [[ ! -r $filename ]] && handleError "Failed to find a restore file (${FUNCNAME[0]})\n   Args Passed: $*"
            $cmdtorun "$disk" "$origname" "$filename" "$fixed_size_partitions" "$origname"
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "Unexpected partition table type: $table_type (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    # make sure kernel knows about the changes
    runPartprobe "$disk"
}
#
# Check if it will be ok to call fillDiskWithPartitions
#
# $1 : the disk device (e.g. /dev/sda)
# $2 : imagePath   (e.g. /images/foo)
# $3 : disk number (e.g. 1)
fillDiskWithPartitionsIsOK() {
    local disk="$1"
    local imagePath="$2"
    local disk_number="$3"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local table_type=""
    getDesiredPartitionTableType "$imagePath" "$disk_number"
    local filename=""
    local sfdiskminimumpartitionfilename=""
    local sfdiskoriginalpartitionfilename=""
    local sfdisklegacyoriginalpartitionfilename=""
    do_fill=1
    case $table_type in
        MBR|GPT)
            sfdiskMinimumPartitionFileName "$imagePath" "$disk_number"
            sfdiskOriginalPartitionFileName "$imagePath" "$disk_number"
            sfdiskLegacyOriginalPartitionFileName "$imagePath" "$disk_number"
            filename="$sfdiskminimumpartitionfilename"
            [[ ! -r $filename ]] && filename="$sfdiskoriginalpartitionfilename"
            [[ ! -r $filename ]] && filename="$sfdisklegacyoriginalpartitionfilename"
            [[ ! -r $filename ]] && do_fill=0
            return
            ;;
        *)
            do_fill=0
            return
            ;;
    esac
}
#
# Show the current partition table
#
# $1 : the disk device (e.g. /dev/sda)
# $2 : disk number (e.g. 1)
majorDebugShowCurrentPartitionTable() {
    [[ $ismajordebug -le 0 ]] && return
    local disk="$1"
    local disk_number="$2"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local table_type=""
    getDesiredPartitionTableType "$imagePath" "$disk_number"
    echo "Current partition table:"
    case $table_type in
        MBR|GPT)
            flock $disk sfdisk -d $disk
            ;;
    esac
}
