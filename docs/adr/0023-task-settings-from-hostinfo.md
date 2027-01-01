# FOS reads its task settings from the server, not only from the kernel line

FOS gets every task setting from the kernel command line. Examples are the
image, the storage node, the OS, the multicast port and `winuser=`. `boot.php`
writes that line for any caller that sends the host's MAC. The values are
fixed when the machine PXE boots. A registration that deploys in the same boot
(FOS 1.6.1) must ask the server again. It asks through `status/hostgetkey.php`
and `service/hostinfo.php`.

We decided that **`service/hostinfo.php` becomes the source of a task's
settings, in two phases.** This ADR covers both and ships phase 1.

## What moves, and what stays on the kernel line

| Stays on the kernel line | Why |
|---|---|
| `web=`, `fogpin=` | FOS needs them to reach the server at all (ADR-0011, ADR-0020) |
| `ramdisk_size`, `loglevel`, `keymap`, `consoleblank`, `setmacto`, `ipv6boot`, `root`, `initrd` | the kernel or the boot scripts read them before any network call |
| `mode=` of a menu entry (registration, debug, Secure Boot enrollment), `fogtoken=` | there is no task, so `hostinfo.php` cannot answer (`Invalid tasking!`) |
| kernel flags with no `=` (`debug`, `nomodeset`) | they are for the kernel, not variables |

Everything else is task data and moves: `type`, `img`, `imgid`, `imgFormat`,
`imgType`, `imgPartitionType`, `osid`, `osfamily`, `storage`, `storageip`,
`ftp`, `mac`, `hostname`, `chkdsk`, `PIGZ_COMP`, `mcastrdv`, `port`,
`mcastMaxWait`, `pct`, `ignorepg`, `winuser`, `isdebug`, `shutdown`,
`hostearly`, `seconds`, `bitlockerbypass`, `fdrive`, and the task type's own
arguments.

## Phase 1 (this change): FOS prefers the server, the server still sends all

- The server adds `taskinfo=1` to the kernel line of a FOS task boot for a
  registered host. It never adds it to a menu boot or to a hostless
  (unregistered) task.
- `hostinfo.php` sends the same task values as the kernel line, because one
  function builds both. `BootMenuBase::taskKernelArgs()` returns the task
  arguments, and `flattenKernelArgs()` orders and de-duplicates them.
  `boot.php` prints the result, and `hostinfo.php` sends it. So the
  precedence is the same too. The task type's arguments come first, then
  `FOG_KERNEL_ARGS`, then the host's own kernel arguments. The last one wins.
- The node is the one the task recorded at boot. `loadTaskInfo()` posts
  `taskinfo=1`, so `hostinfo.php` does not ask a plugin such as Location to
  choose again. A registration that continues in the same boot does not post
  it. Its task never went through the boot menu, so the plugin's choice still
  applies.
- For a multicast task, both paths use the session's image when it differs
  from the task's image. Before this change, the kernel line named the task's
  image while the stream carried the session's.
- `hostinfo.php` sends a task variable only when the kernel line carries it.
  One input reaches only the kernel line: the `extraargs` of the iPXE chain,
  which can set `shutdown=1`. `hostinfo.php` then sends no `shutdown`, so the
  kernel's value stands.
- `S99fog` calls `loadTaskInfo()` once per boot, before it reads `isdebug` and
  `shutdown`. It acts only when `taskinfo=1` and `web=` are set and the boot
  is not from USB. It then gets the host key and the `hostinfo.php` reply.
  `writeHostInfoOverride()` writes the reply's values to `/tmp/hinfo.continue`. `S99fog` sources that file, and
  `funcs.sh` sources it in every script after the kernel arguments. So the
  server's values win everywhere, debug tasks included.
- **Any failure keeps the kernel line.** FOS prints one line and runs on the
  kernel arguments, as it always did. A failure is a refused key, an error
  body, a transfer that curl reports as failed, or an old server. A key is
  refused, for example, for a caller outside `FOG_HOSTKEY_ALLOWED_SOURCES`.
- An old init ignores `taskinfo=1`. A new init on an old server never sees it.
  Only a new init on a new server changes: it takes its values from
  `hostinfo.php`.

