# 0031 — A capture finishes the journal of a Linux that was not shut down cleanly

## Status

Implemented in `checkHibernatedLinux()`, `checkHibernatedOtherDisks()` and
`replaySourceJournal()` in `funcs.sh`, called by the `n`, `mps` and `mpa` captures in
`bin/fog.upload`. Tested on image files. The replay of XFS and btrfs is done by the
kernel, so only a capture of a real disk can prove it. That is not done yet.

## Context

After a power cut, the last changes of a file system are only in its journal.
partclone reads the file system without the journal and says nothing. The image then has
old or damaged files, and nobody sees it until a computer has the image.

A single disk or all disks capture (`mps`, `mpa`) never wrote to a source file system.

## Decision

**A capture now writes to a source file system that was not shut down cleanly.** It writes
the open changes to their place, as the next start of the computer would. A file system
without open changes is not written to. What the image does not contain, or contains as a
raw copy, is not written to either.

| File system | How |
|---|---|
| ext3, ext4 | `e2fsck -p`, as at the start of Linux: the journal, and the free counts, which partclone checks. It stops at an error that needs a decision. A resizable capture runs its full `e2fsck`, as before |
| XFS | a mount and an unmount, with `nouuid` |
| btrfs | a mount and an unmount, with `skip_balance`, so an interrupted balance does not go on |

When that fails, the capture stops before anything is stored. When the state cannot be
read, the capture goes on as before, with a warning on the screen and in the task log.

**A hibernated Linux stops the capture first.** Its memory describes the file systems as
they were, so a replay would damage them. The check looks at swap areas in partitions, in
LVM and on disks without partitions. A capture of one disk also looks at the other disks
when the captured disk has a Linux file system or LVM. For a Windows disk it does not.

LVM volumes are activated for these checks. Volumes that are not linear are left alone, and
so are a snapshot and its origin: a write to one of them changes the other. A volume group
is chosen by its UUID, because two disks can have groups with one name.

## Considered options

- **Stop on each open journal.** The admin would have to start each computer again, also
  one that starts from the network only because its Linux does not. Rejected.
- **Warn and capture as before.** The image would still have damaged files. Rejected.
- **Replay on a temporary layer, and leave the source alone.** The layer
  of ADR-0029 is only for an NTFS in a resizable capture (a clear key partition, or
  Fast Startup), and it needs memory. The next start of that Linux writes the same open changes. A possible later step.

## Consequences

- An open journal stops a resizable capture when Windows on the same disk was shut down
  with Fast Startup. FOS then writes nothing to that disk (ADR-0029).
- A resume image in a swap file or in an encrypted swap area is not found. Neither is one
  in a swap volume that has an LVM snapshot, or that is not linear.
- A resizable capture mounts btrfs once more to shrink it, without `skip_balance`. btrfs
  refuses to change its size while a balance runs or is paused, so the option would only
  make sure that the shrink fails.
- A new step that writes to the source must run after `checkHibernatedLinux`.
