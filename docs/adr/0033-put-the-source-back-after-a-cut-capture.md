# 0033 — Put the source back after a capture that was cut off

## Status

Implemented (fos#360): `writeSourceRecord()` and `restoreCutCapture()` in
`partition-funcs.sh`, and `bin/fog.upload`. Only for a resizable capture (image
type `n`). Tested in VMs with the FOS kernel: the power cut while a partition is
stored, while a partition is moved in the table, after the shrink of a file system,
and during the repair itself. GPT with ext4, and MBR with NTFS.

## Context

A resizable capture makes the partitions of the source smaller, and larger again at
the end. FOS had the original table only in `/tmp`, which is RAM. After a power cut
the partitions stayed small, and the next capture took the small size as the
original. On a GPT disk FOS also moves the table entries for some seconds. After a
cut in that time, the moved partition could not be read.

## Decision

**A small record is on the source disk itself**, in the 16 KiB before the first
partition, or before 1 MiB when that comes first. It has the original table, the
table that FOS writes next, the file systems that it shrinks, and a hybrid MBR.

| Other place | Why not |
|---|---|
| The image folder on the share | The next capture can use another storage node, and an HTTPS capture has no share |
| The task on the server | It needs a new server version, and the record is lost with the task |
| The space behind the smaller partition | Nobody finds it again while the entries are moved |

**FOS writes there only when all of it is zero.** A boot loader or a license marker
there stays. The capture then goes on without a record and says so. At the end FOS
writes zeros again. The record is never in the image, and a deploy removes it.

**Two slots, written in turn, each with a checksum.** A write that is cut off leaves
the other slot. The first sector marks a slot as used. It is written first and removed
last, so a slot that was cut off is found and cleared. FOS writes the record before it writes the table, so the disk always
has a table that one of the slots knows.

**The repair needs an exact match.** The next capture compares the entries of the disk
with the tables of the record. With any other table, somebody changed the disk after
the cut, and FOS leaves the sizes alone and removes the record. The same table is not
enough when an entry was moved: a deploy of one partition, or a format, writes new data
at the moved place and changes no entry.
FOS therefore looks for data at the old and at the new place of each moved entry:

| Data at | Meaning | FOS |
|---|---|---|
| the old place only | the cut | puts the partitions back |
| the new place only | new data | changes nothing, removes the record |
| both | nobody can tell | stops, keeps the record, and prints one command for each choice |

A place that cannot be read counts as data.

**The repair comes after the checks of the source.** Windows can run between the cut
and the next capture. With Fast Startup, FOS must not write (ADR-0029), so it says how
to shut Windows down and keeps the record. That capture can still finish, without a
write to the source, so the end of a capture removes only a record of its own. After the repair the capture starts again
from its first check, because the checks saw the smaller partitions.

**FOS holds the lock of the disk until udev is done.** After a write to the whole disk,
udev reads the table again, and the partitions are gone for a moment. That stopped a
shrink in a test.

## Limits

- An image of another type does not start the repair. The record stays for the next
  resizable capture.
- A disk with no empty 16 KiB before its first partition gets no record. A GPT with its
  entries not at sector 2 gets none either.
