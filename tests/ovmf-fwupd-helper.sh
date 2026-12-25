#!/usr/bin/env bash
# Trust and one-shot fallback probe. No capsule or physical disk is attached.
set -euo pipefail

if (( $# != 5 )); then
    echo "Usage: $0 fwupdx64.efi ipxe-shimx64.efi OVMF_CODE.secboot.fd OVMF_VARS.fd OVMF_VARS.ms.fd" >&2
    exit 2
fi

helper=$(realpath -- "$1")
shim=$(realpath -- "$2")
code=$(realpath -- "$3")
blank=$(realpath -- "$4")
ms=$(realpath -- "$5")
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
cd "$scratch"

owner=191f5af0-98ce-4314-8c31-3bd89cf5d791
openssl req -new -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=FOS OVMF fixture/' \
    -keyout fixture.key -out fixture.pem >/dev/null 2>&1
sbsign --key fixture.key --cert fixture.pem --output approved.efi "$helper"
sbverify --cert fixture.pem approved.efi
virt-fw-vars -i "$blank" --enroll-cert fixture.pem --no-microsoft --secure-boot \
    --add-db "$owner" fixture.pem -o db.fd
virt-fw-vars -i "$ms" --add-mok "$owner" fixture.pem --set-shim-verbose -o mok.fd

run_case() {
    local mode=$1 baseline=$2 image=$3 status=0
    mkdir -p "$mode/disk/EFI/fog"
    cp "$image" "$mode/disk/EFI/fog/fwupdx64.efi"
    if [[ $mode == mok ]]; then
        cp "$shim" "$mode/disk/EFI/fog/shimx64.efi"
    fi
    # Use the same Shim load option as fwupd. This exercises the trust path
    # and BootNext consumption independently of capsule staging.
    python3 - "$baseline" "$mode" <<'PY'
import sys
from virt.firmware.efi.devpath import DevicePath
from virt.firmware.varstore.edk2 import Edk2VarStore

source, mode = sys.argv[1:]
store = Edk2VarStore(source)
variables = store.get_varlist()
directory = "\\EFI\\fog\\"
helper_name = "fwupdx64.efi"
image_name = "shimx64.efi" if mode == "mok" else helper_name
options = (helper_name + "\0").encode("utf-16-le") if mode == "mok" else None
index = variables.add_boot_entry(
    "FOS one-time helper probe", DevicePath.filepath(directory + image_name), options
)
variables.set_boot_next(index)
store.write_varstore(mode + "/vars.fd", variables)
with open(mode + "/boot-index", "w", encoding="ascii") as output:
    output.write(f"{index:04x}")
PY
    timeout 35 qemu-system-x86_64 -accel tcg -machine q35,smm=on -m 256 \
        -display none -vga none -serial stdio -monitor none -nic none -no-reboot \
        -global driver=cfi.pflash01,property=secure,value=on \
        -drive "if=pflash,format=raw,unit=0,readonly=on,file=$code" \
        -drive "if=pflash,format=raw,unit=1,file=$scratch/$mode/vars.fd" \
        -drive "format=raw,file=fat:rw:$scratch/$mode/disk" > "$mode/run.log" 2>&1 || status=$?
    [[ $status == 0 || $status == 124 ]] || { cat "$mode/run.log"; return 1; }
    virt-fw-vars -i "$mode/vars.fd" -p > "$mode/after.txt"
    if grep -Eq '^BootNext[[:space:]]*:' "$mode/after.txt"; then
        return 1
    fi
    local order index
    order=$(awk -F ': boot order: ' '/^BootOrder[[:space:]]*:/ { print $2 }' "$mode/after.txt")
    index=$(cat "$mode/boot-index")
    [[ -n $order && ! $order =~ (^|[[:space:],])$index($|[[:space:],]) ]] || return 1
    grep -q 'FOS one-time helper probe' "$mode/run.log"
    grep -q 'UEFI QEMU' "$mode/run.log"
    if [[ $mode == db-unsigned ]]; then
        grep -q 'FOS one-time helper probe.*Access Denied' "$mode/run.log"
        if grep -q 'fwupd-efi version' "$mode/run.log"; then
            return 1
        fi
    else
        [[ $(grep -c 'fwupd-efi version' "$mode/run.log") == 1 ]]
    fi
    echo "$mode passed"
}

pids=()
for mode in db-signed db-unsigned mok; do
    case $mode in
        db-signed) run_case "$mode" db.fd approved.efi & ;;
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
    for log in */run.log; do echo "$log"; tail -20 "$log"; done
    exit 1
fi
