#!/bin/bash
# Real FOS staging and cleanup code against disposable ESP and efivarfs fixtures.
set -euo pipefail
exec 3>&2

root=$(cd "$(dirname "$0")/../.." && pwd)
lib="$root/Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"
. "$lib/fwupd-funcs.sh"
. "$lib/fwupd-nvram.sh"
scratch=$(mktemp -d) || exit 1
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
dmiVendor=LENOVO
dmiProduct=20QN0006GE
dmiModel='ThinkPad P53'
dmiBios='N2NET65W (2.00 )'
expectedTested=1
fwNvramDmiValue() {
    case $1 in
        sys_vendor) printf '%s\n' "$dmiVendor" ;;
        product_name) printf '%s\n' "$dmiProduct" ;;
        product_version) printf '%s\n' "$dmiModel" ;;
        bios_version) printf '%s\n' "$dmiBios" ;;
        *) return 1 ;;
    esac
}
fwNvramScope 42
stagedHash=$fwNvramScopeHash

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
reportToServer() { echo "$1 $2" >> "$scratch/reports"; }
sbEnsureEfiVars() { :; }
# A regular file keeps its old tail with conv=notrunc. An efivarfs file does not.
dd() {
    [[ -z ${ddFails-} ]] || return 1
    command dd "${@/conv=notrunc/status=none}"
}
fwFindEsps() { echo /dev/fixture; }
mount() { mv "$FWUPD_UEFI_ESP_PATH/EFI" "${@: -1}/"; }
umount() { mv "$1/EFI" "$FWUPD_UEFI_ESP_PATH/"; }
fog.curl() {
    local request
    request=$(cat)
    [[ $request == *"&delivery=nvram&nvramScopeHash=$stagedHash&fogtoken="* && $1 == --strict ]] || return 1
    printf '%s' "$grantCode"
}
efiPath() {
    printf '\\EFI\\fog-fwupd\\%s\\%s' "$fwNvramScopeHash" "$1" | \
        python3 -c 'import sys; sys.stdout.buffer.write(sys.stdin.read().encode("utf-16-le"))'
}
timeout() {
    [[ $* == *'fwupdtool install'* && $* != *--force* ]] || return 1
    [[ $FWUPD_FOS_ONESHOT == "$fwNvramTransaction" && $FWUPD_FOS_DIRECT_DB == 1 ]] || return 1
    if [[ $expectedTested == 1 ]]; then
        [[ ${FWUPD_FOS_BOOTNEXT_TESTED-} == 1 ]] || return 1
    else
        [[ -z ${FWUPD_FOS_BOOTNEXT_TESTED+x} ]] || return 1
        return 95 # patched fwupd retains its modify-bootorder refusal
    fi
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
    [[ $stageRc == 0 ]] || echo 'fixture native staging failure'
    return "$stageRc"
}

installCapsule() {
    printf 'cab contents' > "$lvfs/test.cab"
    fwInstall "$lvfs/test.cab" "$device" "$sha" '2.0' nvram || return $?
}
grantCode=404 stageRc=0
installCapsule
[[ $fwInstallRc == 1 && ! -e $scratch/writes && ! -e $dir ]]

# The physical BootNext exception requires the exact DMI tuple. A stale or
# user-supplied environment value must never enable another device.
grantCode=204
dmiProduct=11T3005SGE dmiModel='ThinkCentre M70q Gen 3' dmiBios=M43KT32A
fwNvramBootNextTested
dmiBios=M43KT33A
fwNvramBootNextTested
# One attribute off is another computer: BIOS, model, machine type, BIOS of another model.
for near in '11T3005SGE|ThinkCentre M70q Gen 3|M43KT33' '11T3005SGE|ThinkCentre M70q Gen 3|M43KT33AA' \
    '11T3005SGE|ThinkCentre M70q Gen 2|M43KT33A' '12T3005SGE|ThinkCentre M70q Gen 3|M43KT33A' \
    '20QN0006GE|ThinkPad P53|M43KT33A'; do
    IFS='|' read -r dmiProduct dmiModel dmiBios <<< "$near"
    if fwNvramBootNextTested; then
        echo "FAIL: $near is on the tested list"
        exit 1
    fi
