# 0030 — An all disks deploy knows each target disk before it writes

## Status

Implemented in `checkImageDisks()` and `verifyImageDisks()` in `funcs.sh`, which
`bin/fog.download` calls for the image type `mpa`, and in the `mpa` capture in
`bin/fog.upload`. Tested off target only. A capture and a deploy on real disks are not
checked yet.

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
  of only the partition tables even ended as a success. A deploy of one partition
  erased no table. It wrote that partition on the first disks by order, and stopped at
  the extra one.
- **The computer has fewer disks.** FOS wrote the first disks of the image, by order,
  and reported success. Nothing said that a part of the image was missing. When a USB
  stick made up the number, FOS wrote to the stick.
- **A disk is too small.** FOS erased its table, and then `sgdisk` refused the new one.
- **A name in Host Primary Disk is for no disk.** FOS printed a warning that nobody sees
  and went on without that name. The order could be right or wrong.
- **A disk was not in the image, and nobody knew.** A capture skips a disk without
  partitions, such as a disk that is one LVM volume or one file system. The task log
  did not say so. The numbers in the image then do not fit the numbers in the
  computer.

## Decision

**Decide first, then write.** `checkImageDisks` runs right after `findHDDInfo`: before
the health check, the boot entry snapshot, the multicast join and the first erase.
After it, `$disks` holds only disks for the image, in the order of the image. A multicast
join can take minutes, so `verifyImageDisks` runs just before the first write. It stops
when a disk has not the same size and WWN or serial number as at the decision.

**A stop is for a disk outside the image that could get erased.** When the computer has no
more disks than the image, each of them is written in any case, and FOS goes on as before.
And no deploy writes a disk that FOS left alone before in a deploy that worked.

A disk of the computer is a **possible target** unless one of these is true:

- It is a boot area of an eMMC (`mmcblk0boot0`). A capture skips them too.
- It is a USB or removable disk (`TRAN` and `RM` of `lsblk`), and the computer has
  another disk. `getHardDisk` has the same rule for the automatic choice of one disk.
  Not even the right size makes such a disk a target.
- `getHardDisk` left it out before: a member of a RAID volume, a card reader without
  a card (0 bytes), an optical drive.

The rules, in this order:

1. **Host Primary Disk** names disks. They are the first disks of the image. A USB disk
   can be one of them. The next rules are for the disks that are left.
2. **The sizes to the byte**, when they give each disk of the image a disk. When the image
   and the computer have the same number of disks of one size, the order decides within
   them.
3. **The order**, when there are as many possible targets as disks in the image, or fewer.
   With fewer, they get the first disks of the image. That is what FOS always did, and no
   disk outside the image is written. A warning on the screen and in the task log names
   the disks of the image that are not deployed. It also names a USB disk that is left,
   and says that Host Primary Disk can choose it.
4. **Stop.** There are more possible targets than disks in the image, and the sizes do not
   decide. The error lists the disks with size and model, says what is matched and what is
   not, and what to do.

**A name for no disk** stops a deploy when the computer has more possible targets than the
image has disks: the name after it can be the one of a data disk. A named USB disk counts
as a target here, because FOS would write to it. If there are not more, FOS goes on
without that name, and says so on the screen and in the task log. A capture erases nothing,
so it only gives the warning. A second name for a disk that is named already never stops.

**A USB disk of the exact size** can be the disk that the image is of. FOS wrote to it by
size before. So the order does not decide when an internal disk of another size would get
that disk of the image: FOS stops and asks for the name. With fewer internal disks than the
image, FOS stops only when it went by size before, which is when each disk of the image had
just one match, and an internal disk would now get another disk of the image.

**A disk that is too small stops the deploy, and it never helps to choose.** The disk that
is large enough can be the data disk of a computer whose system disk is a little smaller
than the one in the image. Too small means that the deploy could not work
(`imageDiskNeed`):

- GPT: `sgdisk` refuses the table when the last partition ends behind the last usable
  sector. FOS stopped there before too, but the disk had lost its table.
- MBR: `sfdisk` refuses the table too, but FOS goes on with the one in the MBR. The kernel
  cuts the last partition, and the files in it can fit. So only a partition that starts
  behind the end of the disk counts, when the image has a file for it.
- A deploy of one partition writes no table, so nothing is too small.

**A missing file stops the deploy before the first erase**: the partition table of each
disk that is deployed, and at least one partition file for it. A disk with only swap has
no such file, and that is no error. One partition file that is missing is none either,
because an admin can delete one on purpose. When one partition is chosen, a disk without
it is left alone, and the deploy stops when no disk has it.

