#!/usr/bin/env bash
# Build the unsigned x64 app. The serving FOG installer owns signing.
set -euo pipefail
export LC_ALL=C SOURCE_DATE_EPOCH=1784150400

output=$(realpath -- "$1")
[[ $(uname -m) == x86_64 ]]
mkdir -p "$output"
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
cd "$scratch"

fwupd_efi_version=1.9
gnu_efi_commit=37cd8f069bde6715eebdc5e38a8f15ee6de5edcf
curl -qfsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 120 \
    --retry 4 --retry-all-errors --retry-delay 5 \
    "https://github.com/fwupd/fwupd-efi/releases/download/$fwupd_efi_version/fwupd-efi-$fwupd_efi_version.tar.xz" \
    -o fwupd-efi.tar.xz
curl -qfsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 120 \
    --retry 4 --retry-all-errors --retry-delay 5 \
    "https://codeload.github.com/ncroxon/gnu-efi/tar.gz/$gnu_efi_commit" -o gnu-efi.tar.gz
sha256sum --strict -c <<'CHECKSUMS'
0a03491d07be2ad05798cc7fecb495ac5b9d77e046b7e56988515204bea1a9ea  fwupd-efi.tar.xz
271e33fd15b49f388c221c8796f60ef75b6761268f8b2f7b6e4254c8f29c25f2  gnu-efi.tar.gz
CHECKSUMS
tar -xf fwupd-efi.tar.xz
# fwup_warning's %g expects an EFI_GUID pointer. The packed update-info
# member must be copied to an aligned local before printing the error.
python3 - "fwupd-efi-$fwupd_efi_version/efi/fwupdate.c" <<'PYTHON'
import sys
from pathlib import Path

source = Path(sys.argv[1])
code = source.read_text()
before = '\t\t\t/* ignore a failing capsule */\n'
guid_arg = 'updates[i]->info->guid, rc);'
if code.count(before) != 1 or code.count(guid_arg) != 1:
    raise SystemExit("fwupd-efi capsule error path changed")
code = code.replace(before, '\t\t\tEFI_GUID capsule_guid = updates[i]->info->guid;\n' + before)
source.write_text(code.replace(guid_arg, '&capsule_guid, rc);'))
PYTHON
tar -xf gnu-efi.tar.gz
make -C "gnu-efi-$gnu_efi_commit" -j2
make -C "gnu-efi-$gnu_efi_commit" INSTALLROOT="$scratch/gnu-root" PREFIX=/usr install

export PKG_CONFIG_PATH="$scratch/gnu-root/usr/lib/pkgconfig"
meson setup build "fwupd-efi-$fwupd_efi_version" \
    -Defi-libdir="$scratch/gnu-root/usr/lib" -Defi-includedir="$scratch/gnu-root/usr/include/efi" \
    -Defi_sbat_distro_id=fog -Defi_sbat_distro_summary=FOG -Defi_sbat_distro_pkgname=fwupd-efi \
    -Defi_sbat_distro_version="$fwupd_efi_version" -Defi_sbat_distro_url=https://fogproject.org/
ninja -C build
meson test -C build --print-errorlogs
install -m 0644 build/efi/fwupdx64.efi "$output/fwupdx64.efi"
cd "$output"
sha256sum fwupdx64.efi > fwupdx64.efi.sha256