## The reply is filtered, not sourced

`writeHostInfoOverride()` splits the reply into shell statements, with the
shell's own quoting rules, so a value can span lines. It keeps a statement
only when it has the form `[[ -z $NAME ]] && export NAME='...'`, which is what
`hostinfo.php` prints. The value must be exactly one `escapeshellarg()` token.
It strips the `[[ -z $NAME ]] && ` guard, so the server's value wins. It drops
every other statement, so an error body or extra shell never runs.

It also drops `hostadpass` and `hostproductkey`. FOS does not hold the Active
Directory join password or the product key. A post-download script that needs
them asks the server itself (fog-docs `kb/how-tos/post-download-scripts.md`).
`hostinfo.php` consumes the host token FOS used, so that script can still get
its own token. `continueIntoTask()` uses the same writer, so it no longer
carries the two values either.

Every task boot now asks for a host key, so the key must not stay locked
after a failure. Before this change, only a successful `hostinfo.php` answer
unlocked it. A host that lost power between the two requests stayed locked
until its task ended. Its next boot, and any post-download script, got "Host
token is currently in use". A separate fogproject change, which ships
before phase 1, makes the key a one-time token:

- `hostinfo.php` consumes the key as soon as it matches, before it builds
  the reply. A failure after that point cannot leave it locked.
- A key is valid for 120 seconds. After that, `hostgetkey.php` treats the
  lock as abandoned and issues a new key, and the old one stops working.
- The database stores only a hash of the key, and `hostgetkey.php` never
  hands out a stored key again.

## Phase 2 (later): the server stops sending the task data

Phase 2 starts when every supported init has `loadTaskInfo()`. The server
then drops the task data from the kernel line. It keeps only the "stays" set
above. That is a separate
change with its own floor. Two things change then:

- A refused key stops the task instead of falling back, because there is
  nothing to fall back to. FOS must then say which setting refused it
  (`FOG_HOSTKEY_ALLOWED_SOURCES`), per ADR-0003.
- `winuser=` and the rest no longer appear in the `boot.php` output that any
  MAC can fetch. They sit behind the one-time host token instead.

## Why not move it all at once

The server and the init ship separately, and stable installs keep a pinned
init. Removing the kernel variables first would leave every pinned init with
no task data. Phase 1 makes the new path real, and the kernel line keeps every
old init working while the new one takes over.

## Amendment: the four HTTPS content values (fos#126)

The reply can carry `fogcontenturl`, `fogcontentpin`, `fogcontenttoken` and
`fogcontentmanifest` (fogproject ADR 0046). The token opens one storage node for
one task, so it must not reach a script that someone else wrote.

- `writeHostInfoOverride()` writes these four statements to
  `/tmp/fogcontent.vars` (mode 0600) and never to `hinfo.continue`. Every script
  sources `hinfo.continue`, and no script sources `fogcontent.vars`. A line inside
  another statement's quoted value is part of that statement, so it never reaches
  the file. The one re-fetch runs the same split (`splitHostInfoReply`) with
  `/dev/null` in place of `hinfo.continue`, so it writes only
  `fogcontent.vars`.
- FOS asks for them with `content=1`. `loadTaskInfo()` and `continueIntoTask()`
  send it. The USB path in `bin/fog` does not, because it sources the whole reply.
  The server sends the four empty, and mints no token, without `content=1`. An
  older FOS never sends it, so it never receives a token.
- `readContentVars()` parses `fogcontent.vars` as text. It never sources the file
  and never reads the shell variables of the same names. It accepts the file only
  when it holds exactly one line per name and each line matches its grammar. It
  sets `ctUrl`, `ctPin`, `ctToken` and `ctManifest`, runs `export -n` on them, and
  leaves all four empty on any other input, on a USB boot, or when one of the four
  names carries an attribute from outside (readonly, nameref, integer). Empty
  means NFS. `contentOn()` is true only when all four are set and each name is a
  plain global (`declare -p` shows `declare --`), so a leftover from the kernel
  line never takes the HTTPS branch.