done
dmiProduct=20QN0006GE dmiModel='ThinkPad P53' dmiBios='N2NET65W (2.00 )'
fwNvramBootNextTested
dmiProduct=11T3005SGE dmiModel='ThinkCentre M70q Gen 3' dmiBios=M43KT34A
expectedTested=0
FWUPD_FOS_BOOTNEXT_TESTED=1
installCapsule
[[ $fwInstallRc != 0 && ! -e $scratch/writes && ! -e $dir ]]
dmiBios=M43KT32A dmiModel='ThinkCentre M70q Gen 2'
FWUPD_FOS_BOOTNEXT_TESTED=true
installCapsule
[[ $fwInstallRc != 0 && ! -e $scratch/writes && ! -e $dir ]]
dmiProduct=12T3005SGE dmiModel='ThinkCentre M70q Gen 3'
installCapsule
[[ $fwInstallRc != 0 && ! -e $scratch/writes && ! -e $dir ]]
unset FWUPD_FOS_BOOTNEXT_TESTED
dmiProduct=20QN0006GE dmiModel='ThinkPad P53' dmiBios='N2NET65W (2.00 )'
expectedTested=1

grantCode=204
installCapsule
[[ $fwInstallRc == 0 && -f $fixtureBoot && -f $fixtureNext && -f $info ]]
grep -Fx 'warning Native NVRAM capsule staged with the task-owned BootNext and unchanged BootOrder.' "$scratch/reports" > /dev/null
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
grep -Fx 'warning Native NVRAM capsule staging failed (exit 7): fixture native staging failure' "$scratch/reports" > /dev/null
[[ $(wc -l < "$scratch/writes") == 2 && -f $foreign && -f $previous ]]
cmp "$fixtureOrder" "$scratch/original-order"

# The state after the reboot: staged, and BootNext is used.
staged() {
    grantCode=204 stageRc=0
    installCapsule
    rm -f -- "$fixtureNext" "$scratch/reports"
}
order() { od -An -v -tx1 "$fixtureOrder" | tr -d '[:space:]'; }
clean() { [[ ! -e $fixtureBoot && ! -e $info && ! -e $dir && -f $foreign && -f $previous ]]; }
refused() { if "$@" > /dev/null 2>&1; then return 1; fi; }

# A firmware that ignores BootNext must be reported as a failed verification,
# even though FOS safely removes its own handoff artifacts.
staged
printf '\7\0\0\0\11\0' > "$fixtureNext"
refused fwNvramVerify 42 "$stagedHash"
clean
grep -F "Firmware did not consume this task's BootNext selection" "$scratch/reports" > /dev/null
cmp "$fixtureOrder" "$scratch/original-order"

# Firmware that adds our entry to BootOrder: only our number goes. The order and
# the attributes of the rest stay. 0x000a is a line feed, so one write matters.
staged
printf '\3\0\0\0\12\0\11\0\1\0\11\0' > "$fixtureOrder"
printf '\7\0\0\0\11\0' > "$fixtureNext"
fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
clean
[[ $(order) == 030000000a000100 && ! -e $fixtureNext ]]
# The firmware refuses the write: the entry stays, so the next boot can retry.
staged
printf '\7\0\0\0\11\0\1\0' > "$fixtureOrder"
ddFails=1
refused fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
[[ -f $fixtureBoot && $(order) == 0700000009000100 ]]
ddFails=""
fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
clean
# Our entry is the only one: nothing is deleted.
staged
printf '\7\0\0\0\11\0' > "$fixtureOrder"
printf '\7\0\0\0\11\0' > "$fixtureNext"
refused fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
[[ -f $fixtureBoot && -f $fixtureNext && -f $info && $(order) == 070000000900 ]]
# No BootOrder variable: nothing names the entry.
rm -- "$fixtureOrder"
fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
clean
cp "$scratch/original-order" "$fixtureOrder"

# A power cut during a write leaves the temporary name of g_file_set_contents.
staged
touch "$dir/fwupdx64.efi.AB12CD" "$dir/shimx64.efi.ZZZZZ9" "$dir/fw/$cap.0AB1C2"
fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
clean
for name in other.efi fwupdx64.efi.ab12cd fwupdx64.efi.AB12C fwupdx64.efi.AB12CDE grub.efi.AB12CD "fw/$cap.txt" .hidden; do
    staged
    touch "$dir/$name"
    refused fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
    [[ -f $dir/$name ]]
    rm -- "$dir/$name"
    fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
    clean
