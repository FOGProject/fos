# 0029 — Shrink a partition on a temporary layer in memory

## Status

Implemented for a BitLocker partition with a clear key in a resizable capture
(image type `n`): `storeOnLayer()`, `saveLayeredTables()` and `closeLayer()` in
`funcs.sh`, and `bin/fog.upload`. It changes ADR-0028, where such a partition
always kept its size. Tested in a VM (Windows 11). "Checks on a real machine" lists
what is open.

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
cannot get smaller. FOS never empties the journal of such a volume.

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

**What FOS writes on such a disk, and what not.** This decision protects one
partition, not the whole disk.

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

## What it beat

- **A writable mapping.** `ntfsresize` would move data on the only copy of the
  volume. A power loss in between leaves it broken.
- **A smaller number in the table, without a shrink.** partclone stores the used
  blocks at their places. A block near the end does not exist on a smaller disk.
- **The layer on the FOG server or on another disk.** The speed of a network
  share decides then, and an HTTPS capture has no share.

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
