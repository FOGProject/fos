# 0028 — Capture a BitLocker partition with a clear key, read-only

## Status

Implemented in `checkCaptureBitlocker()` and `savePartition()` in `funcs.sh`,
and in `bin/fog.upload` (fogproject#3764). Tested off target only. A capture and
a deploy of a real Windows disk are not checked yet.

Changed by ADR-0029: a resizable capture shrinks the partition on a layer in
memory, so its image fits a smaller disk. The source is still only read. What
this ADR says about the full size and the gap holds when there is no layer. It also
accepts a Windows that was shut down with Fast Startup there.

## Context

Windows 11 prepares a disk for BitLocker during setup. Until a recovery key is
saved, it leaves the key on the disk, unprotected. This is a clear key. A
suspended BitLocker is in the same state. The data is encrypted, but anyone who
has the disk can read it. FOS refused every such disk.

`cryptsetup` 2.8 opens a volume with a clear key and asks for nothing. It needs
`CONFIG_DM_ZERO` in the kernel.

## Decision

**FOS captures the partition through a read-only mapping.** Nobody types a key.
Stdin of `cryptsetup` is empty, so a volume with no clear key fails at once. It
applies to the image types `n`, `mps` and `mpa`. The raw type `dd` does not
change.

**The image holds plain NTFS and is not encrypted.** FOS says so on the screen.
The partition counts as `ntfs` in the image, so a deploy can expand it. A
computer deployed from the image starts without BitLocker.

**Nothing on the source changes for this partition.** It is not mounted, shrunk,
expanded or repaired, and its entry in the partition table does not move. A move
is put back later, but an error or a power loss before that leaves the entry at
the wrong start, and Windows cannot find the volume. The gap in front of the
partition stays in the minimum partition table. A deploy packs the partitions
again, so the gap changes nothing on a disk of the same size or a larger one. On
a smaller GPT disk it counts. A deploy erases the old table and then loads
`d1.mbr`, which holds the gap. `sgdisk` refuses it when the last partition of
that table does not end before the backup GPT. So a disk can be refused although
the packed partitions would fit on it.

**The mapping is open only for the check and for the read.** It keeps the disk
busy, and a partition table change needs a disk that is not busy. `handleError()`
closes it, and a capture closes any leftover first.

**Everything else stops the capture before anything is stored:** an active
BitLocker, a volume that Windows still encrypts or decrypts, a kernel without
`dm-zero`, no NTFS inside, and a Windows that is hibernated or used Fast Startup.
Read-only, FOS cannot remove `hiberfil.sys`.

## What it beat

- **A raw copy of the encrypted partition.** It copies the free space too, it
  cannot be resized, and the clear key is in the image. The image looks
  protected and is not.
- **A writable mapping, to shrink the partition.** The image could then deploy to
  a smaller disk. But `ntfsresize` moves data on the only copy of a volume whose
  metadata Windows owns. A read-only mapping cannot damage it.
- **Asking for a recovery key or a password.** It would cover an active
  BitLocker, but the key must be handled safely. It is planned for a later
  release in fogproject#3764.

## Consequences

- The target disk must have room for the partition at its original size. A disk
  that is too small behaves as for any other image: `checkImageFits()` stops the
  deploy before the disk is erased (fos#340). When FOS cannot read a size, the
  partition table step or partclone stops it later.
- The partition keeps its size, so its minimum is often not a multiple of the
  256 KiB alignment. When the disk has room for every minimum, `fill_disk()` in
  `procsfdisk.awk` makes no partition smaller than its minimum. A disk of the
  original size always has room.
- A table that fails `sgdisk -v` stops the capture of such a disk in the image
  types `n`, `mps` and `mpa`. FOS does not run `fixparts` there.
- A first sector that FOS cannot read stops the capture, because FOS cannot tell
  if BitLocker is on the partition.
- `fog.chpass` writes to the partition, so it still refuses every BitLocker
  partition.
- Guarded by `tests/checks/bitlocker-clear-key.sh`.