done
# A symlink refuses, and its target stays.
staged
ln -s "$foreign" "$dir/fwupdx64.efi.AB12CD"
refused fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
rm -- "$dir/fwupdx64.efi.AB12CD"
fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
staged
mv "$dir/fw" "$scratch/elsewhere"
ln -s "$scratch/elsewhere" "$dir/fw"
refused fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
[[ -f $scratch/elsewhere/$cap && -f $foreign ]]
rm -- "$dir/fw"
fwNvramCleanup "$FWUPD_UEFI_ESP_PATH"
clean

# The current URL would find the wrong directory. Only the original grant's
# hash may select the staging directory, including after a partial power cut.
staged
web=https://192.0.2.7/fog/
wrongHash=$(printf '%s' "$web|${mac,,}|42" | sha256sum)
wrongHash=${wrongHash%% *}
refused fwNvramVerify 42
refused fwNvramVerify 42 "../$stagedHash"
refused fwNvramVerify "" "$stagedHash"
# Nothing of that hash exists: the entry of another task is a warning, and the
# readback decides. All that the other task wrote stays.
fwNvramVerify 42 "$wrongHash" > /dev/null
[[ -f $fixtureBoot && -f $info && -f $dir/fwupdx64.efi ]]
# A folder or an update variable of that hash without its entry is a stop.
mkdir "$FWUPD_UEFI_ESP_PATH/EFI/fog-fwupd/$wrongHash"
refused fwNvramVerify 42 "$wrongHash"
grep 'warning The boot entry of this task is gone' "$scratch/reports" > /dev/null
[[ ! -e $FWUPD_UEFI_ESP_PATH/EFI/fog-fwupd/$wrongHash ]]
(fwNvramScopeHash=$wrongHash; printf '\7\0\0\0'; printf '\\EFI\\fog-fwupd\\%s\\fw\\' "$wrongHash" | sed 's/./&\x00/g') \
    > "$sbEfiVarDir/fwupd-wrong-0-$fwNvramVendor"
refused fwNvramVerify 42 "$wrongHash"
[[ ! -e $sbEfiVarDir/fwupd-wrong-0-$fwNvramVendor ]]
[[ -f $fixtureBoot && -f $info && -f $dir/fwupdx64.efi ]]
grep 'warning The verification boot did not provide a valid NVRAM grant' "$scratch/reports" > /dev/null
grep 'warning Boot0009 points to a different FOG EFI directory' "$scratch/reports" > /dev/null
cp "$fixtureBoot" "$sbEfiVarDir/Boot000A-$fwNvramGlobal"
refused fwNvramVerify 42 "$stagedHash"
[[ -f $fixtureBoot && -f $info && -f $dir/fwupdx64.efi ]]
rm -- "$sbEfiVarDir/Boot000A-$fwNvramGlobal"
fwNvramVerify 42 "$stagedHash" > /dev/null
clean
web=https://fog.example/fog/
staged
rm -- "$fixtureBoot"
touch "$dir/fwupdx64.efi.AB12CD"
web=https://192.0.2.7/fog/
fwNvramVerify 42 "$stagedHash" > /dev/null
clean
web=https://fog.example/fog/

# An old entry of another task beside our own: it stays, and it does not fail
# the verification of this task.
staged
abandoned="$sbEfiVarDir/Boot00AA-$fwNvramGlobal"
LC_ALL=C sed 's/\(d\x00\\\x00\)[0-9a-f]\x00/\1z\x00/' "$fixtureBoot" > "$abandoned"
! cmp -s "$fixtureBoot" "$abandoned"
fwNvramVerify 42 "$stagedHash" > /dev/null
[[ -f $abandoned && ! -f $fixtureBoot ]]
grep 'warning Boot00AA points to a different FOG EFI directory' "$scratch/reports" > /dev/null
rm -- "$abandoned"
clean

