#!/usr/bin/env bash
# Trust and one-shot fallback probe using a deliberately invalid capsule in a disposable VM.
set -euo pipefail

if (( $# != 5 && $# != 7 )); then
    echo "Usage: $0 fwupdx64.efi ipxe-shimx64.efi OVMF_CODE.secboot.fd OVMF_VARS.fd OVMF_VARS.ms.fd [signed-helper.efi anchor.pem]" >&2
    exit 2
fi

helper=$(realpath -- "$1")
shim=$(realpath -- "$2")
code=$(realpath -- "$3")
blank=$(realpath -- "$4")
ms=$(realpath -- "$5")
signed=""
if (( $# == 7 )); then
    signed=$(realpath -- "$6")
    anchor=$(realpath -- "$7")
fi
scratch=$(mktemp -d) || exit 1
save_logs() {
    local status=$? output log
    if [[ -n ${FOG_OVMF_LOG_DIR:-} ]]; then
        output=$(mktemp -d "$FOG_OVMF_LOG_DIR/fwupd-ovmf.XXXXXXXX") || exit 1
        if [[ -n $output ]]; then
            for log in "$scratch"/*/*.log "$scratch"/*/after.txt; do
                [[ -f $log ]] || continue
                cp -- "$log" "$output/$(basename "$(dirname "$log")")-$(basename "$log")"
            done
            echo "OVMF logs: $output"
        else
            status=1
        fi
    fi
    rm -rf -- "$scratch"
    exit "$status"
}
trap save_logs EXIT
cd "$scratch"

owner=191f5af0-98ce-4314-8c31-3bd89cf5d791
if [[ -n $signed ]]; then
    cp -- "$signed" approved.efi
    cp -- "$anchor" fixture.pem
else
    openssl req -new -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=FOS OVMF fixture/' \
        -keyout fixture.key -out fixture.pem >/dev/null 2>&1
    sbsign --key fixture.key --cert fixture.pem --output approved.efi "$helper"
fi
sbverify --cert fixture.pem approved.efi
virt-fw-vars -i "$blank" --enroll-cert fixture.pem --no-microsoft --secure-boot \
    --add-db "$owner" fixture.pem -o db.fd
virt-fw-vars -i "$ms" --add-mok "$owner" fixture.pem -o mok.fd
virt-fw-vars -i "$ms" -o no-mok.fd

boot_probe() {
    local mode=$1 log=$2 status=0 disk
    disk="fat:rw:$scratch/$mode/disk"
    if [[ $mode == db-malformed ]]; then
        disk="$scratch/$mode/esp-disk.img"
    fi
    timeout "${FOG_OVMF_TIMEOUT:-35}" qemu-system-x86_64 -accel tcg -machine q35,smm=on -m 256 \
        -display none -vga none -serial stdio -monitor none -nic none -no-reboot \
        -global driver=cfi.pflash01,property=secure,value=on \
        -drive "if=pflash,format=raw,unit=0,readonly=on,file=$code" \
        -drive "if=pflash,format=raw,unit=1,file=$scratch/$mode/vars.fd" \
        -drive "format=raw,file=$disk" > "$log" 2>&1 || status=$?
    [[ $status == 0 || $status == 124 ]] || { cat "$log"; return 1; }
}

# Each update-info variable, and the capsule, must still be what run_case wrote:
# the helper gives up before it records an attempt (ADR 0027).
malformed_left_behind() {
    python3 - "$1" <<'PY'
import sys
from pathlib import Path

from virt.firmware.varstore.edk2 import Edk2VarStore

mode = sys.argv[1]
index = Path(mode, "boot-index").read_text(encoding="ascii")
variables = Edk2VarStore(mode + "/vars.fd").get_varlist()
updates = [name for name in variables if str(name).startswith("fwupd-")]
if len(updates) != 1:
    sys.exit(f"{mode}: expected one update variable, found {updates}")
if bytes(variables[updates[0]].data) != Path(mode, "update-info").read_bytes():
    sys.exit(f"{mode}: the helper changed the update variable")
if f"Boot{index.upper()}" not in [str(name) for name in variables]:
    sys.exit(f"{mode}: Boot{index} is gone")
PY
    mcopy -n -i "$1/esp-disk.img@@1M" "::EFI/fog-fwupd/fw/*.cap" "$1/left.cap"
    cmp "$1/left.cap" "$1"/disk/EFI/fog-fwupd/fw/*.cap
    echo "$1: the update variable (attempt pending), the boot entry and the capsule stay behind"
}

# Modes with "shim" in the name start the helper through the shim.
run_case() {
    local mode=$1 baseline=$2 image=$3
    mkdir -p "$mode/disk/EFI/fog-fwupd"
    cp "$image" "$mode/disk/EFI/fog-fwupd/fwupdx64.efi"
    if [[ $mode == *shim* ]]; then
        cp "$shim" "$mode/disk/EFI/fog-fwupd/shimx64.efi"
    fi
    # Use the same Shim load option as fwupd. This exercises the trust path
    # and BootNext consumption independently of capsule staging.
    python3 - "$baseline" "$mode" <<'PY'
import sys
import struct
import uuid
from pathlib import Path

from virt.firmware.efi import efivar, ucs16
from virt.firmware.efi.devpath import DevicePath, DevicePathElem
from virt.firmware.varstore.edk2 import Edk2VarStore

source, mode = sys.argv[1:]
store = Edk2VarStore(source)
variables = store.get_varlist()
directory = "\\EFI\\fog-fwupd\\"
helper_name = "fwupdx64.efi"
image_name = "shimx64.efi" if "shim" in mode else helper_name
options = (helper_name + "\0").encode("utf-16-le") if "shim" in mode else None
index = variables.add_boot_entry(
    "FOS one-time helper probe", DevicePath.filepath(directory + image_name), options
)
variables.set_boot_next(index)
vendor = uuid.UUID("0abba7dc-e516-4167-bbf5-4d9d1c739416")
if mode in ("db-signed", "mok-shim"):
    # The physical no-capsule probe uses the helper's own persistent log.
    # BootNext consumption alone also occurs when an image is refused.
    name = "FWUPDATE_VERBOSE"
    variables[name] = efivar.EfiVar(
        ucs16.from_string(name), guid=vendor, attr=7, data=b"\x01"
    )
if mode == "db-malformed":
    fixture = uuid.UUID("30aff962-e57c-4c57-bda4-54062f7d8ec7")
    name = f"fwupd-{fixture}-0"
    capsule = Path(mode, "disk", "EFI", "fog-fwupd", "fw", f"fwupd-{fixture}.cap")
    capsule.parent.mkdir()
    capsule.write_bytes(b"fixture")
    esp_guid = uuid.UUID("70c2cbbe-d898-4c0b-aa03-a0fb82a8640b")
    partition = DevicePathElem()
    partition.set_gpt(1, 2048, 65536, esp_guid)
    device_path = DevicePath.filepath(directory + "fw\\" + capsule.name)
    device_path.insert(0, partition)
    path = bytes(device_path)
    # FWUP_UPDATE_INFO v7, ATTEMPT_UPDATE, followed by the EFI device path.
    data = struct.pack("<I16sIQ16sI", 7, fixture.bytes_le, 0, 0, bytes(16), 1) + path
    variables[name] = efivar.EfiVar(
        ucs16.from_string(name), guid=vendor, attr=7, data=data
    )
    Path(mode, "update-info").write_bytes(data)
store.write_varstore(mode + "/vars.fd", variables)
with open(mode + "/boot-index", "w", encoding="ascii") as output:
    output.write(f"{index:04x}")
PY
    if [[ $mode == db-malformed ]]; then
        # Native fwupd includes the ESP's GPT partition in the capsule path.
        # Use a real image here, as QEMU's FAT directory backend invents a disk.
        truncate -s 40M "$mode/esp-disk.img"
        sgdisk --clear --new=1:2048:67583 --typecode=1:ef00 \
            --partition-guid=1:70c2cbbe-d898-4c0b-aa03-a0fb82a8640b "$mode/esp-disk.img"
        truncate -s 32M "$mode/esp.fat"
        mkfs.vfat "$mode/esp.fat"
        mcopy -i "$mode/esp.fat" -s "$mode/disk/EFI" ::
        dd if="$mode/esp.fat" of="$mode/esp-disk.img" bs=512 seek=2048 conv=notrunc status=none
    fi
    boot_probe "$mode" "$mode/run.log"
    virt-fw-vars -i "$mode/vars.fd" -p > "$mode/after.txt"
    if grep -Eq '^BootNext[[:space:]]*:' "$mode/after.txt"; then
        return 1
    fi
    local order index
    order=$(awk -F ': boot order: ' '/^BootOrder[[:space:]]*:/ { print $2 }' "$mode/after.txt")
    index=$(cat "$mode/boot-index")
    [[ -n $order && ! $order =~ (^|[[:space:],])$index($|[[:space:],]) ]] || return 1
    grep -q 'FOS one-time helper probe' "$mode/run.log"
    case $mode in
        *-refused)
            # The firmware denies the image itself. The shim starts, and then
            # reports that it could not verify the helper.
            if [[ $mode == *shim* ]]; then
                grep -Eq 'Verification failed: (Security Policy Violation|\(0x1A\) Security Violation)' "$mode/run.log" || return 1
            else
                grep -q 'FOS one-time helper probe.*Access Denied' "$mode/run.log" || return 1
            fi
            if grep -q 'fwupd-efi version' "$mode/run.log"; then
                return 1
            fi
            ;;
        *) [[ $(grep -c 'fwupd-efi version' "$mode/run.log") == 1 ]] || return 1 ;;
    esac
    if [[ $mode == db-signed || $mode == mok-shim ]]; then
        python3 - "$mode" <<'PY'
import sys

from virt.firmware.varstore.edk2 import Edk2VarStore

variables = Edk2VarStore(sys.argv[1] + "/vars.fd").get_varlist()
assert not any(str(name).startswith("fwupd-") for name in variables)
log = bytes(variables["FWUPDATE_DEBUG_LOG"].data).decode("utf-16-le")
assert "fwupd-efi version" in log and "No updates to process" in log, log
PY
    fi
    if [[ $mode == db-malformed ]]; then
        grep -q 'Invalid capsule size' "$mode/run.log"
        grep -q 'Could not build update list' "$mode/run.log"
        boot_probe "$mode" "$mode/second.log"
        malformed_left_behind "$mode"
        grep -q 'UEFI QEMU' "$mode/second.log"
        if grep -Eq 'fwupd-efi version|FOS one-time helper probe' "$mode/second.log"; then
            return 1
        fi
    fi
    # On a Shim rejection the console can wait for acknowledgement.
    if [[ $mode != mok-shim-*-refused ]]; then
        grep -q 'UEFI QEMU' "$mode/run.log"
    fi
    echo "$mode passed"
}

run_cases() {
    local mode pid failed=0 pids=()
    for mode in "$@"; do
        case $mode in
            db-signed|db-malformed) run_case "$mode" db.fd approved.efi & ;;
            db-unsigned-refused) run_case "$mode" db.fd "$helper" & ;;
            mok-direct-refused) run_case "$mode" mok.fd "$helper" & ;;
            mok-shim) run_case "$mode" mok.fd approved.efi & ;;
            mok-shim-unsigned-refused) run_case "$mode" mok.fd "$helper" & ;;
            mok-shim-not-enrolled-refused) run_case "$mode" no-mok.fd approved.efi & ;;
        esac
        pids+=("$!")
    done
    for pid in "${pids[@]}"; do
        wait "$pid" || failed=1
    done
    if (( failed )); then
        for mode in "$@"; do
            for log in "$mode"/*.log; do echo "$log"; tail -20 "$log"; done
        done
        [[ -z $hint ]] || echo "$hint" >&2
        exit 1
    fi
}

# With Secure Boot off, every image starts and the other cases prove nothing.
# So the firmware must first refuse an unsigned image with each set of keys.
# Do not call run_cases in a condition: that turns errexit off inside it.
hint="Secure Boot is not on: the firmware did not refuse an unsigned image"
run_cases db-unsigned-refused mok-direct-refused
hint=""
run_cases db-signed mok-shim db-malformed
run_cases mok-shim-unsigned-refused mok-shim-not-enrolled-refused