- Fail closed. Only the FOG server decides that a deploy uses NFS, by sending the
  four values empty (also after the one re-fetch). Once they are set, every failure
  before the manifest matches, and every staged-fetch failure, fails the task
  with a line that names the storage node and the reason: a 403, 404, 503 or other
  code, a curl error, a pin mismatch, an unparseable manifest, a failed re-fetch,
  a second 401, a file over its size cap. Nothing a storage node answers moves the
  deploy to NFS. The admin's way back is to uncheck "Serve images over HTTPS" on the
  node, and the line says so. The one NFS fallback that remains is the 16 MiB
  metadata cap, because the size comes from the manifest the FOG server named.
- The re-fetch follows the same rule. Only all four values empty means NFS.
  Anything else from the re-fetch (a value that fails its grammar, some values
  empty, no values at all) fails the task.
- The one re-fetch also covers a first 401 on a staged metadata file. A 401 is
  the code 401 with curl exit 0 or 63 (63: an error body larger than the file's
  `--max-filesize`). When the new digest equals the sha256 of the accepted
  manifest, FOS fetches that file once more. When it differs, the image changed
  on the server and no disk is written yet. FOS removes the mirror, then fetches
  and checks the new manifest and stages every file again. The re-fetch is then
  spent, so a 401 or a digest mismatch fails the task. A 401 on a partition
  stream still fails the task and wipes the target.
- FOS unsets the kernel-line names. After the kernel-line loop, the builtin
  guard and the source of `hinfo.continue`, `funcs.sh` runs
  `clearCmdlineContentNames()` on the four `fogcontent*` names. `bin/fog` runs
  it again after the USB path sources its reply. So a kernel-line
  `fogcontenttoken=x` reaches no child of a script that sources `funcs.sh`,
  including the post-download scripts. `unset -n` runs before `unset -v`, so a
  nameref loses only its name. A readonly nameref keeps its name, so FOS skips
  `unset -v` for it: that step would unset the variable it points at. Each
  unset runs in a subshell first, so a readonly name never ends the shell under
  `set -e` or in POSIX mode. A readonly name stays set, but nothing reads it:
  FOS takes the values only from `fogcontent.vars`. The unset does not reach a
  process that does not source `funcs.sh`. A task boot never carries iPXE
  `extraargs`, and no server path delivers a literal `fogcontent*` name to
  init. So `/proc/1/environ` holds none of the four names (lab count: 0). The
  server's strip of these names from the kernel line
  (`BootMenuBase::stripContentArgs()`) is hygiene, not the boundary.
- A failed stream leaves nothing bootable. partclone writes a stream to the disk
  before its sha256 can be checked. So a failed HTTPS stream or restore (a
  transfer error, a short stream, a hash mismatch) runs `wipefs -a` on its target
  before `handleError`. The error line says whether the erase worked. The NFS
  path is unchanged.
- `contentNamePlain()` reads the attributes from `declare -p` with parameter
  expansion, and `readContentVars()` takes each name and value the same way. No
  path reads `BASH_REMATCH`, because the kernel line can make it readonly.
- Right after the kernel line, `funcs.sh` enters POSIX mode by assignment,
  removes every function named for a bash builtin (`fogBuiltinNames`), turns
  every builtin back on and removes every alias, then leaves POSIX mode.
  The guard removes a simple kernel-line function, alias or disabled builtin
  that shadows a bash builtin. `contentShellSafe()` repeats the POSIX entry and
  `unset -f` in a subshell, checks that `enable -n` and `alias` print nothing,
  and changes nothing in the caller. HTTPS stays off when it fails (for
  example, a readonly `POSIXLY_CORRECT` or a readonly shadow function).
  The guard is a check against a simple shadow. It is not a boundary. A kernel
  line built to defeat it can do so. Example one: a read-only function that
  `funcs.sh` defines later. Example two: read-only `unalias`, `enable` and
  `unset` shadows, plus a kernel-line alias. Example three: a read-only
  `POSIXLY_CORRECT` with `expand_aliases` on. The kernel line already runs any
  command as an admin, so all of these are inside the boundary below.
