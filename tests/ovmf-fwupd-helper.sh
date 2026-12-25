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
scratch=$(mktemp -d)
save_logs() {
    local status=$? output log
    if [[ -n ${FOG_OVMF_LOG_DIR:-} ]]; then
        output=$(mktemp -d "$FOG_OVMF_LOG_DIR/fwupd-ovmf.XXXXXXXX")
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
virt-fw-vars -i "$ms" --add-mok "$owner" fixture.pem --set-shim-verbose -o mok.fd

boot_probe() {
    local mode=$1 log=$2 status=0 disk
    disk="fat:rw:$scratch/$mode/disk"
    if [[ $mode == db-malformed ]]; then
        disk="$scratch/$mode/esp-disk.img"
    fi
    timeout 35 qemu-system-x86_64 -accel tcg -machine q35,smm=on -m 256 \
        -display none -vga none -serial stdio -monitor none -nic none -no-reboot \
        -global driver=cfi.pflash01,property=secure,value=on \
        -drive "if=pflash,format=raw,unit=0,readonly=on,file=$code" \
        -drive "if=pflash,format=raw,unit=1,file=$scratch/$mode/vars.fd" \
        -drive "format=raw,file=$disk" > "$log" 2>&1 || status=$?
    [[ $status == 0 || $status == 124 ]] || { cat "$log"; return 1; }
}

run_case() {
    local mode=$1 baseline=$2 image=$3
    mkdir -p "$mode/disk/EFI/fog-fwupd"
    cp "$image" "$mode/disk/EFI/fog-fwupd/fwupdx64.efi"
    if [[ $mode == mok ]]; then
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
image_name = "shimx64.efi" if mode == "mok" else helper_name
options = (helper_name + "\0").encode("utf-16-le") if mode == "mok" else None
index = variables.add_boot_entry(
    "FOS one-time helper probe", DevicePath.filepath(directory + image_name), options
)
variables.set_boot_next(index)
if mode == "db-malformed":
    vendor = uuid.UUID("0abba7dc-e516-4167-bbf5-4d9d1c739416")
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
    data = struct.pack("<I16sIQ16sI", 7, fixture.bytes_le, 0, 0, bytes(16), 1)
    variables[name] = efivar.EfiVar(
        ucs16.from_string(name), guid=vendor, attr=7, data=data + path
    )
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
    if [[ $mode == db-unsigned ]]; then
        grep -q 'FOS one-time helper probe.*Access Denied' "$mode/run.log"
        if grep -q 'fwupd-efi version' "$mode/run.log"; then
            return 1
        fi
    else
        [[ $(grep -c 'fwupd-efi version' "$mode/run.log") == 1 ]]
    fi
    if [[ $mode == db-malformed ]]; then
        grep -q 'Invalid capsule size' "$mode/run.log"
        grep -q 'Could not build update list' "$mode/run.log"
        boot_probe "$mode" "$mode/second.log"
        grep -q 'UEFI QEMU' "$mode/second.log"
        if grep -Eq 'fwupd-efi version|FOS one-time helper probe' "$mode/second.log"; then
            return 1
        fi
    fi
    grep -q 'UEFI QEMU' "$mode/run.log"
    echo "$mode passed"
}

pids=()
for mode in db-signed db-unsigned mok db-malformed; do
    case $mode in
        db-signed|db-malformed) run_case "$mode" db.fd approved.efi & ;;
        db-unsigned) run_case "$mode" db.fd "$helper" & ;;
        mok) run_case "$mode" mok.fd approved.efi & ;;
    esac
    pids+=("$!")
done
failed=0
for pid in "${pids[@]}"; do
    wait "$pid" || failed=1
done
if (( failed )); then
    for log in */*.log; do echo "$log"; tail -20 "$log"; done
    exit 1
fi
