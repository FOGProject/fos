# FOS dev test harnesses

Dev-only tests. They live outside `Buildroot/board/FOG/FOS/rootfs_overlay`, so
nothing here ever enters the built init.

## run-all.sh — the whole suite

```sh
sh tests/run-all.sh                   # every check, $(nproc) at a time
FOG_TEST_JOBS=4 sh tests/run-all.sh   # at most 4 checks at once
FOG_TEST_JOBS=1 sh tests/run-all.sh   # one at a time
```

The runner runs each `checks/*.sh` with `bash` as a separate job, up to
`FOG_TEST_JOBS` at once (default: `nproc`). When all of them have finished, it
prints one line for each check in name order: `ok    <name>`, or
`FAIL  <name> (exit N)` followed by the check's output, indented. Then it runs
`golden/run.sh check` on its own and prints that line. A `host-commands` line
follows only when a check reached a command of this computer. The last lines are
`N passed, M failed` and, on a failure, `failed: <names>` on stderr. Before the
totals, the runner lists the 15 slowest checks with their seconds. The exit
status is 0 when every check passed, 1 when one failed or reached a command of
this computer (see below), and 2 when `awk` is not gawk or `FOG_TEST_JOBS` is not
a positive integer.

The checks run in parallel, so a new check must follow these rules:

- Use `mktemp` (or `mktemp -d`) for every temporary file and directory. Never
  write to a fixed path, in the repo or under `/tmp`.
- Stop when `mktemp -d` fails: `SANDBOX="$(mktemp -d)" || exit 1`. With an empty
  variable, `"$SANDBOX/tmp"` is the real `/tmp`. `sandbox-is-checked.sh` refuses
  a line without the check.
- Bind any server to port 0, and read back the port it got.
- Do not depend on another check: on its output, its files, or its order.
- Do not read stdin. The runner gives each check `/dev/null`.
- Put a double on `PATH` for each `umount`, `mount`, `reboot` and `poweroff` that
  the code under test reaches. `handleError` alone runs `umount /ntfs`. In the
  runner these four write the call to a file and return 1, and at the end the
  line `FAIL  host-commands` names each check that reached one. Outside the runner
  nothing catches them.

When a check fails only in the full run, run the suite with
`FOG_TEST_JOBS=1`. A check that passes then is interfering with another check.

### Parts and timings

CI runs the suite in four parts, on four machines:

```sh
FOG_TEST_PART=2/4 sh tests/run-all.sh                   # the second of four parts
FOG_TEST_LIST=1 FOG_TEST_PART=2/4 sh tests/run-all.sh   # only list its checks
```

Every check is in exactly one part, whatever the number of parts is.
`golden/run.sh check` runs in part 1. `checks/run-all-parts.sh` pins this. The
required check `fos / tests` passes only when all four parts passed. The parts
are in FOGProject/fog-workflows, `fos-tests.yml`.

`timings.txt` holds the CPU seconds of each long check. It decides only which
part a check is in, and in which order the checks start: the longest first. A
check that the file does not name counts as short, so a new check needs no line
there. When one part takes much longer than the others, look at the "slowest
checks" lists at the end of the CI logs, and measure those checks again with
`bash -c 'time tests/checks/<name>.sh'` (user plus sys). The CI lists show the
elapsed time, which neighbors make longer. A wrong number costs balance, never
coverage.

### The nightly run

FOGProject/fog-workflows runs the suite on `master` each night
(`fos-nightly.yml`). It runs the same checks as a pull request, but two of them
try more random cases:

| Check | Pull request | Nightly |
|---|---|---|
| `all-disks-rules.sh` | `SEED=3`, `LAYOUTS=300` | a new `SEED`, `LAYOUTS=3000` |
| `deploy-size-before-erase.sh` | a random `SEED`, `SEEDS=2` | a new `SEED`, `SEEDS=20` |

A failed check prints the seed. To repeat it, run the check with the same
numbers:

```sh
SEED=<n> LAYOUTS=3000 tests/checks/all-disks-rules.sh
SEED=<n> SEEDS=20 tests/checks/deploy-size-before-erase.sh
```

The result of the last nightly run is the badge "FOS nightly tests" in the
README of the repository. A red night opens an issue with the label
`ci-nightly`, or adds a comment to the open one.

## ovmf-fwupd-helper.sh — the fwupd EFI helper under Secure Boot

`run-all.sh` does not run this probe, because it needs QEMU, OVMF and a built
helper. It boots the helper in OVMF with disposable keys. The signed helper
must start through the firmware `db` and through the shim with a MOK. An
unsigned helper, and a signed helper whose key is not enrolled, must be
refused. A bad capsule must leave the update variable, the boot entry and the
capsule behind, because the FOS task has to clean them up (ADR-0027). The probe
stops first if Secure Boot is not on.

```
tests/ovmf-fwupd-helper.sh fwupdx64.efi shimx64.efi OVMF_CODE.secboot.fd OVMF_VARS.fd OVMF_VARS.secboot.fd
```

Set `FOG_OVMF_LOG_DIR` to an existing directory to keep the logs.
Set `FOG_OVMF_TIMEOUT` in seconds if the emulator needs more time. The
capsule-free firmware `db` and Shim/MOK cases also read back the helper's
persistent debug log, which is the execution evidence used by the physical
BootNext probe.

## golden/ — output differential harness

Proves that refactors of the shared libraries (`funcs.sh`,
`partition-funcs.sh`) change no observable output. It drives the
deterministic, refactor-targeted functions over a fixed battery of inputs and
compares the result against a committed fixture:

```sh
tests/golden/run.sh capture   # write fixtures/golden.txt (run BEFORE a refactor)
tests/golden/run.sh check     # regenerate and assert byte-identical to the fixture
tests/golden/run.sh print     # dump current output to stdout
```

Covered: every `*FileName()` output string, and the `doInventory` dmidecode and
base64 blocks. `tests/checks/hostname.sh` pins the registry commands of
`changeHostname`.

The library hardcodes `/usr/share/fog/lib` paths and calls hardware tools, so
the harness sources a sandbox copy with those paths rewritten and the external
tools stubbed deterministically. The fixture is therefore machine-independent.

Workflow for a refactor: run `check` on a clean tree (should pass against the
committed fixture), make the change, run `check` again — it must still pass.

## checks/ — assertion harnesses

Pass/fail assertions for behavior that a single golden output stream can't
express (e.g. "does this function abort or not?"). Each script runs a battery of
cases and exits non-zero if any fail.

