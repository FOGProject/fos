# 0029 — Shrink a partition on a temporary layer in memory

## Status

Implemented for a BitLocker partition with a clear key in a resizable capture
(image type `n`): `storeOnLayer()`, `saveLayeredTables()` and `closeLayer()` in
`funcs.sh`, and `bin/fog.upload`. It changes ADR-0028, where such a partition
always kept its size. Tested in a VM (Windows 11). "Checks on a real machine" lists
what is open.

Also implemented for a Windows that was shut down with Fast Startup, in the same
image type: `checkFastStartup()` in `funcs.sh`. See "Fast Startup". The whole
capture is not tested in a VM yet, only its steps.

## Context

A resizable capture shrinks each NTFS on the source disk, stores it, and grows
it back. FOS never writes to a clear key partition (ADR-0028), so its image had
the full size and did not fit a smaller disk. Windows 11 puts many disks into
this state without a question to the user.

Measured in a VM: `ntfsresize` works through the BitLocker mapping, and Windows
starts from the result on a smaller disk. The shrink writes the data that it
moves and 64 MiB for the NTFS journal, and nothing else.

## Decision

**The changes go to memory, not to the disk.** A `dm-snapshot` sits on the
read-only mapping. Its changes go to one sparse file on a tmpfs of its own,
through a loop device. No command gets the source with write access. A source
that is not a mapping goes under a read-only `dm-linear` first.

**The layer reports when it is full.** The file is as large as the available
memory minus 1 GiB, and the tmpfs is 16 MiB larger. So the snapshot is full
before the tmpfs is. The kernel accepts a write that it loses later, so
`layerStatus()` flushes the device and reads `dmsetup status` after each step
that writes and once more after partclone. Anything but numbers is a failure.

**Everything that can fail comes before partclone.** Until then FOS drops the
layer, says why on the screen, and stores the whole partition as ADR-0028 does.
After partclone started, a failure stops the capture. The reasons to keep the
size are: no kernel support, not enough memory, a journal that Windows has to
replay or a volume with errors, a failed mount, a failed volume check, a failed shrink, and a volume that
cannot get smaller. FOS empties the journal of a volume only for Fast Startup (below).

**partclone reads a device that ends at the new size.** An image of the whole
mapping does not restore into a smaller partition. The size is a multiple of
4096 bytes. The file system, the device, and the table entry use that one number.

**The partition is stored first, then the tables.** Only after the shrink is it
known which size is true. The sizes are in `/tmp/foglayer.sizes`. Without a line
there, the rest of the capture is that of ADR-0028.

**The smaller table is made on a copy of the disk.** On a GPT disk, `sfdisk`
writes it to a second layer over the whole disk, and `sgdisk` makes `d1.mbr` from
there. `d1.minimum.partitions` is that same table, read back, with the device
names of the disk. No entry moves on the disk itself. On an MBR disk only the
size in `d1.minimum.partitions` changes, because a capture moves nothing there.

**One layer at a time, with fixed names.** So `closeLayer()` needs no variable of
the capture that opened it. `handleError()` runs it, and a new capture runs it
before anything else. When a device does not close, `/foglayer` stays, so the next
capture finds the rest. It also looks for the devices themselves.

**A table that no step changed is not written.** `restoreOriginalPartitions` wrote
the original table back in every case, and `sfdisk` then changes the protective
MBR. It now writes only after a step of the capture wrote the table. The same
holds for the move back.

**What FOS writes on such a disk, and what not.** For a clear key partition, this
decision protects one partition, not the whole disk. With Fast Startup, FOS writes
nothing to the disk (see below).

| Part of the disk | Written? |
|---|---|
| The clear key partition | Never |
| Its entry in the partition table | Its start and size never change |
| The partition table and its MBR | No, when no partition of the disk was shrunk or moved on the disk. Otherwise FOS writes it and puts the original back. A hybrid MBR is made protective and put back |
| The boot code in sector 0, for OS id 2 (Vista) | No. `correctVistaMBR` does not run for such a disk |
| An ordinary NTFS, the recovery partition included | Yes, as in every resizable capture: FOS mounts it with write access and may remove the page file. One that is not fixed in size is also shrunk, gets `ntfsfix`, and is grown back |
| A Linux file system | Yes, as in every resizable capture: FOS finishes open writes of its journal (ADR-0031). An ext file system that is not fixed in size is also shrunk and grown back |

`layermax=<MiB>` on the kernel line makes the layer smaller. It is for tests.
Under 256 MiB there is no layer.

## Fast Startup

Fast Startup signs every user out and then hibernates Windows. Windows goes on
from there at its next start, and counts on each NTFS of the disk as it left it.
`ntfs-3g` refuses to write to such a volume, so a resizable capture stopped.

**FOS writes nothing to such a disk.** It cleans a copy of the volume on a layer:
`ntfsfix` empties the journal, a mount removes `hiberfil.sys`, and the shrink is
the one above. `ntfsfix` exits 1 for a hibernated Windows and empties the journal
all the same (as measured), so the mount after it is the test. This rule holds for
every partition of the disk, not only for NTFS. An ext file system keeps its size.
A Linux with an open journal, a table that needs a repair, and a hybrid MBR stop
the capture, because FOS would have to write.

