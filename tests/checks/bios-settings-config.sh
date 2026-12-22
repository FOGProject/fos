#!/bin/bash
#
# Assertion harness for the BIOS settings drivers in configs/kernel*.config
# (fogproject#3137).
#
#   tests/checks/bios-settings-config.sh                  # check the committed configs
#   tests/checks/bios-settings-config.sh -b               # also check the post-oldconfig
#                                                         # .config in kernelsource<arch>/
#   tests/checks/bios-settings-config.sh --configs <dir>  # check <dir>/kernel<arch>.config
#
# think-lmi, dell-wmi-sysman and hp-bioscfg publish the BIOS settings under
# /sys/class/firmware-attributes. Three traps:
#
#   - The Dell and HP drivers sit behind their own menu symbols. Without
#     X86_PLATFORM_DRIVERS_DELL and _HP, oldconfig drops them with no message.
#   - Those two menus default about 15 laptop drivers to m. FOS has no modules,
#     so m becomes y. They must be written as "not set".
#   - On any other computer, the Dell and HP drivers print "Unable to run on
#     non-Dell system" at error level, on the console of every client.
#     linux.patch turns both lines into pr_debug.
#
# arm64 is not checked: the drivers depend on x86.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."

checkBuilt=0
dir="$REPO/configs"
while [[ $# -gt 0 ]]; do
    case $1 in
        -b) checkBuilt=1; shift ;;
        --configs) [[ -n $2 ]] || exit 2; dir="$2"; shift 2 ;;
        *) echo "usage: $0 [-b] [--configs <dir>]" >&2; exit 2 ;;
    esac
done

REQUIRED=(
    CONFIG_X86_PLATFORM_DEVICES=y
    CONFIG_ACPI_WMI=y
    CONFIG_X86_PLATFORM_DRIVERS_DELL=y
    CONFIG_X86_PLATFORM_DRIVERS_HP=y
    CONFIG_THINKPAD_LMI=y
    CONFIG_DELL_WMI_SYSMAN=y
    CONFIG_HP_BIOSCFG=y
    CONFIG_FW_ATTR_CLASS=y
)
# The "default m" drivers whose prompt oldconfig would answer with y.
OFF=(
    CONFIG_WMI_BMOF
    CONFIG_DCDBAS
    CONFIG_DELL_RBU
    CONFIG_DELL_SMBIOS
    CONFIG_DELL_SMO8800
    CONFIG_DELL_WMI_AIO
    CONFIG_DELL_WMI_DDV
    CONFIG_HP_ACCEL
    CONFIG_HP_WMI
)

fails=0
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

checkConfig() {
    local file="$1" sym
    [[ -f $file ]] || { bad "[$file] file not found"; return; }
    for sym in "${REQUIRED[@]}"; do
        grep -qxF "$sym" "$file" || bad "[$file] missing: $sym"
    done
    for sym in "${OFF[@]}"; do
        grep -qxF "# $sym is not set" "$file" || bad "[$file] must be written as not set: $sym"
    done
    echo "  checked $file"
}

for arch in x64 x86; do
    checkConfig "$dir/kernel$arch.config"
    built="$REPO/kernelsource$arch/.config"
    if [[ $checkBuilt -eq 1 ]]; then
        if [[ -f $built ]]; then
            checkConfig "$built"
        else
            echo "NOTE: no $built, build first"
        fi
    fi
done

for vendor in Dell HP; do
    grep -qF "+		pr_debug(\"Unable to run on non-$vendor system" "$REPO/patch/kernel/linux.patch" \
        || bad "[linux.patch] the non-$vendor line still prints on every client"
done

echo
if [[ $fails -eq 0 ]]; then
    echo "PASS: the BIOS settings drivers are built in"
    exit 0
fi
echo "FAILED: $fails problem(s)"
exit 1
