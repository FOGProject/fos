# ADR-0032: With the passphrase, a LUKS partition is stored by what is inside

## Status

Accepted. fogproject#4023.

## Context

FOS cannot read a LUKS partition, so it copies all of it: the image is as large as the
partition. Each clone then has the same volume key and the same passphrases as the source.

An installed Linux finds its LUKS partition by the UUID in the header. A new container with
the same UUID starts, with another volume key and another passphrase, and one with another
UUID does not. A VM showed this for Debian (LVM in LUKS2) and Fedora (btrfs in LUKS2).

## Decision

**Somebody types the passphrase at the computer.** A capture asks before anything is
stored. It then stores the file systems inside LUKS2, each with its own partclone. A deploy
makes a new container (`cryptsetup luksFormat`) with a new passphrase, typed twice.

**Nobody there means the raw copy of before**, after 60 seconds, with Enter or with a stuck
key, with a line in the task log. The first key ends that limit. From then on, a wrong
passphrase, a long pause, 512 characters or 10 minutes stop the capture. It never becomes a
raw copy that nobody asked for.

**The LUKS partition of the source is never written to.**
- cryptsetup repairs a damaged header copy with each command, `luksDump`, `open --readonly`
  and `close` too. With `--disable-locks` it does not. So each call on a source has it.
- The kernel lets a writable LVM volume write through a read-only mapping. So the volumes
  are activated read-only (`setLvmReadOnly`).
- An open journal stops the capture: ADR-0031 writes it back, and here that is a write.

**The passphrase is only in shell variables of FOS**, never in an argument (`handleError`
prints those), a file or a here-string. xtrace and `set -a` are off while it is known. No key
shows from the first text about it until its last check, but keys typed before FOS finds the
partition do. FOS drops what is typed before a prompt, until no key comes for 1 second.

**A deploy finds each problem before the first write.** `prepareLuksDeploy` checks the
sidecar, the size and the passphrase, and makes a trial container in memory. Nobody there,
or multicast, stops the deploy. There is no deploy without encryption: `restorePartition`
stops when the sidecar is not of the kind that was checked. `makeSwapSystem` leaves data
alone that the deploy wrote: a LUKS partition can have the type of swap.

**The key settings are fixed, not from the image.** A computer that can write to the share
could make them weak. They are the defaults of cryptsetup. Less than 64 MiB for argon2id
stops the deploy.

**FOS copies raw, with the reason, what it cannot make again:** LUKS1, another cipher,
dm-integrity, OPAL, an unfinished reencrypt, no argon2id key or one that is not the typed
one, a header with an unknown flag, an unusual data offset or an error, a partition that GRUB
opens, thin or RAID volumes, a second PV, a volume group that is empty or that FOS cannot
activate, LVM with `skiplvm=1`, btrfs on several devices, and each other type inside.

**What would keep a clone from starting stops the capture:** in `/etc/crypttab` a key file,
`fixate-volume-key=`, a key slot other than 0, or a `keyscript=` other than `decrypt_keyctl`.

The sidecar `d<N>p<M>.lvm` (the restore reads its LVM lines again, without the pattern check):

```
LUKSFORMAT 1
LUKS 2 <uuid> <offset sectors> <sector size> <inner sectors>
LABEL <base64 or ->
FLAGS <comma list or ->
OTHERKEYS <n>
CRYPTTAB <ok|unknown>
FS <fstype> <image file or -> <swap uuid or ->
```

With LVM inside, the `PV`, `VG` and `LV` lines of `LVMFORMAT 2` replace `FS`. Nothing that
protects the source is in it: no header, salt, digest or token. `d<N>p<M>.img` is a text,
so an older FOS fails and does not leave the partition empty.

## Considered options

- **The passphrase in the web interface.** The server would keep it. Not now.
- **Keep the volume key.** Each clone could then open the disk of each other. Rejected.
- **A new UUID.** FOS would have to change crypttab and the initramfs. Rejected.
- **Replay the journal on a layer (ADR-0029).** LVM would see the PV twice. Rejected.

## Consequences

- The image is not encrypted on the server. Over NFS its files cross the network without
  encryption. Key files in it open the source computer.
- A deploy of such an image needs a person at each computer.
- TPM, FIDO2 and recovery keys are not in the image. Both tasks say so.
- The partition does not grow or shrink. In a larger one, LVM gets the free space.
- FOS does not see a crypttab outside LUKS, `rd.luks.key=`, or an old initramfs.
- Tests: `tests/checks/luks-*.sh`. A mapping needs root, so a VM proves that a clone starts.
