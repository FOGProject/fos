# Firmware Update: the trust chain FOS checks

The Firmware Update task (`bin/fog.fwupdate`, fogproject#2457 phase 2) installs
the firmware updates that fwupd offers for a host. FOS downloads the LVFS
metadata and each CAB from the FOG server's cache with `fog.curl`, and fwupd
reads the metadata from a local remote (`/etc/fwupd/remotes.d/fog.conf`, a
`file://` MetadataURI).

fwupd checks no trust on this path. `fu_engine_check_trust` runs only from the
D-Bus daemon (`src/fu-dbus-daemon.c`), and `fwupdtool install` does not use the
daemon. A release from a local remote is marked trusted (`src/fu-release.c`),
and fwupd 2.0.4 loads a local remote's metadata with no signature check
(`fu_engine_load_metadata_store` in `src/fu-engine.c`). Most FOG servers serve
FOS over plain `http://` (ADR-0020), so anyone on the path can change what FOS
downloads. Unchecked, that is a flash of any CAB on any host that runs the task.

We decided **FOS checks the whole chain itself, in two links, before fwupd sees
anything:**

1. **The metadata.** One LVFS PKCS#7 signature must verify
   `/tmp/fog-lvfs/firmware.xml.zst` against `/etc/pki/fwupd-metadata`, with
   `jcat-tool`. `fog.conf` is written only after this passes.
2. **Each CAB.** Its `sha256sum` must equal the SHA-256 that the verified
   metadata gives for that release. fwupd fills a release's `Checksum` from the
   metadata's `<artifact type="binary">` checksums, which hash the CAB itself
   (`fu_release_load_artifact`), so the 64-hex entry is the CAB's SHA-256.

## How the signature is checked, and why not the obvious way

LVFS metadata carries two PKCS#7 signatures today. One is from `LVFS CA 2025PQ`
(post-quantum), which GnuTLS cannot check. On a genuine file, `jcat-tool verify`
prints one FAILED line and one PASSED line and exits 1. So the exit code alone
rejects every genuine file.

Reading the output alone is not safe either. Measured in libjcat 0.2.3
(`jcat_tool_verify_item` in `libjcat/jcat-tool.c`):

- it prints each item's `Id` as is (`g_print("%s:\n", ...)`), and the `Id`
  comes from the `.jcat` JSON, which nothing signs. An `Id` that holds a
  newline and `    PASSED pkcs7: ...` prints a PASSED line of its own;
- a FAILED line carries the signer's name from the signature blob, which the
  sender also controls;
- without GnuTLS, a PKCS#7 blob is SKIPPED and the command exits 0.

So FOS checks each PKCS#7 signature on its own. For each blob of kind 3 with no
`Target` (a blob with a `Target` signs a checksum blob, not the file), FOS
writes a `.jcat` of its own: one item, `Id` `firmware.xml.zst`, and that one
blob. The `Id` makes `jcat-tool` read `/tmp/fog-lvfs/firmware.xml.zst`, the
file fwupd then loads. With one blob, any FAILED result makes the exit code 1.
FOS accepts the metadata when one check exits 0 **and** prints a line that
starts with `PASSED pkcs7:`. Exit 0 with SKIPPED (no GnuTLS) is a refusal.
FOS checks at most the first eight signatures. LVFS sends two. The `.jcat` is
not signed, so a forged one can hold thousands, and each costs a `jcat-tool`
run.

`configs/fsx64.config` and `configs/fsarm64.config` enable GnuTLS for this,
because Buildroot builds libjcat's PKCS#7 engine only with GnuTLS
(`package/libjcat/libjcat.mk`). fwupd installs `LVFS-CA.pem` with or without
it, so the presence of that file proves nothing.

## What the task does not install

UEFI capsule (`uefi_capsule`) and Secure Boot dbx (`uefi_dbx`) devices are
skipped with a line on the console. Both need a reboot that returns to the
task, and a dbx update revokes boot binaries and can block FOG's own PXE chain.
They are phase 2b.

## What this does not protect

- **Older genuine metadata.** A server can serve an older signed file. FOS does
  not compare its date with anything, so newer releases can be withheld. A
  downgrade cannot follow from it: FOS installs only releases that fwupd marks
  `is-upgrade` against the device's current version.
- **A server that withholds files.** A 404 for the metadata or a CAB ends that
  step with a reason line. Nothing is installed.

## Consequences

- An init without GnuTLS, or without `jcat-tool`, refuses every update with a
  reason line. The task still scans, posts and completes.
- The result of each install comes from a fresh scan after it, never from
  `fwupdtool`'s exit code: the new version is Done, `UpdateState` 4 is pending
  reboot, and anything else is failed with the last line of the install output.
- `fwupdtool install` runs under `timeout 1800`, with `--no-safety-check`,
  `--no-reboot-check` and stdin from `/dev/null`. A prompt that reads end of
  file asks again forever (`fu-console.c`).
- `lvfs.conf` and `lvfs-testing.conf` in the overlay set `Enabled=false`, so
  fwupd never reaches the internet.
- Guarded by `tests/checks/firmware-update.sh`, including a forged `Id` and a
  forged signer name.