```sh
tests/checks/sector-size.sh   # validateImageSectorSize() refuses on a
                              # logical-sector-size mismatch, allows on match, refuses when the
                              # sector size of the target cannot be read,
                              # reformats an NVMe target to the image's sector
                              # size when it exposes a matching LBA format, and
                              # names the device class (eMMC/UFS/virtual/NVMe)
                              # in the refusal when the target's size is fixed.
                              # With the first multicast stream open, one
                              # countdown serves all disks, and each disk is
                              # named before it is formatted (fogproject#3538)
tests/checks/fill-engine.sh   # the whole-disk fill engine (processSfdisk +
                              # fillSfdiskWithPartitions + fill_disk in the awk):
                              # 4Kn sector-size rescaling keeps a small partition
                              # alive, the GPT backup-header clamp holds, no
                              # partition comes out below its minimum size when
                              # the disk has room, and an unusable computed table
                              # aborts instead of being written
tests/checks/resize-engine.sh # the capture-time shrink (processSfdisk +
                              # resizeSfdiskPartition + resize_partition in the
                              # awk), the deploy engine's sibling: the disk's own
                              # last-lba is passed through rather than recomputed,
                              # the byte-count argument is divided by the LOGICAL
                              # sector size (not the alignment quantum) so a 4Kn
                              # shrink asks for an eighth as many sectors rather
                              # than eight times too many, that division rounds up
                              # so a partition is never smaller than the
                              # filesystem already shrunk into it, and a valid 4Kn
                              # shrink reaches the sfdisk write (ADR-0016)
tests/checks/sfdisk-quoted-commas.sh
                              # a GPT sfdisk -d line with a comma inside a
                              # quoted value (ChromeOS attrs="GUID:49,56", a
                              # name with a comma): resize and filldisk keep it
                              # intact, the table is accepted by sfdisk
                              # --no-act, and the corrupted-name case still
                              # yields its attrs. A failed table write raises
                              # the error and expands nothing before it
tests/checks/dots-line-closed-on-error.sh
                              # a dots() line still open when handleError or
                              # handleWarning prints its banner: the line is
                              # closed with Failed (Warning for handleWarning)
                              # and the banner starts on the next line; a line
                              # a caller already closed with echo (a word or a
                              # value, in any branch) gets no second Failed;
                              # echo -n keeps it open. Also: both put the modes
                              # of the terminal back that a dead partclone left
                              # off (python3 opens a real pty)
tests/checks/move-partition.sh
                              # movePartition(), which closes the gap a capture-
                              # time shrink leaves on a GPT disk: each partition
                              # is looked up by its exact device name, so sda1
                              # never also matches sda14/sda15 (Debian/Ubuntu
                              # cloud images, fos#189)
tests/checks/restore-moved-table.sh
                              # an error while a resizable capture has the
                              # partitions shrunk or moved in the table (GPT and
                              # MBR): handleError() puts the original table
                              # back once, from a local copy, before it
                              # expands a partition. A restore that
                              # fails prints the table. A read of the disk
                              # decides if a write worked, and an empty or cut
                              # copy on the share does no harm to the source.
                              # The shrunken file systems grow back after the
                              # report. An image file that cannot be written
                              # stops the capture: sgdisk -b exits 0 then
tests/checks/capture-cut-off.sh
                              # power lost in a resizable capture (ADR-0033,
                              # fos#360): the recovery record before the first
                              # partition, and the next capture that puts the
                              # table and the file systems back. Also: a cut
                              # in the write of the record, Fast Startup, a
                              # table or a partition that somebody changed
                              # after the cut, and a disk with no room for the
                              # record. The disks are image files. Needs
                              # sfdisk, flock and mke2fs. Single cases need
                              # sgdisk, or mkfs.btrfs and mkntfs
tests/checks/partition-table-read.sh
                              # the reads of the source's partition table
                              # (saveSfdiskPartitions, saveLocalTableCopy, their
                              # callers, saveGRUB and saveImageTable): up to
                              # three tries, and no good read or a cut file stops
                              # the capture before this step writes to the disk,
                              # each with its own message. A disk on which the kernel has no
                              # partitions goes on as before
tests/checks/boot-loader-copy.sh
                              # d<N>.mbr (saveGRUB, restoreGRUB): a capture saves
                              # everything before the first partition, 1 MiB at
                              # most, with sectors of 512 and of 4096 bytes. A
                              # deploy writes the file up to the first partition,
                              # also a sparse one, and never into that partition
                              # (the GPT backup can be one block too long).
                              # Without a sector size both stop. The header of an
                              # old GPT on an MBR disk does not make the image a
                              # GPT one. Needs gdisk and fdisk, else it fails
tests/checks/source-file-systems-back.sh
                              # the same with the real ntfsresize, resize2fs,
                              # sfdisk and sgdisk on image files: after an error
                              # of a resizable capture (partclone, a half
                              # shrink, the table, the last expand, a second
                              # try) NTFS and ext4 fill their partitions again,
                              # or one line says what to do. The boot loader
                              # file of the image keeps the sectors after the
                              # GPT. Needs the packages ntfs-3g, e2fsprogs,
                              # gdisk, fdisk, util-linux, bc and gawk (Debian
                              # names), else it fails
tests/checks/overlap-and-tiny-partitions.sh
                              # two-way overlap test in procsfdisk.awk
                              # check_overlap, 1-sector partitions kept by
                              # filldisk, a refused move left in place, and
                              # type 5/f/85 extended containers (fos#286)
tests/checks/capture-fixparts-guard.sh
                              # runFixparts() on a capture (type=up): the
                              # source disk is never repaired, so a failed
                              # sgdisk -v and a GPT-MBR disk raise an error
                              # naming the disk, and fixparts never runs. A
                              # deploy and a mode task still run fixparts
                              # (fos#283)
tests/checks/one-partition-identifiers.sh
                              # a deploy of one partition writes no disk GUID
                              # and no partition type or GUID. A deploy of the
                              # whole disk writes them (fogproject#4683)
tests/checks/hybrid-mbr.sh
                              # a GPT disk with a hybrid MBR (fos#283): a
                              # capture records each hybrid entry in
                              # d<N>.hybrid by matching it to a GPT partition,
                              # warns about an entry that matches none, keeps
                              # a protective table in d<N>.mbr, never writes
                              # the source on mps/mpa, and on a resizable
                              # capture puts the source's own table bytes
                              # back. A deploy rebuilds it with sgdisk
                              # --hybrid (EE first or last), restores each
                              # entry's boot flag and type byte at its new
                              # slot, and refuses a malformed d<N>.hybrid, a
                              # failing sgdisk and a disk that does not read
                              # hybrid. Disk doubles read and write an LBA0
                              # image, and the gdisk double reads the MBR
                              # state from those bytes
tests/checks/ntfs-shrink-retry.sh
                              # the NTFS branch of shrinkPartition() when the
                              # ntfsresize dry run fails with ENOSPC (ntfs-3g
                              # issue #142, fogproject#789): the target grows
                              # and is retried until a dry run passes, the
                              # real resize uses the size that passed, any
                              # other failure still aborts on the first try,
                              # and a volume nothing below its present size
                              # fits is recorded as fixed size instead
tests/checks/chromeos-fixed-raw.sh
                              # a partition with the ChromeOS kernel or rootfs
                              # GPT type GUID (any case) is listed as fixed
                              # size, shrinkPartition() skips it without e2fsck
                              # or resize2fs, and savePartition() captures it
                              # with partclone.imager so the dm-verity hash
                              # tree is kept; a Linux ext4 is unaffected (fos#288)
tests/checks/bitlocker-clear-key.sh
                              # a BitLocker partition with a clear key: the n,
                              # mps and mpa captures read a read-only mapping,
                              # write nothing to the partition, and close the
                              # mapping before each table change and after an
                              # error; every other BitLocker partition and a
                              # hibernated Windows stop first (fogproject#3764)
tests/checks/capture-layer.sh
                              # a resizable capture shrinks such a partition on
                              # a layer in memory (ADR-0029): partclone reads a
                              # device of the new size, d1.minimum.partitions
                              # and d1.mbr have it too, each reason to keep the
                              # full size has its text, an error or a leftover
                              # layer is closed, and the disk is the same before
                              # and after. A Windows that was shut down with Fast
                              # Startup is cleaned on such a layer; a signed-in
                              # user, or any doubt, stops the capture. The table
                              # tools are the real ones on
                              # an image file; the NTFS tools and partclone too
                              # where the host has them. dmsetup, losetup and
                              # mount are doubles
tests/checks/hibernated-linux.sh
                              # a Linux that is hibernated (a swap area with a
                              # resume image, in LVM too) stops the n, mps and
                              # mpa captures before the first write, on all
                              # disks. For n and mps the other disks count only
                              # when the captured disk has a Linux; ordinary swap
                              # and a raw capture go on. mkswap makes the swap
                              # areas. Needs ntfs-3g
tests/checks/linux-journal.sh
                              # a file system with changes that are only in its
                              # journal (a power cut) is replayed before
                              # partclone reads it, in LVM too; a clean one is
                              # not written to; a replay that fails stops the
                              # capture; nothing is replayed next to a
                              # hibernated Linux. Real ext4, XFS and btrfs file
                              # systems in files. mount is a double, so a VM
                              # must prove the replay of XFS and btrfs. Needs
                              # xfsprogs and btrfs-progs
tests/checks/capture-small-files.sh
                              # the small files that beginUpload() writes itself
                              # (the fixed size list, the file system types and
                              # the swap UUIDs for n, the disk size for mpa): one
                              # that cannot be written stops the capture before a
                              # partition is shrunk or read, with the FOS message
                              # and no error line of bash (fos#348)
tests/checks/luks-prompt.sh   # the passphrase prompt (askLuksPass) on a pseudo
                              # terminal: each key, both limits, the end of the
                              # input, Ctrl-C and an error in the prompt. Checks
                              # the screen, the terminal modes after it and what
                              # the next reader gets
tests/checks/luks-deploy.sh   # the deploy of a LUKS image, from the first step of
                              # fog.download: every bad field, size, passphrase
                              # and multicast stop before the first write. One
                              # case makes a real container with 1 GiB of memory;
                              # in the others cryptsetup is a double. A raw LUKS
                              # image deploys as before
tests/checks/luks-capture.sh  # the capture of a LUKS2 partition through the real
                              # beginUpload(): what is stored, what is copied
                              # whole and why, and what stops. The real cryptsetup
                              # reads real containers in files; the mapping is a
                              # copy of a file, so a VM must prove that a clone
                              # starts. Each case compares the disks before and
                              # after, and searches for the passphrase
tests/checks/capture-facts.sh # what a capture tells the FOG server about each
                              # partition: size, file system, encryption, how it
                              # is stored and why it is raw (fogproject#4025). A
                              # failure there, or a server or proxy that refuses
                              # it, does not stop the capture, and the token is
                              # in no argument. It sources luks-capture.sh and
                              # capture-layer.sh for their rigs
tests/checks/all-disks-image.sh
                              # the All Disks type (mpa), through the real
                              # getHardDisk() and the end of fog.download: one
                              # case for each layout that deploys (same sizes,
                              # same number, USB stick, eMMC, RAID, Host Primary
                              # Disk, fewer disks with a warning) and for each
                              # that stops before the first erase (extra disk,
                              # disk too small, another sector size, a Host
                              # Primary Disk name for no disk, missing file, a
                              # disk that changed). The
                              # limit for GPT is compared with the real sgdisk. A
                              # capture names the disk that has no partitions, on
                              # the screen and in the task log
tests/checks/all-disks-rules.sh
                              # the choice of the disks for the All Disks type on
                              # 100 random layouts with a fixed seed: each result
                              # is compared with an independent model of the
                              # rules, and FOS writes to no disk that no name, no
                              # size and no number of disks chose. Also compared
                              # with the choice before ADR-0030: a deploy that
                              # worked writes no other disk now, and stops only
                              # for a USB disk. SEED=<n> and LAYOUTS=<n> try others
tests/checks/deploy-size-before-erase.sh
                              # checkImageFits(), for the types n and mps: a disk
                              # that is too small stops the deploy, and no byte of
                              # the disk changes, in multicast and debug tasks too.
                              # For a range of disk sizes the check is compared
                              # with the deploy without it, with the real sfdisk
                              # and sgdisk on a sparse file: GPT and MBR, sectors
                              # of 512 and 4096 bytes, and images with random
                              # sizes. A partition behind the end of an MBR disk
                              # gets a warning, but the deploy stops when no
                              # partition with a file is left. Old images and a disk
                              # size that is not known go on. An LVM partition on GPT
                              # gets its smaller size on a smaller disk, and
                              # nothing else in the table changes (fos#342).
                              # SIZES=<n> tries more sizes, and
                              # SEEDS=<n> more random images
tests/checks/xfs-grow.sh      # expandPartition() on a deploy (fos#346): each XFS
                              # partition is mounted, grown and unmounted, and
                              # so is each XFS and btrfs volume in LVM after its
                              # image is written. A mount, a growth or an unmount
                              # that fails is one warning and the deploy goes on.
                              # A capture, and handleError after an error,
                              # mount nothing, and a fixed size partition is
                              # left alone. mount and the grow tools
                              # are doubles: it needs no root
tests/checks/e2fsck-exit-codes.sh
                              # checkExtfs(): e2fsck exit 0, 1 and 2 pass after
                              # one -fp call, 4 or more gets one -fy pass, and
                              # only two passes at 4 or more fail; the
                              # shrinkPartition() ext pre-check no longer aborts
                              # on exit 1 (errors corrected, e.g. quota usage)
tests/checks/mbr-extended.sh  # MBR tables carrying an extended partition with
                              # logicals inside it (issue #150): the emitted
                              # table is ordered by partition number so sfdisk
                              # never meets a logical before its container, each
                              # logical keeps a gap for its EBR, the container is
                              # sized from its contents rather than scaled, and
                              # savePartition/restorePartition treat it as a
                              # container rather than partclone'ing it. Where a
                              # real sfdisk is present each computed table is
                              # also applied to a sparse file
tests/checks/error-report.sh  # the failure report handleError() sends to
                              # service/taskerror.php (fogproject#1206): it goes
                              # to the right URL with mac, sysuuid and the
                              # message, it is time bounded and url-encoded, the
                              # "\n" the callers embed is expanded before
                              # sending, nothing it does reaches the operator's
                              # console, a failed report still lets handleError
                              # reach its last box, and no $web means no
                              # attempt at all. The last box says what the real
                              # end of S99fog then does, power off or reboot
                              # (fogproject#4616)
tests/checks/client-ip.sh     # the client's IP address on the screen
tests/checks/vista-mbr.sh     # the boot sector correction of a Windows Vista capture
                              # (fogproject#4012): the interface that reaches a
                              # numeric web= server, else every interface, IPv4
                              # and global IPv6 on one line, no link-local or
                              # loopback, no name lookup, nothing from a failing
                              # ip; the banner, handleError() and handleWarning()
                              # show it, and the server reports do not carry it
tests/checks/disk-health.sh   # the SMART check on deploy and capture, diskHealthCheck()
                              # (fogproject#2354): every disk is recorded whatever
                              # diskcheck says, and only warn or block on a
                              # deploy acts on a failing disk (a capture never
                              # does, and sends source=capture),
                              # smartctl's failing bits (8, 16) fail a
                              # disk and its "could not ask" bits do not, an
                              # NVMe disk is read with nvme smart-log and
                              # ignores the temperature bit, warn reports and
                              # continues, block stops, only the failing disk is
                              # named, and fog.download calls it after
                              # findHDDInfo and before preparePartitions, and
                              # fog.upload calls it after findHDDInfo and
                              # before beginUpload
tests/checks/disk-diagnostics.sh
                              # the disk health record and the Disk Diagnostics
                              # task (fogproject#2354): diskHealthVerdict() is
                              # the one verdict, diskHealthDetail() maps smartctl
                              # -j JSON (ATA and NVMe fixtures) and is empty for
                              # an unreadable disk, the deploy path posts one
                              # source=deploy record per disk before a block
                              # stops, fog.diskdiag posts source=diagnostics for
                              # every disk with a self-test of passed, failed,
                              # aborted, timeout or unsupported, a failed POST
                              # never stops either flow, bin/fog has the diskdiag
                              # arm, and the task holds no writing command.
                              # getAllHardDisks() is covered too: the physical
                              # pool (md members in, arrays out) and the logical
                              # pool (arrays in, members of a running array out,
                              # members of a stopped array kept), Host Primary
                              # Disk naming one disk, a member, or two disks in
                              # its order, an array expanded to its members in the
                              # physical pool, no match as an error, and each
                              # caller pinned to its pool (testdisk and photorec
                              # logical; surfacetest and diskdiag physical)
tests/checks/firmware-inventory.sh
                              # the Firmware Inventory task (fogproject#2457),
                              # all of bin/fog.firmware with the real funcs.sh
                              # and doubles for fwupdtool, timeout and curl. No
                              # fwupdtool, a timeout (124), a non-zero exit, and
                              # output that is not a device list each skip with
                              # one reason line and still complete the task. An
                              # empty Devices list posts. A normal run posts
                              # once, the data argument is "@<file>", the file
                              # is one line, and urldecode then base64 -d gives
                              # the compact JSON byte for byte. A reply other
                              # than ## or a 404 prints Skipped with the reason,
                              # with one attempt. bin/fog has the firmware arm
tests/checks/firmware-update.sh
                              # the Firmware Update task (fogproject#2457 phase
                              # 2), all of bin/fog.fwupdate with the real
                              # funcs.sh and doubles for fwupdtool, jcat-tool,
                              # timeout and curl, over a fixture from a real
                              # fwupd 2.0.4 scan. Metadata and CABs come from
                              # service/firmware-cache.php; the signature is
                              # checked one PKCS#7 blob at a time (ADR-0025),
                              # so tampered metadata, no keys, no GnuTLS, a
                              # forged .jcat Id and a forged signer name are all
                              # refused with one reason line and no install. A
                              # CAB whose SHA-256 differs is not installed.
                              # A capsule-on-disk device is staged on the one
                              # ESP (FWUPD_UEFI_ESP_PATH), a marker is written
                              # there and the host reboots with the task open;
                              # the second pass judges each capsule from the
                              # new scan and never stages or reboots. BitLocker,
                              # no ESP, two ESPs, an ESP that does not mount
                              # and an NVRAM-only device each skip the capsule
                              # with a reason. dbx devices are left to
                              # fog.fwdbx. No call passes --force. The pick is
                              # the highest is-upgrade release under sort -V.
                              # The verdict comes from the re-scan (Done,
                              # pending reboot, failed), not the exit code. A
                              # failed download, a timeout and an unchanged
                              # version each print one reason line, and every
                              # case still scans, posts and completes. A debug
                              # run (isdebug=yes, the real debugPause) still
                              # handles every device. At most eight signatures
                              # are checked. The real dots keeps one dot after
                              # a long label. With -b, the overlay lvfs.conf
                              # and lvfs-testing.conf must equal the files
                              # fwupd built in fssource<arch>/, apart from
                              # Enabled. Storage node (fogproject#2874 slice
                              # 5c): CABs come from the node named by
                              # fwcacheurl/fwcachepin over fog.curl
                              # --node-pin (10 s, no -L), never the metadata;
                              # a curl error, a non-200, an empty reply or a
                              # hash mismatch falls back once with one line;
                              # both names come only from hinfo.continue, and
                              # a bad URL, a bad pin, or one without the other
                              # is no node. NVRAM delivery (ADR-0027): a whole
                              # temporary update and its check boot with the
                              # real fwupd-nvram.sh, over EFI variables in
                              # files and a helper with a real signature
                              # (needs openssl, and sbsign from Debian's
                              # sbsigntool; the check fails without them).
                              # Each refusal comes before the
                              # write grant and changes nothing
tests/checks/firmware-nvram.sh
                              # the functions of fwupd-nvram.sh on their own
                              # (ADR-0027): the grant, the staging, the cleanup
                              # after a power cut, BootOrder, and which folder
                              # and boot entry belong to the task
tests/checks/firmware-first.sh
                              # the firmware-first deploy (fogproject#2457 phase
                              # 4): bin/fog.download with fwfirst=1 runs
                              # fwRunUpdates after its own check-in, then
                              # images. Cases: the Firmware Update task keeps its
                              # order; no firmware step without fwfirst; no
                              # capsule; capsule staged (reboot, no completion,
                              # with or without the marker); second pass after
                              # the reboot; failed install, BitLocker and ESP
                              # skips still deploy; an ESP that does not unmount
                              # stops the deploy; fog.checkin waits on ##@WAIT;
                              # fwfirst=mc (fogproject#3147): the step runs
                              # before the check-in that joins the session, a
                              # capsule reboots before it, and ##@FAIL fails
                              # the task before the deploy
tests/checks/firmware-dbx.sh
                              # the Secure Boot dbx Update task (fos#248), all
                              # of bin/fog.fwdbx with the real funcs.sh and
                              # fwupd-funcs.sh, and the host's real openssl
                              # against a test PKI (Root, Inter, Leaf, Other,
                              # Unrelated) and PE images built by the test.
                              # fwupdtool's firmware-extract and
                              # efi-signature-list export are doubles built
                              # from fwupd 2.0.4's source. Refused: BitLocker
                              # (before any download), a revoked FOG shim or
                              # ESP *.efi by hash or by X.509 chain, a shim FOS
                              # cannot fetch or parse, MOK.der other than 200
                              # or 404, an ESP that does not mount, an entry
                              # type FOS does not check, a list fwupd's search
                              # skips, and a payload FOS cannot find. FOS
                              # cannot check a signature with no embedded
                              # certificate, or a signature or certificate
                              # that openssl cannot load. Each refusal scans,
                              # posts and completes with no install. The
                              # X.509 check runs without the system CA store.
                              # No call passes --force, and every call has
                              # FWUPD_UEFI_ESP_PATH. Storage node (fogproject
                              # #2874 slice 5c): the CAB comes from the node
                              # named by fwcacheurl/fwcachepin, the metadata
                              # from the FOG server, and a hash mismatch or a
                              # 404 falls back once. Both names are read only
                              # from hinfo.continue; the environment names no
                              # node
tests/checks/network-discovery.sh
                              # the Network Discovery task (fogproject#2477),
                              # all of bin/fog.netdiscovery with the real
                              # funcs.sh and doubles for lldpd, lldpcli, ip,
                              # sleep (it records the total and returns at
                              # once), the sysfs files and curl. The lldpcli
                              # double replays the fixtures in
                              # fixtures/network-discovery/, which are real
                              # `lldpcli -f json0 show neighbors details`
                              # captures from the built lldpd in two network
                              # namespaces joined by a veth pair. A veth port
                              # reports auto-negotiation false, so the real
                              # captures prove false stays false and is not
                              # turned into null. neighbors-autoneg-true.json
                              # is an EDITED COPY of neighbors-vlansubif.json
                              # with the flag set to true. lldpd
                              # runs with -r. The wait ends early when every
                              # interface with carrier has a neighbor, and at
                              # 65 seconds otherwise. An interface with no
                              # neighbor stays in the posted JSON, and a speed
                              # of -1 is null. No lldpd, an lldpd that does not
                              # start and a failed post print one reason line
                              # and still complete the task. bin/fog has the
                              # netdiscovery arm
tests/checks/lldpd-no-boot.sh
                              # lldpd never starts at boot: both configs name
                              # board/FOG/FOS/post-build.sh and the script
                              # removes /etc/init.d/S60lldpd. With -b <rootfs
                              # dir> (for example fssourcex64/output/target) the
                              # built rootfs has usr/sbin/lldpd and lldpcli and
                              # no lldpd init script
tests/checks/boot-report.sh
                              # the boot report, mode=bootdiag (fos#402): only
                              # allow-listed values of the kernel command line are
                              # in it, from dmesg and the console too; serial
                              # numbers, the system UUID, MAC and IP addresses and
                              # the host name are masked; a missing tool does not
                              # stop it; only USB drives are offered, and no file
                              # is overwritten; the end of the input ends the menu;
                              # S40network tries each card once for IPv4 and once
                              # for IPv6, then goes on, and S99fog
                              # runs the report before loadTaskInfo and mdadm
tests/checks/result-pause.sh
                              # a task that shows results goes on by itself
                              # after 10 seconds, a debug task waits; the Disk
                              # Surface Test reports bad blocks to the task log
                              # (fogproject#4438)
tests/checks/run-all-runner.sh
                              # tests/run-all.sh itself, on a copy in a mktemp
                              # tree with four throwaway checks: two 2 s
                              # sleepers finish together under 3.5 s with
                              # FOG_TEST_JOBS=4, the lines come in name order
                              # though the sleepers finish last, and a failing
                              # check prints its exit status, its output
                              # indented, and makes the runner exit 1 (fos#267).
                              # A check that reaches the umount or the mount of
                              # this computer fails the run and is named
tests/checks/run-all-parts.sh # the parts of the runner (FOG_TEST_PART): every
                              # check is in exactly one, golden/run.sh check is
                              # in part 1, a failed part fails, and a part with
                              # no check is an error
tests/checks/network-ipv6-fallback.sh
                              # getAddress() in S40network. With ipv6boot=1 on
                              # the kernel line, three IPv6 attempts run first
                              # and make no IPv4 request. Then the same three
                              # IPv4 attempts as a boot without ipv6boot run.
                              # A stateful DHCPv6 lease and a SLAAC address
                              # each count as success. An IPv4 attempt stops
                              # udhcpc6 first, so its DNS lines go. ip, udhcpc
                              # and udhcpc6 are stubs, so no network is touched
tests/checks/network-static-ip.sh
                              # staticip=, staticgw= and staticdns= in S40network
                              # (fos#297). The whole script runs with stubs. The
                              # address is set before the server check, with no
                              # DHCP request of either family. A card that fails
                              # loses the address before the next card gets it.
                              # A bad value touches no card and stops. Without
                              # staticip= the boot is DHCP, as before.
                              # staticip=ask asks for the card and the values,
                              # repeats a question after a bad answer, asks
                              # again when the server does not answer, and stops
                              # when there is no keyboard input
tests/checks/network-ipv6-storage-v4boot.sh
                              # ensureStorageFamily() in funcs.sh, called before
                              # each NFS mount. A PC that booted over IPv4 has
                              # IPv6 off. When storage= is the bracketed IPv6
                              # form, IPv6 comes up on the interface with the
                              # IPv4 default route, and IPv4 stays. This holds
                              # for storage= on the kernel line and for storage=
                              # from loadTaskInfo. An IPv4 address, a host name,
                              # no storage=, and a PC with a global IPv6 address
                              # (ipv6boot=1) get no bring-up. A failed bring-up
                              # prints one line, and the mount still runs. With
                              # no IPv4 default route, the interface with a
                              # global IPv4 address is used. With no IPv4
                              # interface, one line says so. The real
                              # bin/fog.mount runs. ip, udhcpc6 and mount are
                              # stubs
tests/checks/udhcpc6-resolv.sh
                              # the resolv.conf lines of default6.script. They
                              # carry no "# <interface>" tag, because busybox
                              # nslookup rejects a tagged address. The script
                              # removes only the lines it wrote. The tagged
                              # lines of the IPv4 script survive. See
                              # fogproject#2152
tests/checks/empty-mac-fallback.sh
                              # what $mac is when the server sent none
                              # (fogproject#1767). A FOG 1.5 server builds a
                              # menu-started task's kernel line with an empty
                              # mac= for any machine with no host row, and $mac
                              # is how FOS names itself to taskerror.php,
                              # progress.php and the Secure Boot report for the
                              # whole run -- so an empty one makes every report
                              # anonymous and silently discarded. The check
                              # pins that an empty or absent mac= is answered
                              # from the NICs, that a mac= the server DID send
                              # is kept and costs no lookup, that a USB boot's
                              # own /tmp/hinfo.txt answer still wins, and that
                              # the result is exported so a child process (the
                              # backgrounded fog.statusreporter) sees it. Its
                              # ip double reproduces FOS's OWN busybox output,
                              # which omits the `state`/`group` fields a
                              # distribution's ip prints -- getMACAddresses
                              # reads field 11, so a stub built from the host's
                              # format returns junk and fails correct code
tests/checks/debug-ssh-keys.sh
                              # installDebugSshKeys() for debug tasks
                              # (fogproject#2193). The keys come only from the
                              # stored hostinfo.php reply: a debugsshkeys kernel
                              # argument is ignored when the reply sends the
                              # field empty, sends none, or is absent. Only
                              # public key lines are written, never an option
                              # line. The file is 0600 in a 0700 .ssh, and the
                              # home loses group write for sshd StrictModes.
                              # Only global addresses are printed. The ip double
                              # is a capture of FOS's busybox ip -o addr show
tests/checks/https-deploy.sh
                              # The HTTPS image deploy (fos#126, ADR-0023):
                              # content values, manifest digest, staged files,
                              # one hostinfo.php call per boot. The script trees
                              # are in fos-scripts.sh, not here
tests/checks/content-put.sh
                              # The capture upload over HTTPS (fogproject#3028):
                              # contentPut() pieces, offsets, commit size and
                              # SHA-256, the failures that name the file and the
                              # status, the bare first file name, the routing of
                              # the fogcontentup* lines, readContentUpVars(), and
                              # contentup=1 sent only by the taskinfo call at
                              # boot and before a later capture of the same
                              # boot; a failed asking call or unusable values
                              # stop the task
tests/checks/fos-scripts.sh
                              # The scripts FOS runs as root. With fosscripts=<group> both trees
                              # come from the FOG server through fog.curl
                              # --strict: post-init mounts nothing, a share
                              # copy never runs, an empty list runs nothing,
                              # and every failure (404, 503, 413, size, sha256,
                              # caps, listing, curl, --strict refusal) fails
                              # the task. fosscripts must be a plain 1-10 digit
                              # global. An http web= fetches from the server
                              # with the same checks. No fosscripts reads
                              # the share as before. Post-download is fetched before any disk
                              # write on NFS and multicast deploys, and only
                              # that copy is sourced. A USB boot takes
                              # fosscripts from the hostinfo reply. fog.curl
                              # --strict never uses -k without a pin
tests/checks/fos-secrets.sh
                              # The secrets of the post-init and post-download
                              # scripts (fogproject#2607). One POST to
                              # fossecrets.php with the token in the body only.
                              # FOGSECRET_<NAME> is a plain variable, set around
                              # each source and unset after it, never exported.
                              # The 0600 file goes at handleError and task end.
                              # A refusal or a 404 sets nothing; an http://
                              # web= sends no request
tests/checks/kernel-line.sh
                              # The kernel-line loop in funcs.sh and in
                              # S40network (fos#254). A word that fails in its
                              # eval (a=x;b=1 exits 127, i915.modeset=0 exits 1)
                              # never ends a set -e shell, and the next word
                              # still sets. funcs.sh is sourced whole from a
                              # sandbox copy; the S40network loop is cut out
tests/checks/memory-serials.sh
                              # The memory-module serials FOS posts as
                              # memserials= (fogproject#2329): one line per
                              # SMBIOS type 17 device in table order, read from
                              # the raw dmi-sysfs structures as iPXE reads offset
                              # 0x18 (dmidecode hides an empty slot's
                              # serial), base64 on one line, and on every
                              # registration and inventory POST.
                              # The structures are built byte by byte in the
                              # sandbox
tests/checks/man-reg-fields.sh
                              # regfields= in fog.man.reg (fogproject#2189).
                              # Without it, every y/N question is asked as
                              # before. With it, a listed field is asked with no
                              # y/N question, any other field is skipped, and a
                              # group or image is picked from a whiptail list.
                              # A listed deploy or domain still asks y/N.
                              # The pick reaches the POST as base64. The listing
                              # double is a capture of grouplisting.php, which
                              # sends literal \t and \n escapes
tests/checks/server-post-reporting.sh
                              # callServer() and every script that talks to the
                              # FOG server (fogproject#1380): a connect failure,
                              # an HTTP >= 400, a 2xx with an EMPTY body and a
                              # real answer are told apart rather than all
                              # printing as one blank "Error returned:", and the
                              # three get distinct return codes so a caller can
                              # tell a dead server from an endpoint that answers
                              # nothing on purpose. An empty 200 points at the
                              # PHP error log because a PHP fatal is not
                              # catchable server-side; a multi-line body survives
                              # the -w status split; trailing newlines are
                              # stripped, because every caller compares the reply
                              # against a bare sentinel ("##") and used to get
                              # that stripping free from $(curl ...). GET when no
                              # data is passed, POST when there is. And -- the
                              # case that matters -- the caller can still read
                              # serverReason after the call, since $(callServer
                              # ...) runs in a subshell that discards it, so no
                              # call site anywhere in the overlay may wrap it,
                              # and raw curl may read a reply only in the
                              # exceptions named in the check
tests/checks/secrets-on-stdin.sh
                              # no token, key or login is an argument of curl.
                              # callServer(), fogLogin(), fetchHostInfo(),
                              # reportDiskHealth(), reportToServer() and both posts of
                              # fog.statusreporter run against the REAL curl and
                              # a local server, also through a 307. Each body is
                              # byte for byte the one of the old arguments, no
                              # post reads the stdin of its caller, and the exit
                              # code is curl's. Needs curl, jq and python3
tests/checks/waiting-time-text.sh
                              # sec2string() prints a time with units: "1 min 5 s",
                              # and "0 s" for zero
tests/checks/upload-token-kept.sh
                              # after hostinfo.php was asked with contentup=1,
                              # no call in the same boot asks without it before
                              # the capture ends: the server ends the upload
                              # token then (fogproject#4130). A caller of
                              # fetchHostInfo() that is not in the list fails
tests/checks/hostinfo-booted-host.sh
                              # fos#377: every caller of fetchHostInfo() asks
                              # for the host of the kernel line's mac=, also
                              # when the network adapter belongs to another
                              # host with a task, and when an administrator
                              # added a mac= to the line (iPXE and U-Boot). USB
                              # and a registration send the MACs of the network
                              # cards. A task boot whose line has no valid MAC
                              # asks which cards are of the host, in each
                              # language of the server, and runs only when the
                              # reply is for the host and the task of the line
                              # (lines and replies of 1.7.0, 1.8.1 and 1.9). The
                              # key, hostinfo.php, the inventory of a deploy and
                              # each post get the same MAC. The
                              # replies are captured from a real server
                              # (fixtures/hostinfo-booted-host)
tests/checks/usb-boot-refusal.sh
                              # fogproject#4547: a USB boot whose hostinfo.php
                              # request is refused. Only a reply with the
                              # settings line is sourced, and any other reply
                              # is removed. With no mode and no type, bin/fog
                              # stops and shows the text of the server, or that
                              # it did not answer. With a mode (the registration
                              # entries of the USB menu), its script runs.
                              # Also the end of a USB boot (fos#388): the
                              # shipped S99fog starts the shipped bin/fog. The
                              # computer powers off or restarts as the reply
                              # says, also after an error, and the box says the
                              # same. A debug task opens the debug shell, and
                              # each "fog" typed there with a clean environment
                              # starts the task. shutdown= on the kernel line
                              # wins, a mode= there means that the reply does
                              # not count, and a host description or a wrong
                              # value is never a setting
tests/checks/shutdown-at-checkout.sh
                              # the shutdown flag at task end (fogproject#2286).
                              # callServer() reads the X-FOG-Shutdown response
                              # header into serverShutdown (and X-FOG-Next into
                              # serverNext, fogproject#3147): 0 and 1 are kept,
                              # absent or any other value is empty, and a
                              # multi-line body or a body ending in "1" is not
                              # mistaken for it. fog.imgcomplete writes 0 or 1
                              # to /tmp/shutdown.fog once the server says "##",
                              # writes nothing without the header, and removes a
                              # stale file. resolveShutdown() lets the file win
                              # over shutdown= unless shutdownforced=1 (the full
                              # truth table). S99fog calls it before it powers
                              # off or reboots, and a failed poweroff still ends
                              # in reboot -f. The curl doubles build their reply
                              # from the -w string callServer passes
                              # (tests/lib/curl-writeout.sh)
tests/checks/checkin-no-task.sh
                              # the check-in of a task that is gone. The shipped
                              # checkin() and callServer() run: 12 replies in a
                              # row with X-FOG-Task: none stop FOS with the
                              # server's text. A queue place, ##@WAIT, an error
                              # that carries the header, an empty reply and a
                              # failed connection start the count again. With no
                              # header (an older server) FOS waits without a
                              # limit
tests/checks/task-id-in-posts.sh
                              # the task ID in every check-in and checkout, the
                              # blame, the progress, the reports
                              # (fogproject#4576) and a later request for the
                              # settings (fogproject#4587). It is the number that
                              # the server sent for this boot, never the kernel
                              # line's. With no number, and in a debug task, the
                              # posts are as before; a debug task asks for the
                              # settings with its type. A task that is gone stops at
                              # the check-in or the checkout with a clear text
                              # and sends no error report
tests/checks/tls-trust.sh
                              # fog.curl, the TLS trust decision on every FOS
                              # call to the FOG server (fos#102, ADR-0020). Runs
                              # the shipped fog.curl against REAL curl and a
                              # local HTTPS server with a throwaway CA, because
                              # what is under test is what curl does with a real
                              # certificate. A matching fogpin= connects to a
                              # server no bundle trusts, with or without its
                              # base64 padding; a wrong pin refuses with exit 90
                              # even when the bundle trusts the server; with no
                              # pin a trusted chain verifies and an untrusted one
                              # warns once and falls back to -k; a network
                              # failure records nothing. No call site may run
                              # curl directly or hand fog.curl a -k
tests/checks/boot-token-reporting.sh
                              # fogtoken= (forum 18086): an unregistered host's
                              # boot token rides on check-in, progress,
                              # completion, the error report and blame, even
                              # with capone=1; with no token every post is
                              # unchanged and capone still skips check-in and
                              # completion; handleError never prints the token
tests/checks/replace-host.sh
                              # bin/fog.replacehost (fogproject#3049): preview
                              # before commit, expectmacs echoes the preview's
                              # macs=, a No sends nothing, a refusal runs no
                              # inventory, a hostile reply is printed and never
                              # run, retry only on return 1 or 2
tests/checks/man-reg-login.sh
                              # fogLogin() in lib/reg-funcs.sh: the password
                              # reaches the server byte for byte, one accepted
                              # login is asked once, three rejections leave no
                              # credential
tests/checks/register-continue.sh
                              # continueIntoTask: after registering with deploy
                              # now, FOS deploys in the same boot when the server
                              # says samebootok='1' and no Secure Boot key was
                              # written; otherwise (or on an old server) it
                              # returns and the host reboots as before. The
                              # host-info reply stays 0600 and is removed. Also
                              # continueIntoFirmware (fogproject#3147): S99fog
                              # runs the Firmware Update task that is queued
                              # behind a deploy, with its own variables, before
                              # the final action; no variables means a reboot.
                              # After a registration FOS asks for the task of
                              # the MAC in X-FOG-Host-MAC (fogproject#4550):
                              # no header means the network cards, and any other
                              # value means no task in this boot.
                              # S99fog ends that boot with the shutdown
                              # settings of the deploy only (fos#388), not with
                              # those of the kernel line, also when the deploy
                              # or a firmware update behind it fails.
                              # When no task starts, the screen says why for 10
                              # seconds (fos#390): the key request failed or was
                              # refused, or hostinfo.php failed or refused; a
                              # task that needs a restart gets one line. A text
                              # of the server is one line of 300 characters that
                              # runs nothing, and no key, token or password shows.
                              # Also
                              # loadTaskInfo (ADR-0023): with taskinfo=1 on a
                              # non-USB boot the task settings from hostinfo.php
                              # override the kernel arguments through
                              # hinfo.continue (0600, non-export statements and
                              # hostadpass/hostproductkey dropped); a refused
                              # key, an error body or a failed request leaves
                              # the kernel arguments in force
tests/checks/status-reporting.sh
                              # fog.statusreporter: what actually reaches
                              # the server while a task images. It reads
                              # partclone's /tmp/partclone.json, and the check
                              # feeds it documents a real partclone 0.3.56
                              # wrote. It once treated the producer's snapshot
                              # file as a stream, emptying it after every read,
                              # which posted an EMPTY status whenever the read
                              # landed between that and the next tick. The
                              # check pins that the producer's file survives a
                              # read, that a partial, foreign or "bitmap"
                              # document sends nothing, that a failing jq or
                              # awk neither ends the loop nor writes on the
                              # console, that an unchanged value is not re-posted
                              # every three seconds (a host lookup, a task
                              # load, an image load and a save per post, times
                              # every client in a multicast), that it IS
                              # re-posted on the keepalive interval so a quiet
                              # client and a stalled one are distinguishable in
                              # the server's log, and that the poll loop
                              # contains no `continue` -- the old empty-MAC
                              # guard jumped past the sleep and span at 100%
                              # CPU. The spin is measured from /proc, not from
                              # `ps -o time=`: the loop burns its time in the
                              # processes it forks, so ps reports 00:00:00 for a
                              # process eating a core
tests/checks/link-speed-reporting.sh
                              # fog.statusreporter appends the NIC link speed
                              # (Mb/s, from the interface whose MAC matches) as
                              # an 8th field of the 7-field status line, only
                              # when the speed is known. -1, 0, empty,
                              # unreadable, or no matching interface sends the
                              # line unchanged (fogproject#2391)
tests/checks/fwupd-patch-applies.sh
                              # each patch in Buildroot/package/fwupd applies,
                              # with Buildroot's own options (no fuzz), to the
                              # fwupd source that the pinned Buildroot builds.
                              # The download is hash-checked, and without
                              # network the check fails. A new Buildroot pin in
                              # build.sh fails it until the fwupd version and
                              # hash in the check are read again (ADR-0027).
                              # Then firmware-explicit-device.py compiles and
                              # runs the patched functions with test doubles
                              # (needs cc and libglib2.0-dev)
tests/checks/partclone-json-progress.sh
                              # the producer half of the same path: progress
                              # comes from partclone's own --json-status, not
                              # from a FOG patch (fos#323). Pins that the
                              # package carries no patch file, that the
                              # partclone.mk hook which drops docs and tests
                              # fails the build when the Makefile.am line
                              # changes, that every live partclone call writes
                              # /tmp/partclone.json, that the reporter signals
                              # and ends nothing, and that its line for older
                              # servers is byte for byte what the deleted C
                              # patch wrote (fixtures/partclone-json/)
tests/checks/task-started.sh
                              # a disk wipe asks the server directly before it
                              # erases, and stops when its task was canceled.
                              # Password reset does the same; Test Disk and File
                              # Recovery check in (fogproject#4443)
tests/checks/wipe.sh          # wipeDisk() issues the right erase primitive per
                              # device class (NVMe/SSD/HDD) and mode
                              # (fast/normal/full), never issues an `nvme format`
                              # without an explicit --ses, warns that overwriting
                              # an SSD is not a guaranteed erase, and refuses
                              # instead of reporting a wipe that did not run
tests/checks/secureboot.sh    # secureboot-funcs.sh: derives the right firmware
                              # state from efivarfs (keeping Setup Mode distinct
                              # from "Secure Boot merely off"), rejects a
                              # non-certificate download, and stages the MOK
                              # request non-interactively without ever putting
                              # the one-time password on a mokutil argv --
                              # refusing when mokutil exits 0 having staged
                              # nothing. Also covers the Setup Mode db path:
                              # db goes to the image-security GUID and not the
                              # global one, the attribute prefix carries the
                              # authenticated-write bit, the variable is written
                              # in a single full-block dd, PK is written LAST,
                              # a failed download writes nothing at all, and a
                              # SetupMode that does not flip 1 -> 0 is a refusal
                              # rather than a success. db and KEK entries
                              # only the maker added survive those writes, an
                              # old FOG certificate does not, and a variable
                              # that cannot be parsed or stored falls back to
                              # FOG's own set
                              # with a warning (fos#141). And the User Mode path
                              # (ADR-0019): Microsoft's signed 2023 CA updates
                              # are appended, not written over db, only where
                              # the 2011 counterpart and Microsoft's KEK are
                              # present, and a write the firmware did not apply
                              # is a failure. sbEnroll() end to end: each path
                              # sets the outcome the task reports (a staged
                              # request is 'mok', never 'db'), handleError
                              # aborts while handleWarning returns, and
                              # registration enrolls only on sbenroll=true,
                              # skips BIOS and 32-bit UEFI quietly, and posts
                              # no report (fogproject#1860)
tests/checks/boot-entries.sh  # the UEFI boot entry cleanup (fogproject#3567,
                              # ADR-0026). Each case runs the end of the real
                              # fog.download and the real completeTasking()
                              # over doubles for the disk and efivarfs. 17
                              # entries in fixtures/boot-entries/ give each
                              # reason once: three go, 14 stay. Also: off
                              # without cleanbootentries=1; the snapshot is
                              # before the multicast join and the first write
                              # for n, mps, mpa and dd; the cleanup is before
                              # the completion post, also for a hostless run;
                              # a file is missing only after a full read of its
                              # partition; a failed disk read is not "not on
                              # this disk"; one entry that can start remains;
                              # readonly variables and functions that a
                              # post-download script leaves change nothing;
                              # BootOrder is written once and before the
                              # deletes, a refused write deletes nothing, and
                              # a wrong value is put back once
tests/checks/secureboot-enrollment-report.sh
                              # sbReport() tells the FOG server WHICH of
                              # sbEnroll()'s three outcomes was reached -- all
                              # three otherwise end in the same argument-free
                              # completion POST and look identical from the
                              # server. Pins that a staged MOK is reported as
                              # 'mok' and never as an enrollment (turning Secure
                              # Boot on after that lie stops the machine
                              # booting), that every exit reports BEFORE
                              # completing the task, and that a server that is
                              # unreachable, 404s or answers nothing never
                              # fails the task the enrollment already finished
tests/checks/secureboot-config.sh
                              # configs/kernel*.config carry the Secure Boot
                              # hardening symbols (lockdown LSM in CONFIG_LSM,
                              # platform keyring, no CONFIG_KEXEC). See ADR-0010
tests/checks/pcie-aspm-config.sh
                              # configs/kernel*.config leave the kernel able to
                              # control PCIe ASPM: CONFIG_PCIEASPM, CONFIG_PCI_
                              # MMCONFIG on x86, a non-power-saving ASPM policy.
                              # Without these, pci_disable_link_state() is a stub
                              # that reports success, and r8169 enables ASPM and
                              # L1.2 on the NIC believing the OS disabled L1 --
                              # a ~5x deploy throughput loss. See ADR-0013
tests/checks/acpi-battery-config.sh
                              # configs/kernel*.config build the ACPI AC and
                              # battery drivers in, so a post-init or post-
                              # download script can read /sys/class/power_
                              # supply/ (fogproject#2802). Also asserts that
                              # CONFIG_PM, SUSPEND, HIBERNATION and INTEL_IDLE
                              # stay off on x64/x86 (arm64 needs CONFIG_PM)
tests/checks/bios-settings-config.sh
                              # configs/kernel{x64,x86}.config build in the BIOS
                              # settings drivers of Lenovo, HP and (x64) Dell,
                              # and write their "default m" neighbors as not set
                              # (FOS has no modules, so m becomes y)
                              # (fogproject#3137)
tests/checks/capture-layer-config.sh
                              # configs/kernel*.config build in the loop devices
                              # and the dm-snapshot target that the temporary
                              # layer of a capture needs (ADR-0029)
tests/checks/luks-config.sh   # configs/fs*.config and configs/kernel*.config have
                              # cryptsetup, argon2id with threads, jq, dm-crypt and
                              # the file systems for LUKS (ADR-0032)
tests/checks/bios-settings.sh
                              # bin/fog.biossettings on a fake /sys tree
                              # (fogproject#3137)
tests/checks/initrd-format.sh
                              # the init image build.sh publishes for each arch
                              # (rootfs.ext2.xz on x64/x86, rootfs.cpio.gz on
                              # arm64) is one that arch's kernel can actually
                              # decompress: CONFIG_RD_<fmt>/CONFIG_DECOMPRESS_
                              # <fmt> present, and fs<arch>.config really emits
                              # that image type and compression. The two ends
                              # had drifted -- the released arm64 kernel shipped
                              # with RD_GZIP off against a gzip init, which
                              # cannot boot at all. Also asserts CONFIG_MODULES
                              # is off on every arch: the init is the root
                              # filesystem and has no /lib/modules, so an =m
                              # driver is a driver that silently isn't there
tests/checks/arm64-platform-config.sh
                              # configs/kernelarm64.config describes an actual
                              # ARM platform: ARCH_BCM2835 (Pi 3/4/5), the
                              # VideoCore firmware+mailbox+clock chain, SD card
                              # (sdhci-iproc, sdhost, DMA), NICs (genet,
                              # lan78xx, smsc95xx, macb for Pi 5's RP1),
                              # PCIE_BRCMSTB, the SoC watchdog FOS reboots
                              # through, and the RP1 overlay symbols -- plus
                              # ACPI, PCI_HOST_GENERIC and PL011 for non-Pi
                              # arm64. Also that build.sh builds dtbs.
                              # See ADR-0015
tests/checks/nfs-mount-type.sh
                              # every FOS mount carrying the NFS-only option
                              # list also names -t nfs. busybox mount infers
                              # NFS from the SOURCE ("host:/path"), not from
                              # the options, and the init ships no mount.nfs
                              # helper -- so an empty or malformed storage=
                              # silently falls through to a walk of every
                              # block-backed filesystem in /proc/filesystems,
                              # each one rejecting 'nolock'. The console then
                              # blames ext2/ext4/vfat/f2fs for a bad NFS path.
                              # See forums topic 18229
tests/checks/nfs-mount-ipv6.sh
                              # no FOS NFS mount sets proto=. The kernel
                              # rejects proto=tcp with an IPv6 server address
                              # ("Invalid argument"). With no proto=, the
                              # kernel uses tcp or tcp6 to match the server.
                              # Also: the busybox fragment turns off
                              # FEATURE_PREFER_IPV4_ADDRESS. With it on, a
                              # mount by a name with A and AAAA records took
                              # the A record, and an IPv6-only client failed.
                              # See fogproject#2152
tests/checks/udpcast-ipv6.sh
                              # udpcast receives multicast over IPv6. udpcast.mk
                              # builds from the FOGProject/udpcast release,
                              # and udpcast.hash pins that tarball. FOS
                              # carries no udpcast patch: a change goes to
                              # FOGProject/udpcast. A built udp-receiver
                              # carries the IPv6 text; UDP_RECEIVER=<path> names it,
                              # and the check skips when none is built. The
                              # bracket strip in writeImage() maps [fd00::1]
                              # to fd00::1 and leaves IPv4 unchanged
tests/checks/mdraid-gate.sh
                              # md arrays assemble only with mdraid=true:
                              # the overlay masks mdadm's udev
                              # 64-md-raid-assembly.rules with a copy gated on
                              # the kernel command line, and S99fog stops any
                              # array when the flag is off. Without the gate an
                              # array holds its member partitions and capture
                              # fails with 'Could not find partitions'. -b also
                              # diffs the copy against the built upstream rule.
                              # See forums topic 18202
tests/checks/firmware-raid.sh
                              # Intel firmware RAID (IMSM) assembles without
                              # mdraid=true: only IMSM containers and their
                              # volumes, only when mdadm reports an Intel RAID
                              # platform, always --no-degraded. getHardDisk()
                              # never picks a disk an md device holds (any md
                              # array, mdraid=true included; a dm holder such
                              # as a whole-disk LVM PV does not count); when
                              # every disk is a held member, a capture or a
                              # deploy stops and other tasks still get a disk.
                              # mdraid=false opts out.
                              # See fogproject#2269
tests/checks/disk-select.sh   # choosing the target disk at the client
                              # (fogproject#2419). With diskselect=1 on a
                              # unicast deploy, getHardDisk() shows a numbered
                              # menu once per boot. With diskselect=multi
                              # (fos#270) it shows the menu only when two or
                              # more disks are in the pool (USB included) and
                              # no Host Primary Disk is set; one disk deploys
                              # with no menu. The pick becomes fdrive
                              # (WWN, else serial, else path), in memory only.
                              # A timeout, a cancel, or three invalid answers
                              # stop the task before any write. A USB or
                              # removable pick needs a typed yes. No prompt
                              # without diskselect, for a capture, or for an
                              # all-disks image. A twin identity is refused.
                              # verifySelectedDisk() stops the deploy when the
                              # disk's WWN or serial changed or the device is
                              # gone
tests/checks/multicast-receiver.sh
                              # writeImage() gives both udp-receiver call
                              # sites --start-timeout of max(mcastMaxWait*60,
                              # 600)+120 seconds when the server sent a positive
                              # integer mcastMaxWait, and no flag otherwise (an
                              # older server, 0, or garbage). Without it a host
                              # that boots after its sender started or gave up
                              # waits forever. An empty receiver stream is
                              # reported as "no multicast sender answered"
                              # rather than a stream mismatch against ''.
                              # See fos#48
tests/checks/multicast-connect-first.sh
                              # A multicast deploy joins the session before the
                              # disk is written. The end of the shipped
                              # fog.download runs with stubs: with no data, or
                              # with the second partition's stream,
                              # preparePartitions is never reached. With the
                              # right stream it is, writeImage() starts no
                              # second receiver, and the stream arrives
                              # complete. Debug, MBR only and unicast deploys
                              # keep their order. mcFindFirstFile() is compared
                              # with the first file of the real restore for
                              # each image layout. FOS_TEST_FUNCS= and
                              # FOS_TEST_DOWNLOAD= test other copies.
                              # See fogproject#3538
tests/checks/graphics-names.sh
                              # getGraphics() keeps a vendor name that holds a
                              # comma whole, and each product with its vendor.
                              # See fogproject#3539
tests/checks/fixparts-binary-present.sh
                              # runFixparts() calls fixparts, which Buildroot's
                              # gptfdisk package cannot build. fs.patch adds
                              # BR2_PACKAGE_GPTFDISK_FIXPARTS; this asserts the
                              # patch still defines it and every fs config sets
                              # it. A symbol with no Kconfig definition is
                              # dropped silently, which is how every init from
                              # 2023-12 on shipped without it. See fos#194
tests/checks/fogzchunk.sh
                              # fogzchunk, the capture-side compressor of image
                              # formats 5 and 6 (fogproject#2331). The check
                              # compiles fogzchunk.c with the host cc and
                              # -lzstd and needs cc, zstd, python3 and zstd.h;
                              # a missing one fails the check. Each chunk is
                              # one zstd frame with a checksum and a content
                              # size, 32 KiB to 512 KiB (the last may be
                              # smaller). Empty input is one empty frame.
                              # Level -0 (what FOG sends) works, and 22 needs
                              # --ultra. -T 1, 4, 8, the default and a ragged
                              # pipe at -T 7 write the same bytes. One byte
                              # inserted in the middle keeps at least 95% of
                              # the frames. A closed stdout and an unreadable
                              # stdin exit non-zero
tests/checks/fogzchunk-wired.sh
                              # uploadFormat() calls fogzchunk --ultra
                              # $PIGZ_COMP for formats 5 and 6 and for no other
                              # format; fog.mk depends on zstd, builds and
                              # strips fogzchunk and installs /bin/fogzchunk.
                              # Like fixparts-binary-present.sh, it cannot see
                              # a built init
tests/checks/openssl-binary-present.sh
                              # fog.fwdbx runs the openssl tool, which
                              # Buildroot builds only with
                              # BR2_PACKAGE_LIBOPENSSL_BIN. Every fs config that
                              # builds fwupd must set it. firmware-dbx.sh uses
                              # the host's openssl, so it cannot see this. See
                              # fos#248
tests/checks/tmp-size.sh
                              # /tmp is a real, capped tmpfs: SHMEM/TMPFS in
                              # every kernel config (-b: post-oldconfig), a
                              # size= default in fstab, and S00tmpsize's size
                              # from ramdisk_size= clamped to 64 MiB..half of
                              # RAM. See ADR-0021
tests/checks/perftest.sh
                              # fog.perftest (Performance Test task): MB/s and
                              # GB/min arithmetic, the dev/ share mapped to the
                              # stored images, the sampled image (never a
                              # capture in progress), real zstdmt/pigz on a
                              # stream cut mid-way, scaling compressed rates
                              # to uncompressed, and which stage it blames.
                              # See fos#55
tests/checks/report-token.sh
                              # the report token (fogproject#2549): every
                              # hostinfo.php request carries report=1; the
                              # fogreporttoken statement leaves hinfo.txt for
                              # fogreport.vars (quote-aware, fail closed);
                              # never in hinfo.continue or the environment on
                              # the PXE and USB paths; reportTokenField()
                              # accepts one 64-hex line, no symlink, never the
                              # kernel line; fog.inventory posts it; the file
                              # is gone before the post-download scripts and in
                              # handleError, and kept by contentCleanup. See
                              # ADR-0023
tests/checks/fast-startup-off.sh
                              # faststartupoff=1: Fast Startup goes off in a
                              # deployed Windows. Each case runs the end of the
                              # real fog.download, performRestore() and
                              # completeTasking() over doubles for the disk.
                              # Off by default, for a deploy of Windows Vista
                              # and later only, before the completion post, and
                              # in the hostless arm; only the partitions that
                              # this deploy wrote are mounted; nothing is
                              # written without the Power key; done means a
                              # read back of 0; each failure is one warning and
                              # the deploy goes on. The reged double takes only
                              # commands proven on a real hive and prints the
                              # captured output (fixtures/fast-startup-off/).
                              # With a real reged on PATH it also runs on real
                              # hives
tests/checks/hostname.sh      # the host name that a deploy writes into Windows:
                              # only partitions that this deploy wrote are
                              # mounted; the control set that Windows starts
                              # with, and 001; Done means a read back of the
                              # new name; a missing key writes nothing; a
                              # failure, a failed mount too, is one warning
                              # and the deploy goes on. Also the message of
                              # clearMountedDevices(). Same sandbox
                              # (tests/lib/deploy-end.sh) and the same kind of
                              # reged double as fast-startup-off.sh
tests/checks/nothing-written.sh
                              # a deploy that writes nothing ends in an error,
                              # not in the completion post: a raw image with one
                              # partition chosen (before the firmware step and
                              # every write), a chosen partition without a file,
                              # and a restore that wrote nothing. MBR only, LVM,
                              # multicast and "everything" with some files
                              # missing still finish. Same sandbox
                              # (tests/lib/deploy-end.sh)
tests/checks/deploy-screen.sh
                              # four texts of the task screen (fos#349): the
                              # extended partitions end in Skipped and a reason
                              # when the table of the image ends past the end of
                              # the disk, and in Failed for another error; one
                              # banner with two check-ins; "Send method" names
                              # HTTPS, NFS or multicast, and an inventory task
                              # prints none; the last line of S99fog says "after
                              # an error" after handleError. Same sandbox
                              # (tests/lib/deploy-end.sh)
tests/checks/os-class.sh
                              # osClass (ADR-0022): a truth table of the osid
                              # lists each site had before the change, run
                              # against the osClass patterns in the real source
                              # for every known osid with the family empty and
                              # seeded; new ids resolved from the family, the
                              # server-wins conflict and every error; the
                              # callers that pass the family; and no osid
                              # comparison left outside determineOS(). See
                              # fos#204
tests/checks/package-mirrors.sh
                              # build.sh's package-mirror seeding: resolves each
                              # package's version/source/site out of its own .mk
                              # (including Buildroot's github macro), falls
                              # through upstream -> Debian -> Fedora lookaside,
                              # refuses a source serving bytes that don't match
                              # the package's .hash, repairs rather than trusts a
                              # cached tarball whose hash no longer matches,
                              # skips a package that has no .hash, and returns 0
                              # when every source is down so Buildroot still gets
                              # its own attempt. Also covers bump-package.sh:
                              # a bump rewrites version and hashes together and
                              # drops the superseded lines, a failed download
                              # restores the .mk rather than leaving a half-bump,
                              # and --dry-run writes nothing
tests/checks/check-overlay-list.sh   # the release workflows restore the Buildroot
                              # tree cache by a key prefix, so a tree built from
                              # an older rootfs overlay file list can come back.
                              # An added file keeps the tree. A removed file, or
                              # a tree with no manifest, removes it for a full
                              # build. A bad arch name is refused before any rm
tests/checks/sandbox-is-checked.sh   # a check that got no temporary folder stops
tests/checks/us-spelling.sh   # FOS's own source carries US spellings. A
                              # whole-tree scan rather than a diff, because a
                              # diff-scoped check needs a base ref a shallow
                              # clone does not have -- and would then pass for a
                              # reason unrelated to spelling, silently. Two
                              # patterns: word/camelCase, and ALL CAPS with a
                              # tighter right edge, so the five-letter UK form
                              # does not fire inside ENROLL_SECUREBOOT
```

