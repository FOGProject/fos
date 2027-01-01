#!/bin/bash
#
# Assertion harness for the Intel remapped-NVMe kernel patch (ADR-0024,
# fogproject#2269).
#
#   tests/checks/nvme-remap-patch.sh       # check the committed patch and config
#   tests/checks/nvme-remap-patch.sh -b    # also check kernelsourcex64/vmlinux
#
# Why this exists. On Intel chipsets before 11th gen, BIOS "RAID On" hides each
# NVMe drive inside the SATA controller. Mainline Linux cannot see it, so FOS
# found no disk on a Dell Precision 3640. patch/kernel/linux.patch now carries
# the downstream intel-nvme-remap driver. Three parts of that patch fail
# silently if a rebase drops them:
#
#   - The Endless fixup "nr_res->parent = res->parent". Without it, probe
#     oopses in release_resource() on some machines (CachyOS/linux-cachyos
#     #1153), and the machine does not boot at all.
#   - The ahci.c hunk that makes ahci decline the controller. Without it, ahci
#     binds first and the driver never runs.
#   - The Makefile line. The driver has no Kconfig symbol. It builds only
#     under CONFIG_X86_64 and CONFIG_SATA_AHCI.
#
# The -b mode proves the driver is linked into the kernel that was built, not
# only present in the patch (the ADR-0010 trap).

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."
PATCH="$REPO/patch/kernel/linux.patch"
CONFIG="$REPO/configs/kernelx64.config"

fail=0
ok()  { echo "ok    $1"; }
bad() { echo "FAIL  $1"; fail=1; }

has() { # has <description> <fixed string>
    if grep -qF -- "$2" "$PATCH"; then ok "$1"; else bad "$1"; fi
}
# has2 <description> <line> <next line>: the two lines are adjacent, so a
# common line such as "return -ENODEV;" matches only in its own hunk.
has2() {
    if grep -A1 -F -- "$2" "$PATCH" | grep -qF -- "$3"; then ok "$1"; else bad "$1"; fi
}

[[ -f $PATCH ]] || { echo "ERROR: $PATCH not found" >&2; exit 2; }

has "the patch creates drivers/pci/controller/intel-nvme-remap.c" \
    '+++ b/drivers/pci/controller/intel-nvme-remap.c'
has "Endless fixup: copied resources keep their parent (boot oops otherwise)" \
    '+			nr_res->parent = res->parent;'
has "Endless fixup: the virtual AHCI skips bus PM" \
    '+			child->skip_bus_pm = 1;'
# The vmd driver of 7.3 takes its PCI domain from this allocator. A search of
# the existing buses can give both drivers the same number.
has "the PCI domain number comes from the allocator that vmd uses" \
    '+	nrdev->sysdata.domain = pci_bus_find_emul_domain_nr(0, 0x10000, INT_MAX);'
has2 "the devm_kzalloc result is checked" \
    '+	nrdev = devm_kzalloc(&dev->dev, sizeof(*nrdev), GFP_KERNEL);' \
    '+	if (!nrdev)'
has2 "ahci declines a controller that has remapped NVMe" \
    '+	dev_info(&pdev->dev, "Device will be handled by intel-nvme-remap.\n");' \
    '+	return -ENODEV;'
# The driver builds only on x86_64. Without this guard, the 32-bit kernel
# declines the controller with no driver to take it, and loses its SATA ports.
has2 "ahci declines the controller only on x86_64, where the driver builds" \
    '+#if IS_ENABLED(CONFIG_X86_64)' \
    '+	/* Abort probe, allowing intel-nvme-remap to step in when available */'
has "ahci_remap_check() result stops the ahci probe" \
    '+	rc = ahci_remap_check(pdev, ahci_pci_bar, hpriv);'
has "the driver is built in under CONFIG_X86_64 and CONFIG_SATA_AHCI" \
    '+obj-y += intel-nvme-remap.o'
has "pci_real_dma_dev() maps the virtual devices back to the real controller" \
    '+		return to_pci_sysdata(dev->bus)->nvme_remap_dev;'

# The Makefile line is inside "ifdef CONFIG_SATA_AHCI". With AHCI off, the
# driver silently drops out of the build.
if grep -qx 'CONFIG_SATA_AHCI=y' "$CONFIG"; then
    ok "configs/kernelx64.config builds SATA_AHCI in"
else
    bad "configs/kernelx64.config builds SATA_AHCI in"
fi

if [[ ${1:-} == -b ]]; then
    vmlinux="$REPO/kernelsourcex64/vmlinux"
    if [[ ! -f $vmlinux ]]; then
        bad "-b: $vmlinux not found; build the x64 kernel first"
    elif nm "$vmlinux" | grep -q ' nvme_remap_probe$'; then
        ok "-b: nvme_remap_probe is linked into vmlinux"
    else
        bad "-b: nvme_remap_probe is linked into vmlinux"
    fi
fi

echo
[[ $fail -eq 0 ]] && echo "PASS" || echo "FAIL"
exit $fail
