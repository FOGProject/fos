# 0024 — Intel RST remapped NVMe: carry the intel-nvme-remap driver

## Status

Implemented in `patch/kernel/linux.patch`, with a clearer no-disk error in
`getHardDisk()`. **Not validated on hardware.** What is proven (2026-12-01):
the x64 kernel builds with `configs/kernelx64.config`, and `nm vmlinux` shows
`nvme_remap_probe` and `nvme_remap_drv_init`. The 32-bit `ahci.o` compiles
with the guard, and the driver is not built there. A QEMU q35 boot with an
ICH9 AHCI disk is unchanged: `ahci` binds, `sda` appears, and `/init` runs.
QEMU cannot emulate a remapping controller. The machine that needs it, a Dell Precision 3640
in "RAID On" (fogproject#2269), has not booted it yet. The driver acts only when the controller hides an
NVMe, so the change is additive and ships to Latest. The reporter tests it
there.

## Context

On Intel chipsets before 11th gen (for example Comet Lake PCH-H, `8086:06d6`),
the BIOS "RAID On" / "Intel RST" mode hides each NVMe drive inside the SATA
controller's AHCI BAR. The drive has no PCI function of its own. Mainline
Linux only logs this:

    ahci 0000:00:17.0: Found 1 remapped NVMe devices.
    ahci 0000:00:17.0: Switch your BIOS from RAID to AHCI mode to use them.

FOS then finds no disk, and every deploy, capture, and registration stops with
"Could not determine a suitable disk automatically." 11th gen and later use
VMD instead. The in-tree `vmd` driver handles that, and FOS also carries the
Arrow Lake second-rootbus patch for it.

Upstream rejected every driver for this, in 2016 and in 2019. The NVMe has no
real config space. So PCI-ID quirks, reset escalation, SR-IOV, and power
management cannot work. Intel never documented the scheme. The maintainers'
answer is "switch the BIOS to AHCI". Sources:

- v1 driver: <https://lore.kernel.org/linux-pci/20190610074456.2761-1-drake@endlessm.com/>
- v2 driver: <https://lore.kernel.org/linux-pci/20190620051333.2235-1-drake@endlessm.com/>
- Hellwig's rejection: <https://lore.kernel.org/linux-pci/20190624061617.GA2848@lst.de/>
- 2016 attempt: <https://marc.info/?l=linux-ide&m=147709610621480&w=2>

## Decision

Carry Daniel Drake's v1 driver as CachyOS carries it for 6.18. Add Endless
OS's fixup to it. Sources:

- CachyOS: <https://github.com/CachyOS/linux/commit/b01220ba69fd9acd14a455408f0b65e7b323dcec>
- Endless fixup: <https://github.com/endlessm/linux/commit/e3965702107dceff7c0081ac03de24ddd2fed045>

The driver builds a
virtual PCI domain (`10000:`) and exposes the AHCI and each NVMe on it, so the
stock `ahci` and `nvme` drivers bind. `ahci` declines the real controller only
when remapped NVMe exist.

Why carry it, given the upstream rejection:

- Most upstream objections concern a general-purpose kernel: SR-IOV, power
  management, suspend, and VFIO. An imaging environment uses none of them.
- The driver acts only on a machine whose Intel controller hides an NVMe
  drive. FOS cannot image such a machine today. In AHCI mode, or in RAID mode
  with no remapped NVMe, `ahci` binds as before.
- The reporting site's 3640s arrived in "RAID On". Without the driver, each
  machine in such a fleet needs a manual BIOS change.
- FOS already carries one out-of-tree patch of this kind: Ubuntu's VMD
  second-rootbus SAUCE. CachyOS carries this driver on 6.18 through 7.4.

The rejected option was AHCI-only: no kernel change, and a clear error that
tells the admin to change the BIOS. It loses on fleets that arrive in "RAID
On". It also loses on an existing Windows install in RAID mode. That install
must switch its RST driver before it boots in AHCI.

## Consequences

- **The Endless fixup is load-bearing.** Without `nr_res->parent =
  res->parent`, the root-bus setup oopses in `release_resource()` since
  upstream `e54223275ba1`, and the machine does not boot
  (CachyOS/linux-cachyos#1153). `tests/checks/nvme-remap-patch.sh` pins it.
- **Throughput.** The AHCI and every NVMe share one legacy INTx; there is no
  MSI-X. Nobody has measured the cost. A deploy in "RAID On" may be slower
  than the same deploy in AHCI mode.
- **No NVMe quirks.** The fake device ID is `8086:0000`, so a drive model that
  needs an `nvme_id_table` quirk does not get it.
- **Escape hatch.** `initcall_blacklist=nvme_remap_drv_init` on the kernel
  line turns the driver off. `module_pci_driver()` generates that name.
  `ahci` still declines the controller. So the NVMe and any SATA disk behind
  that controller are hidden, and `getHardDisk()` prints the RAID-mode hint.
  The real fix on such a machine is the BIOS AHCI setting.
- **x86_64 only.** The driver builds only under `CONFIG_X86_64`. FOS guards
  the `ahci` hunk that declines the controller the same way. This change is
  FOS's, not CachyOS's. Without it, the 32-bit kernel declines the controller
  with no driver to take it, and loses the SATA ports behind it.
- **RST RAID volumes on remapped NVMe** (two drives in RAID 1) are untested.
  Nobody has checked whether mdadm's IMSM code accepts the virtual NVMe
  devices as members through `assembleFirmwareRaid()`.
- **PCI domain number (Linux 7.3).** The driver takes its domain from
  `pci_bus_find_emul_domain_nr()`, as the `vmd` driver does since 7.x. This is
  a FOS change. CachyOS still searches the existing buses. Then `vmd` can get
  the same number `10000:` on one machine, and its disks are lost.
- **Rebase.** The patch and the VMD patch both edit `struct pci_sysdata` in
  `arch/x86/include/asm/pci.h`. Re-check that hunk on a kernel bump. Remove
  the driver only if upstream ever supports remapping.
- The no-disk errors in `getHardDisk()` and `findHDDInfo()` append
  `raidModeHint()`. When an Intel controller is
  in RAID mode (PCI class 0x0104), the hint names it and tells the admin to
  set the BIOS to AHCI. That holds with or without the driver.
