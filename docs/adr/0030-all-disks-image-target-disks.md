# 0030 — An all disks deploy knows each target disk before it writes

## Status

Implemented in `checkImageDisks()` in `funcs.sh`, which `bin/fog.download` calls
for the image type `mpa`, and in the `mpa` capture in `bin/fog.upload`. Tested off
target only. A capture and a deploy on real disks are not checked yet.

## Context

An all disks image has files for disk 1, disk 2 and so on. A deploy has to decide
which disk of the computer gets which of them. `getHardDisk()` compared the sizes.
When one size did not match exactly one disk, it used the order of the disks, for
all of them, however many there were.

That went wrong in these cases:

- **The computer has more disks than the image.** FOS erased the partition table of
  each disk in turn. For the extra disk there was no file, so the deploy stopped
  there. The data disk had lost its table by then, and no disk had data. Windows XP
  to 8.1 have a default MBR in FOS, so for them the extra disk got that MBR. A deploy
  of only the partition tables even ended as a success.
- **The computer has fewer disks.** FOS wrote the first ones and reported success.
- **A disk was not in the image, and nobody knew.** A capture skips a disk without
  partitions, such as a disk that is one LVM volume or one file system. The task log
  did not say so. The numbers in the image then do not fit the numbers in the
  computer.

## Decision

**Decide first, then write.** `checkImageDisks` runs right after `findHDDInfo`: before
the health check, the boot entry snapshot, the multicast join and the first erase.
After it, `$disks` holds exactly the disks for the image, in the order of the image.

A disk of the computer is a **possible target** unless one of these is true:

- It is a boot area of an eMMC (`mmcblk0boot0`). A capture skips them too.
- It is a USB or removable disk (`TRAN` and `RM` of `lsblk`), and the computer has
  another disk. `getHardDisk` has the same rule for the automatic choice of one disk.
- `getHardDisk` left it out before: a member of a RAID volume, a card reader without
  a card (0 bytes), an optical drive.

The rules, in this order:

1. **Host Primary Disk** names disks. They are the first disks of the image.
2. **The same number.** There are as many possible targets as disks in the image. The
   order decides, as before.
3. **The same size.** One disk of the image and one disk of the computer have the same
   size to the byte. They belong together, a USB disk too. For the disks that are left,
   the disks that are smaller than the smallest partition table that is left do not
   count, and rule 2 applies again.
4. **Stop.** The error lists the disks of the image and of the computer with size and
   model, says what is matched and what is not, and what to do.

`getHardDisk` still matches all sizes first. When each size fits exactly one disk, only
those disks reach `checkImageDisks`, so an extra data disk changes nothing.

**A missing file stops the deploy before the first erase**: the partition table of each
disk, and at least one partition file for each disk, or the file of the chosen
partition. One partition file that is missing is no error, because an admin can delete
one on purpose, and swap has none.

**A capture names the disk that it leaves out**, on the screen and in the task log. It
goes on. It does not wait for a minute, because this is normal for a data disk.

## Who is stopped now

| Computer | Before | Now |
|---|---|---|
| More possible targets than disks in the image, and a size does not match | It erased all tables and stopped with an error | It stops first |
| The same with Windows XP to 8.1, only the partition tables | It wrote the extra disk and reported success | It stops first |
| Fewer disks than the image | It wrote the first disks and reported success | It stops first |
| A USB disk is needed to reach the number, and its size does not match | It wrote the USB disk | It stops first |
| A file is missing for one disk | It stopped with an error after it erased disks | It stops first |

These cases failed before and work now: a USB stick or a USB disk next to the disks of
other sizes, an eMMC with boot areas, an extra disk that is too small, and Host
Primary Disk that names the disk next to a data disk.

## Considered options

- **Use the size match first also when the numbers are equal.** An image of 256 GB and
  512 GB on a computer with 512 GB and 1 TB works by order. By size, disk 2 would go to
  the first disk, and the computer would start from the other one. Both disks are
  written in any case, so no data is saved by it. Rejected.
- **Take the first disks when there are more.** This is a guess. The first disk can be
  the data disk. Rejected.
- **Treat an SD card in a built-in reader as removable.** Some computers start from one,
  and `lsblk` does not mark it. Not done: it counts as a possible target.
- **Find the USB stick that FOS started from.** FOS runs from memory, and the kernel
  does not know where the firmware read it. The rule for USB disks covers it.

## Consequences

- An image of a computer with a USB stick in it, captured by accident, has one disk too
  many. It deployed with the stick removed. Now it stops.
- A new layout that must work needs a rule that is certain, and a case in
  `tests/checks/all-disks-image.sh`.
- `checkImageDisks` must stay before every step that uses `$disks` in
  `bin/fog.download`.
