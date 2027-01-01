#!/bin/bash
#
# Each new driver of the kernel is on, or has a reason, and each firmware file
# that a driver asks for is built in, or has a reason (fos#398):
#
#   tests/checks/kernel-lists.sh
#
# kernel-lists.py makes the lists from the kernel source. Its check needs only the
# lists in configs/kernel-lists/. The second part changes a copy, and the check
# must see each change.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$HERE/../.."
WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT
fails=0

python3 "$ROOT/kernel-lists.py" check || fails=1

copy() {
    command rm -rf "$WORK/fos"
    mkdir -p "$WORK/fos" && cp -r "$ROOT/configs" "$ROOT/build.sh" "$WORK/fos/"
}
red() { # red <what> <text of the message>
    local out status=0
    out="$(FOS_ROOT="$WORK/fos" python3 "$ROOT/kernel-lists.py" check)" || status=$?
    if [[ $status -eq 1 && $out == *"$2"* ]]; then
        echo "ok   red: $1"
    else
        echo "FAIL not red: $1 (exit $status): $out"
        fails=1
    fi
}
lists="$WORK/fos/configs/kernel-lists"

copy
sed -i "s/KERNEL_VERSION='[^']*'/KERNEL_VERSION='7.99.1'/" "$WORK/fos/build.sh"
red "a new KERNEL_VERSION without new lists" "new-options.tsv is for Linux"
red "a new KERNEL_VERSION without new firmware names" "firmware.tsv is for Linux"
red "a new KERNEL_VERSION without new configs" "kernelarm64.config is for Linux"

copy
printf 'NEW_CARD\tdrivers/net/ethernet/new/Kconfig\tNew card\tPCI\n' >> "$lists/new-options.tsv"
red "a new driver without an answer" "new option NEW_CARD (New card, drivers/net/ethernet/new/Kconfig) is hidden, depends on PCI in x64,x86,arm64"

copy
sed -i 's/^CONFIG_SCSI_LEAPRAID=y/# CONFIG_SCSI_LEAPRAID is not set/' "$WORK/fos/configs/kernelx86.config"
red "a new driver that is off in one kernel" "new option SCSI_LEAPRAID (LeapIO RAID Adapter, drivers/scsi/leapraid/Kconfig) is off in x86:"
red "a config that changed after the lists" "kernelx86.config changed after firmware.tsv was made"

copy
sed -i 's# rtl_nic/rtl8125b-2.fw##' "$WORK/fos/configs/kernelarm64.config"
red "a firmware file that is not built in" "r8169_main.c asks for rtl_nic/rtl8125b-2.fw in arm64:"

copy
printf 'drivers/net/ethernet/new/new.c\tnew/card.bin\tx64\n' >> "$lists/firmware.tsv"
red "a driver that asks for a new file" "new.c asks for new/card.bin in x64:"

copy
echo 'MGBE' > "$lists/off.txt"
red "a line without a reason" "MGBE has no reason"

copy
echo 'OLD_CARD It was slow.' >> "$lists/off.txt"
red "a reason that nothing needs" "OLD_CARD matches nothing"

exit $fails
