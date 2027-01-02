#!/bin/bash
# Removes dead UEFI boot entries after a deploy (fogproject#3567, ADR-0026).
#
# bin/fog.download sources this file only when the server sends
# cleanbootentries=1. It calls beSnapshot before the first write to a disk.
# completeTasking() calls beCleanBootEntries after the deploy, just before the
# completion post.
#
# FOS removes an entry only with proof from the disk:
#
#   - its partition was on a target disk before this deploy, and is on no disk
#     now, or
#   - its partition is on a target disk now, and its boot file is not on it.
#
# With cleanorphanedbootentries=1, also remove a known OS loader whose GPT
# partition is absent from every connected disk that FOS can account for.
#
# Everything else stays, each with its reason. Nothing here calls handleError or
# handleWarning: a failed cleanup is a line in the task log, never a failed
# deploy.
#
# The variables are read and deleted in efivarfs, not with efibootmgr. Its text
# output is no stable input for a decision, and its -B deletes the variable
# before it writes BootOrder.
. /usr/share/fog/lib/secureboot-funcs.sh

beEspDir="/tmp/fog-bootesp"
# Set by beSnapshot. Cleared here, so a kernel argument of that name is not a
# snapshot.
unset beSnapshotRan beDisks beUnreadDisks beOldIds
declare -ga beDisks=() beUnreadDisks=()
declare -gA beOldIds=()

