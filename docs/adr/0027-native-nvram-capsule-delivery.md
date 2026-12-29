# 0027 — Native fwupd NVRAM capsule delivery

## Status

Architecture reviewed for [FOS #318](https://github.com/FOGProject/fos/issues/318).
The x64 helper build and isolated trust checks are available. Two physical
BIOS updates ran on the ThinkCentre M70q Gen 3 (see
[Physical results](#physical-results)). The
standalone firmware-maintenance flow is tracked in
[FOG #3146](https://github.com/FOGProject/fogproject/issues/3146) and
[Core PR #3182](https://github.com/FOGProject/fogproject/pull/3182).
The [maintainer's architecture requirements](https://github.com/FOGProject/fogproject/pull/3182#issuecomment-8052143122)
require review before runtime implementation. Core T13 has a separate
open Capsule-on-Disk hardware test.
[Maintainer review](https://github.com/FOGProject/fos/pull/319#issuecomment-8052260526)

## Existing behavior

The [FOS firmware trust chain](0025-firmware-update-trust-chain.md) verifies
signed LVFS metadata and checks the exact CAB digest before fwupd sees a
package. For a UEFI capsule, `fwRunUpdates` finds and mounts the single ESP
and checks the delivery method reported by fwupd. The FOS build lacks
`fwupd-efi`, so the current write path requires Capsule-on-Disk. A device can
have a valid upgrade and still require a different delivery method. An
`updatable` flag establishes neither the method nor an authorized write.

The pinned fwupd 2.0.4 [NVRAM backend](https://github.com/fwupd/fwupd/blob/2.0.4/plugins/uefi-capsule/fu-uefi-nvram-device.c)
stages the capsule on the ESP, records the update information in EFI variables
and invokes its [boot manager](https://github.com/fwupd/fwupd/blob/2.0.4/plugins/uefi-capsule/fu-uefi-bootmgr.c).
That boot manager can set `BootNext` for the
[fwupd EFI application](https://github.com/fwupd/fwupd-efi). The application
hands the capsule to firmware. fwupd can use shim on platforms that need it.
Some device quirks also request a `BootOrder` change. A one-shot test must
account for those quirks even when the ordinary path only uses `BootNext`.

## Proposed integration

1. Build `fwupd-efi` from pinned source compatible with the shipped fwupd
   and publish the unsigned x64 artifact and its SHA-256 with FOS. Track
   arm64 separately when suitable hardware is available. The installer in
   a separate fogproject `working-1.9` PR signs the artifact on the serving
   FOG server with the same key used for its FOS kernels. FOS obtains that
   signed helper from the server. This requires neither a new enrolled key
   nor a release-wide signature. A missing helper or untrusted signature
   produces a reported skip before requesting a write grant.
2. Verify trust from the actual ESP boot path. A firmware `db` that trusts
   the FOG key can start the signed helper directly. A MOK-only installation
   must start the helper through a trusted shim on the ESP. Test the iPXE
   shim already served by FOG before relying on that path. If it cannot
   chain to the helper, report the reason and limit the first implementation
   to firmware `db` trust. Check signature acceptance and applicable SBAT
   handling in OVMF for both paths. A signed PXE boot alone does not establish
   trust for the ESP boot.
3. Select delivery from the native fwupd device result after ESP discovery.
   Keep the existing Capsule-on-Disk path and introduce NVRAM as a second
   supported native path. For the first qualification, exercise NVRAM only
   in the standalone #3146 firmware-maintenance flow. Report an unsupported
   mode or an unavailable helper before requesting a write grant.
4. Use the existing write authorization. Keep the exact device and release
   binding, signed metadata, SHA-256, a unique and writable ESP, BitLocker,
   power, vendor and version checks. Native fwupd stages the approved
   capsule and owns its EFI variables, boot entry and handoff. Preserve an
   existing unrelated `BootNext`. Allow a one-time next boot only. Skip a
   native backend or device quirk that requires changing permanent
   `BootOrder`.
   Keep `--force` out of the installation path.
5. Persist the grant before staging and keep the original maintenance task
   available for readback. Confirm that the staged request and one-shot
   handoff correspond to that grant before requesting a reboot. If staging
   is uncertain, use the existing recovery scope and deadline. Discovery
   after a successful or failed capsule attempt must return to the original
   network task as verification-only, report the running version and ESRT
   result, and avoid a second write. Prove that the
   task, helper and recovery paths remove the FOG-owned capsule, temporary
   boot entry, EFI helper and any shim copy that FOG added, without modifying
   files belonging to the installed system. Retain the audit before native
   release of the temporary host and MAC reservation.

   The helper can also fail by itself, for example on a capsule that it cannot
   read. It then returns to the firmware before it changes the status in the
   update variable. The firmware has used `BootNext`, but the update variable
   still says that an attempt is pending. The capsule, the helper, the shim and
   the boot entry are still there. The verification boot must treat this state
   as a failed attempt. It must remove all of these artifacts, and it must not
   report a pending update or stage again.
6. Test interactions with [boot entry cleanup](0026-remove-dead-uefi-boot-entries.md).
   The deploy cleanup remains separate. It must not clear, reorder or
   consume the entry that a pending update needs. A caller that cannot
   establish the state of a prior update must preserve the evidence for
   recovery.

The packaging and native staging checks target the current FOS master.
The eventual write and reboot qualification uses a compatible Core #3182
candidate with its FOS maintenance companion. Record the exact pair before
testing. A later T13 update can pin the qualified FOS revision and attach
the hardware evidence.

## Qualification matrix

| Layer | Acceptance |
| --- | --- |
| FOS regression tests | Capsule-on-Disk selection and existing check-in, CAB handling, reboot and readback behavior pass the current tests. NVRAM tests cover helper absent or untrusted, foreign `BootNext`, Boot Order Lock, ambiguous ESP, rejected grant, partial staging and a replayed verification request. |
| Firmware boot test | Use OVMF with a persistent variable store to cover direct firmware DB trust and iPXE shim plus MOK trust. Verify the one-shot handoff, the explicit skip for an unsupported or untrusted helper, and recovery after a failed capsule. Preserve unrelated boot entries, boot order and installed system files. |
| ThinkPad P53 | Reuse the read-only evidence for BIOS 2.00 to 2.01 and NVRAM delivery with Secure Boot enabled. Reconfirm the exact device, release and approval against the qualified image before any write. |
| Lenovo M70q Gen 3 | Use the unit with M43KT32A and the native M43KT34A upgrade offer, with Secure Boot enabled. Reuse its diagnostic results and verify the exact CAB for approval. The unit already on M43KT34A supplies read-only evidence. |
| Hardware completion | Record signed-helper acceptance, ESRT outcome, before and after BIOS versions and Secure Boot state, continuation of the same PXE task, exactly one install authorization, native audit, and release of the temporary MAC. Preserve the existing PXE entries and their default. |

## Helper build and isolated OVMF evidence

The [release build](../../.github/scripts/build-fwupd-efi.sh) pins fwupd-efi 1.9
and gnu-efi 4.0.4, verifies both source archives, runs the upstream self-test
and publishes the unsigned x64 EFI image and its SHA-256. The separate
[installer Draft #3742](https://github.com/FOGProject/fogproject/pull/3742)
implements signing with the server key and publication after verification.

The [OVMF probe](../../tests/ovmf-fwupd-helper.sh) uses disposable EFI
variable stores and an isolated test certificate. It covers the signed
helper via firmware db and the existing iPXE shim with MOK, rejection of
the unsigned helper, and one-time BootNext consumption. Through the shim it
also covers two refusals: the unsigned helper, and a signed helper whose key
is not enrolled. Before the other cases, the probe proves that Secure Boot is
on. The capsule failure case uses a synthetic payload on a GPT ESP and runs a
second boot with the same EFI variables. It checks that the update variable,
the boot entry and the capsule stay behind. It also exposed a GUID formatting bug in the
pinned helper. The build applies a targeted correction to the failure log.

The [Buildroot patch](../../Buildroot/package/fwupd/0001-Scope-native-capsules-to-the-FOS-transaction.patch)
adds an opt-in native staging scope with a dedicated ESP path and a fresh
one-time boot entry. The normal Capsule-on-Disk mode uses the existing native
behavior. The caller sets these variables:

| Variable | Meaning |
| --- | --- |
| `FWUPD_FOS_ONESHOT` | The text that names the transaction. Its SHA-256 names the folder `EFI/fog-fwupd/<hash>`. Unset or empty is off. |
| `FWUPD_FOS_DIRECT_DB` | `1` says that the firmware `db` trusts the signed helper, so no shim is used. With any other value the shim is required. |
| `FWUPD_UEFI_ESP_PATH` | The mount point of the ESP. The patch reads the partition values from the partition behind this mount, and refuses anything but a GPT ESP. |
| `FWUPD_FOS_BOOTNEXT_TESTED` | `1` says that `BootNext` was tested on this exact model and BIOS version, so a device with the `modify-bootorder` quirk is accepted. `BootOrder` still does not change. With any other value the patch refuses that device. |
| `FWUPD_FOS_CHECK_ONLY` | `1` runs every check of the staging and stops before the first write ([patch 0004](../../Buildroot/package/fwupd/0004-Check-the-FOS-transaction-without-a-write.patch)). The report metadata has `FosNvramCheckOnly` when the build knows this variable. |

All checks run before the first write to the ESP or to an EFI variable. The
patch refuses a pending `BootNext`, a missing `BootOrder`, a quirk that changes
permanent `BootOrder` on a model that was not tested, any fwupd update variable,
and a file with other content in the task folder. It skips a free boot slot
that `BootOrder`
still names. The ESP is synced before `BootNext` is written. After a later
error, the patch removes only what this run wrote.

The server gives one write grant, so FOS finds each refusal before it asks.
`fwNvramPrepare` in `fwupd-nvram.sh` verifies the Authenticode signature of the
helper against the server's certificate and compares the signed hash with the
file. `fwNvramCheck` then runs the staging with `FWUPD_FOS_CHECK_ONLY`. Both
runs use one call, `fwNvramInstall`. Each refusal is a skip with its reason.

A refused update does not end as complete. FOS first sends the reason to the
task log. When no grant was used, the checkout (`Post_Wipe.php`) then carries
`unwritten=refused`, and Core ends the task as failed. An older Core ignores the
field and ends the task as complete. A task with nothing to update has no reason
to send and ends as complete. When the last scan fails, FOS has no readback to
send. It then checks out as refused only if it asked for no grant. After a grant
request the task stays open, because the reply to that request can be lost.

An earlier task can leave a boot entry, an update variable or a folder.
`fwNvramLeftovers` names each one in the task log and says how to clear it. It
removes nothing. Core reserves one network address for each task, so a start
from another network card, or from another FOG server, can reach the staging
while the earlier task waits for its check boot. The server's reply does not
tell FOS about that task. An update variable that is left stops the new task
before the grant.

`fwNvramStage` calls the patched path after the write grant, and
`fwNvramCleanup` removes the artifacts of the task. If the firmware added the
boot entry to `BootOrder`, the cleanup takes only that number out, in one write,
before it deletes the entry. It never leaves an empty `BootOrder`. Before the
cleanup, `fwNvramVerify` writes the status and the time in the update variable
to the task log.

The staging folder is derived from the server URL, MAC address and task ID.
FOS sends its hash as `nvramScopeHash` with the native write grant. Core
stores it in the same grant and returns it as `fwnvramhash` alongside the
original `fwnvramtask` and the fresh verification proof. Verification uses
the recorded hash even if the server URL changed. A missing or malformed
association or an ambiguous matching entry leaves the task open. A foreign
entry always remains untouched. When it is the only entry, and no folder and no
update variable of the recorded hash exist, it is a warning and the readback
decides. When one of them does exist, the task stays open. Each stop names its
cause in the task log.

The `nvramScope` policy capability is required for new NVRAM staging. Older
FOS can still use its original grant and verify on its original path. Use the
original FOS build to finish an in-flight legacy NVRAM grant without a stored
scope. Capsule-on-Disk uses the same grant and verification format as before.

For the Lenovo BootNext-only probe, the signed helper's native
`FWUPDATE_DEBUG_LOG` proves execution without an update variable or capsule.
The OVMF firmware-db and Shim/MOK cases assert that the log reports no updates.
The latest rerun of the OVMF probe did not pass: it stopped before the firmware
wrote to the serial port. The earlier OVMF results above are from before it.

The `modify-bootorder` check stays in place for each computer but these, where
the capsule-free probe passed. `fwNvramBootNextTested` compares the vendor, the
machine type, the model and the BIOS version exactly, so another BIOS version
needs its own probe.

| Vendor | Machine type | Model | BIOS versions |
| --- | --- | --- | --- |
| LENOVO | 20QN | ThinkPad P53 | `N2NET65W (2.00 )` |
| LENOVO | 11T3 | ThinkCentre M70q Gen 3 | `M43KT32A`, `M43KT33A` |

## Physical results

In the runs that finished, Secure Boot stayed on and `BootOrder` stayed the same.

| Run | Computer | Result |
| --- | --- | --- |
| `BootNext` with no capsule, helper trusted by the firmware `db` | ThinkPad P53 | Passed |
| `BootNext` with no capsule, helper started through the shim and MOK | ThinkCentre M70q Gen 3 | Passed |
| `BootNext` with no capsule, two separate devices on M43KT33A | ThinkCentre M70q Gen 3 | Passed |
| First write attempt | ThinkCentre M70q Gen 3 | Not staged. fwupd queued the device twice, and [patch 0003](../../Buildroot/package/fwupd/0003-Avoid-adding-the-explicit-install-device-twice.patch) corrects that. |
| BIOS update M43KT33A to M43KT34A | ThinkCentre M70q Gen 3 | The BIOS was updated, and the same task resumed and cleaned up. Core then compared the versions wrongly, so the task stays `Failed`. |
| Independent BIOS update with the corrected Core | ThinkCentre M70q Gen 3 | Passed. The task ended as `Complete`. |

These runs are from before the signature check, the check-only run and patch
0004.

For the host-side OVMF probe, install QEMU, OVMF, python3-virt-firmware,
sbsigntools, gdisk, dosfstools and mtools. Set `FOG_OVMF_LOG_DIR` to an
existing directory to retain the serial logs and final EFI variable
listings for each case. The optional final arguments take a signed helper
and its test anchor, so the same probe can check the artifact published by
the Core installer. Use disposable test keys when generating fixtures.

## Outstanding review

- [x] Audit the Capsule-on-Disk and native fwupd paths.
- [x] Agree on the package, supported architectures and signing approach.
- [x] Build the unsigned x64 helper from pinned sources and test both trust paths in OVMF without staging a capsule.
- [x] Prepare server-side signing and delivery in a separate fogproject Draft PR.
- [x] Implement native staging and the delivery-mode admission checks.
- [x] Bind verification cleanup to the hash saved with the original grant.
- [x] Complete paired regression and the OVMF cases.
- [ ] Pass the rerun of the OVMF probe.
- [ ] Complete CI on the follow-up heads.
- [x] Run the no-capsule BootNext probe on the P53 and M70q separately.
- [x] Qualify actual firmware updates on the M70q Gen 3.
- [ ] Integrate the qualified revision and evidence into T13.