- Every staged fetch passes `--max-filesize <manifest size>`, and the manifest
  fetch passes 16 MiB, so a node cannot fill `/tmp` (RAM) by sending more than it
  named.
- `contentCleanup()` removes the file, the header, the manifest, the hash files
  and the mirror, and unsets the four names. It runs before the post-download
  scripts and in `handleError()`. It unsets the names one at a time, as
  `clearCmdlineContentNames()` does. Each unset is probed in a subshell first.
  A readonly nameref gets no `unset -v`. Before, one `unset` took all four
  names. So one readonly name ended the shell under `set -e` or in POSIX mode.
  And a readonly nameref unset the variable it points at.
- The boundary: the kernel line already runs commands in FOS through the `eval`
  loop at the top of `funcs.sh`. Whoever can write the kernel line (an admin who
  edits a host, a task type or `FOG_KERNEL_ARGS`) already controls the boot. This
  is the same trust the `installDebugSshKeys()` comment states for `web=`. The text
  parse makes sure no value from the kernel line, stale or mistyped, reaches the
  download. It is not a defense against that admin.

Guarded by `tests/checks/https-deploy.sh`.

### Addendum: the post-init and post-download scripts come from the FOG server

This replaces the node fetch of fogproject#2545 (`stageContentScripts()`, which
never reached a FOS release). A host that reaches NFS on a storage node can
write the script folders in the share, and FOS runs those scripts as root.
So FOS no longer reads a script from a share when the FOG server serves it.

- The FOG server sends `fosscripts=<storage group id>` on the kernel line and
  in the `hostinfo.php` reply. `fosScriptsFromServer()` accepts it only as a
  plain global (an exported name is fine) of 1 to 10 digits. Any other value,
  and any other attribute (readonly, nameref, integer), fails the boot.
- `fetchFosScripts <tree> <base>` reads
  `${web}service/fosscripts.php?op=scripts&tree=<tree>&group=<id>`, checks the
  listing (parse, folder name, the path grammar of `contentPathsOk()`, the
  caps), and fetches each file with `op=script` and `--max-filesize <size>`.
  Each file must match its sha256 and size, and gets mode 755. A 200 with an
  empty list stages an empty folder, and nothing runs. Every other answer and
  every failed check fails the task (`handleError()`), with the reason and the
  fix. A 503 means the group's script set is not imported.
- Every request goes through `fog.curl --strict`: the pinned mode (`fogpin=`)
  or the verified mode, never `-k` without a pin. Where the chain does not
  verify and no pin is set, `--strict` exits 2 with no request, and the boot
  fails. Integrity comes from TLS to the FOG server, not from a token.
- Post-init: `preparePostInitScripts()` stages the tree in `/imagesinit` and
  mounts nothing. `bin/fog` sources `fog.postinit` at its top level, so a
  `declare` in a script stays global. `finishPostInitScripts()` removes the
  staged tree.
- Post-download: `fog.download` stages the tree in `/tmp/fogscripts` before
  any disk write, on every deploy (unicast or multicast, NFS or HTTPS).
  `completeTasking()` sources `fog.postdownload` only from that folder, never
  from a path under `/images`, and fails the task when `${postdownpath}` is not
  `$fosScriptsDir/`. `bin/fog.download` and `completeTasking()` both hold the
  `/tmp/fogscripts` literal, so the guard catches a change to only one. On an
  HTTPS deploy the share is still mounted read-only after the restore, best
  effort, for data such as `/images/drivers`. Nothing is bound over
  `/images/postdownloadscripts`. A script must name its own files through
  `${postdownpath}`. A hard-coded `/images/postdownloadscripts/...` path reads
  the NFS share, and nothing checks that share.
- No `fosscripts` means an older FOG server: FOS reads the share as before.
  On the NFS path, a share with `.mntcheck` and no `fog.postinit` sources
  nothing. With an `http` `web=`, FOS fetches from the same endpoint over plain HTTP,
  with the same size and sha256 checks. There is no TLS key to pin, but an HTTP
  netboot already trusts the network for the kernel and the init. The script
  editor writes only to the FOG server, so a share read would run stale
  scripts (Tom, 2026-12-08).