# Reads the partition table of a disk.
#
# Sets beTableState:
#   read   the table was read. beTableIds holds one "<id> <partition device>"
#          line for each GPT partition ID, in lowercase. A dos table has none.
#   none   the disk can be read, and it has no partition table.
#   failed anything else. A dos table with a partition of type ee is a
#          protective MBR whose GPT is damaged, so its IDs are not known.
#
# JSON, not sfdisk -d: a partition name can hold a comma.
#
# The wait for the lock ends after 30 seconds. A process that a post-download
# script left behind can hold it, and the deploy still has to complete.
#
# $1 is the disk; $2 is "strict" for an absence check across all disks.
beReadTable() {
    local disk="$1" strict="${2-}" errfile="/tmp/.be-sfdisk" json="" out="" line="" label=""
    beTableState="failed"
    beTableIds=()
    if json=$(LC_ALL=C flock -w 30 "$disk" sfdisk -J "$disk" 2>"$errfile"); then
        [[ $strict != strict || ! -s $errfile ]] || return 0
        # No output at all is no JSON, but jq exits 0 on it.
        [[ -n $json ]] || return 0
        out=$(jq -r '.partitiontable
            | (.label | strings) // error("no label"),
              (.label as $l | (.partitions // [])[]
                | if $l == "gpt" then "\(.uuid) \(.node)"
                  elif $l == "dos" and (.type | ascii_downcase) == "ee" then "protective"
                  else empty end)' <<< "$json" 2>/dev/null) || return 0
        while read -r line; do
            if [[ -z $label ]]; then
                label="$line"
            elif [[ $line == protective ]]; then
                beTableIds=()
                return 0
            elif beIsId "${line%% *}"; then
                beTableIds+=("$beId ${line#* }")
            elif [[ $strict == strict ]]; then
                return 0
            fi
        done <<< "$out"
        [[ $strict != strict || $label == gpt || $label == dos ]] || return 0
        [[ -n $label ]] && beTableState="read"
    elif grep -q 'does not contain a recognized partition table' "$errfile" 2>/dev/null; then
        [[ $strict != strict ]] || return 0
        # The same message can hide a disk that gives read errors.
        dd if="$disk" of=/dev/null bs=1M count=1 >/dev/null 2>&1 && beTableState="none"
    fi
    return 0
}
# Returns 0 when $1 is a partition ID that can name a partition: a GUID that is
# not all zeros. Sets beId to it, in lowercase.
beIsId() {
    beId="${1,,}"
    [[ $beId =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ && $beId != 00000000-0000-0000-0000-000000000000 ]]
}
# Stores the partition IDs of the target disks before the deploy writes them.
#
# Sets beDisks (the disks), beOldIds (the GPT partition IDs on them) and
# beUnreadDisks (the disks it could not read). Prints nothing and always
# returns 0.
#
# $@ are the disks
beSnapshot() {
    local disk="" entry=""
    beSnapshotRan=1
    beDisks=("$@")
    for disk in "$@"; do
        beReadTable "$disk"
        [[ $beTableState == failed ]] && beUnreadDisks+=("$disk")
        for entry in "${beTableIds[@]}"; do
            beOldIds["${entry%% *}"]=1
        done
    done
    return 0
}
# Prints a line on the console and keeps it for the task log.
beSay() {
    printf '%s\n' "$1"
    beLines+=("$1")
}
# Prints the line for one entry. An entry that FOS cannot parse has no label.
#
# $1 is the result (Removed, Kept, Not removed), $2 the number, $3 the reason
beSayEntry() {
    local label=""
    [[ -n ${beLabels[$2]+x} ]] && label=" (${beLabels[$2]})"
    beSay "   $1 Boot$2$label: $3"
}
# Sends the printed lines to the task log. Not handleWarning: it holds the
# deploy for a minute. reportToServer expands backslashes, so they are doubled.
# The type is warning: the server knows only error and warning, and an error
# fails the task.
beReport() {
    local text=""
    text=$(printf '%s\n' "${beLines[@]}")
    reportToServer warning "UEFI boot entries after the deploy:\n${text//\\/\\\\}"
}
# Sets beHex to a whole efivarfs file (attributes and data) as lowercase hex.
# Returns 1 and an empty beHex when it cannot be read.
#
# One od for the whole file, never od -j: od seeks in a file over 4096 bytes,
# and efivarfs does not support that.
#
# $1 is the variable, such as BootOrder
beReadVar() {
    beHex=""
    local hex=""
    hex=$(od -An -tx1 -v "$sbEfiVarDir/$1-$sbEfiGlobalGuid" 2>/dev/null) || return 1
    beHex="${hex//[[:space:]]/}"
    [[ -n $beHex ]]
}
# Writes a whole efivarfs file. efivarfs takes the attributes and the data in
# one write(), as sbWriteEfiAuthVar() explains. It returns no result: only a
# read-back shows what the firmware stored.
#
# $1 is the variable, $2 the attributes and the data as hex
beWriteVar() {
    local payload="/tmp/.be-payload" size=$((${#2} / 2)) esc="" i=0
    for ((i = 0; i < ${#2}; i += 2)); do
        esc+="\\x${2:i:2}"
    done
    rm -f "$payload" >/dev/null 2>&1
    printf '%b' "$esc" > "$payload" 2>/dev/null
    # A full /tmp must not send a short value to the firmware.
    if [[ $(stat -c %s "$payload" 2>/dev/null) == "$size" ]]; then
        dd if="$payload" of="$sbEfiVarDir/$1-$sbEfiGlobalGuid" bs="$size" count=1 \
            conv=notrunc iflag=fullblock >/dev/null 2>&1
    fi
    rm -f "$payload" >/dev/null 2>&1
}
# Sets beNumber to the little-endian number in the hex string $1.
beLe() {
    local hex="$1" big=""
    while [[ -n $hex ]]; do
        big="${hex:0:2}$big"
        hex="${hex:2}"
    done
    beNumber=$((16#${big:-0}))
}
# Sets beText to the UTF-16 text in the hex string $1, with ? for a character
# that is not printable ASCII. Returns 1 when there was one.
beUtf16() {
    local hex="$1" i=0 code=0 char="" plain=0
    beText=""
    for ((i = 0; i < ${#hex}; i += 4)); do
        code=$((16#${hex:i+2:2}${hex:i:2}))
        if ((code >= 0x20 && code <= 0x7e)); then
            printf -v char '%b' "\\x${hex:i:2}"
        else
            char="?"
            plain=1
        fi
        beText+="$char"
    done
    return $plain
}
# Sets beOrder to the numbers in the BootOrder value $1 (attributes and data as
# hex). Returns 1 when it is not a usable BootOrder.
beParseOrder() {
    local hex="$1" i=0
    beOrder=()
    [[ ${hex:0:8} == 07000000 ]] || return 1
    ((${#hex} > 8 && ${#hex} % 4 == 0)) || return 1
    hex="${hex^^}"
    for ((i = 8; i < ${#hex}; i += 4)); do
        beOrder+=("${hex:i+2:2}${hex:i:2}")
    done
}
# Sets beNamed to the entry that BootNext or BootCurrent names, or to nothing
# when the variable is absent. Returns 1 when it is there and FOS cannot read
# it: then FOS does not know which entry it must not touch.
#
# $1 is the variable
beReadPointer() {
    beNamed=""
    [[ -e $sbEfiVarDir/$1-$sbEfiGlobalGuid ]] || return 0
    beReadVar "$1" && [[ ${#beHex} -eq 12 ]] || return 1
    beNamed="${beHex:10:2}${beHex:8:2}"
    beNamed="${beNamed^^}"
}
# Parses one boot entry (EFI_LOAD_OPTION, UEFI specification 3.1.3).
#
# $1 is the whole efivarfs file as hex. Returns 1 when FOS cannot read it.
# Otherwise sets:
#   beAttrs    the option attributes
#   beLabel    the label, 64 characters at most
#   beDiskNodes  how many hard disk nodes the path has
#   beForeign  1 when a node before the first one is a USB or network device
#   beOdd      1 when the path has a form that FOS does not check
#   beGpt      1 when the hard disk node holds a GPT partition ID (beEntryId)
#   beFileHex  the data of the file node, empty when there is none
#   beShortHd  1 when the device path starts directly with the hard disk node
# The partition number, start and size are not read: a resized deploy can
# change them and keep the ID.
beParseEntry() {
    local hex="$1" pos=20 end=0 type="" len=0 body=""
    beAttrs=0 beLabel="" beDiskNodes=0 beForeign=0 beOdd=0 beGpt=0 beEntryId="" beFileHex="" beShortHd=0
    # 8192 bytes at most; attributes, option attributes, path length, label end.
    ((${#hex} <= 16384 && ${#hex} >= 24)) || return 1
    [[ ${hex:0:8} == 07000000 ]] || return 1
    beLe "${hex:8:8}"
    beAttrs=$beNumber
    beLe "${hex:16:4}"
    len=$beNumber
    while [[ ${hex:pos:4} != 0000 ]]; do
        ((pos + 4 < ${#hex})) || return 1
        ((pos += 4))
    done
    # At most 64 characters of 4 hex digits.
    body="${hex:20:pos-20}"
    beUtf16 "${body:0:256}"
    beLabel="$beText"
    ((pos += 4))
    end=$((pos + len * 2))
    ((end <= ${#hex})) || return 1
    [[ ${hex:pos:4} == 0401 ]] && beShortHd=1
    while :; do
        ((pos + 8 <= end)) || return 1
        type="${hex:pos:4}"
        beLe "${hex:pos+4:4}"
        len=$beNumber
        ((len >= 4 && pos + len * 2 <= end)) || return 1
        body="${hex:pos+8:len*2-8}"
        ((pos += len * 2))
        if [[ $type == 7fff ]]; then
            ((len == 4 && pos == end)) || return 1
            return 0
        fi
        if [[ $type == 0401 ]]; then
            ((beDiskNodes += 1))
            ((beDiskNodes == 1 && len == 42)) || beOdd=1
            # Format 2 (GPT) and signature type 2 (GUID). The first three
            # groups of the GUID are little-endian.
            if [[ ${body:72:4} == 0202 ]]; then
                beGpt=1
                body="${body:40:32}"
                beEntryId="${body:6:2}${body:4:2}${body:2:2}${body:0:2}-${body:10:2}${body:8:2}"
                beEntryId+="-${body:14:2}${body:12:2}-${body:16:4}-${body:20:12}"
            fi
        elif ((beDiskNodes == 0)); then
            case $type in
                01*|02*) ;;
                # ATAPI, SCSI, vendor, SATA, SAS, NVMe, UFS, SD, eMMC
                0301|0302|030a|0312|0316|0317|0319|031a|031d) ;;
                03*) beForeign=1 ;;
                *) beOdd=1 ;;
            esac
        elif [[ $type == 0404 && -z $beFileHex ]]; then
            # "none" is not hex: an empty file node is still a file node.
            beFileHex="${body:-none}"
        else
            beOdd=1
        fi
    done
}
# Splits the path in beFileHex into bePath (as the entry holds it) and
# bePathParts. Returns 1 when FOS cannot read the name.
beParsePath() {
    local hex="$beFileHex" i=0
    bePath="" bePathParts=()
    ((${#hex} % 4 == 0 && ${#hex} > 4)) && [[ ${hex: -4} == 0000 ]] || return 1
    beUtf16 "${hex:0:${#hex}-4}" || return 1
    bePath="$beText"
    # Some tools write /. It separates for the kernel, so it separates here.
    IFS='\/' read -r -a bePathParts <<< "$bePath"
    for i in "${!bePathParts[@]}"; do
        [[ ${bePathParts[i]} == .. ]] && return 1
        [[ -n ${bePathParts[i]} ]] || unset "bePathParts[i]"
    done
    ((${#bePathParts[@]} > 0))
}
# Mounts the partition $1 read-only at beEspDir. Returns 1 when it cannot.
# A partition stays mounted for the next entry.
beMount() {
    [[ $beMounted == "$1" ]] && return 0
    [[ -n ${beMountFailed[$1]} ]] && return 1
    beUnmount || return 1
    mkdir -p "$beEspDir" >/dev/null 2>&1
    if ! mount -t vfat -o ro "$1" "$beEspDir" >/dev/null 2>&1; then
        beMountFailed[$1]=1
        return 1
    fi
    beMounted="$1"
}
beUnmount() {
    [[ -n $beMounted ]] || return 0
    umount "$beEspDir" >/dev/null 2>&1 || return 1
    beMounted=""
}
# Looks for the file of bePathParts on the mounted partition, one part at a
# time, without regard to case.
#
# Returns 0 when it is there, 1 when it is not in the listing, 2 when FOS
# cannot tell.
beWalk() {
    local dir="$beEspDir" part="" list="" name="" hit=""
    for part in "${bePathParts[@]}"; do
        list=$(ls -A1 "$dir" 2>/dev/null) || return 2
        hit=""
        while IFS= read -r name; do
            [[ ${name,,} == "${part,,}" ]] || continue
            hit="$name"
            break
        done <<< "$list"
        if [[ -z $hit ]]; then
            # ls does not show an 8.3 short name, but the kernel finds it.
            printf -v name '/%s' "${bePathParts[@]}"
            [[ -e $beEspDir$name ]] && return 0
            return 1
        fi
        dir="$dir/$hit"
    done
    return 0
}
# Is the boot file on the partition $1? Returns what beWalk returns.
#
# A listing alone does not prove that a file is missing. The kernel skips a FAT
# directory block that it cannot read (fat__get_entry() in fs/fat/dir.c), and ls
# then exits 0 with names missing. So "not there" needs a full read of the
# partition with no error, on a fresh mount, and a second look. The full read
# happens once for each partition. It ends after 60 seconds, so a slow disk does
# not hold up the deploy, and a read that did not end proves nothing.
beFileOn() {
    local result=0
    beMount "$1" || return 2
    beWalk
    result=$?
    [[ $result -eq 1 ]] || return $result
    # The kernel may still have the old start and size of this partition.
    [[ -z ${beStale[$1]} ]] || return 2
    case ${beFullRead[$1]} in
        good) return 1 ;;
        bad) return 2 ;;
    esac
    beFullRead[$1]="bad"
    beUnmount && beMount "$1" || return 2
    timeout 60 cat "$1" >/dev/null 2>&1 || return 2
    beFullRead[$1]="good"
    beWalk
}
# Reads the partition IDs of every disk that is not a target. Sets beOtherIds,
# and beOthersKnown to 1 when that list is complete.
beReadOtherDisks() {
    local -A ours=()
    local disk="" member="" json="" out="" kind="" parent="" id=""
    beOthersKnown=0
    for disk in "${beDisks[@]}"; do
        ours[$disk]=1
        # A member of a target array shows the partitions of the array too.
        for member in $(mdMembers "$disk"); do
            ours[$member]=1
        done
    done
    json=$(lsblk -Jlpo KNAME,TYPE,PKNAME,PARTUUID 2>/dev/null) || return 0
    [[ -n $json ]] || return 0
    out=$(jq -r '.blockdevices[] | "\(.type) \(.pkname) \(.partuuid // "")"' <<< "$json" 2>/dev/null) || return 0
    beOthersKnown=1
    while read -r kind parent id; do
        [[ $kind == part && -z ${ours[$parent]} ]] || continue
        if [[ -n $id ]]; then
            beOtherIds[${id,,}]=1
        else
            beOthersKnown=0
        fi
    done <<< "$out"
}
# Can Linux see every disk behind the storage controllers? Returns 1 and sets
# beOrphanReason when a disk can be hidden. A board with no PCI bus passes.
# SYSFS_ROOT is for tests, as in mdMembers().
beCheckControllers() {
    local pci="${SYSFS_ROOT:-/sys}/bus/pci" dev="" file="" value=""
    # FOS allows no Thunderbolt device, so a disk in one never shows up. The
    # controller of the computer itself has the value 1.
    for file in "${SYSFS_ROOT:-/sys}"/bus/thunderbolt/devices/*/authorized; do
        [[ -e $file ]] || continue
        value=$(cat "$file" 2>/dev/null)
        [[ $value == [1-9]* ]] && continue
        dev="${file%/*}"
        beOrphanReason="FOS cannot see behind the Thunderbolt device ${dev##*/}"
        return 1
    done
    # An Intel controller in RAID mode can hide NVMe disks. Plain ahci counts
    # them. The x64 kernel of FOS shows them as own PCI devices instead.
    for file in "$pci"/drivers/ahci/*/remapped_nvme; do
        [[ -e $file ]] || continue
        value=$(cat "$file" 2>/dev/null)
        [[ $value != 0 ]] || continue
        dev="${file%/*}"
        beOrphanReason="the storage controller ${dev##*/} can hide an NVMe disk from FOS"
        return 1
    done
    for dev in "$pci"/devices/*; do
        [[ -e $dev ]] || continue
        value=$(cat "$dev/class" 2>/dev/null)
        beOrphanReason="FOS cannot read the type of the PCI device ${dev##*/}"
        [[ $value == 0x* ]] || return 1
        # Mass storage, SD and eMMC, Fibre Channel
        [[ $value == 0x01* || $value == 0x0805* || $value == 0x0c04* ]] || continue
        beOrphanReason="FOS has no driver for the storage controller ${dev##*/}"
        [[ -L $dev/driver ]] || return 1
        [[ $value == 0x0108* ]] || continue
        # The nvme driver stays on a controller whose disk it cannot use.
        beOrphanReason="FOS sees no disk on the NVMe controller ${dev##*/}"
        for file in "$dev"/nvme/nvme*/nvme*n*; do
            [[ -e $file ]] && continue 2
        done
        return 1
    done
    return 0
}
# A current disk scan can prove absence only if all the connected disks can
# be read. Use both the kernel's partition IDs and the on-disk tables: either
# one showing a partition is enough to keep the corresponding entry.
#
# Returns 1 and sets beOrphanReason when the scan proves nothing.
beReadOrphanDisks() {
    local json="" rows="" disk="" id="" entry="" kind="" size="" removable=""
    beOrphanDisks=""
    beOrphanIds=()
    beCheckControllers || return 1
    beOrphanReason="FOS cannot list the connected disks"
    json=$(lsblk -Jblpo KNAME,TYPE,PKNAME,PARTUUID,SIZE,RM 2>/dev/null) || return 1
    rows=$(jq -er '
        .blockdevices | arrays |
        if any(.[]; .type == "disk")
        then .[] | [.type, .kname, (.size | tostring), (.rm | tostring), (.partuuid // "-")] | join(" ")
        else error("no disk") end
    ' <<< "$json" 2>/dev/null) || return 1
    rows=$(LC_ALL=C sort -u <<< "$rows")
    while read -r kind disk size removable id; do
        [[ $disk == /dev/* ]] || return 1
        case $kind in
            part) beIsId "$id" && beOrphanIds[$beId]=1 ;;
            disk)
                # The boot and RPMB areas of an eMMC hold no partitions.
                [[ $disk =~ ^/dev/mmcblk[0-9]+(boot[0-9]+|rpmb)$ ]] && continue
                # An empty card reader
                [[ $size == 0 && $removable == true ]] && continue
                beReadTable "$disk" strict
                if [[ $beTableState != read ]]; then
                    beOrphanReason="FOS cannot read the partition table of $disk"
                    return 1
                fi
                for entry in "${beTableIds[@]}"; do
                    beOrphanIds[${entry%% *}]=1
                done
                rows+=$'\n'"$disk: ${beTableIds[*]}"
                ;;
            rom|loop) ;;
            *)
                beOrphanReason="FOS does not check the disk $disk of type $kind"
                return 1
                ;;
        esac
    done <<< "$rows"
    beOrphanDisks="$rows"
}
# The exact, case-insensitive system-loader paths eligible for the extension.
# Generic fallback paths and arbitrary files under EFI are not system loaders.
beKnownSystemLoader() {
    local loader="" path="${bePath//\\//}"
    local -a loaders=(
        '/efi/microsoft/boot/bootmgfw.efi'
        '/efi/ubuntu/shimx64.efi' '/efi/ubuntu/grubx64.efi'
        '/efi/debian/shimx64.efi' '/efi/debian/grubx64.efi'
        '/efi/fedora/shimx64.efi' '/efi/fedora/grubx64.efi'
        '/efi/redhat/shimx64.efi' '/efi/redhat/grubx64.efi'
        '/efi/rocky/shimx64.efi' '/efi/rocky/grubx64.efi'
        '/efi/almalinux/shimx64.efi' '/efi/almalinux/grubx64.efi'
        '/efi/opensuse/shim.efi' '/efi/opensuse/grubx64.efi'
        '/efi/sles/shim.efi' '/efi/sles/grubx64.efi'
    )
    for loader in "${loaders[@]}"; do
        [[ ${path,,} == "$loader" ]] && return 0
    done
    return 1
}
# Decides about one entry. The first rule that matches wins. Sets beReason, and
# returns 0 when the entry goes and 1 when it stays.
#
# $1 is the number. beHexOf[$1] holds the entry.
beJudge() {
    local node="" result=0 unknown=0
    beReason="FOS cannot read it"
    [[ -n ${beHexOf[$1]} ]] && beParseEntry "${beHexOf[$1]}" || return 1
    beLabels[$1]="$beLabel"
    # Active (0x1), not hidden (0x8), category 0 (0x1f00): the last-entry rule.
    (((beAttrs & 0x1f09) == 1)) && beBootable[$1]=1
    beReason="it does not start from a disk partition"
    ((beDiskNodes > 0)) || return 1
    beReason="it starts from a USB or network device"
    ((beForeign == 0)) || return 1
    beReason="its device path has a form that FOS does not check"
    ((beOdd == 0)) || return 1
    beReason="its partition has no GPT ID"
    ((beGpt == 1)) || return 1
    beReason="it names no boot file"
    [[ -n $beFileHex ]] || return 1
    beReason="FOS cannot read the name of its boot file"
    beParsePath || return 1
    beReason="it is turned off"
    ((beAttrs & 0x1)) || return 1
    beReason="it is a firmware entry"
    (((beAttrs & 0x1f08) == 0)) || return 1
    beReason="the next start uses it"
    [[ $1 != "$beNext" ]] || return 1
    beReason="this start used it"
    [[ $1 != "$beCurrent" ]] || return 1
    beReason="FOS cannot read the partitions of another disk"
    ((beOthersKnown == 1)) || return 1
    beReason="its partition is on another disk"
    [[ -z ${beOtherIds[$beEntryId]} ]] || return 1
    if [[ -n ${beNewIds[$beEntryId]} ]]; then
        # Two target disks can have the ID. The file must be missing on each.
        for node in ${beNewIds[$beEntryId]}; do
            beFileOn "$node"
            result=$?
            beReason="its boot file is on the disk"
            [[ $result -ne 0 ]] || return 1
            [[ $result -eq 1 ]] || unknown=1
        done
        beReason="FOS cannot read its partition"
        [[ $unknown -eq 0 ]] || return 1
        beReason="its boot file $bePath is not on the disk"
        return 0
    fi
    beReason="its partition is gone from the disk"
    [[ -z ${beOldIds[$beEntryId]} ]] || return 0
    beReason="FOS could not read the disk before the deploy"
    ((${#beUnreadDisks[@]} == 0)) || return 1
    beReason="its partition was not on this disk before the deploy"
    [[ ${cleanorphanedbootentries-} == 1 ]] || return 1
    beReason="it is not a known system loader with a short GPT device path"
    ((beShortHd == 1)) && beKnownSystemLoader || return 1
    case "${beLabel,,}" in
        *recover*|*diagnostic*|*oem*|*pxe*|*usb*)
            beReason="it has a protected boot label"
            return 1 ;;
    esac
    beReason="$beOrphanReason"
    [[ -n $beOrphanDisks ]] || return 1
    beReason="its partition ID is not valid"
    beIsId "$beEntryId" || return 1
    beReason="its partition is on a connected disk"
    [[ -z ${beOrphanIds[$beId]} ]] || return 1
    beOrphans[$1]=1
    beReason="its known system loader references a partition on no connected disk"
    return 0
}
# Returns 0 when the entry $1 still holds the bytes that the decision used.
beUnchanged() {
    beReadVar "Boot$1" && [[ $beHex == "${beHexOf[$1]}" ]]
}
# Prints the kept entries, then one " * UEFI boot entries: nothing removed" line.
beNothing() {
    local num=""
    for num in "${beNums[@]}"; do
        [[ -n ${beKept[$num]} ]] && beSayEntry "Kept" "$num" "${beKept[$num]}"
    done
    beSay " * UEFI boot entries: nothing removed. $1"
}
# Tests that a check is possible, runs it and reports. beCleanBootEntries runs it
# in a new bash.
beCheckAndReport() {
    local efiVars=0
    local -a beLines=() beNums=() candidates=() beOrder=() bePathParts=() beTableIds=()
    local -A beNewIds=() beOtherIds=() beHexOf=() beLabels=() beBootable=()
    local -A beKept=() beGone=() beLeft=() beMountFailed=() beFullRead=() beStale=()
    local -A beOrphanIds=() beOrphans=()
    local beOrphanDisks="" beOrphanReason=""
    local beMounted="" beNext="" beCurrent="" beOthersKnown=0
    sbEnsureEfiVars
    efiVars=$?
    if [[ $efiVars -eq 1 ]]; then
        beSay " * UEFI boot entries: not checked. This computer did not start in UEFI mode"
        return
    fi
    if [[ $beSnapshotRan != 1 ]]; then
        beSay " * UEFI boot entries: not checked. FOS has no record of the disk before the deploy"
        beReport
        return
    fi
    # The same test of nombr as fog.download, which skips the table on it.
    if [[ $imgPartitionType != all || $nombr -eq 1 ]]; then
        beSay " * UEFI boot entries: not checked. This deploy did not write the whole image"
        return
    fi
    if [[ $efiVars -ne 0 ]]; then
        beSay " * UEFI boot entries: not checked. FOS cannot read the firmware variables"
        beReport
        return
    fi
    beSay " * Checking the UEFI boot entries"
    beCheckEntries
    beReport
}
# Decides, removes and prints. It uses the variables of beCheckAndReport.
beCheckEntries() {
    local disk="" entry="" file="" num="" order="" new="" notRemoved="" i=0 left=0 stale=""
    local orphanDisks=""
    for disk in "${beDisks[@]}"; do
        stale=""
        if [[ $imgType == dd ]]; then
            # A raw image brings its own table, and nothing has told the kernel.
            # Not runPartprobe: it ends the task on a failure.
            udevadm settle >/dev/null 2>&1
            # It fails when a partition of the disk is in use.
            blockdev --rereadpt "$disk" >/dev/null 2>&1 || stale=1
        fi
        beReadTable "$disk"
        if [[ $beTableState != read ]]; then
            beNothing "FOS cannot read the partition table of $disk"
            return
        fi
        for entry in "${beTableIds[@]}"; do
            beNewIds[${entry%% *}]+=" ${entry#* }"
            [[ -z $stale ]] || beStale[${entry#* }]=1
        done
    done
    beReadOtherDisks
    if [[ ${cleanorphanedbootentries-} == 1 ]]; then
        beReadOrphanDisks || :
    fi
    beReadVar BootOrder
    order="$beHex"
    if ! { beParseOrder "$order" &&
        beReadPointer BootNext && beNext="$beNamed" &&
        beReadPointer BootCurrent && beCurrent="$beNamed"; }; then
        beNothing "FOS cannot read the boot order"
        return
    fi

    # The decision, in number order.
    for file in "$sbEfiVarDir"/Boot[0-9A-F][0-9A-F][0-9A-F][0-9A-F]-"$sbEfiGlobalGuid"; do
        [[ -e $file ]] || continue
        num="${file##*/Boot}"
        num="${num:0:4}"
        beNums+=("$num")
        beReadVar "Boot$num"
        beHexOf[$num]="$beHex"
        if beJudge "$num"; then
            beGone[$num]="$beReason"
        else
            beKept[$num]="$beReason"
        fi
    done
    beUnmount
    if ((${#beOrphans[@]} > 0)); then
        orphanDisks="$beOrphanDisks"
        if ! { beReadOrphanDisks && [[ $beOrphanDisks == "$orphanDisks" ]] &&
            beReadPointer BootNext && [[ $beNamed == "$beNext" ]] &&
            beReadPointer BootCurrent && [[ $beNamed == "$beCurrent" ]]; }; then
            for num in "${!beOrphans[@]}"; do
                unset "beGone[$num]"
                beKept[$num]="the connected disks or boot pointers changed during the check"
            done
        fi
    fi

    # Read each candidate again before anything is written.
    for num in "${beNums[@]}"; do
        [[ -n ${beGone[$num]} ]] || continue
        if beUnchanged "$num"; then
            candidates+=("$num")
        else
            unset "beGone[$num]"
            beKept[$num]="it changed during the check"
        fi
    done
    if ((${#candidates[@]} > 0)); then
        # The new order: the old one without the removed numbers. A number that
        # has no variable stays.
        new="${order:0:8}"
        left=0
        for ((i = 0; i < ${#beOrder[@]}; i++)); do
            num="${beOrder[i]}"
            [[ -z ${beGone[$num]} ]] || continue
            new+="${order:8+i*4:4}"
            # The last-entry rule: one entry must remain that the firmware can
            # start. PXE counts.
            [[ $left -eq 0 && -n ${beBootable[$num]} ]] && beUnchanged "$num" && left=1
        done
        if [[ $left -eq 0 ]]; then
            for num in "${candidates[@]}"; do
                unset "beGone[$num]"
                beKept[$num]="no other entry would remain in the boot order"
            done
            candidates=()
        else
            # The last step before the write.
            beReadVar BootOrder
            if [[ $beHex != "$order" ]]; then
                beNothing "The boot order changed during the check"
                return
            fi
            if [[ $new != "$order" ]]; then
                beWriteVar BootOrder "$new"
                # The read-back decides, not the exit status of dd.
                beReadVar BootOrder
                if [[ $beHex == "$order" ]]; then
                    beNothing "The firmware did not accept the new boot order"
                    return
                elif [[ $beHex != "$new" ]]; then
                    beWriteVar BootOrder "$order"
                    beReadVar BootOrder
                    if [[ $beHex == "$order" ]]; then
                        beNothing "The firmware stored a wrong boot order. FOS put the old one back"
                    else
                        beNothing "The firmware stored a wrong boot order, and FOS could not put the old one back. Check the boot order in the firmware setup"
                    fi
                    return
                fi
            fi
        fi
    fi

    # The order no longer holds the dead entries, so now their variables go.
    for num in "${candidates[@]}"; do
        file="$sbEfiVarDir/Boot$num-$sbEfiGlobalGuid"
        if ! beUnchanged "$num"; then
            beLeft[$num]="it changed during the check. It is no longer in the boot order"
        else
            rm -f "$file" >/dev/null 2>&1
            [[ -e $file ]] && beLeft[$num]="the firmware refused. It is no longer in the boot order"
        fi
    done

    for num in "${beNums[@]}"; do
        if [[ -n ${beLeft[$num]} ]]; then
            beSayEntry "Not removed" "$num" "${beLeft[$num]}"
        elif [[ -n ${beGone[$num]} ]]; then
            beSayEntry "Removed" "$num" "${beGone[$num]}"
        else
            beSayEntry "Kept" "$num" "${beKept[$num]}"
        fi
    done
    ((${#beLeft[@]} > 0)) && notRemoved=", ${#beLeft[@]} not removed"
    beSay " * UEFI boot entries: $((${#beGone[@]} - ${#beLeft[@]})) removed, ${#beKept[@]} kept$notRemoved"
}
# Removes the boot entries that this deploy left dead, prints the result and
# sends it to the task log. Always returns 0.
#
# The check runs in a new bash. A post-download script runs in the caller's
# shell, and a subshell inherits what it left there: a readonly variable, a
# function named ls, noglob, IFS. "readonly name=x" makes "local name" fail, and
# a loop that never ran would then look like proof. The new bash gets the
# library and the state below. It still sees exported variables, but with -p it
# takes no function and no shell option from the environment.
beCleanBootEntries() {
    # In a subshell, so a readonly beState ends only the cleanup.
    (
        # A name that is not set prints an error, and stays unset there too.
        beState=$(
            declare -p beSnapshotRan beDisks beUnreadDisks beOldIds \
                imgType imgPartitionType nombr web mac sysuuid fogtoken \
                fogtaskid isdebug mode cleanorphanedbootentries 2>/dev/null
            declare -f mdMembers serverTransport reportToServer reportTokenField taskIdField
        ) || :
        LC_ALL=C bash -p -c ". /usr/share/fog/lib/bootentry-funcs.sh
$beState
beCheckAndReport" "$0"
    ) || :
    return 0
}
