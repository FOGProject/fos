# Offline operating system detection

FOS can inspect one selected physical disk by running `fog.osdetect /dev/sda`.
Pass an explicit whole-disk device, or a device link that resolves to one.
The command examines that disk and its partitions. A capture runs it at the
start, before FOS assembles a RAID array, or else just before the check-in (a
USB boot, or a second capture from a debug shell). `lib/capture-os.sh` holds
those steps.

Run the probe before opening an imaging writer, replaying any journal, removing
Windows hibernation files or invoking partition tools that can repair the disk.
The probe uses explicit filesystem drivers with read-only mounts and recovery
disabled. It does not unlock encrypted volumes. For a complete, single-PV
LVM volume group, it can temporarily activate public linear logical volumes
read-only. It deactivates each volume when finished. An already active device
is reported as an issue. The probe does not alter LV permissions or VG metadata.
The Registry reader receives a temporary copy of the hive in FOS RAM.

## Result

On exit 0 stdout contains one schema version 1 JSON object. The disk and volume
paths are local evidence. UI and API callers can use a separate display format.

```json
{
  "schema_version": 1,
  "disk": "/dev/sda",
  "status": "detected",
  "candidates": [
    {
      "volume": "/dev/sda2",
      "family": "windows",
      "kind": "client",
      "generation": "11",
      "name": "Windows 11 Pro 24H2",
      "product_name": "Windows 10 Pro",
      "edition_id": "Professional",
      "build": 26100,
      "version": "24H2"
    }
  ],
  "issues": []
}
```

| Status | Meaning |
|---|---|
| `detected` | Exactly one installation was identified and every relevant volume was examinable. |
| `ambiguous` | At least two installations were identified. This includes two installations of the same OS. |
| `incomplete` | A volume might contain an OS, but its data was unavailable, unsupported, or inconsistent. |
| `unknown` | The volumes inspected did not provide evidence of an installation. |

Candidates identify each installation by its volume. Windows reports
`kind`, `generation`, raw `product_name`, `edition_id`, numeric `build`,
and nullable `version`. Linux reports `distribution_id`, `distribution`
and nullable `version`. Both have a display `name`. The client family and
build can resolve the known Windows 11 `Windows 10` registry name. Conflicting
build fields and unsupported build or product combinations fail closed.
Linux reads the installed root's `os-release`, preferring `/etc` to the vendor
copy under `/usr/lib`. An unversioned distribution may omit `VERSION_ID`.

Each issue has a `volume` and a machine-readable `reason`. Version 1 reasons
include `encrypted`, `unrecognized_volume`, `unsupported_filesystem`,
`unsupported_os`, `unsupported_lvm`, `in_use`, `activation_failed`,
`mount_failed` and `invalid_metadata`. Callers should treat future issue
reasons as unresolved. Only `detected` can supply an automatic choice.
A nonzero exit means invalid input (2) or an operational error (1).
Consumers must check both the exit status and the result status.

## Scope

Windows classification covers recognized Windows 7, 8, 8.1, 10 and 11 client
builds and the listed Windows Server LTSC generations from 2008 R2 through
2025. Linux recognition covers common distribution IDs on ext, XFS, F2FS and
Btrfs on one device. On Btrfs, the system is the default subvolume, or the one
that its own `/etc/fstab` names for `/`. So a snapshot is not a second system.
A system whose `fstab` names a subvolume with another system is unclear.
BitLocker, LUKS, multi-device Btrfs, multi-PV and complex LVM layouts, active mappings,
RAID and other multi-device layouts need an explicit fallback. The probe
does not search other disks for an OS when the selected disk is unresolved.
A distribution that is not in the list counts when its `ID_LIKE` names one that
is. The probe skips known boot support partitions and swap. It looks at other
FAT and exFAT volumes for a `Windows` folder. Without one, the volume holds only
data and does not stop the detection.

Core owns the allow-listed imaging OS ID, image persistence, and task
authorization. A display name, volume path or a CaptureFacts value does not
authorize any imaging action.