**The decision is for the whole disk, before anything is stored.** A volume with
changes in the cache of Windows has a `$LogFile` of version 2.0. No volume with
that version means that nothing changes, also with an old `hiberfil.sys`.

| `$LogFile` 2.0, and `hiberfil.sys` | FOS |
|---|---|
| starts with `HIBR` or `hibr` | captures when `windowsSession()` says that nobody is signed in, else stops |
| has no such start, and another partition of the disk passed that test | cleans the volume too |
| has no such start, and no partition passed | stops: its Windows is on another disk, or did not shut down cleanly |
| the same, and only clear key partitions have version 2.0 | stores them whole from their mapping, as ADR-0028 does |

On a disk with version 2.0 somewhere, an NTFS without it goes one of two ways:

| `hiberfil.sys` | FOS |
|---|---|
| starts with `HIBR` or `hibr`: an older hibernation | makes the same test, then cleans the volume too |
| has no such start | shrinks it on a layer when it is not fixed in size, and never empties its journal. A fixed one is read as it is |

**The partition table is never written.** That also holds when `sfdisk` cannot read
the disk at the end or after an error. FOS then says that it did not write the table.

**A user who is signed in stops the capture.** The memory of a full hibernation
holds open files, and the image would lose them. `windowsSession()` alone decides
it, from two signs:

- The Hiberboot field in the header of `hiberfil.sys`. It is 1 after Fast Startup
  and 0 after a hibernation. Its place depends on the length of the header.
- The two sequence numbers of each `NTUSER.DAT` and `UsrClass.dat` under `Users`.
  They are equal after the user signed out.

Hiberboot 0 means that a user is signed in. Hiberboot 1 with equal numbers in at
least one profile, not counting `Default`, means that nobody is. In every other
case FOS cannot tell, and stops. That includes `hibr` in small letters, a header
length that the table in `windowsSession()` does not have, a folder that cannot be
listed, and a link in `Users` that Windows does not make itself.

This is measured on Windows 11 build 26300 only, with the header length 0x4F0. The
other lengths in the table come from `PO_MEMORY_IMAGE` in Microsoft's public
symbols, for Windows 10 1507 to Windows 11 26H1.

**A volume that is not clean is never stored.** When the shrink does not work, FOS
cleans the volume on a new layer and stores it with its whole size. When there is
no layer, or the volume check fails, it stops.

**The registry in such an image is still open.** The two sequence numbers of the
`SYSTEM` file differ, and its log files hold newer changes. At its first start,
Windows can write those over a change that a deploy made. So when the numbers differ
(`isHiveClosed()`), FOS sets the computer name and turns off Fast Startup as always,
but it warns and does not say `Done`. FOS does not replay the log files, and never
changes them or the numbers: that would be a second implementation of the registry
recovery of Windows.

## What it beat

- **A writable mapping.** `ntfsresize` would move data on the only copy of the
  volume. A power loss in between leaves it broken.
- **A smaller number in the table, without a shrink.** partclone stores the used
  blocks at their places. A block near the end does not exist on a smaller disk.
- **The layer on the FOG server or on another disk.** The speed of a network
  share decides then, and an HTTPS capture has no share.
- **`ntfsfix` and `remove_hiberfile` on the disk itself**, for Fast Startup. The
  source would lose what Windows left in memory, before anyone has an image.

## Consequences

- The capture needs memory: the moved data, 64 MiB, 10 % more, and 1 GiB free.
- With `ignorepg=1`, the page file is removed on the layer. An ordinary capture
  removes it on the disk.
- Other partitions of the disk are handled as always. FOS mounts and shrinks an
  ordinary NTFS on the source and puts it back.
- The types `mps`, `mpa` and `dd` do not change.
- Guarded by `tests/checks/capture-layer.sh`, `tests/checks/bitlocker-clear-key.sh`
  and `tests/checks/restore-moved-table.sh`, and the kernel symbols by
  `tests/checks/capture-layer-config.sh`.

## Checks on a real machine

- `dmsetup targets` lists `snapshot`, and `/dev/loop-control` exists.
- The clear key partition has the same hash before and after. So has the whole
  disk when no other partition is an NTFS that FOS writes to.
- A deploy to a smaller disk starts Windows, with the recovery partition behind
  C:. The same tables on a disk with 4096 byte sectors.
- A layer that runs full while the shrink writes: `dmsetup status` says
  `Invalid`, and the partition is stored at its full size.
- Ctrl-C in a debug task, then a second capture without a restart.
- Fast Startup, with a D: that Windows keeps in its cache: the whole disk has the
  same hash before and after, the source goes on, and `chkdsk` passes on all
  volumes. The image starts on a disk of the same size and on a smaller one.
- A deploy of that image with a new computer name and with `faststartupoff=1`. The
  `SYSTEM` registry file was not closed, so Windows may replay its log files over
  a change that FOS made (its sequence numbers were 410 and 409 in a VM).
