# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repository is

FOS (FOG Operating System) is the Linux-based init/kernel environment that FOG
imaging clients PXE-boot into. This repo does not contain the built OS — it
contains Buildroot configs/overlays and a kernel source patch that `build.sh`
uses to produce the init (filesystem) and kernel images consumed by
[FOGProject/fogproject](https://github.com/FOGProject/fogproject).

Nearly all imaging logic (capture, deploy, resize, wipe, LVM handling) lives
in two shell libraries under
`Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib/`:

- **`funcs.sh`** (~3600 lines) — the bulk of the imaging logic: partition
  save/restore, LVM capture/deploy/resize, disk wiping, hostname/registry
  changes, hardware inventory, sector-size validation/NVMe reformatting,
  error handling (`handleError`/`handleWarning`), filename helpers
  (`*FileName()`), etc.
- **`partition-funcs.sh`** (~790 lines) — the sfdisk-based partition
  table save/restore/fill/resize engine, EBR and swap-UUID handling, backed by
  `procsfdisk.awk` for the actual table-filling arithmetic.

Everything else under `rootfs_overlay/bin/fog.*` is a thin entry point
(`fog.download`, `fog.upload`, `fog.wipe`, `fog.inventory`, …) that sources
`funcs.sh`/`partition-funcs.sh` and calls into it. `bin/fog` is the top-level
dispatcher invoked by `etc/init.d/S99fog` at boot, branching on the `$mode`
(wipe/checkdisk/inventory/…) or `$type` (down/up) kernel command-line
variables. `fog.bootdiag` (the boot report) is the exception: it does not source
`funcs.sh`, because it must work with no server and no network.

## Documentation

User docs live in [FOGProject/fog-docs](https://github.com/FOGProject/fog-docs),
published at <https://docs.fogproject.org/>. An ADR in `docs/adr/` is not user
docs. Every pull request here ships with its docs decision. Write it as a
`Docs:` line in the pull request body:

- `Docs: FOGProject/fog-docs#<n>` names the fog-docs pull request for the change.
- `Docs: none — <reason>` is for a change that a user cannot see.
- `Docs: needed — <what>` is for when you cannot open the fog-docs pull request.

Where the docs go, under fog-docs `docs/`:

| What changed | fog-docs target |
|---|---|
| Post-download or post-init behavior, or a variable a script can read | `kb/how-tos/post-download-scripts.md`, `kb/how-tos/post-init-scripts.md` |
| A small customization that needs no rebuild | `kb/how-tos/customize-the-fos-init.md`, `kb/customization/` |
| An imaging behavior (disks, sectors, LVM, multicast) | the matching page under `kb/reference/` |
| A refusal or error message, or a bug fix that a user can see | a `kb/troubleshooting/` entry: the message verbatim, the cause, the fixed-in version, and a workaround |

Follow fog-docs `CLAUDE.md` for the page format.

## Build commands

`build.sh` builds both the Buildroot-based filesystem (init) and the Linux
kernel, for one or all of `x64`, `x86`, `arm64`. It downloads Buildroot and
kernel sources into the repo root (`fssource<arch>/`, `kernelsource<arch>/`)
the first time, applies `patch/filesystem/fs.patch` and `patch/kernel/linux.patch`
if present, and writes output into `dist/`.

```sh
./build.sh -n                # build everything (all archs, no confirmation prompts)
./build.sh -nf               # filesystem/init only, all archs
./build.sh -nfa x64           # filesystem/init only, x64
./build.sh -nk                # kernel only, all archs
./build.sh -nka arm64          # kernel only, arm64
./build.sh -n --diag           # the diagnostic x64 kernel, bzImage-diag (needs Rust)
./build.sh -i                 # attempt to install build dependencies first
./build.sh --fs-download-only # just download Buildroot source packages
./build.sh -h                 # full flag reference
```

Without `-n`/`--noconfirm`, the script pauses interactively to offer
`menuconfig` before each build. `dependencies.sh` (sourced by `build.sh`)
checks/installs required packages for Debian/Ubuntu and RHEL/Rocky/Fedora.

Buildroot filesystem configs live in `configs/fs{x64,x86,arm64}.config`;
kernel configs in `configs/kernel{x64,x86,arm64}.config`. Extra kernel driver
sources/configs to merge into the kernel tree live in
`KernelPackages/drivers/`.

`bump-package.sh` moves one of FOG's own Buildroot packages to a new version,
rewriting its `_VERSION` and its `.hash` together (see the next section):

```sh
./bump-package.sh cabextract 1.12            # bump, fetching from upstream
./bump-package.sh cabextract 1.12 --dry-run  # report, write nothing
./bump-package.sh --check                    # re-verify every committed hash
```

`create-usb-image.sh` builds a bootable USB image from released
kernel/init artifacts (used by the `make_usb.yml` release workflow, not part
of the normal dev loop). `release.sh` is used for cutting releases.

CI (`.github/workflows/create_release.yml`, `create_experimental_release.yml`)
builds every arch/kernel-vs-filesystem combination in parallel via
`./build.sh --install-dep -n[fk]a <arch>` and publishes a GitHub release; do
not change the `RELEASE_NAME`/tag format, FOG's Kernel Update page parses it.

## Package sources and hashes (read before bumping a package version)

The five packages under `Buildroot/package/` (`cabextract`, `chntpw`,
`testdisk`, `partimage`, `partclone`) are FOG's own additions. None exists
upstream in Buildroot, so `sources.buildroot.net` — the backup mirror that
covers every other package in the tree — has never carried them and 404s
instead of helping. Buildroot allows a package exactly one `_SITE`, so upstream
is the only source it knows about. That cost two release builds (2026-08-03 and
2026-08-17, both cabextract) and is the usual cause of a local build failing
behind corporate egress filtering.

`Buildroot/package/udpcast/` is different. udpcast is a Buildroot package, and
FOS overrides it. The override builds udpcast from the `FOGProject/udpcast`
release tarball. That tarball is upstream 20250223 plus FOG's IPv6 port, with a
generated configure. Buildroot's own patch 0001 (musl) still applies. FOS
carries a copy of `udpcast.mk` and a `udpcast.hash`. Bump them together.
Re-diff that `.mk` against upstream on a `BUILDROOT_VERSION` bump.

`seedFragileSources()` is the mirror list Buildroot has nowhere to put. It lives
in `package-funcs.sh` alongside the `.mk` parsing, because `build.sh`,
`bump-package.sh` and the test harness all need it and `build.sh` cannot be
sourced (it runs a whole build). It seeds `$DL_DIR` before Buildroot looks at it, which works because
`dl-wrapper` keeps a file that is already present *when it matches the
package's `.hash`* and exits without touching the network. It runs for a plain
local build as well as `--fs-download-only`.

Rules that matter when touching any of this:

- **Use `./bump-package.sh <pkg> <version>` rather than editing by hand.** The
  version determines the source filename and Buildroot looks the hash up *by
  filename*, so the two have to move together; without a matching line the
  build aborts with `ERROR: No hash found for <file>` — loud, but potentially
  ~50 minutes into a release. The helper fetches the new tarball from the
  package's own upstream site, rewrites both files, and restores the `.mk` if
  the download fails so the tree is never left half-bumped. It will not fall
  back to a mirror for this: a mirror cannot establish what upstream published
  and will not carry a release upstream has only just made, so it refuses
  instead, with `--from <url>` to override for a copy you trust.
  `tests/checks/package-mirrors.sh` catches a mismatch in seconds either way;
  run it after any version change.
- **Replace stale hash lines, don't accumulate them.** Both Buildroot and
  `seedPackage()` select on the filename column, so a leftover line for an
  older release is inert rather than harmful — but a *new* line for the wrong
  filename means no hash matches, which is the abort above.
- **Keep the `sha512` line.** It is not redundant with the `sha256`: for every
  package whose mirror list includes `@FEDORA@`, `build.sh` builds the Fedora
  lookaside URL out of it, because that cache is addressed by sha512. Deleting
  it as a duplicate silently removes a mirror. `partimage` is the exception —
  it has no Fedora copy, so its sha512 is verification only.
- **Only add a mirror you have verified byte-identical to upstream.** The
  current table is deliberately not uniform: Debian is absent for `chntpw` and
  `partclone` because it repacks both (`.zip` → `.tar.gz`, and `.tar.xz`), and
  Fedora is absent for `partimage` because it has no copy. A mirror serving
  different bytes is not a mirror, and the hash check will reject it anyway.
- **`partclone`'s tarball is generated by GitHub, not uploaded by upstream.**
  It is whatever `git archive` produces for the tag, so its hash cannot be
  taken from a repack or regenerated locally — get the bytes from the
  `github.com/Thomas-Tsai/partclone/archive/<version>/` URL itself (or Fedora's
  lookaside, whose spec fetches exactly that URL).
- **Rewrite the `.hash` prose yourself after a bump.** The helper replaces hash
  lines mechanically but leaves comments alone, and some of them describe how
  *those specific bytes* were verified — `partclone.hash` names the tag and
  commit its archive was checked against. It warns when the old version is
  still mentioned; take the warning seriously rather than leaving a comment
  that describes verification which never happened for the new bytes.
- **A Buildroot package can join the table too.** FOG ships only its `.hash`
  under `Buildroot/package/<pkg>/`, with the sha512 added; `build.sh`'s rsync
  lays it over Buildroot's copy and the `.mk` stays Buildroot's. `ntfs-3g` is
  the one so far (download.tuxera.com returned 403 to GitHub's runners,
  2026-10-01). When `BUILDROOT_VERSION` moves ntfs-3g, update that `.hash` by
  hand — `bump-package.sh` refuses it, because the version is not FOG's.
- **Keep `_SITE` on https.** Plain HTTP is what egress filtering drops, and it
  is what timed out on GitHub's runners.

## Updating the kernel (read before changing `KERNEL_VERSION`)

**Policy (Tom, 2026-12-31).** FOS uses the newest longterm (LTS) line of Linux,
because schools get new computers all the time, and a fix or a driver is then
not ported by hand. The FOS releases with older kernels stay available. Our
release notes and docs point to the release notes and the removals of that
kernel. They do not copy them.

- Look at `https://www.kernel.org/category/releases.html` for the longterm
  lines. `releases.json` can still call a new one "stable". Compare the tarball
  with `sha256sums.asc` of the same folder.
- Set `KERNEL_VERSION` in `build.sh`. Rebase each part of
  `patch/kernel/linux.patch`, or remove it when the kernel has it. It must apply
  with `--fuzz=0`. Compile the changed files.
- Bring the three configs to the new version. Read each question of
  `make listnewconfig` first: `olddefconfig` answers without telling, and it
  drops an option whose dependencies changed (7.3 took `NTFS3_FS` that way).
  Compare the `=y` lines before and after.
- Make the lists with both kernel sources unpacked:

  ```sh
  ./kernel-lists.py make <last kernel of the old line> <new kernel>
  ```

  For a point release, compare with the last kernel of the line **before** the
  current one (6.18.65 for each 7.3.x), so that the answers stay valid.
- Answer each `FAIL` line. Switch a new driver on when a computer that FOS
  images can have it, or give the reason in `configs/kernel-lists/off.txt`. Add a
  firmware file to `CONFIG_EXTRA_FIRMWARE` in the three configs when a card does
  not start without it, or give the reason in
  `configs/kernel-lists/no-firmware.txt`. "Hidden" is an option whose
  dependencies are off: look if one of those should be on.
- A firmware file must be a real file in linux-firmware. A `Link:` in its
  `WHENCE` does not exist in the clone that `build.sh` makes.
- Run `make` again after each change of a config. The check is red until then.
- Read the lines that Linux removed, and name the hardware that FOS loses in the
  pull request.

`tests/checks/kernel-lists.sh` runs in CI without a kernel source. It is red when
`KERNEL_VERSION`, a config and the lists do not belong together. It does not see an
older option that a kernel changed, or a driver outside the groups in
`kernel-lists.py`.

## Tests

There is no test suite for the kernel/Buildroot build itself — the only
tests are dev-only shell harnesses in `tests/`, covering the two shared
libraries, the kernel configs, and `build.sh`'s package-download fallback.
They live outside `rootfs_overlay`, so they never enter the built init. See
`tests/README.md` for full details.

```sh
tests/golden/run.sh capture   # (re)write the golden fixture — run BEFORE a refactor
tests/golden/run.sh check     # regenerate output and diff against the committed fixture
tests/golden/run.sh print     # dump current output to stdout, no comparison

tests/checks/sector-size.sh   # validateImageSectorSize() refusal (mismatch, size not readable) and reformat
tests/checks/fill-engine.sh   # sfdisk fill engine: 4Kn rescaling, GPT clamp, abort-on-unusable-table
tests/checks/resize-engine.sh # capture-time shrink: 4Kn units, last-lba passthrough, round-up (ADR-0016)
tests/checks/move-partition.sh # capture-time gap close: exact device-name lookup, sda1 vs sda14 (fos#189)
tests/checks/restore-moved-table.sh # an error while a capture has the partitions shrunk or moved: handleError puts the original table back once, from a local copy (GPT and MBR), and grows the shrunken file systems back after the report; an image file that cannot be written stops the capture (sgdisk -b exits 0 then)
tests/checks/capture-cut-off.sh        # power lost in a resizable capture: the recovery record on the source disk, and the next capture that puts the partitions back; needs sfdisk, flock, mke2fs, and sgdisk for one case (ADR-0033, fos#360)
tests/checks/partition-table-read.sh # the source's partition table is read up to three times during a capture; no good read or a cut file stops it before this step writes to the disk; a disk without partitions goes on
tests/checks/boot-loader-copy.sh # d<N>.mbr has everything before the first partition (1 MiB at most) for 512 and 4096 byte sectors, and a deploy writes it up to the first partition, also a sparse file; without a sector size both stop; an old GPT header on an MBR disk does not make the image a GPT one; needs sgdisk (gdisk), sfdisk (fdisk), else it fails
tests/checks/source-file-systems-back.sh # the same with real NTFS and ext4 file systems on image files: after any error of a resizable capture they fill their partitions again, or one line says what to do; the boot loader file of the image keeps the sectors after the GPT; needs ntfs-3g, e2fsprogs, gdisk, fdisk, util-linux, bc and gawk (Debian names), else it fails
tests/checks/inventory-answer.sh # fog.inventory shows what the server answered: Done, or the reason of a refusal (fos#375)
tests/checks/overlap-and-tiny-partitions.sh # two-way overlap test, 1-sector partitions in filldisk, refused move kept in place (fos#286)
tests/checks/mbr-extended.sh  # MBR extended/logical layouts: emission order, EBR gaps, container sizing
tests/checks/hybrid-mbr.sh    # GPT hybrid MBR: capture records d<N>.hybrid, d<N>.mbr stays protective, a resizable capture puts the source table back; deploy rebuild (fos#283)
tests/checks/one-partition-identifiers.sh # a deploy of one partition writes no disk GUID, partition type or partition GUID (fogproject#4683)
tests/checks/capture-fixparts-guard.sh # a capture (type=up) never runs fixparts on the source; GPT-MBR refuses; deploy and mode tasks still repair (fos#283)
tests/checks/wipe.sh          # wipeDisk() erase-primitive-per-device-class correctness
tests/checks/lvm.sh           # per-LV LVM capture/deploy/resize paths; the pauses of a debug task (isdebug=yes) skip no volume
tests/checks/xfs-grow.sh      # a deploy grows XFS partitions, and XFS and btrfs in LVM: mount, grow, unmount; a failure is one warning and the deploy goes on; a capture mounts nothing, and handleError grows nothing (fos#346)
tests/checks/e2fsck-exit-codes.sh # checkExtfs(): e2fsck exit < 4 is clean or corrected, >= 4 fails after a -fy pass; the shrinkPartition ext pre-check accepts exit 1
tests/checks/chromeos-fixed-raw.sh # ChromeOS kernel/rootfs GPT GUIDs (case-insensitive) are fixed size and captured raw with partclone.imager; shrinkPartition never runs e2fsck on them (fos#288)
tests/checks/bitlocker-clear-key.sh # a BitLocker partition with a clear key is captured through a read-only mapping and never written; every other BitLocker partition stops the capture, and so does a hibernated Windows (after Fast Startup, a resizable capture goes on: capture-layer.sh) (fogproject#3764)
tests/checks/capture-layer.sh # a resizable capture shrinks a clear key partition on a dm-snapshot in memory: sizes in d1.minimum.partitions and d1.mbr, each reason to keep the full size, errors, leftovers; Fast Startup: which disks are captured, cleaned on the layer, and which stop; the disk is the same before and after (ADR-0029)
tests/checks/hibernated-linux.sh # a hibernated Linux (a resume image in a swap partition or volume) stops n, mps and mpa before the first write, on all disks; for n and mps the other disks count only next to a Linux; a raw capture goes on; needs mkswap (util-linux), mke2fs, mkntfs, python3 (ADR-0031)
tests/checks/linux-journal.sh # changes that are only in the journal of a source file system are written before partclone reads it, a clean one is not touched, a failed replay stops the capture (ext3/4, XFS, btrfs); needs e2fsprogs, xfsprogs, btrfs-progs, mkswap, python3 (ADR-0031)
tests/checks/luks-prompt.sh   # the passphrase prompt on a pseudo terminal: keys, limits, Ctrl-C, terminal modes, what the next reader gets, no trace, export or argument with it; needs python3 (ADR-0032)
tests/checks/luks-deploy.sh   # a LUKS image: each check stops before the first write, the new container (real cryptsetup), its flags and what goes into it; a raw LUKS image deploys as before; needs cryptsetup, jq, python3 (ADR-0032)
tests/checks/luks-capture.sh  # a LUKS2 partition is stored by what is inside, copied whole with a reason, or stops the capture; it is never written to; crypttab; needs cryptsetup, jq, mke2fs, xfsprogs, btrfs-progs, mkfs.vfat, python3 (ADR-0032)
tests/checks/capture-facts.sh # what a capture tells the FOG server about each partition: sizes from before the shrink, file system, encryption, method, reason; a failure there or a refused post never stops the capture, no token in an argument, same image files; needs what luks-capture.sh and capture-layer.sh need (fogproject#4025)
tests/checks/all-disks-image.sh # mpa: which disk gets which disk of the image, decided before the first erase; stops when that is not certain, a disk is too small or has another sector size, a Host Primary Disk name is for no disk and there are more disks than in the image, a USB disk was meant, or a file is missing; a capture names a disk that it leaves out; needs sfdisk (fdisk), sgdisk (gdisk), mke2fs (ADR-0030)
tests/checks/all-disks-rules.sh # mpa: the choice of the disks on 300 random layouts (fixed seed) against an independent model of the rules; no disk is written that nothing chose, or that the old choice left alone in a deploy that worked; needs python3 (ADR-0030)
tests/checks/deploy-size-before-erase.sh # n and mps: a disk that is too small stops the deploy before every write (checkImageFits), exactly when the deploy without the check fails, for a range of disk sizes (GPT, MBR, 512, 4Kn, NVMe reformat) and for images with random sizes; a partition behind the end of an MBR disk gets a warning, and the deploy stops when no partition with a file is left; an old image or a size that is not known goes on; an LVM partition on GPT gets its smaller size on a smaller disk (fos#342); a resizable Windows image on a disk with little free space gets a warning; needs sfdisk (fdisk), sgdisk (gdisk), and uses partclone where the host has it (fos#340)
tests/checks/secureboot.sh    # firmware-state detection, non-interactive MOK staging, Setup Mode db writes
tests/checks/boot-entries.sh  # cleanbootentries=1: which UEFI boot entries go after a deploy and why the rest stay, through the real end of fog.download and completeTasking(); snapshot before the first write, BootOrder before the deletes, a refused or wrong write deletes nothing (fogproject#3567; ADR-0026)
tests/checks/fast-startup-off.sh  # faststartupoff=1: HiberbootEnabled goes to 0 in the Windows a Partclone deploy wrote; which partitions, the proven reged commands, read back decides, a failure never holds the deploy; a real reged on PATH adds real hives
tests/checks/hostname.sh      # changeHostname(): only partitions this deploy wrote, the current control set and 001, read back decides, a missing key writes nothing, a failure never stops the deploy; clearMountedDevices() says Done only for a write
tests/checks/password-reset.sh   # fog.chntpw (fos#396): NTFS through ntfs-3g with remove_hiberfile, no mount in the overlay without a type, chntpw exit 2 is written and 0 is nothing, no password changed ends in an error, BitLocker is never mounted
tests/checks/boot-report.sh  # the boot report (mode=bootdiag): what it masks, that it saves only a new file on a USB drive, and that it needs no network or server
tests/checks/nothing-written.sh  # a deploy that writes nothing ends in an error: a raw image with one partition chosen, a chosen partition without a file, an empty restore; MBR only, LVM, multicast and missing swap files still finish
tests/checks/empty-mac-fallback.sh  # $mac resolved from the NICs when the server sent none (fogproject#1767)
tests/checks/status-reporting.sh    # fog.statusreporter: what reaches service/progress.php, and what must not
tests/checks/boot-token-reporting.sh  # fogtoken= rides on check-in, progress, completion, errors and blame for an unregistered host (forum 18086)
tests/checks/replace-host.sh        # bin/fog.replacehost (fogproject#3049): preview before commit, expectmacs, a refusal runs no inventory, a hostile reply is never run, retry only on return 1 or 2
tests/checks/man-reg-login.sh       # fogLogin() in lib/reg-funcs.sh: password sent byte for byte, asked once, three rejections leave no credential
tests/checks/register-continue.sh   # continueIntoTask: deploy-now after registration without a reboot, and when it must reboot instead, with the reason on the screen for 10 seconds and no key, token or password in it (fos#390); loadTaskInfo: taskinfo=1 reads the task settings from hostinfo.php (ADR-0023); continueIntoFirmware: a Firmware Update task queued behind a deploy runs before the final action (fogproject#3147)
tests/checks/secrets-on-stdin.sh    # no token, key or login is an argument of curl; each body is byte for byte the old one, against the real curl and a local server, also through a 307; no post reads the stdin of its caller; needs curl, jq, python3
tests/checks/upload-token-kept.sh   # no hostinfo.php request without contentup=1 between the one that has it and the end of the capture; a new caller of fetchHostInfo() fails until it is in the list (fogproject#4130)
tests/checks/hostinfo-booted-host.sh  # hostgetkey.php and hostinfo.php are asked for the host of the kernel line's mac=, not for the owner of the network adapter or a mac= of an administrator; no request when the line does not name one host; USB and registration send the MACs of the cards; the inventory of a deploy names the same host (fos#377)
tests/checks/tls-trust.sh           # fog.curl: fogpin= pinning, CA-bundle verification, warn-once -k fallback (fos#102)
tests/checks/partclone-json-progress.sh  # progress from partclone --json-status: no patch file, the partclone.mk hook fails on a changed Makefile.am, every live call has the option, the reporter ends nothing, its old-server line matches the deleted C patch (fos#323)

tests/checks/kernel-lists.sh        # each new driver of the kernel is on or has a reason, each firmware file that a driver asks for is built in or has a reason; both lists belong to KERNEL_VERSION and the configs; no kernel source needed (fos#398)
tests/checks/builtin-firmware-config.sh # the three kernels have the same firmware files, with each file that a network or SCSI card needs to start (fos#397)
tests/checks/secureboot-config.sh   # kernel configs carry the Secure Boot hardening symbols (ADR-0010)
tests/checks/pcie-aspm-config.sh    # kernel configs can control PCIe ASPM (ADR-0013)
tests/checks/acpi-battery-config.sh # kernel configs build in ACPI AC/battery; x64/x86 keep PM, suspend, hibernation, intel_idle off (fogproject#2802)
tests/checks/bios-settings-config.sh # x64 builds in think-lmi, dell-wmi-sysman and hp-bioscfg, x86 all but the Dell one, and none of the laptop drivers their menus default to; linux.patch starts the class before the drivers and silences the non-Dell/non-HP lines (fogproject#3137)
tests/checks/capture-layer-config.sh # all three kernel configs build in loop devices and the dm-snapshot target, for the temporary layer of a capture (ADR-0029)
tests/checks/luks-config.sh   # all three architectures build in cryptsetup with argon2, jq, dm-crypt and the ciphers and file systems for LUKS (ADR-0032)
tests/checks/bios-settings.sh       # fog.biossettings on a fake /sys: values, choices, password state, no serial number or password in the output (fogproject#3137)
tests/checks/initrd-format.sh       # each arch's kernel can unpack the init build.sh ships
tests/checks/arm64-platform-config.sh  # arm64 kernel describes a real ARM platform (ADR-0015)

tests/checks/nfs-mount-type.sh       # FOS's NFS mounts name -t nfs instead of relying on busybox inference
tests/checks/nfs-mount-ipv6.sh       # no NFS mount sets proto=; busybox does not prefer IPv4, so a mount by an A+AAAA name works over IPv6 (fogproject#2152)
tests/checks/network-ipv6-fallback.sh  # S40network: boot family first, then the other, then error; IPv6 off until an IPv6 attempt; an IPv4 attempt stops udhcpc6 first (fogproject#2152)
tests/checks/network-static-ip.sh    # S40network: staticip=/staticgw=/staticdns= set the address with no DHCP and no fallback; a bad value stops (fos#297)
tests/checks/udhcpc6-resolv.sh       # default6.script: untagged nameserver/search lines; removes only its own lines; IPv4-tagged lines survive (fogproject#2152)
tests/checks/udpcast-ipv6.sh         # udpcast comes from the FOGProject/udpcast release, hash pinned, old patches 0002-0004 gone; built udp-receiver has the IPv6 text (UDP_RECEIVER=); writeImage() strips [] from the rendezvous address
tests/checks/mdraid-gate.sh          # md arrays auto-assemble only with mdraid=true (forums 18202)
tests/checks/firmware-raid.sh        # Intel firmware RAID assembles without mdraid=true; getHardDisk skips held members; no disk behind a RAID-mode controller names it and AHCI (fogproject#2269)
tests/checks/fwupd-patch-applies.sh  # FOS's fwupd patches apply to the fwupd that Buildroot pins, with no fuzz, and tests/firmware-explicit-device.py runs the patched functions; hash-checked download, fails without network, cc or libglib2.0-dev (ADR-0027)
tests/checks/nvme-remap-patch.sh     # linux.patch carries intel-nvme-remap with the Endless fixup and the ahci hunk; -b: linked into vmlinux (ADR-0024)
tests/checks/lenovo-iil-ec-patch.sh  # linux.patch carries the EC entry for Lenovo Ice Lake laptops; without it the kernel disables IRQ 9 (fogproject#4564)
tests/checks/multicast-receiver.sh    # udp-receiver gets --start-timeout from mcastMaxWait; an empty stream says no sender answered (fos#48)
tests/checks/multicast-connect-first.sh  # a multicast deploy joins the session and sees the right first stream before preparePartitions; writeImage() takes the open stream; mcFindFirstFile() agrees with the real restore order for each image layout (fogproject#3538)

tests/checks/fixparts-binary-present.sh  # fs.patch builds fixparts, which runFixparts() calls (fos#194)
tests/checks/fogzchunk.sh                # fogzchunk (host cc + libzstd): one zstd frame per content-defined chunk, empty input is one frame, -0 works, same bytes for any -T or read() size, one inserted byte keeps >= 95% of frames, error exits (fogproject#2331)
tests/checks/fogzchunk-wired.sh          # uploadFormat() formats 5 and 6 call fogzchunk and no other format does; fog.mk depends on zstd and installs /bin/fogzchunk (fogproject#2331)
tests/checks/tmp-size.sh                 # /tmp is real tmpfs, sized from ramdisk_size= and clamped (ADR-0021)
tests/checks/perftest.sh                 # Performance Test task: rates, sampled image, dev/ share, bottleneck (fos#55)
tests/checks/os-class.sh                 # osClass truth table vs the pre-change osid lists; new ids from osfamily=; errors; callers (ADR-0022, fos#204)
tests/checks/debug-ssh-keys.sh           # debug task installs root SSH keys from the stored hostinfo reply only, never a kernel arg (fogproject#2193)
tests/checks/client-ip.sh                # the client's IP address on the banner and the error and warning screens: the interface that reaches a numeric web=, else all; no link-local, no name lookup, not in the server reports (fogproject#4012)
tests/checks/vista-mbr.sh                # correctVistaMBR() on a disk image with the real fogmbrfix (needs g++) and xxd: clears the disk signature, keeps the boot flag and the partition, leaves a GPT disk alone
tests/checks/https-deploy.sh             # HTTPS image deploy: the four values stay out of hinfo.continue, readContentVars() ignores the kernel line, manifest digest and one re-fetch, staged metadata, hash-checked streams, clean-up before post-download, kernel-line fogcontent* names unset (13), staged 401 re-fetch (14), 503 fail-closed (15), one hostinfo.php call per boot (16) (fos#126; ADR-0020, ADR-0023)
tests/checks/content-put.sh               # capture upload over HTTPS: contentPut() pieces, offsets, commit size and SHA-256, failures name the file and status (one handleError from the capture path), bare first file name, fogcontentup* lines only in /tmp/fogcontentup.vars (never hinfo.txt), readContentUpVars(), contentup=1 only at boot (loadTaskInfo()) and before a later capture of the same boot (contentUpAskAgain()), a failed asking call or unusable values stop the task, the 0600 header file (fogproject#3028; ADR-0023)
tests/checks/fos-scripts.sh              # the scripts FOS runs as root come from the FOG server: fosscripts= post-init mounts nothing and a share copy never runs, an empty list runs nothing, every failure reaches handleError, fosscripts is a plain 1-10 digit global, an http web= fetches from the server too with the same checks, no fosscripts reads the share, post-download is fetched before any disk write on NFS and multicast deploys, a USB boot takes fosscripts from the hostinfo reply, fog.curl --strict refuses without a pin and never uses -k (ADR-0023)
tests/checks/fos-secrets.sh              # the secrets of the post-init and post-download scripts (fogproject#2607): fetched once by POST body, set as plain FOGSECRET_<NAME> variables around each source and unset after it, never exported; the 0600 file goes at handleError and task end; a refusal or 404 sets nothing; an http:// web= sends no request
tests/checks/kernel-line.sh              # the kernel-line loop in funcs.sh and S40network: a failing word (a=x;b=1, i915.modeset=0) never ends a set -e shell, and the next word still sets (fos#254)
tests/checks/firmware-inventory.sh       # fog.firmware: scan, one line per device, post through a file, every failure completes (fogproject#2457)
tests/checks/firmware-update.sh          # fog.fwupdate: per-blob LVFS signature check, CAB SHA-256, capsule staged on the ESP then judged after the reboot, BitLocker/ESP/no-cod skips, dbx left to fog.fwdbx, verdict from the re-scan (ADR-0025); CABs from a storage node named by hostinfo fwcacheurl/fwcachepin (never the metadata), hash-checked, one fallback to the FOG server (fogproject#2874); -b: overlay remotes vs fwupd's built ones; NVRAM delivery with the real fwupd-nvram.sh: every refusal before the grant, the staging, the check boot (ADR-0027)
tests/checks/firmware-nvram.sh           # fwupd-nvram.sh on its own: grant, staging, scoped cleanup after a power cut, BootOrder, foreign entries (ADR-0027)
tests/checks/firmware-first.sh           # firmware-first deploy: fog.download with fwfirst=1 runs fwRunUpdates after its check-in; capsule reboot with or without the marker; an ESP that stays mounted stops the deploy; fog.checkin waits on ##@WAIT (fogproject#2457 phase 4); what did not work goes to the task log as one warning, and ##@GO nofirmware leaves the step out; fwafter=1 after a deploy: no prompt, own final action (fogproject#3147); fwfirst=mc (multicast): the step runs through fwStageCheckIn before the check-in that joins the session, never after it, because the server refuses a rejoin, and ##@FAIL fails the task (fogproject#3147)
tests/checks/firmware-dbx.sh             # fog.fwdbx: refused on BitLocker, on a revoked FOG shim or ESP *.efi (hash or X.509, real openssl), on an unchecked entry type; no --force; the dbx CAB from a storage node with the same hash check and fallback (ADR-0025, fos#248)
tests/checks/openssl-binary-present.sh   # the fs configs that build fwupd also build the openssl tool fog.fwdbx runs (fos#248)
tests/checks/network-discovery.sh        # fog.netdiscovery: LLDP listen on every physical NIC, one reason line when nothing is heard, post through a file, every failure completes (fogproject#2477)
tests/checks/lldpd-no-boot.sh            # lldpd never starts at boot: the post-build script removes S60lldpd; -b <rootfs>: absent from a built rootfs (fogproject#2477)

tests/checks/package-mirrors.sh     # build.sh's package mirror fallback and hash enforcement
tests/checks/run-all-parts.sh       # the parts of tests/run-all.sh (FOG_TEST_PART): every check is in exactly one
tests/checks/run-all-runner.sh      # tests/run-all.sh runs checks in parallel and reports them in name order (fos#267), and fails when a check reaches the umount, mount, reboot or poweroff of this computer

sh tests/run-all.sh                 # every check, FOG_TEST_JOBS (default nproc) at a time, then golden check; FOG_TEST_PART=2/4 runs the second of four parts, as CI does; see tests/README.md
```

The four config harnesses (`*-config.sh` and `initrd-format.sh`) assert on
`configs/kernel*.config` rather than on shell code; pass `-b` to also inspect
the post-`oldconfig` `.config` in any `kernelsource<arch>/` present, which is
the check that actually proves the symbol survived Kconfig.

Both harness families work the same way: they copy `funcs.sh`/
`partition-funcs.sh` into a temp sandbox, rewrite the hardcoded
`/usr/share/fog/lib` paths, PATH-shadow external tools (`blockdev`, `nvme`,
`shred`, `pvs`/`vgs`/`lvs`, …) with deterministic stubs, then source and
exercise the real functions — so they run on any host without real hardware
or root. `golden/` proves refactors of deterministic output-producing
functions change nothing observable; `checks/` asserts pass/fail behavior
(does it abort, does it issue the right command) that a single output stream
can't express. When touching either library, run the relevant harness(es)
before and after your change.

## Architecture notes and hard-won invariants

Design decisions with the reasoning behind them are recorded as ADRs in
`docs/adr/` — read the relevant one before changing behavior in these areas,
and add a new ADR for any similarly hard-to-reverse decision:

- **0001/0002/0005 — sector-size (512n/512e/4Kn) geometry.** A captured
  image's partition table and filesystem metadata bake in the source disk's
  *logical* sector size; deploying onto a target with a different logical
  sector size produces an unbootable disk, and FOS cannot safely translate
  that geometry. `validateImageSectorSize()` in `funcs.sh` refuses such a
  deploy — except on NVMe targets that expose a matching metadata-free LBA
  format, where it auto-reformats the namespace (with a 60s cancelable
  countdown) rather than refusing. Every other device class (eMMC/UFS/SATA/
  SAS/USB/virtual) stays refusal-only; the refusal message gets a
  class-specific hint instead. See `docs/CONTEXT.md` for the 512n/512e/4Kn
  vocabulary itself.
- **0003 — fail loud, never silently continue.** Partition-table
  compute/apply failures (`applySfdiskPartitions`, `fillSfdiskWithPartitions`,
  the `procsfdisk.awk` fill engine) are fatal (`handleError`) rather than
  logged-and-continued. A deploy that "succeeds" onto a half-written or wrong
  table is worse than one that stops with a message. This same principle
  governs the wipe path (0008) and the LVM paths (0004/0006): any new failure
  mode in these areas should abort, not warn-and-proceed.
- **0004/0006/0007 — LVM.** An LVM physical-volume partition is captured
  per-logical-volume (not as a raw PV blob) with a `d<disk>p<part>.lvm`
  sidecar plus a `vgcfgbackup`-produced `.lvm.vgcfg` describing the VG/LV
  layout; deploy recreates the PV/VG/LVs and restores each LV, preserving
  every UUID where possible. LV device paths (`/dev/<vg>/<lv>`) are handled in
  their own code path and must never be threaded through the `/dev/sdXN`
  partition-name machinery (`getPartitions`, `getPartitionNumber`, the sfdisk
  awk). ext filesystems inside LVs can shrink/grow at capture/deploy to fit
  different target sizes. XFS and btrfs grow at deploy only; when that fails,
  the deploy warns and goes on (`growMounted`). Other filesystem types and swap
  LVs keep their original size. LVM images currently refuse multicast deploy unless both
  client and server understand the `.lvm` sidecar ordering contract.
- **0008 — secure wipe.** The erase primitive `wipeDisk()` selects is keyed
  off **device class** (`diskClass()`: nvme / ssd / hdd / unknown from
  `/sys/block/*/queue/rotational`), never off a name match alone, and the
  return status of every erase command is checked — a wipe that didn't
  actually run must never report success. A bare `nvme format` with no
  `--ses` flag must never be issued (it doesn't guarantee erasure); prefer
  `sanitize` when supported, falling back to `format --ses=1` only when no
  sanitize is in progress or unrecoverably failed.
- **0009 — Secure Boot enrollment.** shim's `MokList` is a boot-services-only
  variable, so the running OS *cannot* enroll a MOK — only MokManager can, behind
  a physical-presence password. `secureboot-funcs.sh`/`fog.enrollsb` therefore
  **stage** a request and must never report that they enrolled anything. The
  automatable path is writing `db` while the platform is in **Setup Mode**; note
  that Secure Boot merely being switched *off* does not make `db` writable (the
  write policy follows the presence of a PK), so `sbState()` keeps `setup` and
  `disabled` as distinct answers. Signing tooling stays on the server — FOS
  writes `.auth` bytes it was handed, and no private key ever reaches the init.
  Four things in `sbWriteEfiAuthVar()`/`sbEnrollDb()` are load-bearing and fail
  *silently* if changed: `db` uses `EFI_IMAGE_SECURITY_DATABASE_GUID` while
  `PK`/`KEK` use the global GUID; the attribute prefix is `0x27` (the
  authenticated-write bit is not optional); efivarfs needs prefix and payload in
  a single `write()`; and `PK` is written **last**, because writing it leaves
  Setup Mode and any write after it must be signature-checked.
- **0010 — Secure Boot kernel hardening.** The lockdown LSM and the platform
  keyring are built into all three arch configs but lockdown is **not activated**
  (`CONFIG_LOCK_DOWN_KERNEL_FORCE_NONE=y`) — activating it is downstream-only
  work gated on the vendor-shim question. `CONFIG_LSM` is set explicitly rather
  than left to `oldconfig`, because an LSM missing from the ordered list never
  initializes, and `CONFIG_LOAD_UEFI_KEYS` is what imports the firmware's `db`
  and `MokList` into the platform keyring. The trap this ADR exists for:
  `make oldconfig` **silently drops** any symbol whose dependencies are unmet,
  so a config can look right in git and produce a kernel missing lockdown
  entirely — which is why `tests/checks/secureboot-config.sh -b` inspects the
  post-`oldconfig` `.config` rather than the one we wrote.
- **0011 — UKI feasibility.** Settles the question ADR 0010 left open:
  adopting a Unified Kernel Image is feasible and does not require FOS to run
  systemd (the addon mechanism is boot-stage-only), and does not touch the
  custom kernel itself (Realtek drivers, Intel VMD, module-free build). It is
  gated on redesigning FOS's boot-time config channel, which splits into three
  subclasses, only the first of which this ADR actually solves: server-known
  task data (`mode=`, `type=`, image id) can move into an extended version of
  the runtime checkin `bin/fog.checkin` already performs; the `web=` server
  address **cannot** — `S40network` needs it before any network round-trip is
  reachable, so it needs a signed addon or DHCP-derived discovery instead, not
  a coin-flip choice; and boot-menu flags a human picks at iPXE (`isdebug`,
  `keymap`, `mdraid`, `chkdsk`, `mc`, `setmacto`) aren't server-known data at
  all and need their own design pass. See the ADR for the full analysis.
- **0012 — Microsoft-signed FOG shim (proposed, unstarted).** The only way to
  remove Secure Boot enrollment entirely rather than automate it further —
  gated on ADR-0011's redesign actually shipping, and on the still-inactive
  ADR-0010 lockdown patch. `ipxe/shim` cannot be repurposed for this (it
  trusts exactly one thing, derives its second stage from its own filename,
  and has no downstream hook by design); it requires FOG's own shim fork with
  FOG's certificate as the vendor cert, an EV cert from the Microsoft Hardware
  Dev Center, HSM/smartcard key custody, and a `rhboot/shim-review`
  submission — which carries **permanent** CVE/hash-revocation duty
  afterward, not a one-time cost. Tracked upstream as
  FOGProject/fogproject#995.
- **0013 — PCIe ASPM.** `CONFIG_PCIEASPM` and (on x86) `CONFIG_PCI_MMCONFIG`
  must stay enabled, and the ASPM policy must stay `DEFAULT` or `PERFORMANCE` —
  never a power-saving one. Both symbols are `default y` upstream and were off
  in FOS from 2016 until this ADR; the out-of-tree Realtek vendor drivers hid
  that by managing ASPM themselves, so switching to in-kernel `r8169` turned it
  into a 5x deploy-throughput loss on RTL8168h under UEFI (1.2 → 6.5 GB/min,
  measured). The trap: with `CONFIG_PCIEASPM=n`, `pci_disable_link_state()` is
  a stub that **returns success**, so `r8169` believes the OS disabled L1, sets
  `aspm_manageable`, and then enables ASPM and L1.2 in the chip — silently.
  Without `CONFIG_PCI_MMCONFIG` the L1-substates extended capability is not even
  reachable (that is what the `falling back to CSI` notice reports), and
  `pcie_aspm=off` on the command line does nothing because the `__setup()` that
  registers it is compiled out. Guarded by `tests/checks/pcie-aspm-config.sh`.
- **0014 — MBR extended partitions.** Two invariants for a DOS table carrying an
  extended partition. First, **`procsfdisk.awk` must emit partitions in ascending
  partition number**: sfdisk applies a script top to bottom and takes the number
  from the device name, so a logical reaching it before its container aborts the
  whole write. `for (name in array)` is unordered in awk and only *looked* right
  because gawk's hash order matches insertion order for `/dev/sdaN` while N <= 9
  — ten partitions is where it broke. Every `partition_names` traversal is now
  ordered explicitly; the `ordered_starts` walk is pinned to `@ind_num_asc`
  because it accumulates `curr_start` and needs asort's index order instead.
  Second, **an extended partition is a container, never content**: Linux exposes
  it as the ~1 KB EBR window, so imaging it and writing it back destroys the EBR
  chain and every logical after the first disappears mid-deploy. Capture tests
  for it *before* the `$fstype` dispatch (it has no filesystem, so
  `fsTypeSetting` calls it `imager` and the old check below that was
  unreachable); deploy keys its skip off the partition **type**, not off a
  missing `.img`, because every image captured before this fix still carries one.
  The container's size is derived from where its logicals land, never scaled.
  Guarded by `tests/checks/mbr-extended.sh`.
- **0015 — arm64 platform support.** `configs/kernelarm64.config` was added in
  2018 by someone who said they could not test it, and eight years of `make
  oldconfig` carried it forward without ever adding an ARM platform: no
  `CONFIG_ARCH_BCM`, no ACPI, no `PCI_HOST_GENERIC`, no PL011 UART. It could
  not boot a Raspberry Pi and had no console on an arm64 server either. Now
  carries Broadcom/Pi support (Pi 3 through Pi 5, `ARCH_BCM2835` being the
  umbrella for BCM2837/2711/2712) plus the generic arm64 symbols, merged as a
  fragment onto the existing config rather than rebased on mainline's
  `defconfig` — because FOS builds `CONFIG_MODULES=n` and `olddefconfig` drops
  `=m` symbols instead of promoting them. `build.sh` also builds `dtbs` and
  publishes `arm_dtbs.tar.gz`. Two symbols were dropped silently by Kconfig on
  the first pass (`SERIAL_8250_BCM2835AUX` wants `SERIAL_8250_SHARE_IRQ`,
  `DMA_BCM2835` wants `DMADEVICES`), which is the ADR-0010 trap again. **The
  server half does not exist** — FOG emits iPXE, not U-Boot `boot.scr`, so a Pi
  still cannot be imaged end to end. Guarded by
  `tests/checks/arm64-platform-config.sh`.
- **0016 — sector units in the resize path.** `processSfdisk()` converted
  `blockdev --getsz`'s 512-byte units into the disk's logical-sector unit for
  `action=filldisk` only, so the capture-time shrink read a 4Kn disk as eight
  times its real size; and `resize_partition()` divided its **byte** argument by
  `SECTOR_SIZE`, which is an *alignment quantum*, not a sector size — the two
  coincide only on 512-byte disks, which is why this survived for years. The raw
  logical sector size now travels as its own `LOGICAL_SECTOR_SIZE`: **do not
  merge it back into `SECTOR_SIZE`.** The conversion rounds **up**, because the
  filesystem has already been shrunk to that byte count. Third invariant: a
  capture-time shrink **never recomputes `last-lba`** — it describes where the
  disk ends, `sfdisk -d` read it from that same disk, and shrinking a partition
  does not move it; `fill_disk()`'s identical-looking assignment is a different
  case and stays. The trap this ADR exists for: none of this was a regression.
  The same broken table was computed on every 4Kn capture for years, and
  ADR-0003's fail-loud apply is the only reason anyone found out — so reverting
  to an older init re-hides it rather than fixing it. Guarded by
  `tests/checks/resize-engine.sh`.
- **0017 — arm64 display / vc4.** FOS builds no DRM anywhere and attaches
  `fbcon` to a framebuffer the *firmware* set up — `FB_EFI`/`FB_VESA` off EFI
  GOP on a PC, which is guaranteed there. On a Pi it is not: mainline's
  `bcm2711-rpi-4-b.dtb` that `arm_dtbs.tar.gz` ships has the
  `brcm,bcm2711-hdmi0/1` nodes only vc4 binds to and **no**
  `simple-framebuffer`, and the node the VideoCore firmware would inject into
  *its own* DTB is suppressed as soon as `config.txt` enables `vc4-kms-v3d` —
  which current Raspberry Pi OS ships enabled. A Pi therefore had no console at
  all, and a healthy boot was indistinguishable from an early hang, which is
  what made forums topic 18229 unreadable. `CONFIG_DRM_VC4` now builds in, at a
  measured `Image` cost of +1,067,008 bytes (+3.8%); `DRM_V3D` stays off, being
  the 3D accelerator. The trap this ADR exists for is ADR-0010's again and it
  fired twice: `DRM_VC4` `depends on SND && SND_SOC` (HDMI audio is integral)
  and on `PM`, all three excluded by FOS, and missing any one makes
  `oldconfig` drop the driver **silently** — so assert it is *linked*
  (`nm vmlinux | grep vc4_`), never merely configured. Validated on real
  hardware 2026-08-27: first end-to-end FOS capture on a Raspberry Pi, which
  also first-exercised ADR-0015 and the `mount -t nfs` fix off QEMU. Guarded by
  `tests/checks/arm64-platform-config.sh`.

- **0019 — Microsoft 2023 CAs in User Mode.** Windows servicing is moving the
  boot manager to one signed by **Windows UEFI CA 2023**, and an image captured
  after that fails with `Security Policy Violation` on a target whose `db` has
  only the 2011 CAs (forums topic 18246). `fog.enrollsb` now applies
  Microsoft's own KEK-signed db updates, shipped in
  `rootfs_overlay/usr/share/fog/secureboot/`, on a machine in User Mode. This
  does not contradict ADR-0009: the trust comes from Microsoft's key, already in
  `KEK`. The write is an **append** (`0x67`): Microsoft signed it with the
  append bit, so a `0x27` write fails the signature and adds nothing. Each 2023 CA is added only where its 2011
  counterpart is already trusted, and only when `KEK` holds Microsoft's 2011
  key. `db` is re-read after each write, because efivarfs accepts bytes the
  firmware may not apply. The check runs **before** the already-trusted exit,
  because the reporting machine already trusted FOG. Guarded by
  `tests/checks/secureboot.sh` cases 41–50, which use the shipped files.
  Validated on OVMF with SMM, Secure Boot enforcing (2026-09-16); not yet on
  physical firmware.
- **0020 — TLS trust for the FOG server.** Every call to the server goes
  through `bin/fog.curl`; no call site runs `curl` directly or passes `-k`.
  With `fogpin=` on the kernel command line, the server's public key must hash
  to it (`-k --pinnedpubkey`; `-k` stays because a FOG-installer CA is in no
  bundle, and curl still enforces the pin). With no pin, the chain is checked
  against the CA bundle the init now carries; if it does not verify, FOS warns
  once and falls back to `-k`. The pin travels on the command line, not in a
  file injected into `init.xz`: iPXE delivers both over the same channel, an
  injected pin goes stale on certificate rotation, and a pin must come from
  wherever `web=` comes from. The `fogpin=` parser drops base64 padding, so
  `fog.curl` restores it. `fog.curl --node-pin <pin>` is the call to a storage
  node for the HTTPS image deploy: it pins the node's key in place of `fogpin=`,
  exits 2 with no request on an empty pin, and exits 90 on a mismatch. Guarded
  by `tests/checks/tls-trust.sh`.

- **0021 — initramfs for every arch.** x64/x86 now ship an xz cpio initramfs
  (same names, `init.xz`/`init_32.xz`) instead of an ext2 image booted as a
  classic initrd: mainline is removing `root=/dev/ram0` initrd support
  (January 2027), and fos#75 panics inside that loader. The server's
  `root=`/`ramdisk_size=`/`rootfstype=` are ignored once `/init` exists, so no
  server change is needed. Two traps: customizing the init is now an appended
  overlay cpio, not a loop mount (`xz --check=crc32` still required); and
  `CONFIG_SHMEM` was off, which made every "tmpfs" a size-ignoring ramfs, so
  `/tmp` was never capped. SHMEM/TMPFS are now on and `S00tmpsize` sizes `/tmp`
  from `ramdisk_size=` (FOG_KERNEL_RAMDISK_SIZE), clamped to half of RAM.
  Guarded by `tests/checks/initrd-format.sh` and `tests/checks/tmp-size.sh`.
- **0022 — OS class.** Sites no longer branch on osid lists such as
  `[5-7]|9|10|11`. `determineOS "$osid" "$family"` sets one global, `osClass`,
  and every site tests it. Frozen ids stay osid-keyed: 1 `xp`, 2 `vista`,
  3 `win98`, 4 `winother`, 5-7 `win7`. Every other id is family-keyed
  (`windows` gives `winmodern`, `linux`, `macos` gives `mac`, `other`), so a new
  Windows, Linux, macOS or Other id needs no FOS release. The family comes from
  `osfamily=` and is optional: empty means a built-in fallback for the ids FOS
  knows (8, 9-11, 50/51, 99), and a non-empty family from the server wins. The
  family is an argument, not a global: `fog.checkin` and `fog.debug` pass it,
  `fog.capone` passes the eighth field of the chosen Capone line (empty from a
  seven-field plugin) and exports it, so a Capone image never inherits
  another's. Empty family plus unknown osid, or a bad family on a non-frozen
  id, is fatal (ADR-0003). Do not add an osid comparison outside
  `determineOS()`. Guarded by `tests/checks/os-class.sh`.
- **0023 — task settings from hostinfo.php.** The server adds `taskinfo=1` to
  a registered host's task boot. `S99fog` then calls `loadTaskInfo()` once.
  The call comes before `S99fog` reads `isdebug` or `shutdown`. The `hostinfo.php` reply then
  overrides the kernel line through `/tmp/hinfo.continue`, which `funcs.sh`
  sources in every script. Phase 1 keeps the kernel line as the fallback: any
  failure prints one line and changes nothing. `writeHostInfoOverride()` never
  sources the reply. It splits the reply into shell statements by quoting
  rules, keeps only `export NAME='one escapeshellarg token'`, and drops
  `hostadpass` and `hostproductkey`. Do not loosen that filter, and do not
  call `loadTaskInfo()` from a sub-script. The four `fogcontent*` statements
  (HTTPS image deploy, fos#126) go to `/tmp/fogcontent.vars`, never to
  `hinfo.continue`. FOS asks for them with `content=1` (not on the USB path).
  `readContentVars()` parses that file as text into the non-exported `ctUrl`,
  `ctPin`, `ctToken` and `ctManifest`. Never read the `fogcontent*` shell
  variables, and never source the file. `contentOn()` needs all four set and
  each name a plain global. HTTPS fails closed: only the server sending the four
  empty moves a deploy to NFS; any node failure fails the task with a line that
  names the node. After the one re-fetch, too, only all four empty means NFS;
  anything else fails the task. The one re-fetch covers a first 401 on the
  manifest or on a staged file (curl exit 0 or 63). After a staged 401, a new
  digest stages everything again. Right after `hinfo.continue`, `funcs.sh`
  unsets the four kernel-line `fogcontent*` names (`clearCmdlineContentNames()`).
  Each unset is probed in a subshell first. A readonly name stays set and is
  never read. FOS makes one `hostinfo.php` call per boot, plus that re-fetch.
  The exception is the re-fetch after a firmware admission (fogproject#3148).
  It carries the report token of the boot, which the server keeps, and it can
  post up to four times: a post with no complete reply is made again.
  `continueIntoFirmware()` makes one more after a deploy completed, for the
  Firmware Update task that the server queued behind it (fogproject#3147).
  `contentUpAskAgain()` makes one more before a capture that needs a new upload
  token (see below). `captureOsBeforeCheckin()` makes one more before a second
  capture of the same boot, after the first one completed, and it asks for an
  upload token as the boot did (fogproject#4496).
  Every other call ends the task's token on the server, so do not add a caller. A
  failed HTTPS stream or restore runs
  `wipefs -a` on its target before `handleError`; NFS is unchanged. Do not read
  `BASH_REMATCH` on this path: the kernel line can make it readonly. Right
  after the kernel line, `funcs.sh` removes every function named for a
  builtin (`fogBuiltinNames`) and every alias, and turns every builtin back
  on. `contentShellSafe()` repeats the POSIX entry and `unset -f` in a
  subshell, checks that `enable -n` and `alias` print nothing, and changes
  nothing in the caller. HTTPS stays off when it fails. Keep that block before
  anything else runs a builtin. The guard is a
  check against a simple shadow, not a boundary: a kernel line built to defeat
  it can do so (a read-only function that `funcs.sh` defines later, or
  read-only `unalias`/`enable`/`unset` shadows with an alias). The kernel line
  already runs commands as an admin. With `fosscripts=<group>`,
  both script trees come from the FOG server (over HTTPS, or HTTP on an
  HTTP netboot), never from a share:
  `fetchFosScripts()` goes through `fog.curl --strict`, checks each file's
  sha256 and size against the listing, and every failure fails the task.
  `bin/fog` sources `fog.postinit` at its top level, after
  `preparePostInitScripts()` staged the tree. Do not
  move that source into a function: a `declare` in a script would turn local.
  `completeTasking()` sources `fog.postdownload` only from
  `/tmp/fogscripts/postdownloadscripts/`, never from `/images`, and fails the
  task when that is not `$fosScriptsDir/`. With no `fosscripts` (an older FOG
  server), FOS reads the share as before. The late share mount is best
  effort. Do not bind anything over `/images/postdownloadscripts`: the share
  can swap in a symlink between the check and the mount. A script uses
  `${postdownpath}`; a hard-coded `/images/postdownloadscripts/` path reads the
  unchecked share. The report token is fogproject#2549.
  `fetchHostInfo()` sends `report=1` on every call. `moveReportToken()` then
  moves the `fogreporttoken` statement to `/tmp/fogreport.vars`. It does this
  before any caller reads `hinfo.txt`. A failed move removes both files.
  `reportTokenField()` reads the file as text at each of the six report posts.
  Never read the token from the environment. Never source the file.
  `completeTasking()` removes the file before the post-download scripts.
  `handleError()` removes it too. `contentCleanup()` must not remove it.
  It runs on every NFS deploy, before the inventory and disk health posts.
  The post-init scripts can read the token. They run before every report post.
  They are admin code with the kernel line's trust. The capture upload
  (fogproject#3028) adds three more names: `fogcontentupurl`,
  `fogcontentuppin` and `fogcontentuptoken`. They go to
  `/tmp/fogcontentup.vars`, never to `hinfo.continue`, `hinfo.txt` or
  `fogcontent.vars`. `moveReportToken up` takes them out of the reply. Only
  `readTaskInfo()` sends `contentup=1`, because each send mints a new
  token: once at boot (`loadTaskInfo()`), and once before each later capture
  of the same boot (`contentUpAskAgain()`), with no repeat.
  `contentCleanup()` leaves `/tmp/fogcontentup.ended` for a capture, and
  `fog.upload` asks again while it is there. Without that request a second
  capture would use NFS while the server holds the token. A boot
  request that failed before its post leaves the marker too. An earlier boot
  can have left a token on the server. When the second request also gets no
  host key, the capture uses NFS. A failed asking call, or
  upload values that are present but not usable, stop the task: the server
  may hold a token, and then it moves the capture only from the HTTPS staging
  folder. Guarded by
  `tests/checks/register-continue.sh`, `tests/checks/https-deploy.sh` and
  `tests/checks/report-token.sh`. The upload is guarded by
  `tests/checks/content-put.sh`.
- **0024 — Intel RST remapped NVMe.** On chipsets before 11th gen, BIOS "RAID
  On" hides each NVMe inside the SATA controller, and mainline cannot see it
  (fogproject#2269, Precision 3640). `linux.patch` carries the downstream
  `intel-nvme-remap` driver (CachyOS copy, rebased on 7.3) plus the Endless fixup
  `nr_res->parent = res->parent`. Without that line, some machines oops in
  `release_resource()` and do not boot. The driver acts only when the
  controller hides an NVMe; `ahci` binds as before otherwise. The NVMe shares
  one legacy INTx and gets no PCI-ID quirks. Upstream rejected the driver, so
  keep it until upstream supports remapping. The driver builds only on
  x86_64, so the `ahci` hunk that declines the controller is guarded by
  `CONFIG_X86_64`: the 32-bit kernel keeps mainline's `ahci` behavior. The
  initcall is `nvme_remap_drv_init` (`module_pci_driver` names it), not
  `nvme_remap_driver_init`. Blacklisting it hides the SATA ports behind the
  controller too. Guarded by `tests/checks/nvme-remap-patch.sh`.
- **0025 — Firmware Update trust chain.** `fwupdtool install` checks no
  trust, and fwupd marks a local remote's release as trusted, so
  `fog.fwupdate` checks it. The metadata must carry one LVFS PKCS#7 signature
  that verifies, and each CAB must hash to the SHA-256 in that metadata.
  `fog.conf` is written only after the signature passes. Each PKCS#7 blob is
  checked alone, in a `.jcat` FOS builds with the `Id` `firmware.xml.zst`.
  Accept only exit 0 plus a `PASSED pkcs7:` line. Do not go back to reading
  the output of one `jcat-tool verify` on the downloaded `.jcat`: it prints
  the unsigned item `Id` and the signer name as is, so a forged file prints
  its own PASSED line. The exit code alone fails every genuine file, because
  GnuTLS cannot check LVFS's post-quantum signature. The task stages a
  capsule on the one ESP (`FWUPD_UEFI_ESP_PATH`) and reboots. Its second pass
  judges the capsule after the reboot, and never stages or reboots. The task
  skips a capsule on BitLocker and with no ESP or more than one. It also skips
  a capsule when the firmware does not take capsules from disk. The dbx is its
  own task, `fog.fwdbx` (`mode=fwdbx`). It refuses on BitLocker. It also
  refuses when the update revokes a shim that FOG serves or a `*.efi` on any
  ESP. It checks the Authenticode hash and the X.509 chain. The chain check
  is `openssl verify` with the system CA store off, as EDK2 checks it. Each
  embedded certificate must load first, because verify exits 2 for a leaf it
  cannot load. Any exit code but 0 or 2 refuses. Never pass `--force` to
  `fwupdtool`.
  Guarded by `tests/checks/firmware-update.sh`,
  `tests/checks/firmware-first.sh`, `tests/checks/firmware-dbx.sh` and `tests/checks/openssl-binary-present.sh`.
- **0026 — Dead UEFI boot entries.** With `cleanbootentries=1` only, FOS removes
  the boot entries that a deploy left dead (`bootentry-funcs.sh`). It needs
  proof from the disk: the partition ID was on a target disk before this deploy
  and is on no disk now, or the partition is there and the boot file is not.
  Everything else stays, with a reason. One opt-in exception
  (`cleanorphanedbootentries=1`, fogproject#3989): a known system loader whose
  partition is on no connected disk goes too. Its proof: all PCI storage
  controllers have a driver and hide no disk, no Thunderbolt device waits for
  approval, all disks were read, and two scans are equal. `beSnapshot` must stay before the first
  write, right after `verifySelectedDisk`. `beCleanBootEntries` must stay before
  the completion post, because the server drops a report with no active task. A
  listing without the file is not proof: the kernel skips a FAT block that it
  cannot read, so FOS reads the whole partition once and looks again.
  `BootOrder` is written first, in one write, and its read-back decides. A
  cleanup never calls `handleError` or `handleWarning`. The check runs in a new
  `bash -p`: a subshell would inherit a readonly variable or a function that a
  post-download script left, and could remove a live entry. A new variable or
  `funcs.sh` function that the check uses goes in the lists in
  `beCleanBootEntries`. Do not use `efibootmgr` here: its `-B` deletes the
  variable before it writes `BootOrder`. Guarded by
  `tests/checks/boot-entries.sh`.
- **0028 — BitLocker clear key capture.** FOS captures a BitLocker partition
  whose key is unprotected on the disk, through a read-only mapping
  (`checkCaptureBitlocker()`). The image is plain NTFS and is not encrypted.
  Never write to such a partition and never move its table entry: a new writer
  on the capture path must skip `isReadOnlyPart`. Close the mapping before a
  table change. Every other BitLocker partition stops the capture. Guarded by
  `tests/checks/bitlocker-clear-key.sh`.
- **0029 — Shrink on a temporary layer.** A resizable capture shrinks a clear key
  partition on a `dm-snapshot` whose changes go to memory (`storeOnLayer()`), and
  makes the smaller table on a copy of the disk (`saveLayeredTables()`). Check
  `layerStatus` after each step that writes to a layer: a full layer loses writes
  without an error. Before partclone starts, a failure falls back to the full
  size; after that it stops the capture. A capture writes the original table back
  only when a step wrote the table (`sourceTableWritten`). A Windows that was
  shut down with Fast Startup is captured the same way: `checkFastStartup()` sets
  `cachedParts`, and then no step may write to any part of the disk. When it is
  not sure that nobody is signed in (`windowsSession()`), the capture stops.
  Guarded by `tests/checks/capture-layer.sh`.
- **0030 — All disks deploy: the target of each disk is decided first.**
  `checkImageDisks()` runs right after `findHDDInfo` for `mpa`, before every
  step that uses `$disks`. It uses Host Primary Disk, then the sizes to the
  byte, then the order. Never use the order with more possible targets than
  disks in the image, never choose a USB disk next to an internal one, and
  never let a disk that is too small help to choose: it only stops. A stop is
  for a disk outside the image that could get erased. If no such disk is at
  risk, warn and go on, as with a name for a disk that is gone. With fewer
  disks, the first ones of the image are deployed, with a warning.
  `verifyImageDisks()` stays just before the first write. Guarded by
  `tests/checks/all-disks-image.sh` and `tests/checks/all-disks-rules.sh`.
- **0031 — A capture finishes the journal of the source.** A capture writes the
  open changes of a Linux file system to their place before partclone reads it.
  A new step that writes to the source must run after `checkHibernatedLinux()`.
  Guarded by `tests/checks/hibernated-linux.sh` and
  `tests/checks/linux-journal.sh`.
- **0032 — With the passphrase, a LUKS partition is stored by what is inside.**
  Never write to the LUKS partition of the source: each cryptsetup call on it
  needs `--disable-locks` (without it, also `luksDump` and `close` repair the
  header), and LVM on it is activated with `setLvmReadOnly`. The passphrase is
  only in `luksPass` and `luksTyped`: never in an argument, a file, a
  here-string or an export, and xtrace stays off until `forgetLuksPass`. A
  deploy must find each problem in `prepareLuksDeploy`, before the first write.
  Nobody at the computer means a raw capture and a stopped deploy. Guarded by
  `tests/checks/luks-prompt.sh`, `luks-deploy.sh`, `luks-capture.sh` and
  `luks-config.sh`.

General conventions to preserve when editing `funcs.sh`/`partition-funcs.sh`:

- Both libraries hardcode `/usr/share/fog/lib` as their own path and expect to
  run inside the built init; the only way to unit-test them off-target is the
  sandbox-and-stub mechanism the `tests/` harnesses already use — follow that
  pattern for new tests rather than inventing another.
- Fatal conditions go through `handleError` (aborts the task); recoverable/
  informational ones through `handleWarning`. New failure paths in the
  partition, wipe, or LVM code should be fatal per the ADR-0003 precedent
  unless there's a specific reason to just warn.
- A `while read` loop whose body can reach `debugPause` (also through
  `checkStatus` or `handleError`) reads its list on fd 3 (`read -r -u 3 … done 3<`).
  On stdin, the pause takes the next line of the list, and that item is skipped.
- `*FileName()` helper functions are the single source of truth for on-disk
  sidecar/metadata filenames — reuse them rather than constructing paths
  inline.
