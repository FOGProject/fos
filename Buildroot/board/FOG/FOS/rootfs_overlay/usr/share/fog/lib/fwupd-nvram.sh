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

# Returns 0 when one Authenticode signature of PE file $1 is by the certificate
# $2 (DER), or by a certificate that it issued, and names the hash of this very
# file. The firmware does the same check, but only at the next start: a refused
# helper then leaves the capsule unused after the write grant is gone.
fwNvramSigned() {
    local dir hash sig rc=1
    dir=$(mktemp -d "$lvfs/sig.XXXXXXXX") || return 1
    if hash=$(fwAuthenticodeHash "$1") && [[ -n $hash ]] && fwPeSignatures "$1" "$dir" &&
        openssl x509 -inform DER -in "$2" -out "$dir/anchor.pem" > /dev/null 2>&1; then
        for sig in "$dir"/sig*.p7; do
            [[ -e $sig ]] || continue
            # The signed content (SpcIndirectDataContent) ends with the file hash.
            if openssl smime -verify -inform DER -in "$sig" -CAfile "$dir/anchor.pem" -no-CApath -no-CAstore \
                -partial_chain -no_check_time -purpose any -out "$dir/content" > /dev/null 2>&1 &&
                [[ $(tail -c 32 "$dir/content" | od -An -v -tx1 | tr -d '[:space:]') == "$hash" ]]; then
                rc=0
                break
            fi
        done
    fi
    rm -rf -- "$dir"
    return "$rc"
}

# Only hardware that completed a physical, capsule-free BootNext test may use
# fwupd's exception to its modify-bootorder refusal. Match all three DMI
# attributes exactly; a BIOS change requires a new qualification.
fwNvramDmiValue() {
    cat "/sys/class/dmi/id/$1" 2>/dev/null
}

fwNvramBootNextTested() {
    local vendor product model bios
    vendor=$(fwNvramDmiValue sys_vendor) || return 1
    product=$(fwNvramDmiValue product_name) || return 1
    model=$(fwNvramDmiValue product_version) || return 1
    bios=$(fwNvramDmiValue bios_version) || return 1
    [[ $vendor == LENOVO ]] || return 1
    case "${product:0:4}|$model|$bios" in
        '20QN|ThinkPad P53|N2NET65W (2.00 )'|\
        '11T3|ThinkCentre M70q Gen 3|M43KT32A'|\
        '11T3|ThinkCentre M70q Gen 3|M43KT33A') return 0 ;;
        *) return 1 ;;
    esac
}