- Behavior change: on an HTTPS deploy, a failed late share mount or a missing
  `.mntcheck` does not fail the task. The image is already written and
  checked.
- Behavior change: a FOS that cannot verify the FOG server's TLS key and has no
  `fogpin=` fails the boot at post-init. Before, it continued in insecure mode.

An older FOS ignores `fosscripts=` and keeps reading the share. The kernel line
can be rewritten by whoever controls the boot menu, as the boundary above says.

Guarded by `tests/checks/fos-scripts.sh`.

## Amendment: the report token (fogproject#2549)

Six report endpoints need a token: firmware, disk health, inventory,
performance test, network discovery and Secure Boot report. Each writes only
when the post carries the token. `hostinfo.php` mints it for the host's active
task.

- `fetchHostInfo()` sends `report=1` on every `hostinfo.php` request.
  `loadTaskInfo()`, `contentUpAskAgain()`, `continueIntoTask()`,
  `contentRefetch()` and the USB path all call it. Each call replaces the token on the server.
- The exception is the re-fetch after a firmware admission (fogproject#3148).
  `contentRefetch()` sends `firmwarecontent=1` and the current token, which
  the server keeps. It can post up to four times: a post with no complete reply
  is made again. A complete reply is final, also an HTTP error.
- Right after the curl, `moveReportToken()` moves the `fogreporttoken`
  statement. It goes from `/tmp/hinfo.txt` to `/tmp/fogreport.vars` (0600).
  The move uses the statement split of `splitHostInfoReply()`
  (`hostInfoStatements()`). That split follows the quoting rules. A line
  inside another value's quotes stays in that value. No caller sees the token
  in `hinfo.txt`, `hinfo.continue` or the environment. This holds on the PXE
  path and on the USB path. When the move fails, both files are removed. The
  caller then has no reply.
- `reportTokenField()` reads `fogreport.vars` as text at each post. It needs
  exactly one line with 64 lowercase hex digits. The file must not be a
  symlink. Anything else gives no token. FOS never reads the token from the
  environment. So a kernel-line `fogreporttoken=` is ignored. A post with no
  token leaves the field out. An older server sends no token. It accepts the
  post as before.
- The file is removed in two places. `completeTasking()` removes it before the
  post-download scripts run. That is after the last report post of the
  deploy. `handleError()` removes it when the task ends. `contentCleanup()`
  does not remove it. `contentFallback()` runs `contentCleanup()` on every NFS
  deploy. That happens before `fog.download` posts inventory and disk health.
- The post-init scripts can read the token. `bin/fog` runs them before every
  report post, so the file cannot be removed first. They are admin code with
  the same trust as the kernel line.

Guarded by `tests/checks/report-token.sh` and the harness of each report post.

## Consequences

- Each FOS task boot makes two more requests (`hostgetkey.php`,
  `hostinfo.php`).
- A parity gap between `hostinfo.php` and the kernel line now changes what FOS
  does. Before this change, `hostinfo.php` computed the values a second time.
  Six of them differed: `mac`, `storage` for a task that does not image,
  `storageip`, the imaging-only fields, `shutdown`, and the de-duplication.
  One builder removes that class of bug. A fogproject parity test compares
  the two outputs.
- The USB boot and `continueIntoTask()` read the same reply, so they now get
  the kernel line's values too.
- The kernel line is still the fallback in phase 1, so a broken `hostinfo.php`
  costs nothing worse than today's behavior.

## Amendment: the firmware storage node (fogproject#2874, slice 5c)

For a firmware task the reply can carry two more statements. Both stay in
`hinfo.continue`, as `fwapproval` and `fwdecisions` do. Neither one is a secret:
the pin is a public-key hash and the URL names a node.

| Name | Value | Read by |
|---|---|---|
| `fwcacheurl` | `https://<node>/<root>/service/firmware-cache.php`, empty when no node is offered | `fwLoadCacheNode()` |
| `fwcachepin` | the node's TLS pin, 43 base64 characters and one `=`, empty when no node is offered | `fwLoadCacheNode()` |

`fwLoadCacheNode()` reads each name in its own subshell with both unset first
(ADR-0025). A kernel argument or an inherited variable never sets them. FOS uses
the node only when both values pass their checks. An older FOS ignores both
names. A newer FOS on an older server gets neither and uses the FOG server.

## Amendment: the capture upload (fogproject#3028)

Three more statements, `fogcontentupurl`, `fogcontentuppin` and `fogcontentuptoken`, go to
`/tmp/fogcontentup.vars`. They never reach `hinfo.continue`, `hinfo.txt` or
`fogcontent.vars`. Only `readTaskInfo()` sends `contentup=1`, because each send
mints a new token. `loadTaskInfo()` sends it once at boot, with no repeat. The server may
hold a token after that call, and then it moves the capture only from the HTTPS
staging folder. So a failed asking call stops the task, and so do upload values
that are present but not usable. FOS captures over NFS only when the server sent
all three values empty, or sent none.

A capture that is started again in the same boot (a debug task) asks again.
`contentCleanup()` removes the values when a capture ends, but the server can
still hold the token. So it leaves the marker `/tmp/fogcontentup.ended`, which
holds no secret. `fog.upload` then runs `contentUpAskAgain()` before it chooses
HTTPS or NFS. A good reply removes the marker. A failed one keeps it, and nothing
is captured.

The request at boot can fail before its post, for example when the server gives
no host key. This boot then has no token, but an earlier boot of the task can
have left one. So `loadTaskInfo()` leaves the marker with the word `boot`, and
`fog.upload` asks once more. When that request also gets no key, the capture uses
NFS, as before: a key failure never stops a first capture.

## Amendment: the MAC of the request (fos#377)

The boot menu can find the host by its hardware (`FOG_HOST_IDENTIFY_SMBIOS`).
The network adapter can then belong to another host. With the MACs of the
network cards, FOS got the settings, the image and the tokens of that other host.

So `fetchHostInfo()` asks for the host of the `mac=` on the kernel line, which
the boot menu writes for the host that it selected. The key request and the
`hostinfo.php` request send the same MAC. `bootMenuMac()` reads it from
`/proc/cmdline`, because a sourced reply can change `$mac`. A USB boot and a
registration send the MACs of the network cards. The inventory of a deploy
carries the token of the selected host, so it names that host too.

An administrator can add a `mac=` in `FOG_KERNEL_ARGS` or in the arguments of the
host. The server writes both before its own `mac=` and again after it. So neither
the first nor the last one is safe. The `mac=` of the server is the one with
`ftp=` or `fosscripts=` directly after it. If two are like that, an iPXE line
still has the one of the server directly after `setmacto=` (and `ipv6boot=1`). A
U-Boot line has no `setmacto=`.

The `mac=` of the server can be empty on a task boot (`taskinfo=1`): the host has
no primary MAC. Then its network card is an additional MAC of the host, or the
card belongs to another host and the hardware found this one. FOS asks with the
MACs of the cards and compares the reply with the kernel line
(`confirmHostByCards()`):

- `hostname=` identifies the host, because a host name is unique in FOG. The
  server writes it on the line of 1.7, 1.8 and 1.9.
- `type`, `mode`, `wipemode`, `winuser`, `img`, `imgid` and `osid` identify the
  task and its image. `storage` identifies neither: the node can change. The
  `mode=debug` of an administrator does not count: the reply has `isdebug=yes` in
  its place.

Each `hostinfo.php` request ends the tokens of the task, also when it asks for
none. So FOS first asks `man.hostexists.php` for the name of the host of each
card (`cardsOfHost()`), which changes nothing. Each card is a request of its own,
because that page looks at the first MAC before the others. From then on FOS
uses only the cards of the host on the kernel line. When there is none, FOS asks
nothing more, and a task that runs on another host keeps its tokens. The answers
are in the language of the server, so FOS compares only the name, and it asks for
a key until it gets one, 26 times. When registration is off, the server sends no
name. Then the reply of `hostinfo.php` alone decides, and the other host loses
its tokens, as before this change.

If everything is the same, FOS makes the normal request with the MACs of these
cards. If not, or when the server gives no answer, FOS does not run the task. The
screen says why, and what the administrator does for that cause. The same holds for a `mac=` that is not valid, or when two
are possible. A line with no `hostname=`, or with a second one from an
administrator, does not identify the host, so the task does not run.

On a task boot `$mac` is always this MAC (`setTaskMac()`), so check-in, progress
and the end of the task name the host that the token belongs to. A `mac=` of an
administrator no longer changes the host of a task boot. On any other boot it
works as before.

There is no second request with the MACs of the cards when the server refuses
the MAC of the kernel line. That request could get the task of the other host.
The kernel line then stands, as for any other failure.

Guarded by `tests/checks/hostinfo-booted-host.sh`.

## Amendment: the MAC after a registration (fogproject#4550)

A registration has no kernel line with the MAC of the host. The network card can
belong to another host, and `continueIntoTask()` then ran the deploy of that one.

The server names the host in the `X-FOG-Host-MAC` header of its answer to
`service/auto.register.php`. `keepRegisteredMac()` puts the MAC in
`/tmp/foghost.mac`, and each later request of this boot uses it. The value is
`none` when the server found no host by a MAC that FOS sent. FOS then asks for no
task and restarts, and the boot menu selects the host. A value that is not one MAC
counts as `none`.

It is a header and not a line of the body, because an earlier FOS prints each
line of the body that it does not know. An earlier FOS does not read the header.
A server that does not send it gets the MACs of the network cards, as before.

Guarded by `tests/checks/register-continue.sh`.

## Amendment: a task that FOS reads late (fos#388)

`S99fog` decides at the end of the boot if the computer powers off or restarts,
and at the start if it opens the debug shell. It used `shutdown`,
`shutdownforced` and `isdebug` as they were before it started `fog`. Two kinds of
boot get their task later, in a child process: a USB boot, and a deploy that
starts directly after a registration.

The child now leaves the three settings in `/tmp/hinfo.end` (mode 0600), and
`S99fog` reads the file directly after `fog` returns.

- The file holds only the lines `shutdown=0` or `1`, `shutdownforced=0` or `1`
  and `isdebug=1`. Nothing sources it, and each reader accepts only these lines.
  `S99fog` does not source the reply itself after `fog`, because a reply can hold
  a password.
- `endSettingsIn()` takes the settings from the reply as data, with the statement
  split of `hostInfoStatements()`. It accepts only `shutdown='1'`,
  `shutdownforced='1'`, and `isdebug=` with `yes` or `y`. Any other value counts
  as not there.
- **USB boot** (`usbEndSettings()`): a name on the kernel line wins, as it does
  when the reply is sourced, so it gets no line. With a `mode=` on the kernel
  line, the boot runs an entry of the USB menu and not the task, so FOS writes
  nothing.
- **Debug task on a USB boot**: `bin/fog` ends before the post-init scripts, and
  `S99fog` opens the debug screen. The debug shell is a process of init and gets
  no variable from `S99fog`. So the `isdebug=1` line stays until the computer
  restarts. It tells `bin/fog` that a person typed `fog`, and the task then runs.
  A refused reply runs no task there, although the reply before it had a `type`.
- **Deploy after a registration** (`deployEndSettings()`): the file always has
  both shutdown lines. So only the settings of that deploy count, not a
  `shutdown=1` on the kernel line of the registration. It has no `isdebug` line:
  this deploy does not open the debug shell.
- Both also export `endShutdown` and `endForced`, so that the screen says what
  `S99fog` then does.

A network boot of a task does not change: `loadTaskInfo()` reads the settings
before `S99fog` uses them, and there is no `/tmp/hinfo.end`.

Guarded by `tests/checks/usb-boot-refusal.sh` and
`tests/checks/register-continue.sh`.

## References

- ADR-0011 (boot-time config channel), ADR-0020 (`fogpin=`), ADR-0003 (fail loud).
- `usr/share/fog/lib/funcs.sh`: `loadTaskInfo()`, `writeHostInfoOverride()`,
  `fetchHostInfo()`, `continueIntoTask()`.
- fogproject `packages/web/service/hostinfo.php`, `src/Boot/BootMenuBase.php`.
