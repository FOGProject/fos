# 0027 — Native fwupd NVRAM capsule delivery

## Status

Proposed for [FOS #318](https://github.com/FOGProject/fos/issues/318). The
standalone firmware-maintenance flow is tracked in
[FOG #3146](https://github.com/FOGProject/fogproject/issues/3146) and
[Core PR #3182](https://github.com/FOGProject/fogproject/pull/3182).
The [maintainer's architecture requirements](https://github.com/FOGProject/fogproject/pull/3182#issuecomment-8052143122)
require review before runtime implementation. Core T13 has a separate
open Capsule-on-Disk hardware test.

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

1. Package a reproducible EFI application that is compatible with the pinned
   fwupd application and update-info format. Include it only for tested
   architectures. Record the source version, build inputs, file digest and
   signing provenance. Use the existing FOS release and Secure Boot signing
   process. Verify that the actual ESP boot path trusts the resulting
   binary, including shim and SBAT where used. A successful signed PXE boot
   alone does not establish trust for a subsequent ESP boot. With Secure Boot
   enabled, an absent or untrusted signature causes a reported skip before
   requesting a write grant.
2. Select delivery from the native fwupd device result after ESP discovery.
   Keep the existing Capsule-on-Disk path and introduce NVRAM as a second
   supported native path. For the first qualification, exercise NVRAM only
   in the standalone #3146 firmware-maintenance flow. Report an unsupported
   mode or an unavailable helper before requesting a write grant.
3. Use the existing write authorization. Keep the exact device and release
   binding, signed metadata, SHA-256, a unique and writable ESP, BitLocker,
   power, vendor and version checks. Native fwupd stages the approved
   capsule and owns its EFI variables, boot entry and handoff. Preserve an
   existing unrelated `BootNext`. Allow a one-time next boot only. Skip a
   native backend or device quirk that requires changing permanent
   `BootOrder`.
   Keep `--force` out of the installation path.
4. Persist the grant before staging and keep the original maintenance task
   available for readback. Confirm that the staged request and one-shot
   handoff correspond to that grant before requesting a reboot. If staging
   is uncertain, use the existing recovery scope and deadline. Discovery
   after a successful or failed capsule attempt must return to the original
   network task as verification-only, report the running version and ESRT
   result, and avoid a second write. Prove that the
   task, helper and recovery paths leave no pending FOG-owned capsule or
   boot request after a terminal result. Retain the audit before native
   release of the temporary host and MAC reservation.
5. Test interactions with [boot entry cleanup](0026-remove-dead-uefi-boot-entries.md).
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
| Firmware boot test | Use OVMF with a persistent variable store to check the native staging and one-shot handoff, helper signature acceptance and failure with an untrusted helper. Keep an existing unrelated boot request and ordinary boot order intact. |
| ThinkPad P53 | Reuse the read-only evidence for BIOS 2.00 to 2.01 and NVRAM delivery with Secure Boot enabled. Reconfirm the exact device, release and approval against the qualified image before any write. |
| ThinkCentre M70q Gen 3 | Use the unit with M43KT32A and the native M43KT34A upgrade offer, with Secure Boot enabled. Reuse its diagnostic results and verify the exact CAB for approval. The unit already on M43KT34A supplies read-only evidence. |
| Hardware completion | Record signed-helper acceptance, ESRT outcome, before and after BIOS versions and Secure Boot state, continuation of the same PXE task, exactly one install authorization, native audit, and release of the temporary MAC. Preserve the existing PXE entries and their default. |

## Outstanding review

- [x] Audit the Capsule-on-Disk and native fwupd paths.
- [ ] Agree on the package, supported architectures and signing approach.
- [ ] Implement native staging and the delivery-mode admission checks.
- [ ] Run automated tests and the OVMF Secure Boot and recovery cases.
- [ ] Qualify the P53 and M70q on the same recorded Core/FOS pair.
- [ ] Integrate the qualified revision and evidence into T13.