Like the golden harness, the library harnesses source a sandbox copy of the
library with its hardcoded paths rewritten and the external tools stubbed, so
they run on any host without hardware.

`package-mirrors.sh` is the one harness that tests `build.sh` rather than
anything shipped in the init. It follows the same sandbox-and-stub pattern —
the functions come from `package-funcs.sh` (they live there rather than in
`build.sh`, which would run a whole build if sourced), `wget` is PATH-shadowed,
and the seeding cases run against
a synthetic package whose `.mk`/`.hash` describe a locally generated fixture.
That last part is what keeps it offline: no case touches the network, and none
depends on any upstream still serving a given release. Whether the *committed*
hashes still match the *real* tarballs is a question only a build can answer.

The URL-resolution and shipped-file groups do read the real
`Buildroot/package/*/` files, since both are pure text checks — that each
package's site resolves to the URL Buildroot will actually request, and that
every mirrored package still carries the hashes its mirrors are addressed by.

The two `*-config.sh` harnesses are different: they assert on the kernel
configs rather than on shell code, and take `-b` to additionally inspect the
post-`oldconfig` `.config` in any `kernelsource<arch>/` present. That mode is
the one that proves anything, because `make oldconfig` silently drops symbols
whose dependencies are unmet — a config can look correct in git and still build
a kernel without the feature.

