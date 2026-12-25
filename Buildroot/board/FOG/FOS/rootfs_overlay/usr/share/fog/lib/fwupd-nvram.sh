#!/bin/bash
# Native fwupd owns staging and BootNext. FOS owns the task's private ESP scope
# and removes only artifacts that identify that scope.
fwNvramGlobal=8be4df61-93ca-11d2-aa0d-00e098032b8c
fwNvramVendor=0abba7dc-e516-4167-bbf5-4d9d1c739416

fwNvramScope() {
    local task=$1
    [[ $task =~ ^[1-9][0-9]{0,18}$ && $web == https://* ]] || return 1
    fwNvramTransaction="$web|${mac,,}|$task"
    fwNvramScopeHash=$(printf '%s' "$fwNvramTransaction" | sha256sum) || return 1
    fwNvramScopeHash=${fwNvramScopeHash%% *}
    fwNvramRelative="EFI/fog-fwupd/$fwNvramScopeHash"
}

fwNvramAsset() {
    fog.curl --strict --proto '=https' --fail --silent --show-error \
        --max-time 30 --max-filesize 2097152 -o "$2" "${web}$1" && [[ -s $2 ]]
}

# Kernel start/size are in 512-byte sectors. UEFI's hard-drive device
# path uses the parent disk's logical sectors, including for 4Kn devices.
fwNvramEspGeometry() {
    local dev=$1 sysfs="${2:-/sys/dev/block}" mm part uuid number start size logical ratio
    mm=$(lsblk -dnro MAJ:MIN -- "$dev") || return 1
    [[ $mm =~ ^[0-9]+:[0-9]+$ ]] || return 1
    part=$(readlink -f -- "$sysfs/$mm") || return 1
    uuid=$(blkid -po udev "$dev" | awk -F= '$1 == "ID_PART_ENTRY_UUID" {print tolower($2)}')
    [[ $uuid =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ &&
        $uuid != 00000000-0000-0000-0000-000000000000 ]] || return 1
    read -r number < "$part/partition" && read -r start < "$part/start" &&
        read -r size < "$part/size" && read -r logical < "$part/../queue/logical_block_size" || return 1
    [[ $number =~ ^[1-9][0-9]{0,8}$ && $start =~ ^[1-9][0-9]{0,17}$ &&
        $size =~ ^[1-9][0-9]{0,17}$ && $logical =~ ^[1-9][0-9]{2,6}$ ]] || return 1
    (( logical >= 512 && logical % 512 == 0 )) || return 1
    ratio=$((logical / 512))
    (( start % ratio == 0 && size % ratio == 0 )) || return 1
    printf '%s,%s,%s,%s\n' "$uuid" "$number" "$((start / ratio))" "$((size / ratio))"
}

# Prepare RAM-only assets before scanning, so native fwupd can report updates.
fwNvramPrepare() {
    fwNvramWhy="the server did not advertise NVRAM maintenance"
    fwNvramScope "${fwNvramTask-}" || return 1
    fwNvramWhy="the mounted GPT ESP's partition metadata could not be established"
    fwNvramGeometry=$(fwNvramEspGeometry "$1") || return 1
    fwNvramWhy="native NVRAM maintenance requires x64 UEFI and enforcing Secure Boot"
    [[ $(uname -m) == x86_64 && $(sbPlatformBits) == 64 && $(sbState strict) == enforcing ]] || return 1
    fwNvramWhy="the FOS fwupd build lacks scoped NVRAM staging"
    local metadata
    metadata=$(timeout 60 fwupdtool get-report-metadata 2>/dev/null) || return 1
    grep -Eq '^[[:space:]]*FosNvramTransactionScope:[[:space:]]+1$' <<<"$metadata" || return 1

    fwNvramWhy="the FOG server's signed EFI helper or trust anchor could not be fetched"
    fwNvramAssets=$(mktemp -d "$lvfs/nvram.XXXXXXXX") || return 1
    fwNvramAsset service/ipxe/firmware/fwupdx64.efi "$fwNvramAssets/fwupdx64.efi.signed" &&
        fwNvramAsset service/secureboot/MOK.der "$fwNvramAssets/anchor.der" || return 1
    fwNvramWhy="the FOG signing anchor is absent from firmware db and MOK"
    fwNvramDirect=0
    if sbCertInDb "$fwNvramAssets/anchor.der"; then
        fwNvramDirect=1
    elif sbCertTrusted "$fwNvramAssets/anchor.der"; then
        fwNvramWhy="the FOG server's signed iPXE shim could not be fetched"
        fwNvramAsset service/secureboot/snponly-shimx64.efi "$fwNvramAssets/shimx64.efi.signed" || return 1
    else
        return 1
    fi
    fwNvramWhy=""
}

# efivarfs exposes a four-byte attribute header. Convert EFI paths as ASCII
# UTF-16LE so matching does not depend on the presence of GNU strings.
fwNvramHex() {
    local bytes
    bytes=$(od -An -v -tx1 "$@") || return 1
    tr -d '[:space:]' <<<"$bytes"
}

fwNvramUtf16Hex() {
    od -An -v -tx1 | tr -d '[:space:]' | sed 's/../&00/g'
}

fwNvramPathHex() {
    printf '\\EFI\\fog-fwupd\\%s\\' "$fwNvramScopeHash" | fwNvramUtf16Hex
}

fwNvramBootEntry() {
    local file contents prefix description
    prefix=$(fwNvramPathHex)
    description=$(printf 'FOG Firmware Maintenance\0' | fwNvramUtf16Hex)
    fwNvramEntry=""
    for file in "$sbEfiVarDir"/Boot[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]-"$fwNvramGlobal"; do
        [[ -e $file ]] || continue
        contents=$(fwNvramHex "$file") || return 1
        # The description starts after the EFI load option's six-byte header.
        [[ $contents == ????????????????????"$description"*"$prefix"* ]] || continue
        [[ -z $fwNvramEntry ]] || return 1
        fwNvramEntry=$file
    done
}

fwNvramUpdateVars() {
    local file contents prefix
    prefix=$(fwNvramPathHex)
    for file in "$sbEfiVarDir"/fwupd-*-"$fwNvramVendor"; do
        [[ -e $file ]] || continue
        contents=$(fwNvramHex "$file") || return 1
        [[ $contents != *"$prefix"* ]] || printf '%s\n' "$file"
    done
}

fwNvramDropVar() {
    [[ -e $1 ]] || return 0
    chattr -i "$1" 2>/dev/null || :
    rm -f -- "$1"
}

fwNvramCleanup() {
    local esp=$1 dir="$1/$fwNvramRelative" name index order next file
    local nextPath="$sbEfiVarDir/BootNext-$fwNvramGlobal"
    fwNvramBootEntry || return 1
    if [[ -n $fwNvramEntry ]]; then
        name=${fwNvramEntry##*/}
        index=${name:4:4}
        order=$(od -An -v -tx2 -j4 "$sbEfiVarDir/BootOrder-$fwNvramGlobal") || return 1
        [[ ! " $order " =~ (^|[[:space:]])${index,,}([[:space:]]|$) ]] || return 1
        if [[ -e $nextPath ]]; then
            next=$(od -An -tx2 -j4 "$nextPath") || return 1
            next=${next//[[:space:]]/}
            if [[ $next == "${index,,}" ]]; then
                fwNvramDropVar "$nextPath" || return 1
            fi
        fi
        fwNvramDropVar "$fwNvramEntry" || return 1
    fi
    local owned
    owned=$(fwNvramUpdateVars) || return 1
    while IFS= read -r file; do
        [[ -n $file ]] || continue
        fwNvramDropVar "$file" || return 1
    done <<< "$owned"
    [[ -d $dir ]] || return 0
    for file in "$dir/fw/"*.cap; do
        [[ -e $file ]] || continue
        [[ ${file##*/} =~ ^fwupd-[0-9a-fA-F-]{36}\.cap$ ]] || return 1
        rm -- "$file" || return 1
    done
    if [[ -d $dir/fw ]]; then
        rmdir -- "$dir/fw" || return 1
    fi
    rm -f -- "$dir/fwupdx64.efi" "$dir/shimx64.efi" "$dir/shimfwupdx64.efi" || return 1
    rmdir -- "$dir" || return 1
    rmdir -- "$esp/EFI/fog-fwupd" 2>/dev/null || :
}

fwNvramStage() {
    local esp=$FWUPD_UEFI_ESP_PATH cab=$1 device=$2 rc order before next name
    local dir="$FWUPD_UEFI_ESP_PATH/$fwNvramRelative" caps
    local orderPath="$sbEfiVarDir/BootOrder-$fwNvramGlobal"
    local nextPath="$sbEfiVarDir/BootNext-$fwNvramGlobal"
    [[ ! -e $nextPath && ! -e $dir ]] || { echo "An EFI handoff or the task ESP directory already exists"; return 1; }
    before=$(fwNvramHex "$orderPath") || return 1
    mkdir -p -- "${dir%/*}" && mkdir -- "$dir" || return 1
    # Keep the existing fwupd prompts suppressed, without --force.
    FWUPD_FOS_ONESHOT=$fwNvramTransaction FWUPD_FOS_DIRECT_DB=$fwNvramDirect \
        FWUPD_FOS_ESP_GEOMETRY=$fwNvramGeometry FWUPD_EFIAPPDIR=$fwNvramAssets timeout 1800 fwupdtool install "$cab" "$device" \
        --no-safety-check --no-reboot-check < /dev/null
    rc=$?
    if [[ $rc == 0 ]]; then
        caps=$(fwNvramUpdateVars) || caps=""
        order=$(fwNvramHex "$orderPath")
        if [[ -n $caps && -s $dir/fwupdx64.efi && $order == "$before" && -e $nextPath ]] &&
            fwNvramBootEntry && [[ -n $fwNvramEntry ]]; then
            next=$(od -An -tx2 -j4 "$nextPath" | tr -d '[:space:]')
            name=${fwNvramEntry##*/}
            name=${name:4:4}
            if [[ $next == "${name,,}" ]]; then
                sync
                return 0
            fi
        fi
        echo "fwupd did not leave a task-owned one-time EFI handoff"
        rc=1
    fi
    if ! fwNvramCleanup "$esp"; then
        echo "EFI artifacts need recovery before this task can finish"
        fwNvramUnresolved=1
    fi
    return "$rc"
}

fwNvramVerify() {
    local task=$1 esp rc=0
    local -a esps
    fwNvramScope "$task" && sbEnsureEfiVars || return 1
    mapfile -t esps < <(fwFindEsps)
    [[ ${#esps[@]} == 1 ]] || return 1
    esp=$(mktemp -d /tmp/fog-nvram-esp.XXXXXXXX) || return 1
    if ! mount -t vfat -o rw "${esps[0]}" "$esp"; then
        rmdir -- "$esp"
        return 1
    fi
    fwNvramCleanup "$esp" || rc=1
    sync
    umount "$esp" || return 1
    rmdir -- "$esp" || return 1
    return "$rc"
}