# Prepare RAM-only assets before scanning, so native fwupd can report updates.
fwNvramPrepare() {
    fwNvramWhy="the server did not advertise NVRAM maintenance"
    fwNvramScope "${fwNvramTask-}" || return 1
    fwNvramWhy="native NVRAM maintenance requires x64 UEFI and enforcing Secure Boot"
    [[ $(uname -m) == x86_64 && $(sbPlatformBits) == 64 && $(sbState strict) == enforcing ]] || return 1
    fwNvramWhy="the FOS fwupd build lacks scoped NVRAM staging"
    local metadata
    metadata=$(timeout 60 fwupdtool get-report-metadata 2>/dev/null) || return 1
    grep -Eq '^[[:space:]]*FosNvramTransactionScope:[[:space:]]+1$' <<<"$metadata" || return 1
    # Another build ignores FWUPD_FOS_CHECK_ONLY, and would stage before the grant.
    grep -Eq '^[[:space:]]*FosNvramCheckOnly:[[:space:]]+1$' <<<"$metadata" || return 1

    fwNvramWhy="the FOG server's signed EFI helper or trust anchor could not be fetched"
    fwNvramAssets=$(mktemp -d "$lvfs/nvram.XXXXXXXX") || return 1
    fwNvramAsset service/ipxe/firmware/fwupdx64.efi "$fwNvramAssets/fwupdx64.efi.signed" &&
        fwNvramAsset service/secureboot/MOK.der "$fwNvramAssets/anchor.der" || return 1
    fwNvramWhy="the EFI helper on the FOG server is not signed by the server's own key. Run the FOG installer again to sign it"
    fwNvramSigned "$fwNvramAssets/fwupdx64.efi.signed" "$fwNvramAssets/anchor.der" || return 1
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

# Sets fwNvramEntry to the boot entry of this scope. Sets fwNvramForeign to an
# entry with our description and an EFI\fog-fwupd path of another scope. Returns
# 1, and says why, when it cannot tell which entry is ours.
fwNvramBootEntry() {
    local file contents prefix description base name other
    prefix=$(fwNvramPathHex)
    base=$(printf '\\EFI\\fog-fwupd\\' | fwNvramUtf16Hex)
    description=$(printf 'FOG Firmware Maintenance\0' | fwNvramUtf16Hex)
    fwNvramEntry=""
    fwNvramForeign=""
    for file in "$sbEfiVarDir"/Boot[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]-"$fwNvramGlobal"; do
        [[ -e $file ]] || continue
        name=${file##*/}
        contents=$(fwNvramHex "$file") || { fwNvramSay "FOS could not read the EFI variable ${name%%-*}."; return 1; }
        # The description starts after the EFI load option's six-byte header.
        [[ $contents == ????????????????????"$description"*"$base"* ]] || continue
        if [[ $contents != *"$prefix"* ]]; then
            fwNvramForeign=$file
            continue
        fi
        if [[ -n $fwNvramEntry ]]; then
            other=${fwNvramEntry##*/}
            fwNvramSay "${other%%-*} and ${name%%-*} both start the firmware update of this task, so FOS removed neither."
            return 1
        fi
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

# Write the attributes and the data ($2, as hex) to the variable file $1.
# efivarfs takes both in one write. The read-back decides, not the status of dd.
fwNvramSetVar() {
    local size=$((${#2} / 2)) payload
    payload=$(mktemp) || return 1
    printf '%b' "$(sed 's/../\\x&/g' <<< "$2")" > "$payload"
    # A full /tmp must not send a short value to the firmware.
    if [[ $(stat -c %s "$payload") == "$size" ]]; then
        chattr -i "$1" 2>/dev/null || :
        dd if="$payload" of="$1" bs="$size" count=1 conv=notrunc iflag=fullblock 2>/dev/null || :
    fi
    rm -f -- "$payload"
    [[ $(fwNvramHex "$1") == "$2" ]]
}

# Set fwNvramOrder to BootOrder without the boot number $1 (four hex digits), or
# to nothing when BootOrder does not name it. Returns 1 when BootOrder is not
# readable, or names nothing else: FOS never leaves an empty boot order.
fwNvramOrderWithout() {
    local path="$sbEfiVarDir/BootOrder-$fwNvramGlobal" order new i
    fwNvramOrder=""
    [[ -e $path ]] || return 0
    order=$(fwNvramHex "$path") || return 1
    (( ${#order} >= 12 && ${#order} % 4 == 0 )) || return 1
    new=${order:0:8}
    for ((i = 8; i < ${#order}; i += 4)); do
        [[ ${order:i+2:2}${order:i:2} == "${1,,}" ]] || new+=${order:i:4}
    done
    [[ $new != "$order" ]] || return 0
    (( ${#new} > 8 )) || return 1
    fwNvramOrder=$new
}

# Remove the regular files in $1 whose whole name matches $2. fwupd writes a
# file under a temporary name first (g_file_set_contents: a dot and six
# characters), and a power cut can leave that one. Any other entry refuses
# before a file in $1 is removed.
fwNvramDropFiles() {
    local LC_ALL=C file
    local -a files=()
    for file in "$1"/* "$1"/.[!.]*; do
        [[ -e $file || -L $file ]] || continue
        [[ -f $file && ! -L $file && ${file##*/} =~ ^($2)(\.[A-Z0-9]{6})?$ ]] || return 1
        files+=("$file")
    done
    [[ ${#files[@]} == 0 ]] || rm -f -- "${files[@]}"
}

# The same, and then the empty folder itself.
fwNvramDropDir() {
    [[ -d $1 ]] || return 0
    fwNvramDropFiles "$1" "$2" && rmdir -- "$1"
}

# Say one line on the screen and in the task log.
fwNvramSay() {
    echo " * $1"
    reportToServer warning "$1"
}

# Name what an earlier FOG task left on this computer, before a new one stages.
# $1 is the mounted ESP. FOS removes none of it: that task can still wait for its
# check boot. The server reserves only one network address for each task, so a
# start from another network card, or from another FOG server, can get here while
# it waits, and nothing that the server sends tells FOS so. Sets fwNvramLeft to
# the reason when nothing may be staged now: fwupd refuses any update variable.
fwNvramLeftovers() {
    local file name contents base description
    base=$(printf '\\EFI\\fog-fwupd\\' | fwNvramUtf16Hex)
    description=$(printf 'FOG Firmware Maintenance\0' | fwNvramUtf16Hex)
    local scope="$base((3[0-9]|6[1-6])00){64}5c00"
    local keep="It is from an earlier FOG firmware task. FOS keeps it, because that task can still wait for its check. Finish or cancel that task first."
    fwNvramLeft=""
    for file in "$sbEfiVarDir"/Boot[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]-"$fwNvramGlobal" "$sbEfiVarDir"/fwupd-*-"$fwNvramVendor"; do
        [[ -e $file ]] || continue
        name=${file##*/}
        if ! contents=$(fwNvramHex "$file"); then
            fwNvramLeft="FOS could not read the EFI variable $name"
            fwNvramSay "$fwNvramLeft. Restart this computer and try again."
        elif [[ $name == Boot* && $contents =~ ^.{20}$description.*$scope ]]; then
            name=${name:4:4}
            fwNvramSay "The boot entry Boot$name (FOG Firmware Maintenance) is still on this computer. $keep Then remove it as root in Linux: efibootmgr -b $name -B"
        elif [[ $name == fwupd-* && $contents =~ $scope ]]; then
            fwNvramLeft="the EFI variable $name of an earlier FOG firmware task is still on this computer"
            fwNvramSay "The EFI variable $name is still on this computer. $keep Then remove it as root in Linux: chattr -i $file; rm $file"
        fi
    done
    for file in "$1"/EFI/fog-fwupd/*; do
        [[ ${file##*/} =~ ^[0-9a-f]{64}$ && $file != "$1/$fwNvramRelative" ]] || continue
        fwNvramSay "The folder ${file#"$1/"} is still on the EFI system partition. $keep Then delete the folder."
    done
}

# The update variable is the only record of what the EFI helper did, and the
# cleanup deletes it. Report its status and its time of the attempt first
# (FuStructEfiUpdateInfo in fwupd: the time is at byte 32, the status at 48).
fwNvramReportStatus() {
    local owned file hex when
    owned=$(fwNvramUpdateVars) || { fwNvramSay "FOS could not read the EFI variables of the update (fwupd-*)."; return 1; }
    while IFS= read -r file; do
        [[ -n $file ]] || continue
        hex=$(fwNvramHex "$file") || { fwNvramSay "FOS could not read the EFI variable ${file##*/}."; return 1; }
        when="no time recorded"
        if (( ${#hex} >= 112 )) && [[ ${hex:72:14} != 00000000000000 ]]; then
            printf -v when '%04d-%02d-%02d %02d:%02d:%02d on the firmware clock' \
                "0x${hex:74:2}${hex:72:2}" "0x${hex:76:2}" "0x${hex:78:2}" "0x${hex:80:2}" "0x${hex:82:2}" "0x${hex:84:2}"
        fi
        case ${hex:104:8} in
            01000000) fwNvramSay "Firmware update status 1 ($when): the EFI helper did not give the capsule to the firmware." ;;
            02000000) fwNvramSay "Firmware update status 2 ($when): the EFI helper gave the capsule to the firmware. The installed version shows the result." ;;
            *) fwNvramSay "Firmware update status not known (${hex:104:8}, $when)." ;;
        esac
    done <<< "$owned"
}

# Remove the boot entry, the update variable and the folder of this scope. Each
# stop says its cause, on the screen and in the task log.
fwNvramCleanup() {
    local esp=$1 dir="$1/$fwNvramRelative" name index next file path
    local nextPath="$sbEfiVarDir/BootNext-$fwNvramGlobal"
    fwNvramBootEntry || return 1
    if [[ -n $fwNvramEntry ]]; then
        name=${fwNvramEntry##*/}
        index=${name:4:4}
        # Some firmware adds every new entry to BootOrder. A power cut between
        # two steps never leaves a boot number that names no entry.
        if ! fwNvramOrderWithout "$index"; then
            fwNvramSay "BootOrder is not readable, or names only Boot$index, so FOS did not remove Boot$index."
            return 1
        fi
        if [[ -e $nextPath ]]; then
            next=$(od -An -tx2 -j4 "$nextPath") || { fwNvramSay "FOS could not read the EFI variable BootNext."; return 1; }
            next=${next//[[:space:]]/}
            if [[ $next == "${index,,}" ]]; then
                fwNvramDropVar "$nextPath" || { fwNvramSay "The firmware refused to remove the EFI variable BootNext."; return 1; }
            fi
        fi
        if [[ -n $fwNvramOrder ]]; then
            if ! fwNvramSetVar "$sbEfiVarDir/BootOrder-$fwNvramGlobal" "$fwNvramOrder"; then
                fwNvramSay "The firmware refused to remove Boot$index from BootOrder."
                return 1
            fi
        fi
        fwNvramDropVar "$fwNvramEntry" || { fwNvramSay "The firmware refused to remove Boot$index."; return 1; }
    fi
    local owned
    owned=$(fwNvramUpdateVars) || { fwNvramSay "FOS could not read the EFI variables of the update (fwupd-*)."; return 1; }
    while IFS= read -r file; do
        [[ -n $file ]] || continue
        fwNvramDropVar "$file" || { fwNvramSay "The firmware refused to remove the EFI variable ${file##*/}."; return 1; }
    done <<< "$owned"
    for path in "$esp/EFI" "$esp/EFI/fog-fwupd" "$dir" "$dir/fw"; do
        [[ ! -L $path ]] || { fwNvramSay "${path#"$esp/"} on the EFI system partition is a link, so FOS removed nothing there."; return 1; }
    done
    [[ -d $dir ]] || return 0
    if ! fwNvramDropDir "$dir/fw" 'fwupd-[0-9a-fA-F-]{36}\.cap' ||
        ! fwNvramDropDir "$dir" '(fwupdx64|shimx64|shimfwupdx64)\.efi'; then
        fwNvramSay "FOS could not empty the folder $fwNvramRelative on the EFI system partition. It holds a file that is not from FOG, or it is read-only."
        return 1
    fi
    rmdir -- "$esp/EFI/fog-fwupd" 2>/dev/null || :
}

# Ask fwupd whether it stages CAB file $1 on device $2, before the only write
# grant is used. FWUPD_FOS_CHECK_ONLY does every check of the staging and writes
# nothing. The arguments are the same as in fwNvramStage. The history of this run
# goes to a folder of its own: fwupd records it as an update that waits for a
# reboot. On a refusal, sets fwNvramRefused to the reason and returns 1.
fwNvramCheck() {
    local state rc order log="$lvfs/check.log"
    fwNvramRefused="this computer has no boot order (the EFI variable BootOrder is missing or not readable). Set a boot order in the BIOS setup and try again"
    order=$(fwNvramHex "$sbEfiVarDir/BootOrder-$fwNvramGlobal" 2>/dev/null) || return 1
    (( ${#order} >= 12 )) || return 1
    fwNvramRefused="FOS could not make a temporary folder"
    state=$(mktemp -d "$lvfs/state.XXXXXXXX") || return 1
    unset FWUPD_FOS_BOOTNEXT_TESTED
    fwNvramBootNextTested && export FWUPD_FOS_BOOTNEXT_TESTED=1
    FWUPD_FOS_CHECK_ONLY=1 STATE_DIRECTORY=$state \
        FWUPD_FOS_ONESHOT=$fwNvramTransaction FWUPD_FOS_DIRECT_DB=$fwNvramDirect \
        FWUPD_EFIAPPDIR=$fwNvramAssets timeout 300 fwupdtool install "$1" "$2" \
        --no-safety-check --no-reboot-check < /dev/null > "$log" 2>&1
    rc=$?
    unset FWUPD_FOS_BOOTNEXT_TESTED
    rm -rf -- "$state"
    [[ $rc != 0 ]] || return 0
    fwNvramRefused=$(tail -n 1 "$log")
    fwNvramRefused=${fwNvramRefused//[[:cntrl:]]/}
    [[ $rc != 124 ]] || fwNvramRefused="fwupdtool did not finish the check in 5 minutes"
    [[ -n $fwNvramRefused ]] || fwNvramRefused="fwupd gave no reason (exit $rc)"
    return 1
}

fwNvramStage() {
    local esp=$FWUPD_UEFI_ESP_PATH cab=$1 device=$2 rc order before next name
    local dir="$FWUPD_UEFI_ESP_PATH/$fwNvramRelative" caps
    local orderPath="$sbEfiVarDir/BootOrder-$fwNvramGlobal"
    local nextPath="$sbEfiVarDir/BootNext-$fwNvramGlobal"
    [[ ! -e $nextPath && ! -e $dir ]] || { echo "An EFI handoff or the task ESP directory already exists"; return 1; }
    before=$(fwNvramHex "$orderPath") || return 1
    mkdir -p -- "${dir%/*}" && mkdir -- "$dir" || return 1
    # Without this, fwupd refuses a device that has the restriction, and says why.
    unset FWUPD_FOS_BOOTNEXT_TESTED
    fwNvramBootNextTested && export FWUPD_FOS_BOOTNEXT_TESTED=1
    # No --force. --no-safety-check skips one question only, the one about disk
    # encryption (fwupd 2.0.4, src/fu-tool.c). fwupd asks it again and again when
    # stdin has ended, and FOS checks for BitLocker before this.
    FWUPD_FOS_ONESHOT=$fwNvramTransaction FWUPD_FOS_DIRECT_DB=$fwNvramDirect \
        FWUPD_EFIAPPDIR=$fwNvramAssets timeout 1800 fwupdtool install "$cab" "$device" \
        --no-safety-check --no-reboot-check < /dev/null
    rc=$?
    unset FWUPD_FOS_BOOTNEXT_TESTED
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
    local task=$1 hash=${2-} esp name index next owned rc=0
    local -a esps
    if [[ ! $task =~ ^[1-9][0-9]{0,18}$ || ! $hash =~ ^[0-9a-f]{64}$ ]]; then
        fwNvramSay "The verification boot did not provide a valid NVRAM grant and EFI directory hash for this maintenance task."
        return 1
    fi
    fwNvramScopeHash=$hash
    fwNvramRelative="EFI/fog-fwupd/$hash"
    if ! sbEnsureEfiVars; then
        fwNvramSay "FOS cannot read the EFI variables of this computer. Start FOS in UEFI mode."
        return 1
    fi
    fwNvramBootEntry || return 1
    if [[ -n $fwNvramForeign ]]; then
        name=${fwNvramForeign##*/}
        fwNvramSay "${name%%-*} points to a different FOG EFI directory than the NVRAM grant. FOS did not remove that entry."
    fi
    if [[ -n $fwNvramEntry && -e $sbEfiVarDir/BootNext-$fwNvramGlobal ]]; then
        name=${fwNvramEntry##*/}
        index=${name:4:4}
        next=$(od -An -tx2 -j4 "$sbEfiVarDir/BootNext-$fwNvramGlobal") || { fwNvramSay "FOS could not read the EFI variable BootNext."; return 1; }
        next=${next//[[:space:]]/}
        if [[ $next == "${index,,}" ]]; then
            fwNvramSay "Firmware did not consume this task's BootNext selection; the EFI helper start is unverified."
            rc=1
        fi
    fi
    fwNvramReportStatus || return 1
    mapfile -t esps < <(fwFindEsps)
    if [[ ${#esps[@]} == 0 ]]; then
        fwNvramSay "FOS found no EFI system partition, so it cannot remove the files of the update."
        return 1
    elif [[ ${#esps[@]} != 1 ]]; then
        fwNvramSay "FOS found more than one EFI system partition (${esps[*]}), so it cannot tell which one holds the files of the update."
        return 1
    fi
    esp=$(mktemp -d -t fog-nvram-esp.XXXXXXXX) || { fwNvramSay "FOS could not make a temporary folder."; return 1; }
    if ! mount -t vfat -o rw "${esps[0]}" "$esp"; then
        rmdir -- "$esp"
        fwNvramSay "The EFI system partition ${esps[0]} did not mount."
        return 1
    fi
    # Only the entry of another task, and nothing of this one: this task is clean,
    # or its power was cut before the first write. The readback decides. With
    # something of this task still there, the entry should be there too.
    if [[ -n $fwNvramForeign && -z $fwNvramEntry ]]; then
        owned=$(fwNvramUpdateVars) || owned=unreadable
        if [[ -n $owned || -e $esp/$fwNvramRelative || -L $esp/$fwNvramRelative ]]; then
            fwNvramSay "The boot entry of this task is gone, but its update variable or its folder is still there."
            rc=1
        fi
    fi
    fwNvramCleanup "$esp" || rc=1
    sync
    if ! umount "$esp" || ! rmdir -- "$esp"; then
        fwNvramSay "The EFI system partition ${esps[0]} did not unmount."
        return 1
    fi
    return "$rc"
}
