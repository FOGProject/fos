#!/bin/bash
#
# Assertion harness for CONFIG_EXTRA_FIRMWARE in configs/kernel*.config:
#
#   tests/checks/builtin-firmware-config.sh
#
# FOS has no firmware files at run time, so a file that is not built into the
# kernel is missing. The three kernels have the same network drivers, and each
# config has its own list. The Realtek USB files were added to the x64 list only
# (fogproject#4583). So every network firmware of one kernel must be in all.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIGS="$HERE/../../configs"

list() { # list <arch>: the network firmware of one kernel, one per line
    sed -n 's/^CONFIG_EXTRA_FIRMWARE="\(.*\)"$/\1/p' "$CONFIGS/kernel$1.config" \
        | tr ' ' '\n' | grep -E '^(bnx2x?|rtl_nic|tigon)/' | sort -u
}

fails=0
all="$(list x64; list x86; list arm64)"
all="$(sort -u <<<"$all")"
[[ $all == *rtl_nic/rtl8153a-2.fw* ]] || { echo "FAIL no kernel has the RTL8153 firmware"; fails=1; }
for arch in x64 x86 arm64; do
    missing="$(comm -23 <(echo "$all") <(list "$arch"))"
    [[ -z $missing ]] && continue
    echo "FAIL kernel$arch.config does not have:" $missing
    fails=$((fails + 1))
done

if [[ $fails -ne 0 ]]; then
    echo "FAILED: $fails problem(s)"
    exit 1
fi
echo "PASS: the three kernels have the same network firmware"