**Another sector size stops the deploy before the first erase**
([ADR-0001](0001-sector-size-geometry-match-or-refuse.md)). Each disk has the check again
at its own erase. For disk 2 alone that was too late. An NVMe drive that can be reformatted
([ADR-0002](0002-nvme-reformat-target-to-match-image.md)) passes, and its reformat stays at
its own erase. A deploy of one partition writes no table, so the sector size does not count.

**A capture names the disk that it leaves out**, on the screen and in the task log. It
goes on. It does not wait for a minute, because this is normal for a data disk. When no
disk has partitions, the capture stops: the image would be empty, and it would replace
the image that is there.

## Who is stopped now

These deploys reported success before, and stop now:

| Computer | Before |
|---|---|
| Nobody named a disk, each disk of the image has the exact size of just one disk, and one of those is a USB disk whose place an internal disk of another size would take | It wrote to the USB disk |
| A partition of an MBR image starts behind the end of the disk | It deployed the other partitions |
| More possible targets than disks in the image, Windows XP to 8.1, only the partition tables | It wrote the extra disk too |
| The image folder is empty, Windows XP to 8.1, only the partition tables | It wrote the default MBR to each disk |

These deploys failed before too, and now they stop before the first erase:

| Computer | Before |
|---|---|
| More possible targets than disks in the image, and neither names nor sizes decide | It erased all tables. With one partition chosen, it erased none, and wrote that partition on the first disks |
| A name in Host Primary Disk is for no disk, and there are more possible targets than disks in the image | The same |
| A disk is too small for its disk of the image, GPT | It erased the table |
| A file is missing for a disk that is deployed | It had erased disks |
| Disk 2 or a later one has another sector size than in the image, and cannot be reformatted | It had erased disk 1 |

Two results change without a stop:

- When a USB disk is needed to reach the number of disks, FOS wrote to it. Now FOS deploys
  the other disks, leaves the USB disk alone, and gives a warning. This is also so for an
  image that was made with that USB disk. To deploy to it, name the disks in Host Primary
  Disk.
- When Host Primary Disk names some of the disks, the others went by order. Now the sizes
  decide for them when each one has its match. The same disks are written, but two of them
  can change places when the order worked too. This can also happen without a name, when
  the image has two disks of the same size: FOS went by order for all disks then.

These cases failed before and work now: a USB stick or a USB disk next to the disks of
other sizes, an eMMC with boot areas, a disk with only swap, and Host Primary Disk that
names the disk next to a data disk.

## Considered options

- **Use a part of the size matches also when the numbers are equal.** An image of 256 GB
  and 512 GB on a computer with 512 GB and 1 TB works by order. By size, disk 2 would go
  to the first disk, and the computer would start from the other one. Both disks are
  written in any case, so no data is saved by it. Rejected.
- **Stop when the computer has fewer disks.** The deploy worked before, and it writes to
  no disk that is outside the image. Rejected. A warning is enough.
- **Match by size when there are fewer.** The only disk can have the size of disk 2 of
  the image. By size it would get the data and no system. Rejected.
- **Leave out the disks that are too small, or use the only way that fits.** With an image
  of 512 GB, a system disk of 500 GB and a data disk of 2 TB, only the data disk fits.
  FOS would erase it. Rejected. An extra disk of 16 GB stops the deploy too, as before.
- **Take the first disks when there are more.** This is a guess. The first disk can be
  the data disk. Rejected.
- **Use a USB disk that has the right size.** A backup disk often has the same size as a
  data disk. Rejected.
- **Stop on each name that is for no disk.** Without another disk at risk, the deploy or
  capture worked before. Rejected. A warning is enough.
- **Treat an SD card in a built-in reader as removable.** Some computers start from one,
  and `lsblk` does not mark it. Not done: it counts as a possible target.
- **Find the USB stick that FOS started from.** FOS runs from memory, and the kernel
  does not know where the firmware read it. The rule for USB disks covers it.

## Consequences

- **The same size is not proof.** Disks of different makers have the same standard size to
  the byte: 1000204886016 is each disk of 1 TB. With more disks than the image, a data
  disk can have the size of a disk of the image while the disk that was meant has
  another. FOS then writes to the data disk, as before. Host Primary Disk with a serial
  number is the certain way.
- An NVMe drive can refuse its reformat. When it is disk 2, disk 1 is erased by then.
- An image of a computer with a USB stick in it, captured by accident, has one disk too
  many. It still deploys, with a warning each time.
- A new layout that must work needs a rule that is certain, a case in
  `tests/checks/all-disks-image.sh`, and the rule in the model of
  `tests/checks/all-disks-rules.sh`, which tries random layouts.
- `getHardDisk` returns the disks of the decision when something calls it again in an all
  disks deploy, for example a post-download script.
- `checkImageDisks` must stay before every step that uses `$disks` in
  `bin/fog.download`, and `verifyImageDisks` before the first write.