# Every stop of the check boot names its cause in the task log. $1 is the text.
rm() { [[ -z ${rmFails-} || ${!#} != "$rmFails" ]] || return 1; command rm "$@"; }
stops() {
    local text=$1
    shift
    rm -f -- "$scratch/reports"
    refused "$@"
    grep -F "$text" "$scratch/reports" > /dev/null || { echo "FAIL: no cause '$text' in: $(cat "$scratch/reports" 2>&1)" >&2; exit 1; }
}
verify() { fwNvramVerify 42 "$stagedHash"; }
staged
eval "$(declare -f sbEnsureEfiVars fwFindEsps mount umount | sed 's/^\([a-zA-Z]*\) ()/real_\1 ()/')"
sbEnsureEfiVars() { return 2; }
stops 'FOS cannot read the EFI variables of this computer.' verify
sbEnsureEfiVars() { :; }
fwFindEsps() { :; }
stops 'FOS found no EFI system partition' verify
fwFindEsps() { printf '%s\n' /dev/fixture /dev/stick; }
stops 'FOS found more than one EFI system partition (/dev/fixture /dev/stick)' verify
fwFindEsps() { real_fwFindEsps; }
mount() { return 32; }
stops 'The EFI system partition /dev/fixture did not mount.' verify
mount() { real_mount "$@"; }
mkdir "$sbEfiVarDir/Boot0002-$fwNvramGlobal"
stops 'FOS could not read the EFI variable Boot0002.' verify
rmdir "$sbEfiVarDir/Boot0002-$fwNvramGlobal"
mkdir "$sbEfiVarDir/fwupd-new-0-$fwNvramVendor"
stops 'FOS could not read the EFI variables of the update' verify
rmdir "$sbEfiVarDir/fwupd-new-0-$fwNvramVendor"
cp "$fixtureBoot" "$sbEfiVarDir/Boot000A-$fwNvramGlobal"
stops 'Boot0009 and Boot000A both start the firmware update of this task' verify
rm -- "$sbEfiVarDir/Boot000A-$fwNvramGlobal"
printf '\7\0\0\0\11\0' > "$fixtureOrder"
stops 'names only Boot0009, so FOS did not remove Boot0009.' verify
printf '\7\0\0\0\11\0\1\0' > "$fixtureOrder"
ddFails=1
stops 'The firmware refused to remove Boot0009 from BootOrder.' verify
ddFails=""
cp "$scratch/original-order" "$fixtureOrder"
rmFails=$fixtureBoot
stops 'The firmware refused to remove Boot0009.' verify
rmFails=$info
stops 'The firmware refused to remove the EFI variable fwupd-' verify
rmFails=""
staged
touch "$dir/grub.efi"
stops "FOS could not empty the folder EFI/fog-fwupd/$stagedHash" verify
rm -- "$dir/grub.efi"
verify > /dev/null
staged
mv "$dir/fw" "$scratch/linked"
ln -s "$scratch/linked" "$dir/fw"
stops "EFI/fog-fwupd/$stagedHash/fw on the EFI system partition is a link" verify
rm -- "$dir/fw"
umount() { real_umount "$@"; return 1; }
stops 'The EFI system partition /dev/fixture did not unmount.' verify
umount() { real_umount "$@"; }
verify > /dev/null
clean

# The status and the time in the update variable are reported before it goes.
# $1 is the status byte, $2 the time of the attempt.
verifyStatus() {
    staged
    {
        printf '\7\0\0\0\7\0\0\0'
        head -c 28 /dev/zero
        printf "$2"
        head -c 9 /dev/zero
        printf "$1"
        efiPath "fw\\$cap"
    } > "$info"
    fwNvramVerify 42 "$stagedHash" > /dev/null
    clean
}
verifyStatus '\2\0\0\0' '\352\7\14\31\13\66\5'
grep -Fx 'warning Firmware update status 2 (2026-12-25 11:54:05 on the firmware clock): the EFI helper gave the capsule to the firmware. The installed version shows the result.' "$scratch/reports" > /dev/null
verifyStatus '\1\0\0\0' '\0\0\0\0\0\0\0'
grep -Fx 'warning Firmware update status 1 (no time recorded): the EFI helper did not give the capsule to the firmware.' "$scratch/reports" > /dev/null
verifyStatus '\11\0\0\0' '\0\0\0\0\0\0\0'
grep 'status not known (09000000, no time recorded)' "$scratch/reports" > /dev/null
printf 'PASS: NVRAM grant, handoff, replay, and scoped recovery\n'
