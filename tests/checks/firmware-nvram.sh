#!/bin/bash
# Real FOS staging and cleanup code against disposable ESP and efivarfs fixtures.
set -euo pipefail
exec 3>&2

root=$(cd "$(dirname "$0")/../.." && pwd)
lib="$root/Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"
. "$lib/fwupd-funcs.sh"
. "$lib/fwupd-nvram.sh"
scratch=$(mktemp -d)
finish() {
    local rc=$?
    if [[ $rc != 0 && -f $lvfs/install.log ]]; then
        cat "$lvfs/install.log" >&3
    fi
    rm -rf -- "$scratch"
}
trap finish EXIT
sbEfiVarDir="$scratch/vars"
FWUPD_UEFI_ESP_PATH="$scratch/esp"
fwNvramAssets="$scratch/assets"
lvfs="$scratch/ram"
mkdir -p "$sbEfiVarDir" "$FWUPD_UEFI_ESP_PATH" "$lvfs" "$fwNvramAssets"
export fwmaintenance=update
fwRecoveryProtocol=1
web=https://fog.example/fog/
mac=02:00:00:00:24:01
fogtoken=$(printf 'a%.0s' {1..64})
fwNvramDirect=1
fwNvramScope 42
partFixture="$scratch/block/disk/esp"
mkdir -p "$partFixture" "$partFixture/../queue"
ln -s "$partFixture" "$scratch/block/8:1"
printf '1\n' > "$partFixture/partition"
printf '2048\n' > "$partFixture/start"
printf '65536\n' > "$partFixture/size"
printf '4096\n' > "$partFixture/../queue/logical_block_size"
lsblk() { printf '8:1\n'; }
blkid() { printf 'ID_PART_ENTRY_UUID=70c2cbbe-d898-4c0b-aa03-a0fb82a8640b\n'; }
fwNvramGeometry=$(fwNvramEspGeometry /dev/example "$scratch/block")
[[ $fwNvramGeometry == 70c2cbbe-d898-4c0b-aa03-a0fb82a8640b,1,256,8192 ]]
printf '2049\n' > "$partFixture/start"
if fwNvramEspGeometry /dev/example "$scratch/block"; then exit 1; fi

device=$(printf 'c%.0s' {1..40})
sha=$(printf 'b%.0s' {1..64})
cap=fwupd-1c842681-4a14-42bf-9b74-4babda850a12.cap
fixtureOrder="$sbEfiVarDir/BootOrder-$fwNvramGlobal"
fixtureNext="$sbEfiVarDir/BootNext-$fwNvramGlobal"
fixtureBoot="$sbEfiVarDir/Boot0009-$fwNvramGlobal"
foreign="$sbEfiVarDir/Boot0001-$fwNvramGlobal"
info="$sbEfiVarDir/${cap%.cap}-0-$fwNvramVendor"
previous="$sbEfiVarDir/fwupd-other-0-$fwNvramVendor"
dir="$FWUPD_UEFI_ESP_PATH/$fwNvramRelative"
printf '\7\0\0\0\1\0' > "$fixtureOrder"
cp "$fixtureOrder" "$scratch/original-order"
printf 'unrelated EFI entry' > "$foreign"
printf 'unrelated update state' > "$previous"
mkdir -p "$FWUPD_UEFI_ESP_PATH/EFI/Microsoft"
printf 'installed boot files' > "$FWUPD_UEFI_ESP_PATH/EFI/Microsoft/test.efi"

urlEncode() { printf '%s' "$1"; }
firmwareMaintenanceProof() { printf '&fogtoken=%s' "$fogtoken"; }
dots() { :; }
debugPause() { :; }
chattr() { :; }
fog.curl() {
    local request
    request=$(cat)
    [[ $request == *'&delivery=nvram&fogtoken='* && $1 == --strict ]] || return 1
    printf '%s' "$grantCode"
}
efiPath() {
    printf '\\EFI\\fog-fwupd\\%s\\%s' "$fwNvramScopeHash" "$1" | \
        python3 -c 'import sys; sys.stdout.buffer.write(sys.stdin.read().encode("utf-16-le"))'
}
timeout() {
    [[ $* == *'fwupdtool install'* && $* != *--force* ]] || return 1
    [[ $FWUPD_FOS_ONESHOT == "$fwNvramTransaction" && $FWUPD_FOS_DIRECT_DB == 1 ]] || return 1
    echo "$device" >> "$scratch/writes"
    mkdir -p "$dir/fw"
    printf 'capsule' > "$dir/fw/$cap"
    printf 'signed helper' > "$dir/fwupdx64.efi"
    printf '\7\0\0\0' > "$info"
    efiPath "fw\\$cap" >> "$info"
    printf '\7\0\0\0\1\0\0\0\0\0' > "$fixtureBoot"
    printf 'FOG Firmware Maintenance\0' | \
        python3 -c 'import sys; sys.stdout.buffer.write(sys.stdin.read().encode("utf-16-le"))' >> "$fixtureBoot"
    efiPath fwupdx64.efi >> "$fixtureBoot"
    printf '\7\0\0\0\11\0' > "$fixtureNext"
    return "$stageRc"
}

installCapsule() {
    printf 'cab contents' > "$lvfs/test.cab"
    fwInstall "$lvfs/test.cab" "$device" "$sha" '2.0' nvram || return $?
}
grantCode=404 stageRc=0
installCapsule
[[ $fwInstallRc == 1 && ! -e $scratch/writes && ! -e $dir ]]

grantCode=204
installCapsule
[[ $fwInstallRc == 0 && -f $fixtureBoot && -f $fixtureNext && -f $info ]]
cmp "$fixtureOrder" "$scratch/original-order"

# UEFI consumes BootNext. An unrelated one-time selection on the next boot
# stays intact, and the original verification path does not install firmware.
printf '\7\0\0\0\1\0' > "$fixtureNext"
fwNvramScope 43
fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
[[ -f $fixtureBoot && -f $info && -d $dir ]]
fwNvramScope 42
fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
[[ ! -e $fixtureBoot && ! -e $info && ! -e $dir ]]
[[ $(od -An -tx2 -j4 "$fixtureNext" | tr -d '[:space:]') == 0001 ]]
[[ -f $foreign && -f $previous && -f $FWUPD_UEFI_ESP_PATH/EFI/Microsoft/test.efi ]]
cmp "$fixtureOrder" "$scratch/original-order"

# A spent grant cannot run fwupd again even after the artifacts were removed.
grantCode=404
installCapsule
[[ $fwInstallRc == 1 && $(wc -l < "$scratch/writes") == 1 ]]

# A partial failure rolls back FOS-owned BootNext, update-info and files.
rm -- "$fixtureNext"
grantCode=204 stageRc=7
installCapsule
[[ $fwInstallRc == 7 && ! -e $fixtureBoot && ! -e $info && ! -e $dir && ! -e $fixtureNext ]]
[[ $(wc -l < "$scratch/writes") == 2 && -f $foreign && -f $previous ]]
cmp "$fixtureOrder" "$scratch/original-order"
printf 'PASS: NVRAM grant, handoff, replay, and scoped recovery\n'
