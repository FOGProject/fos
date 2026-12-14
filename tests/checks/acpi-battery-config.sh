#!/bin/bash
#
# Assertion harness for the ACPI AC adapter and battery symbols in
# configs/kernel*.config.
#
#   tests/checks/acpi-battery-config.sh                  # check the committed configs
#   tests/checks/acpi-battery-config.sh -b               # also check post-oldconfig
#                                                        # .config in any
#                                                        # kernelsource<arch>/ present
#   tests/checks/acpi-battery-config.sh --configs <dir>  # check <dir>/kernel<arch>.config
#                                                        # instead (used for red-proofs)
#
# --configs <dir> and -b may be given together, in either order.
#
# Why this exists. FOGProject/fogproject#2802 asks for laptop battery health
# during imaging: a post-init or post-download script reads it from
# /sys/class/power_supply/BAT* and AC*. On x64 and x86 those entries only exist
# when CONFIG_ACPI_AC and CONFIG_ACPI_BATTERY are built in. fos@83bf06a
# (2021-01-31) turned both off with no stated reason, so a script found nothing
# to read. Both are `default y` upstream and `select POWER_SUPPLY`; FOS builds
# with CONFIG_MODULES off, so =y is the only value that gives a working driver.
#
# The power-management symbols stay off on purpose. Neither driver depends on
# CONFIG_PM, and a FOS imaging init on x64/x86 has no use for suspend,
# hibernation or intel_idle. This check pins that, so re-enabling the battery
# driver never becomes the reason to bring PM back. arm64 is exempt from that
# half: its config legitimately carries CONFIG_PM=y.
#
# The -b mode inspects the config Kconfig produced rather than the one we wrote
# -- `make oldconfig` silently drops symbols whose dependencies are unmet (the
# ADR-0010 trap).

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."

usage() {
    echo "usage: $0 [-b] [--configs <dir>]" >&2
    exit 2
}

checkBuilt=0
configDir=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -b)
            checkBuilt=1
            shift
            ;;
        --configs)
            [[ $# -ge 2 && -n $2 ]] || usage
            configDir="$2"
            shift 2
            ;;
        *)
            usage
            ;;
    esac
done

# The label prints the path as it was given: configs/ by default, <dir>/ with
# --configs.
if [[ -n $configDir ]]; then
    labelDir="${configDir%/}"
    fileDir="$labelDir"
else
    labelDir="configs"
    fileDir="$REPO/configs"
fi

# ACPI_AC registers the AC adapter as power_supply/AC*; ACPI_BATTERY registers
# each battery as power_supply/BAT*.
REQUIRED_ALL=(
    CONFIG_ACPI_AC=y
    CONFIG_ACPI_BATTERY=y
)

# Checked only on x64/x86. These stay off: an imaging init never suspends,
# hibernates or needs an idle driver, and this change does not bring them back.
FORBIDDEN_X86=(
    CONFIG_PM=y
    CONFIG_SUSPEND=y
    CONFIG_HIBERNATION=y
    CONFIG_INTEL_IDLE=y
)

fails=0
checked=0

checkConfig() {
    local label="$1" file="$2" arch="$3" sym
    if [[ ! -f $file ]]; then
        echo "FAIL [$label] file not found"
        fails=$((fails + 1))
        return 0
    fi
    checked=$((checked + 1))
    for sym in "${REQUIRED_ALL[@]}"; do
        if ! grep -qxF "$sym" "$file"; then
            echo "FAIL [$label] missing: $sym"
            fails=$((fails + 1))
        fi
    done
    if [[ $arch != arm64 ]]; then
        for sym in "${FORBIDDEN_X86[@]}"; do
            if grep -qxF "$sym" "$file"; then
                echo "FAIL [$label] must not be set: $sym"
                fails=$((fails + 1))
            fi
        done
    fi
    echo "  checked $label"
}

for arch in x64 x86 arm64; do
    checkConfig "$labelDir/kernel${arch}.config" \
                "$fileDir/kernel${arch}.config" "$arch"
done

if [[ $checkBuilt -eq 1 ]]; then
    built=0
    for arch in x64 x86 arm64; do
        f="$REPO/kernelsource${arch}/.config"
        if [[ -f $f ]]; then
            built=1
            checkConfig "kernelsource${arch}/.config (post-oldconfig)" "$f" "$arch"
        fi
    done
    if [[ $built -eq 0 ]]; then
        echo
        echo "NOTE: -b given but no kernelsource<arch>/.config found -- nothing"
        echo "      post-oldconfig was checked. Build first, then re-run."
    fi
fi

echo
if [[ $fails -eq 0 ]]; then
    echo "PASS: $checked config(s) build in the ACPI AC and battery drivers"
    exit 0
fi
echo "FAILED: $fails problem(s) across $checked config(s)"
exit 1