## lib/ — shared test helpers

Sourced by the scripts in `checks/`, never run on their own.

- `capture-source.sh` — runs the real `beginUpload()` of `bin/fog.upload` on
  image files that stand for the partitions and the LVM volumes of a Linux
  computer, with no root and no disk. `hibernated-linux.sh`,
  `linux-journal.sh`, `all-disks-image.sh` and `capture-small-files.sh` use it.
- `curl-writeout.sh` — `curl_writeout <code> <x-fog-shutdown> <argv...>` prints
  the tail of a curl reply from the `-w` string the caller really passed.
  `FAKE_NEXT` sets the `X-FOG-Next` value and `FAKE_TASK` the `X-FOG-Task`
  value. The
  curl doubles in `checks/` use it, so a change to callServer's `-w` string
  changes what every double prints. A write-out variable it does not know makes
  the double exit 99, which callServer reports as a transport failure, so the
  test fails instead of passing on a literal.
- `pty-type.py` — a script that the `luks-*.sh` checks run with `python3`. It
  runs a command on a pseudo terminal, waits for a text and then types keys,
  and writes the screen to a file. A pipe is not enough there: the echo and
  the limits of the prompt need a terminal.
- `disk-doubles.sh` — `write_disk_doubles <bin dir>` writes `lsblk`, `blkid`,
  `dd`, `mount` and `umount` doubles that model a host's disks in
  `$SANDBOX/devs`, and `disk` and `part` add a device. `firmware-update.sh` and
  `firmware-dbx.sh` use it. `FAKE_MOUNT_FAIL=<name>` makes that device's mount
  fail. A read-write mount is copied back at `umount`.
- `full-share.sh` — a `printf` that cuts a partition table on its way to the file
  that `FAKE_SHARE_FULL` names, as a full share does. `partition-table-read.sh`
  and `restore-moved-table.sh` use it.
- `fwupdtool-double.sh` — `write_fwupdtool_double <bin dir>` writes the
  `fwupdtool` double over the fixture in `$FIX/getdevices.json`. An install
  changes what the next scan shows. A capsule install stages on the ESP. With
  `ORDER_LOG` set, the double logs each scan and install. `firmware-update.sh`
  and `firmware-first.sh` use it.
- `zstd-frames.py` — a script that `fogzchunk.sh` runs with `python3`, not one
  it sources: `zstd-frames.py <file>` prints one line for each zstd frame,
  `offset frame_len content_size checksum_flag`, by walking the frame and block
  headers (RFC 8878) without decoding. It exits 1 on malformed input.
