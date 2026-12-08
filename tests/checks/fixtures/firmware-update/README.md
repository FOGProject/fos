# getdevices.json

What `fwupdtool get-devices --json` prints, for `tests/checks/firmware-update.sh`.

**Captured** (2026-12-04, fos#241 lab boot): the FOS init with fwupd 2.0.4 and
libjcat 0.2.3, in QEMU (q35, OVMF in Setup Mode with Microsoft's KEK and dbx),
with a local remote that held the live LVFS metadata. These entries are as
fwupd printed them:

- the two PCI entries with no Name and no DeviceId,
- `QEMU TCG CPU version 2.5+` (plugin `cpu`, no Version, no Releases),
- `UEFI dbx` (plugin `uefi_dbx`) and its first release, `20260707`. That
  release is at the installed version, so its own `Flags` hold no
  `is-upgrade`; the `Reports` entry inside it does.

fwupd also printed one line on stdout before the JSON, `See
https://github.com/fwupd/fwupd/wiki/PluginFlag:capsules-unsupported for more
information.` The fwupdtool double prints it too; this file holds the JSON only.

**Built from the captured objects** (a VM has no NVMe, hub or capsule that
fwupd can update, so fwupd attaches no release to them). Each one is a copy of
the captured dbx device or release with these fields changed: Name, DeviceId,
Plugin, Version, Summary, Protocols, InstanceIds, Guid, VendorIds, Flags, and
in a release AppstreamId, ReleaseId, Name, Summary, Version, Filename,
Protocol, Checksum (SHA-1 and SHA-256), Locations, Flags and Description. The
keys and value types stay fwupd's.

- `UEFI dbx` release `20260901`, `is-upgrade`: the dbx device skip has an
  upgrade to refuse.
- `System Firmware` (`uefi_capsule`) 1.2.3, release 1.2.4 `is-upgrade`.
- `KXG60ZNV512G NVMe KIOXIA 512GB` (`nvme`) AGGA4102: AGGA4104 and AGGA4103
  `is-upgrade`, AGGA4101 `is-downgrade`. AGGA4103 is listed last.
- `VMM5331` (`synaptics_mst`) 5.8.0: 5.10.1 and 5.9.1 `is-upgrade`. 5.9.1 is
  listed last and sorts last as text; 5.10.1 sorts last under `sort -V`.
- `Thunderbolt Controller` (`thunderbolt`) 41.01: a release at 41.01 with no
  `is-upgrade` of its own.

The SHA-256 values are not the hashes of any real file. The harness replaces
the SHA-256 of the release a case installs with the hash of the file its cache
double serves.

# fwdecisions-sample.json

The decision list that `service/hostinfo.php` sends as `fwdecisions` (base64 of
this JSON), for the approval cases of `tests/checks/firmware-update.sh`. JSON
holds no comment, so the note is here. This file and fogproject's
`tests/fixtures/fwdecisions-sample.json` must match byte for byte. The two
repos share no fixture: fogproject's `tests/hostinfo-firmware-approval.test.php`
pins what the server emits, and this file pins what FOS reads. Change both
copies together.

The cases build the `System Firmware` (`uefi_capsule`) device from it: its
`Guid` list holds both GUIDs of the sample, and its releases are 1.2.2 (approved
by both GUIDs) and 1.2.3 (excluded by one GUID).
