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

## Capsule updates (phase 2b, fos#248)

fwupd stages a UEFI capsule (`uefi_capsule`) on the EFI system partition
(ESP). The firmware applies it at the next boot. fwupd finds the ESP from a
path only through `FWUPD_UEFI_ESP_PATH` (`libfwupdplugin/fu-context.c`).
Without the variable, fwupd asks udisks2 over D-Bus. FOS has neither. So the
task mounts the one ESP read-write and sets the variable.

The task stages a capsule only when the device's Summary ends "(Updated via
capsule-on-disk)" (`fu-uefi-cod-device.c`). fwupd gives that Summary only
when the firmware sets the file-capsule-delivery bit. Otherwise fwupd uses
boot variables that FOS cannot test, so the task skips the device.

After it stages a capsule, the task writes a marker on the ESP
(`EFI/fog/fwupdate-staged`). It posts the scan. Then it reboots, and the task
stays open. At the next boot the task runs again and reads the marker. It
judges each staged capsule from the new scan. The target version is Done.
Any other version is failed. This second pass stages nothing and does not
reboot. So a capsule that the firmware never applies cannot make the host
reboot again and again. When the second pass gets no scan, the marker stays.

A registered Firmware Update task writes its task ID in the marker, and sends
its result to the server after the second pass (fogproject#4245). Only the task
that wrote a marker uses it. Any other task or deploy removes it and looks for
updates from the start, so a canceled task cannot block the computer. When the
result is not clear, the task stays open and checks again at the next boot. The
third check ends it as failed. The marker holds the count. Three starts without
a report token end it as complete, because FOS cannot send a result then.

The task skips a capsule, with a reason line, when:

- **The host has a BitLocker volume.** A capsule changes what the TPM
  measures. BitLocker then asks for its recovery key. Windows suspends
  BitLocker before its own firmware updates, but FOS cannot. FOS reads the
  `-FVE-FS-` signature at byte 3 of every disk and partition. So a suspended
  volume counts too.
- **The host has no ESP or more than one, or the ESP does not mount.** FOS
  cannot tell which ESP the firmware reads.
- **The firmware does not take capsules from disk.**

## The Secure Boot dbx (phase 2b, fos#248)

A dbx update is its own task, `mode=fwdbx` (`bin/fog.fwdbx`). It needs no
reboot. It uses the two links above. Then, before the write, FOS refuses the
update when one of these is true:

- **The host has a BitLocker volume.** A dbx change alters PCR 7, as above.
- **The update revokes a shim that the FOG server serves for PXE boot.**
  fwupd cannot see these shims, because they come from the network. A server
  with no `MOK.der` has no Secure Boot kit and serves no shim. FOS also
  refuses when the server has `MOK.der` but no shim. It refuses for any reply
  other than 200 or 404 for `MOK.der` too. In both cases FOS cannot tell what
  FOG serves.
- **The update revokes a `*.efi` file on any ESP of the host.** fwupd makes
  this check on a desktop. In FOS its check does nothing. With
  `FWUPD_UEFI_ESP_PATH` the volume matches no `BootXXXX` entry, so fwupd
  skips every entry. An ESP that does not mount also refuses.
- **The update holds an entry type that FOS does not check.** FOS checks only
  SHA256 and X509 entries. fwupd exports every other type as `unknown`, among
  them the certificate-hash types. fwupd's search skips a list that comes
  before the first SHA256 or X509 list. So the first list must start right
  after the authentication header, or FOS refuses.
- **FOS cannot read the update or check a program.** The payload is the file
  that the release's `target="content"` checksum names in the signed
  metadata. `fwupdtool firmware-extract` writes it as `id-<name>.fw`.

A SHA256 entry revokes the program whose Authenticode hash it lists. fwupd
computes the hash (`firmware-export <file> pefile --no-search`). FOS skips a
host file that is not a PE file, with a line, as fwupd does.

An X509 entry revokes a program when its signature verifies up to that
certificate as a trust anchor. EDK2 checks it this way: `IsForbiddenByDbx`,
then `Pkcs7Verify` with a partial chain, no time check and any purpose. FOS
does the same with `openssl verify`. The system CA store stays out of the
check. FOS ships a CA bundle. With it, an unrelated entry would block every
program that chains to a public root. Exit 0 blocks the program, and exit 2
does not. Any other exit code means that openssl checked nothing, so FOS
refuses. openssl also exits 2 for a leaf that it cannot load. So each
embedded certificate must load before the check, or FOS refuses. The init
needs the openssl command-line tool for this
(`BR2_PACKAGE_LIBOPENSSL_BIN`, x64 and arm64).

FOS never passes `--force` to `fwupdtool`. That flag skips fwupd's own checks.

A refusal is a result, not an error. The task prints it, scans, posts and
completes. FOS writes nothing to the dbx.

## What this does not protect

- **Older genuine metadata.** A server can serve an older signed file. FOS does
  not compare its date with anything, so newer releases can be withheld. A
  downgrade cannot follow from it: FOS installs only releases that fwupd marks
  `is-upgrade` against the device's current version.
- **A server that withholds files.** A 404 for the metadata or a CAB ends that
  step with a reason line. Nothing is installed.
- **A boot program that is not on an ESP or served by FOG.** The dbx check
  reads only the ESPs and FOG's two shims. It does not check an option ROM, a
  USB stick, or a program on another partition.
- **The image digest and the SignerInfo, in the X509 check.** FOS checks only
  that a certificate chains to the dbx entry. A program whose digest or
  SignerInfo does not verify fails at boot anyway. So this can only refuse
  more updates, never fewer.
- **The shims on a server path that an attacker controls.** FOS downloads the
  shims and `MOK.der` from the server, like every other file. On plain
  `http://`, a man in the middle can send a 404 for `MOK.der`. It can also
  send a shim that the update does not revoke. The shim check protects
  against an old shim on the FOG server, not against an attacker. HTTPS with
  `fogpin=` (ADR-0020) closes that path.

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
  forged signer name, and the capsule cases. `tests/checks/firmware-first.sh`
  guards the firmware-first deploy (`fwfirst=1`, fogproject#2457 phase 4).
  A multicast deploy has `fwfirst=mc` (fogproject#3147). It runs the updates
  before the check-in that joins its session.
  `tests/checks/firmware-dbx.sh`
  guards the dbx task. It runs the real `openssl` against a test PKI.
  `tests/checks/openssl-binary-present.sh` checks that the configs build the
  openssl tool.

## Amendment: release approval (2026-12-08, fogproject#2457 phase 3)

The Firmware Update task now flashes only the releases that policy allows.
`fwPickApprovedRelease` replaces `fwPickRelease` in `fog.fwupdate`. `fog.fwdbx`
and `fwPickRelease` do not change: approval does not cover the dbx task.

- **The inputs come only from `/tmp/hinfo.continue`.** `fwLoadApproval` reads
  `fwapproval` (`off` or `required`) and `fwdecisions` (the base64 of a JSON
  array of `{guid, version, state}`) in a subshell with both unset first, as
  `installDebugSshKeys()` reads `debugsshkeys`. A kernel argument can never set
  them.
- **An excluded release beats an approved one, and any GUID counts.** A device
  has one or more GUIDs. A release is excluded when any GUID of the device has
  an `excluded` decision for its version. It is approved when any GUID has an
  `approved` decision and none is excluded.
- **No `fwapproval` line means `off`.** That is an older server. Under `off`,
  FOS picks the newest `is-upgrade` release that is not excluded. Under
  `required`, it picks the newest one that is approved and not excluded. Any
  `fwapproval` value other than `off` is read as `required`.
- **An unreadable list under `required` flashes nothing.** When `fwdecisions`
  does not decode to a JSON array, FOS prints one console line, installs
  nothing, and still posts and completes. Under `off`, such a value is an empty
  list.
- **With no `/tmp/hinfo.continue`, FOS runs as `off`.** The hostinfo fetch
  failed, or the host booted from USB. Under `required`, the server's CAB gate
  in `firmware-cache.php` is the backstop: it refuses an unapproved CAB. FOS
  then does not fall back to an older approved release. The device fails its
  download instead.

`firmwareOfferPost` sends the releases that fwupd offers, before any install, so
a flash does not erase them. Every device carries a `Releases` array, `[]` when
fwupd gave none, so the server replaces the host's offer rows. The first run
under `required` therefore flashes nothing and only reports. The three pickers
share one release projection, `$jqrelease` in `fwupd-funcs.sh`. Guarded by the
phase 3 cases of `tests/checks/firmware-update.sh`.

## Amendment: CABs from a storage node (2026-12-15, fogproject#2874 slice 5c)

A storage node can serve the CAB files. The trust chain does not change: FOS
installs only a CAB whose SHA-256 is in the LVFS-signed metadata that it fetched
from the FOG server. The node is a new source of bytes, not a new source of
trust.

- **The metadata never comes from a node.** `firmware.xml.zst` and its `.jcat`
  prove who signed them, not how recent they are. A node that serves an older
  signed pair could freeze or roll back the releases and the dbx. Only
  `fwCabFetch` passes `node` to `fwCacheGet`. `fwLoadMetadata` does not.
- **The inputs come only from `/tmp/hinfo.continue`.** `fwLoadCacheNode` reads
  `fwcacheurl` and `fwcachepin`, each in its own subshell with both names unset
  first, as `fwLoadApproval` does. A kernel argument can never set them, and a
  `hinfo.continue` with no such line leaves the node off.
- **Both values must be well formed, or there is no node.** The URL is `https`
  with a host name, an IPv4 address or a bracketed IPv6 address, an optional
  port, plain path segments with no `.` or `..` segment, and it ends in
  `/service/firmware-cache.php`. It has no query, user, quote or space. The pin
  is 43 base64 characters and one `=`. One value without the other is no node.
- **The call is pinned and plain.** `fog.curl --node-pin` with a 10 second
  connect timeout, the same query as the FOG server request (`mac`, `file` and
  `sha256`), and no `-L` (ADR-0020).
- **Any failure falls back once.** A curl error, a status other than 200, or a
  CAB that does not hash to the signed SHA-256 prints
  ` * Storage node: <why>; using the FOG server`. FOS then fetches the CAB from
  the FOG server and checks it again, so a node fault costs time and nothing
  else. A node that works prints ` * Firmware files from storage node <host>`.
- **An offer that fails its checks is reported.** When `fwcacheurl` or
  `fwcachepin` is present and fails, FOS prints
  ` * Storage node offer ignored: <name> is not valid; using the FOG server`
  once. It never prints the pin. Absent values print nothing.
- **The dbx task uses the same path.** `fog.fwdbx` calls `fwLoadMetadata`
  (`fog.fwdbx:292`) and `fwCabFetch` (`fog.fwdbx:327`), the functions that
  `fog.fwupdate` calls. One helper, `fwCabGet`, checks every CAB against the
  signed SHA-256, whatever its source.

Guarded by the storage node cases of `tests/checks/firmware-update.sh` and
`tests/checks/firmware-dbx.sh`.
