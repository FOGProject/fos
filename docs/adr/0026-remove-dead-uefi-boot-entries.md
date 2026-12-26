# 0026 — Remove dead UEFI boot entries after a deploy, only with proof

## Status

Implemented in `usr/share/fog/lib/bootentry-funcs.sh`, with a snapshot call in
`bin/fog.download` and the cleanup call in `completeTasking()`
(fogproject#3567, fos#311). Tested off target only. A run in an OVMF virtual
machine and the entries of real hardware are not checked yet.

## Context

A deploy over another operating system leaves UEFI boot entries behind. They
point to partitions or files that no longer exist. Some firmware tries each dead
entry before it starts the new system, and the boot menu fills up.

An entry names its partition by the GPT partition ID and its file by a path. The
firmware keeps the entries in variables, not on the disk, so no image replaces
them.

## Decision

FOS removes dead entries after a deploy, only when the server sends
`cleanbootentries=1`. Any other value is off. FOS makes, repairs, renames and
reorders nothing.

**An entry goes only with proof from the disk.** One of these must be true:

- its partition ID was on a target disk before this deploy, and is on no disk
  now;
- its partition ID is on a target disk now, and its boot file is not on that
  partition.

Everything else stays, and FOS prints a reason for each entry. An ID that FOS
has never seen on this disk is not proof: the disk can be unplugged, or the entry
can be from a deploy before the last one.

**One exception, only when the server also sends `cleanorphanedbootentries=1`**
(fogproject#3989). Then FOS also removes the entry of a known system loader
whose partition is on no connected disk. This includes a system on a disk that
is unplugged during the deploy. The proof has three parts:

- all PCI storage controllers have a driver, none reports a hidden NVMe disk,
  each NVMe controller shows a disk, and no Thunderbolt device waits for
  approval. Not covered: a controller that is not on the PCI bus, a PCIe card
  reader of another class, and a SATA disk that the kernel cannot identify. It
  looks like an empty port;
- FOS reads the partition table of every connected disk. Only an empty card
  reader and the boot and RPMB areas of an eMMC do not count;
- two scans, before and after the decision, give the same result.

Without this proof the entry stays, and the reason names the disk or the
controller that blocks.

**The snapshot comes before the first write.** `beSnapshot` runs directly after
`verifySelectedDisk`. That is before an NVMe reformat, before each tool that
writes the table, and before a multicast deploy joins its session. The cleanup
runs after the post-download scripts, because a script can add a boot file or an
entry. It runs before the completion post, because the server drops a report
that has no active task.

**A disk that FOS cannot read is its own case.** "No table" needs the message of
`sfdisk` and a read of the disk that works. Any other failure is a failed read,
and the reason says so. A `dos` table with a partition of type `ee` is a
protective MBR whose GPT is damaged. Before the deploy it counts as a failed
read. After the deploy it stops the cleanup, as every unreadable table does:
without the new IDs, each entry of the new system would look dead.

**A directory listing does not prove that a file is missing.** The kernel skips
a FAT directory block that it cannot read (`fat__get_entry()` in
`fs/fat/dir.c`), and `ls` then exits 0 with names missing. So FOS mounts the
partition again, reads all of it once, and looks a second time. Only that look
can say "missing". An entry whose file is found costs no full read. After a raw
image, a kernel that refuses to read the new table can still have the old start
and size of the partition, so a missing file there is no proof either.

**`BootOrder` changes first, in one write, and the read-back decides.** Then the
variables go. A refused write leaves everything as it was. A wrong value is
replaced by the old one, once. The other order would leave numbers in
`BootOrder` that have no entry.

**One entry that can start must remain** in the new `BootOrder`. PXE counts. If
none would remain, FOS removes nothing.

**Each value is read again directly before it changes.** A `BootOrder` or an
entry that is not what the decision saw is not touched.

**A cleanup never fails a deploy.** It calls no `handleError` and no
`handleWarning`. The result is a warning in the task log. The wait for the disk
lock ends after 30 seconds and the full read of a partition after 60 seconds.
Both then keep the entry.

**The check runs in a new bash, not in a subshell.** A post-download script runs
in the shell of the deploy. A subshell inherits what the script left there. A
`readonly name=x` in it made `local name` fail, and a loop that never ran then
looked like proof that a file is missing. So `beCleanBootEntries` starts
`bash -p` with the library, the snapshot and the settings it needs.

## Why not efibootmgr

`efibootmgr` 18 is in the init, but FOS does not use it here. Its text output is
not a stable format for a decision. Its `-B` deletes the variable before it
writes `BootOrder`, so a refused write leaves a number with no entry. Its `-o`
refuses an order that holds such a number. FOS already writes efivarfs directly
for Secure Boot (ADR-0009). The kernel lists `Boot*` and `BootOrder` as
variables that are safe to remove (`variable_validate[]`, `fs/efivarfs/vars.c`).

## What stays on purpose

- **Turned-off and hidden entries.** A person or the vendor chose that, and the
  firmware does not try them.
- **The entries that `BootNext` and `BootCurrent` name.** The cost is one dead
  entry. When FOS cannot read one of these two variables, it removes nothing.
- **An entry with the same ID as a partition of another disk.** An entry does
  not say which disk it means. A partition of another disk with no known ID
  keeps every entry, because FOS cannot rule that disk out.
- **An entry with a device path that FOS does not check**, such as one with two
  disk nodes or a node after the file.
- **An entry of an older deploy.** Its ID was not on the disk before this
  deploy. The exception is `cleanorphanedbootentries=1`, with the proof above.

Optional data does not protect an entry. Windows writes it on each Windows Boot
Manager entry.

## Consequences

- The same image deployed again removes nothing that has its file. A GPT restore
  writes the partition IDs of the capture, so the IDs are there before and after.
- A partial deploy (`imgPartitionType` other than `all`, or `nombr=1`) and a BIOS
  start are not checked.
- Some firmware makes an entry again at the next start. FOS cannot prevent that.
- Guarded by `tests/checks/boot-entries.sh`. It drives the end of the real
  `fog.download` and the real `completeTasking()`.
