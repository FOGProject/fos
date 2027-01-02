#!/bin/bash
#
# Assertion harness for continueIntoTask() in funcs.sh and its two callers,
# fog.man.reg and fog.auto.reg (FOG forum 18086).
#
#   tests/checks/register-continue.sh   # run all cases, non-zero on failure
#
# A host that registers with "deploy now" used to reboot, and the next PXE boot
# started the deploy. When the server says the next boot would be the same boot
# (samebootok=1: no host or task type kernel, init or kernel arguments to apply),
# FOS skips the reboot and runs the deploy in the same session.
#
# What has to hold:
#
#   * samebootok=1 runs fog.download with the host's task variables, and with
#     mode empty. mode=manreg is still on the kernel command line, and bin/fog
#     would otherwise send the sub-script back into registration. funcs.sh
#     re-reads the kernel command line in every script, so the override has to
#     live in a file that funcs.sh sources AFTER it (/tmp/hinfo.continue).
#   * every other answer falls back to today's behavior (return, then reboot):
#     samebootok=0, no samebootok line (an old server), a key or hostinfo call
#     that fails, and a Secure Boot enrollment that wrote firmware state this
#     boot (sbEnrollWrote=1) -- that state only takes effect after a reboot.
#   * the function never fails the registration: it always returns 0.
#   * fog.man.reg continues only when the person chose "deploy now"; fog.auto.reg
#     continues after its Secure Boot step.
#   * a boot that does not go on into a task says why, and waits 10 seconds
#     (fos#390): the key request failed (A) or was refused (B), hostinfo.php
#     failed (C) or refused (D). When the task needs a restart, one line says so
#     (E). No key, token or password shows, and a text of the server is one line
#     that runs nothing.
#
# Mechanism mirrors tests/checks/server-post-reporting.sh: a sandbox copy of
# funcs.sh with its hardcoded paths rewritten, PATH-shadowed fog.curl, dmidecode
# and fog.download, and callServer stubbed so each case controls the key reply.
# The fog.download double sources the sandbox funcs.sh itself, as the real one
# does, and records what it sees -- that is the check on the override.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
REPO_BIN="$OVERLAY/bin"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
export SANDBOX
trap 'rm -rf "$SANDBOX"' EXIT

MAC="02:00:00:00:0E:11"
# What FOGCore::createSecToken() returns: bin2hex(random_bytes(64)), 128 hex digits.
KEY="$(printf 'ab%.0s' {1..64})"

# The kernel command line of a manual registration: mode=manreg is what the
# sub-script must NOT inherit.
CMDLINE="$SANDBOX/cmdline"
printf 'loglevel=3 web=http://fog.example/fog/ mac=%s mode=manreg\n' "$MAC" > "$CMDLINE"

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
# The /tmp rule goes first: the sandbox itself can be under /tmp.
sed -e "s#/tmp/#$SANDBOX/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#/proc/cmdline#$CMDLINE#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
printf '#!/bin/bash\nprintf "%%s" "44454C4C-4C00-1034-8044-C4C04F435431"\n' > "$STUBBIN/dmidecode"
printf '#!/bin/bash\necho "$1" >> "$SANDBOX/slept"\n' > "$STUBBIN/usleep"
# ip double: one global address, or none with an empty FAKE_ADDR
cat > "$STUBBIN/ip" <<'EOF'
#!/bin/bash
addr="${FAKE_ADDR-192.0.2.7}"
[[ "$*" != "-o addr show" || -z $addr ]] || echo "2: eth0    inet $addr/24 brd 192.0.2.255 scope global eth0"
EOF

# fog.curl double: writes the hostinfo fixture a case chose to the -o file and
# records the post data, so a case can see whether the call was made at all.
cat > "$STUBBIN/fog.curl" <<'EOF'
#!/bin/bash
out=""
data=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out="$2"; shift ;;
        --data-binary) [[ $2 == @- ]] && data=$(cat); shift ;;
    esac
    shift
done
printf '%s\n' "$data" >> "$SANDBOX/hostinfo.calls"
[[ ${FAKE_HINFO_RC:-0} -ne 0 ]] && exit "$FAKE_HINFO_RC"
# A variable cannot hold a NUL byte, so <NUL> stands for one.
[[ -n $out ]] && printf '%s\n' "$FAKE_HINFO" | sed 's/<NUL>/\x00/g' > "$out"
# A transfer cut off mid-stream: curl leaves what it got and exits non-zero.
exit "${FAKE_HINFO_CUT_RC:-0}"
EOF

# fog.download double: a separate process, as bin/fog starts the real one. It
# sources the library the way every FOS script does, then records what a deploy
# would have seen.
cat > "$STUBBIN/fog.download" <<'EOF'
#!/bin/bash
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
printf 'mode=[%s] storage=[%s] type=[%s] img=[%s] desc=[%s]\n' \
    "$mode" "$storage" "$type" "$img" "$hostdesc" > "$SANDBOX/download.ran"
EOF
chmod +x "$STUBBIN/dmidecode" "$STUBBIN/usleep" "$STUBBIN/ip" "$STUBBIN/fog.curl" "$STUBBIN/fog.download"

# What service/hostinfo.php prints: one `[[ -z $x ]] && export x=...` line per
# field, values through escapeshellarg (so an apostrophe is '\'' ).
hinfo() {
    cat <<EOF
[[ -z \$mac ]] && export mac='$MAC'
[[ -z \$storage ]] && export storage='10.0.0.5:/images/'
[[ -z \$img ]] && export img='win10'
[[ -z \$type ]] && export type='down'
[[ -z \$hostdesc ]] && export hostdesc='a b'\\''c'
[[ -z \$samebootok ]] && export samebootok='$1'
[[ -z \$hostadpass ]] && export hostadpass='s3cret'
[[ -z \$hostproductkey ]] && export hostproductkey='AAAAA-BBBBB'
[[ -z \$fogcontenttoken ]] && export fogcontenttoken='c0ntent-t0ken'
[[ -z \$fogreporttoken ]] && export fogreporttoken='rep0rt-t0ken'
EOF
}

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"; PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"; FAIL=$((FAIL + 1))
    fi
}

# run <hinfo text> [var=value ...] -- drives continueIntoTask in a subshell and
# prints its return code. FAKE_KEY / FAKE_KEY_RC steer the hostgetkey reply.
# The screen is in $SANDBOX/screen, and the waits are in $SANDBOX/slept.
# OLD_HINFO is a hinfo.txt from before the call, HOST_NONE=1 a server that named
# no host.
run() {
    local hi="$1"; shift
    rm -f "$SANDBOX/download.ran" "$SANDBOX/hostinfo.calls" "$SANDBOX/keycalls" \
          "$SANDBOX/hinfo.txt" "$SANDBOX/hinfo.continue" "$SANDBOX/hinfo.end" \
          "$SANDBOX/fog.nohost" "$SANDBOX/fog.unfinished" "$SANDBOX/slept" "$SANDBOX/foghost.mac"
    [[ -z $OLD_HINFO ]] || printf '%s\n' "$OLD_HINFO" > "$SANDBOX/hinfo.txt"
    [[ -z $HOST_NONE ]] || echo none > "$SANDBOX/foghost.mac"
    (
        set +u
        export PATH="$STUBBIN:$PATH"
        export FAKE_HINFO="$hi" FAKE_HINFO_RC
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        getMACAddresses() { echo "$MAC"; }
        callServer() {
            printf '%s %s\n' "$1" "$2" >> "$SANDBOX/keycalls"
            serverBody="${FAKE_KEY-$KEY}"
            serverReason=""
            [[ ${FAKE_KEY_RC:-0} -eq 0 ]] || serverReason="stubbed"
            return "${FAKE_KEY_RC:-0}"
        }
        web="http://fog.example/fog/"
        for kv in "$@"; do export "$kv"; done
        # An empty web must be tested as empty, not as the cmdline's value.
        [[ " $* " == *" web= "* ]] && web=""
        continueIntoTask > "$SANDBOX/screen" 2>&1
        echo $?
    )
}

# --- 1. samebootok=1 continues into the deploy ---------------------------
rc=$(run "$(hinfo 1)")
err=""
[[ -f $SANDBOX/download.ran ]] || err="fog.download was not run"
got=$(cat "$SANDBOX/download.ran" 2>/dev/null)
[[ $got == "mode=[] storage=[10.0.0.5:/images/] type=[down] img=[win10] desc=[a b'c]" ]] \
    || err="$err; the deploy saw: $got"
[[ $rc == 0 ]] || err="$err; returned $rc"
note "1. samebootok=1 runs fog.download with the host's variables and mode empty" "$err"

# continueIntoTask no longer carries the AD join password or the product key.
err=""
grep -q 'hostadpass\|hostproductkey' "$SANDBOX/hinfo.continue" 2>/dev/null \
    && err="a credential line is in hinfo.continue"
grep -Fxq "export storage='10.0.0.5:/images/'" "$SANDBOX/hinfo.continue" 2>/dev/null \
    || err="$err; the storage line is missing"
note "1b. continueIntoTask drops hostadpass and hostproductkey" "$err"

# --- 2. the key and hostinfo calls are made the way bin/fog makes them -----
err=""
b64=$(echo "$MAC" | base64)
hardware='&waiting_uuid=44454C4C-4C00-1034-8044-C4C04F435431&waiting_serial=44454C4C-4C00-1034-8044-C4C04F435431'
grep -Fxq "http://fog.example/fog/status/hostgetkey.php mac=$b64$hardware" "$SANDBOX/keycalls" 2>/dev/null \
    || err="hostgetkey was not asked for the base64 MAC: $(cat "$SANDBOX/keycalls" 2>/dev/null)"
grep -Fxq "sysuuid=44454c4c-4c00-1034-8044-c4c04f435431$hardware&mac=$MAC&hosttoken=$KEY&content=1&report=1" "$SANDBOX/hostinfo.calls" 2>/dev/null \
    || err="$err; hostinfo did not get the key: $(cat "$SANDBOX/hostinfo.calls" 2>/dev/null)"
note "2. the key is fetched with the MAC and sent to hostinfo" "$err"

# --- 3. samebootok=0 falls back --------------------------------------------
rc=$(run "$(hinfo 0)")
err=""
[[ -f $SANDBOX/download.ran ]] && err="fog.download ran although the boot is not equivalent"
[[ -f $SANDBOX/hinfo.continue ]] && err="$err; hinfo.continue was left behind"
[[ $rc == 0 ]] || err="$err; returned $rc"
note "3. samebootok=0 returns without running the deploy" "$err"

# --- 4. an old server has no samebootok line -------------------------------
old=$(hinfo 1 | grep -v samebootok)
rc=$(run "$old")
err=""
[[ -f $SANDBOX/download.ran ]] && err="fog.download ran against a server that never said the boot is equivalent"
[[ $rc == 0 ]] || err="$err; returned $rc"
note "4. a hostinfo with no samebootok line returns without running the deploy" "$err"

# --- 5. hostinfo refused (no task) ----------------------------------------
rc=$(run "Invalid tasking!")
err=""
[[ -f $SANDBOX/download.ran ]] && err="fog.download ran on an error body"
[[ $rc == 0 ]] || err="$err; returned $rc"
note "5. an error body from hostinfo returns without running the deploy" "$err"

# --- 6. Secure Boot enrollment wrote firmware state this boot -------------
rc=$(run "$(hinfo 1)" sbEnrollWrote=1)
err=""
[[ -f $SANDBOX/download.ran ]] && err="fog.download ran after firmware state was written"
[[ -f $SANDBOX/hinfo.continue ]] && err="$err; hinfo.continue was left behind"
[[ $rc == 0 ]] || err="$err; returned $rc"
note "6. sbEnrollWrote=1 returns without running the deploy" "$err"

rc=$(run "$(hinfo 1)" sbEnrollWrote=0)
err=""
[[ -f $SANDBOX/download.ran ]] || err="sbEnrollWrote=0 blocked the deploy"
note "6b. sbEnrollWrote=0 does not block it" "$err"

# --- 7. no key ------------------------------------------------------------
rc=$(run "$(hinfo 1)" FAKE_KEY=)
err=""
[[ -f $SANDBOX/download.ran ]] && err="fog.download ran with no key"
[[ -f $SANDBOX/hostinfo.calls ]] && err="$err; hostinfo was asked without a key"
[[ $rc == 0 ]] || err="$err; returned $rc"
note "7. an empty key stops before hostinfo" "$err"

FAKE_KEY_RC=1
rc=$(run "$(hinfo 1)")
err=""
[[ -f $SANDBOX/download.ran ]] && err="fog.download ran after the key call failed"
[[ -f $SANDBOX/hostinfo.calls ]] && err="$err; hostinfo was asked after the key call failed"
[[ $rc == 0 ]] || err="$err; returned $rc"
note "7b. a failed key call stops before hostinfo" "$err"
FAKE_KEY_RC=0

# --- 8. hostinfo request fails --------------------------------------------
FAKE_HINFO_RC=22
rc=$(run "$(hinfo 1)")
err=""
[[ -f $SANDBOX/download.ran ]] && err="fog.download ran after the hostinfo request failed"
[[ $rc == 0 ]] || err="$err; returned $rc"
note "8. a failed hostinfo request returns without running the deploy" "$err"
FAKE_HINFO_RC=0

# --- 9. no server configured ----------------------------------------------
rc=$(run "$(hinfo 1)" web=)
err=""
[[ -f $SANDBOX/keycalls ]] && err="a server call was made with no \$web"
[[ -f $SANDBOX/download.ran ]] && err="$err; fog.download ran"
[[ $rc == 0 ]] || err="$err; returned $rc"
note "9. no \$web means no attempt" "$err"

# --- 10. a normal boot is unaffected by the new library line ---------------
out=$(
    set +u
    export PATH="$STUBBIN:$PATH"
    rm -f "$SANDBOX/hinfo.continue"
    . "$SANDBOX/funcs.sh" >/dev/null 2>&1
    echo "mode=[$mode]"
)
err=""
[[ $out == "mode=[manreg]" ]] || err="the kernel command line was not read: $out"
note "10. with no hinfo.continue the kernel command line wins" "$err"

# --- 13. a refusal body is not a key ---------------------------------------
# hostgetkey.php answers its refusals as 200 with text. Matching the token
# shape (128 hex digits) rather than the refusal strings covers all of them.
for bad in "Invalid Tasking" "Host Invalid" "Host token is currently in use" "${KEY}0" "${KEY:1}"; do
    rc=$(run "$(hinfo 1)" "FAKE_KEY=$bad")
    err=""
    [[ -f $SANDBOX/hostinfo.calls ]] && err="hostinfo was asked with '$bad' as the key"
    [[ -f $SANDBOX/download.ran ]] && err="$err; fog.download ran"
    [[ $rc == 0 ]] || err="$err; returned $rc"
    note "13. a key reply of '${bad:0:30}' stops before hostinfo" "$err"
done

# --- 14. the credential files ----------------------------------------------
# hostinfo.php can carry the AD join password, so neither file may be readable
# by others, and the reply is deleted once the continue file replaces it.
modeof() { stat -c %a "$1" 2>/dev/null; }
# run() deletes its files on entry only, so after it returns they are still
# here. The umask is the usual one, to show the code does not depend on it.
( umask 022; run "$(hinfo 1)" >/dev/null )
err=""
[[ $(modeof "$SANDBOX/hinfo.continue") == 600 ]] || err="hinfo.continue mode is '$(modeof "$SANDBOX/hinfo.continue")'"
[[ -e $SANDBOX/hinfo.txt ]] && err="$err; hinfo.txt was left behind after a continue"
note "14. hinfo.continue is 0600 and hinfo.txt is removed after a continue" "$err"

for hi in "$(hinfo 0)" "Invalid tasking!"; do
    run "$hi" >/dev/null
    err=""
    [[ -e $SANDBOX/hinfo.txt ]] && err="hinfo.txt was left behind"
    note "14b. hinfo.txt is removed when the deploy does not continue (${hi:0:16})" "$err"
done
run "$(hinfo 1)" sbEnrollWrote=1 >/dev/null
err=""
[[ -e $SANDBOX/hinfo.txt ]] && err="hinfo.txt was left behind"
note "14c. hinfo.txt is removed when firmware state was written" "$err"

# --- 15. fetchHostInfo, used by both paths -----------------------------------
# A reply file that already exists with a loose mode must not keep it, and the
# umask of the caller must not matter.
fetch() {
    (
        set +u
        umask 022
        export PATH="$STUBBIN:$PATH" FAKE_HINFO="$(hinfo 1)" FAKE_HINFO_RC
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        getMACAddresses() { echo "$MAC"; }
        callServer() { serverBody="${FAKE_KEY-$KEY}"; serverReason="stubbed"; return 0; }
        web="http://fog.example/fog/"
        "$@"
    )
}
rm -f "$SANDBOX/hinfo.txt"; : > "$SANDBOX/hinfo.txt"; chmod 644 "$SANDBOX/hinfo.txt"
fetch fetchHostInfo >/dev/null 2>&1
err=""
[[ $(modeof "$SANDBOX/hinfo.txt") == 600 ]] || err="hinfo.txt mode is '$(modeof "$SANDBOX/hinfo.txt")'"
grep -q "samebootok" "$SANDBOX/hinfo.txt" 2>/dev/null || err="$err; the reply was not written"
note "15. fetchHostInfo writes the reply 0600, replacing a looser file" "$err"

# --- 16. the USB boot path still sources the reply ---------------------------
# The block is cut out of bin/fog by its braces, so the shipped lines run. Its
# own refusal handling stays what it was: it prints a message and carries on.
USBBLOCK=$(awk '/^if \[\[ \$boottype == usb/ {on=1} on {print} on && /^fi$/ {exit}' "$REPO_BIN/fog" \
    | sed -e "s#/tmp/hinfo\\.#$SANDBOX/hinfo.#g" -e "s#/tmp/fog\\.nohost#$SANDBOX/fog.nohost#g")
[[ -n $USBBLOCK ]] || { echo "FAIL: no USB block in bin/fog"; exit 1; }
usb() {
    # $1 = key reply
    rm -f "$SANDBOX/hinfo.txt" "$SANDBOX/hostinfo.calls"
    (
        set +u
        umask 022
        export PATH="$STUBBIN:$PATH" FAKE_HINFO="$(hinfo 1)" FAKE_HINFO_RC FAKE_KEY="$1"
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        getMACAddresses() { echo "$MAC"; }
        callServer() { serverBody="$FAKE_KEY"; serverReason="stubbed"; return 0; }
        unset storage
        web="http://fog.example/fog/"; boottype=usb
        eval "$USBBLOCK"
        printf 'storage=[%s] mac=[%s]\n' "$storage" "$mac"
    )
}
out=$(usb "$KEY")
err=""
[[ $out == *"storage=[10.0.0.5:/images/]"* ]] || err="the reply was not sourced: $out"
[[ $out == *"mac=[$MAC]"* ]] || err="$err; mac was not set: $out"
[[ $(modeof "$SANDBOX/hinfo.txt") == 600 ]] || err="$err; hinfo.txt mode is '$(modeof "$SANDBOX/hinfo.txt")'"
note "16. the USB path sources the reply, and the reply file is 0600" "$err"

out=$(usb "Invalid Tasking")
err=""
[[ -f $SANDBOX/hostinfo.calls ]] || err="the USB path stopped at a refusal; it must carry on as before"
note "16b. the USB path still carries on after a refusal" "$err"

out=$(usb "")
err=""
[[ $out == *"Could not get this host's key"* ]] || err="no message for a missing key: $out"
note "16c. the USB path still says when the key could not be fetched" "$err"

# --- 11/12. the callers, whole-line anchored -------------------------------
MAN="$REPO_BIN/fog.man.reg"
AUTO="$REPO_BIN/fog.auto.reg"

err=""
grep -Fxq '[[ $realdoimage == "$(echo -n 1 | base64)" ]] && continueIntoTask' "$MAN" \
    || err="fog.man.reg does not continue on exactly the deploy-now answer"
sbline=$(grep -n '^sbEnrollAtRegistration ' "$MAN" | cut -d: -f1)
ctline=$(grep -n 'continueIntoTask$' "$MAN" | cut -d: -f1)
[[ -n $sbline && -n $ctline && $ctline -gt $sbline ]] \
    || err="$err; the continue is not after sbEnrollAtRegistration (sb=$sbline ct=$ctline)"
note "11. fog.man.reg continues only on deploy-now, after Secure Boot" "$err"

err=""
grep -q 'This host will reboot and deployment will start' "$MAN" \
    && err="fog.man.reg still promises a reboot"
grep -Fq 'Deployment will start (this host may reboot first)' "$MAN" \
    || err="$err; the new message is missing"
note "11b. fog.man.reg no longer promises a reboot" "$err"

err=""
grep -Fxq 'continueIntoTask' "$AUTO" || err="fog.auto.reg does not call continueIntoTask"
sbline=$(grep -n '^sbEnrollAtRegistration ' "$AUTO" | cut -d: -f1)
ctline=$(grep -n '^continueIntoTask$' "$AUTO" | cut -d: -f1)
[[ -n $sbline && -n $ctline && $ctline -gt $sbline ]] \
    || err="$err; the continue is not after sbEnrollAtRegistration (sb=$sbline ct=$ctline)"
note "12. fog.auto.reg continues after Secure Boot" "$err"

# --- 17. loadTaskInfo() (ADR-0023) -------------------------------------------
# A registered host's task boot has taskinfo=1; S99fog then calls loadTaskInfo(),
# which reads the task settings from hostinfo.php, and they override the kernel
# arguments.
# ti <hinfo text> [var=value ...] -- runs loadTaskInfo in a subshell, prints its
# output and then "rc=N". The call and file state is left in $SANDBOX.
ti() {
    local hi="$1"; shift
    rm -f "$SANDBOX/hostinfo.calls" "$SANDBOX/keycalls" "$SANDBOX/hinfo.txt" "$SANDBOX/hinfo.continue"
    (
        set +u
        umask 022
        export PATH="$STUBBIN:$PATH"
        export FAKE_HINFO="$hi" FAKE_HINFO_RC
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        getMACAddresses() { echo "$MAC"; }
        callServer() {
            printf '%s %s\n' "$1" "$2" >> "$SANDBOX/keycalls"
            serverBody="${FAKE_KEY-$KEY}"
            serverReason="stubbed"
            return "${FAKE_KEY_RC:-0}"
        }
        web="http://fog.example/fog/"
        taskinfo=1
        for kv in "$@"; do export "$kv"; done
        [[ " $* " == *" taskinfo= "* ]] && unset taskinfo
        loadTaskInfo 2>&1
        echo "rc=$?"
    )
}
FALLBACK=" * Could not read the task settings from the server; using the boot settings"
# What the server sends for a task boot, plus a line that is not an export.
tinfo() {
    hinfo 0
    echo "echo pwned"
    echo "[[ -z \$bad ]] && export other='x'"
}

out=$(ti "$(tinfo)")
err=""
[[ $out == *"rc=0" ]] || err="did not return 0: $out"
[[ $out == *" * Task settings read from the server"* ]] || err="$err; no success line: $out"
grep -Fxq "export storage='10.0.0.5:/images/'" "$SANDBOX/hinfo.continue" 2>/dev/null \
    || err="$err; the storage line is missing"
grep -Fxq "export hostdesc='a b'\\''c'" "$SANDBOX/hinfo.continue" 2>/dev/null \
    || err="$err; the quoted hostdesc line is missing"
grep -q '\[\[ -z' "$SANDBOX/hinfo.continue" 2>/dev/null && err="$err; a [[ -z prefix was left on"
note "17. taskinfo=1 writes the task settings to hinfo.continue, prefix stripped" "$err"

err=""
grep -q 'hostadpass\|hostproductkey' "$SANDBOX/hinfo.continue" 2>/dev/null \
    && err="a credential line is in hinfo.continue"
note "17b. hostadpass and hostproductkey are dropped" "$err"

err=""
grep -q 'pwned\|other' "$SANDBOX/hinfo.continue" 2>/dev/null && err="a statement that is not a matching export was kept"
note "17c. a statement that is not '[[ -z \$X ]] && export X=' is dropped" "$err"

err=""
[[ $(modeof "$SANDBOX/hinfo.continue") == 600 ]] || err="hinfo.continue mode is '$(modeof "$SANDBOX/hinfo.continue")'"
[[ -e $SANDBOX/hinfo.txt ]] && err="$err; hinfo.txt was left behind"
note "17d. hinfo.continue is 0600 (umask 022) and hinfo.txt is removed" "$err"

# hostinfo.php keeps the boot's storage node only when told the boot came
# through the boot menu. Check 2 pins the registration call without taskinfo=1.
# Both calls carry content=1: their reply goes through writeHostInfoOverride().
err=""
grep -Fxq "sysuuid=44454c4c-4c00-1034-8044-c4c04f435431$hardware&mac=$MAC&hosttoken=$KEY&taskinfo=1&content=1&report=1" "$SANDBOX/hostinfo.calls" 2>/dev/null \
    || err="hostinfo was not told taskinfo=1: $(cat "$SANDBOX/hostinfo.calls" 2>/dev/null)"
note "17d2. loadTaskInfo sends taskinfo=1 to hostinfo" "$err"

# Values as PHP escapeshellarg() prints them: wrapped in single quotes, with each
# embedded ' written as '\''. A newline stays a newline inside the quotes.
NLV=$'line one\nline two; echo pwned\n[[ -z $x ]] && export x=1'
BSV="a\\'b"
nlesc="'line one
line two; echo pwned
[[ -z \$x ]] && export x=1'"
bsesc="'a\\'\\''b'"
multi() {
    printf '[[ -z $mac ]] && export mac='"'%s'"'\n' "$MAC"
    printf '[[ -z $hostdesc ]] && export hostdesc=%s\n' "$nlesc"
    printf '[[ -z $hostname ]] && export hostname=%s\n' "$bsesc"
    printf '[[ -z $hostadpass ]] && export hostadpass=%s\n' "'pw
second line'"
    printf '[[ -z $img ]] && export img=%s\n' "'win10'"
}
out=$(ti "$(multi)")
err=""
bash -n "$SANDBOX/hinfo.continue" 2>/dev/null || err="hinfo.continue is not valid shell"
got=$(unset hostdesc hostname img x; . "$SANDBOX/hinfo.continue" 2>/dev/null
      [[ $hostdesc == "$NLV" ]] && echo nl-ok; [[ $hostname == "$BSV" ]] && echo bs-ok
      [[ $img == win10 ]] && echo img-ok; [[ -z $x ]] && echo no-inject)
[[ $got == *nl-ok* ]] || err="$err; the multi-line value did not survive"
[[ $got == *bs-ok* ]] || err="$err; the a\\'b value did not round-trip"
[[ $got == *img-ok* ]] || err="$err; a line after the multi-line values was lost"
[[ $got == *no-inject* ]] || err="$err; a line inside a value ran as a statement"
grep -q 'hostadpass\|second line' "$SANDBOX/hinfo.continue" && err="$err; the multi-line credential was not dropped whole"
note "17p. a multi-line value and a quote-and-backslash value round-trip; the file sources cleanly" "$err"

# Only one escapeshellarg token may follow "export N=": no other shell from the
# reply runs. Each bad value sits between two good lines.
shape() {
    # $1 = the text after "export a=" ; prints the sourced result
    ti "$(printf '[[ -z $mac ]] && export mac=%s\n[[ -z $a ]] && export a=%s\n[[ -z $b ]] && export b=%s\n' "'$MAC'" "$1" "'ok'")" >/dev/null
    grep -Fxq "export b='ok'" "$SANDBOX/hinfo.continue" || echo "[b lost] "
    (unset a; . "$SANDBOX/hinfo.continue" >/dev/null 2>&1; [[ -v a ]] && printf 'a=[%s]' "$a")
}
err=""
for bad in "'x'; touch $SANDBOX/ran" "x" "'x'y" "'x' " "'x'\\'" "'x''y'" "\$(touch $SANDBOX/ran)" "'x' #" ""; do
    got=$(shape "$bad")
    [[ $got == "" ]] || err="$err; '$bad' was kept: $got"
done
[[ -e $SANDBOX/ran ]] && err="$err; trailing shell ran"
note "17r. a value that is not one escapeshellarg token is dropped (trailing shell, unquoted, glued text)" "$err"

err=""
[[ $(shape "''") == "a=[]" ]] || err="the empty value '' was not kept as empty: $(shape "''")"
[[ $(shape "'it'\\''s'") == "a=[it's]" ]] || err="$err; 'it'\\''s' did not give it's: $(shape "'it'\\''s'")"
note "17s. '' and 'it'\\''s' are kept" "$err"

# A statement still open at the end of the reply is incomplete: dropped, rest kept.
out=$(ti "$(multi)
[[ -z \$hostfoo ]] && export hostfoo='abc
def")
err=""
bash -n "$SANDBOX/hinfo.continue" 2>/dev/null || err="hinfo.continue is not valid shell"
grep -q 'hostfoo\|abc' "$SANDBOX/hinfo.continue" && err="$err; the unterminated statement was kept"
grep -Fxq "export img='win10'" "$SANDBOX/hinfo.continue" || err="$err; the earlier lines were lost"
note "17q. an unterminated trailing statement is dropped and the rest loads" "$err"

# The override reaches a script that sources funcs.sh after the kernel line.
err=""
ti "$(tinfo)" >/dev/null
got=$(set +u; . "$SANDBOX/funcs.sh" >/dev/null 2>&1; echo "mode=[$mode] storage=[$storage]")
[[ $got == "mode=[manreg] storage=[10.0.0.5:/images/]" ]] \
    || err="the override was not sourced after the kernel line: $got"
note "17e. a script that sources funcs.sh sees the override" "$err"

out=$(ti "$(tinfo)" taskinfo=)
err=""
[[ -f $SANDBOX/keycalls || -f $SANDBOX/hostinfo.calls ]] && err="a request was made without taskinfo"
[[ -f $SANDBOX/hinfo.continue ]] && err="$err; hinfo.continue was written"
[[ $out == "rc=0" ]] || err="$err; unexpected output: $out"
note "17f. no taskinfo: no request, no file, no message" "$err"

out=$(ti "$(tinfo)" taskinfo=0)
err=""
[[ -f $SANDBOX/keycalls ]] && err="a request was made with taskinfo=0"
note "17g. taskinfo=0: no request" "$err"

out=$(ti "$(tinfo)" web=)
err=""
[[ -f $SANDBOX/keycalls ]] && err="a request was made with no \$web"
note "17h. taskinfo=1 with no \$web: no request" "$err"

out=$(ti "$(tinfo)" boottype=usb)
err=""
[[ -f $SANDBOX/keycalls || -f $SANDBOX/hostinfo.calls ]] && err="a request was made on a USB boot"
[[ -f $SANDBOX/hinfo.continue ]] && err="$err; hinfo.continue was written"
note "17i. a USB boot makes no request (bin/fog reads hostinfo itself)" "$err"

out=$(ti "$(tinfo)" FAKE_KEY=)
err=""
[[ $out == *"$FALLBACK"* ]] || err="no fallback line: $out"
[[ $out == *"rc=0" ]] || err="$err; did not return 0"
[[ -f $SANDBOX/hinfo.continue ]] && err="$err; hinfo.continue was written"
[[ -e $SANDBOX/hinfo.txt ]] && err="$err; hinfo.txt was left behind"
[[ -f $SANDBOX/hostinfo.calls ]] && err="$err; hostinfo was asked without a key"
note "17j. a refused key: fallback line, no file" "$err"

out=$(ti "Invalid tasking!")
err=""
[[ $out == *"$FALLBACK"* ]] || err="no fallback line: $out"
[[ $out == *"rc=0" ]] || err="$err; did not return 0"
[[ -f $SANDBOX/hinfo.continue ]] && err="$err; hinfo.continue was written"
[[ -e $SANDBOX/hinfo.txt ]] && err="$err; hinfo.txt was left behind"
note "17k. an error body: fallback line, no file" "$err"

# A reply of export lines with no mac line is not a hostinfo reply.
out=$(ti "$(tinfo | grep -v 'z \$mac')")
err=""
[[ $out == *"$FALLBACK"* ]] || err="no fallback line: $out"
[[ -f $SANDBOX/hinfo.continue ]] && err="$err; hinfo.continue was written"
note "17l. a reply with no mac line: fallback line, no file" "$err"

FAKE_HINFO_RC=22
out=$(ti "$(tinfo)")
err=""
[[ $out == *"$FALLBACK"* ]] || err="no fallback line: $out"
[[ $out == *"rc=0" ]] || err="$err; did not return 0"
[[ -f $SANDBOX/hinfo.continue ]] && err="$err; hinfo.continue was written"
note "17m. a failed hostinfo request: fallback line, no file" "$err"
FAKE_HINFO_RC=0

# The reply arrives up to the mac line and the first segment of a value, then
# the transfer fails (curl 18, partial file). It must not count as an answer.
export FAKE_HINFO_CUT_RC=18
out=$(ti "$(printf "[[ -z \$mac ]] && export mac='%s'\n[[ -z \$hostdesc ]] && export hostdesc='it'" "$MAC")")
err=""
[[ $out == *"$FALLBACK"* ]] || err="no fallback line: $out"
[[ -f $SANDBOX/hinfo.continue ]] && err="$err; hinfo.continue was written"
note "17m2. a reply cut off mid-transfer: fallback line, no file" "$err"
unset FAKE_HINFO_CUT_RC

# A stale override from an earlier call must not survive a failed read.
: > "$SANDBOX/hinfo.continue"
out=$(
    set +u; export PATH="$STUBBIN:$PATH" FAKE_HINFO="Invalid tasking!" FAKE_HINFO_RC
    . "$SANDBOX/funcs.sh" >/dev/null 2>&1
    getMACAddresses() { echo "$MAC"; }
    callServer() { serverBody="$KEY"; serverReason="stubbed"; return 0; }
    web="http://fog.example/fog/"; taskinfo=1
    loadTaskInfo >/dev/null 2>&1
    [[ -f $SANDBOX/hinfo.continue ]] && echo stale
)
note "17n. a failed read removes a stale hinfo.continue" "$([[ $out == stale ]] && echo 'stale file kept')"

# --- 18. etc/init.d/S99fog runs loadTaskInfo once per boot -----------------
# S99fog reads $isdebug and $shutdown before bin/fog runs, so the server's
# answer has to be in place by then. The real script runs in the sandbox with
# its funcs.sh, /tmp files and kernel command line pointed at the sandbox, and
# with its commands (fog, fog.debug, reboot, poweroff, loadkeys, mdadm) stubbed.
S99BIN="$SANDBOX/s99bin"
mkdir -p "$S99BIN"
CMD99="$SANDBOX/cmdline99"
for c in fog fog.debug fog.fwupdate reboot poweroff loadkeys mdadm; do
    printf '#!/bin/bash\necho "%s $*" >> "$SANDBOX/s99.log"\n' "$c" > "$S99BIN/$c"
    chmod +x "$S99BIN/$c"
done
# fog.curl double for callServer(): the key call (no -o) gets the key and an
# HTTP code; the hostinfo call (-o) gets the fixture and is counted.
cat > "$S99BIN/fog.curl" <<'EOF'
#!/bin/bash
out=""
while [[ $# -gt 0 ]]; do
    [[ $1 == -o ]] && { out="$2"; shift; }
    shift
done
if [[ -n $out ]]; then
    echo hostinfo >> "$SANDBOX/s99.hostinfo"
    printf '%s\n' "$FAKE_HINFO" > "$out"
else
    printf '%s\n200' "${FAKE_KEY-$KEY}"
fi
EOF
chmod +x "$S99BIN/fog.curl"
# funcs.sh for this section: its own command line file, and getMACAddresses
# answers from $MAC (the real one reads the NICs).
sed -e "s#$CMDLINE#$CMD99#g" \
    -e 's#^getMACAddresses() {#getMACAddresses() { echo "$MAC"; return 0#' \
    "$SANDBOX/funcs.sh" > "$SANDBOX/funcs99.sh"
sed -e '/^\[\[ ! -h \/dev\//d' \
    -e "s#/tmp/#$SANDBOX/#g" \
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs99.sh#" \
    -e "s#^\( *\)resolveShutdown\$#\1resolveShutdown $SANDBOX/shutdown.fog#" \
    -e "s#^\( *\)continueIntoFirmware\$#\1continueIntoFirmware $SANDBOX/next.fog#" \
    "$OVERLAY/etc/init.d/S99fog" > "$SANDBOX/S99fog.test"
# s99 <kernel args> <server reply lines> -- prints the commands S99fog ran.
s99() {
    rm -f "$SANDBOX/s99.log" "$SANDBOX/s99.hostinfo" "$SANDBOX/hinfo.txt" "$SANDBOX/hinfo.continue" "$SANDBOX/hinfo.end"
    printf 'loglevel=3 web=http://fog.example/fog/ mac=%s ftp= %s\n' "$MAC" "$1" > "$CMD99"
    (
        export PATH="$S99BIN:$STUBBIN:$PATH" SANDBOX KEY MAC
        export FAKE_HINFO="$(printf "[[ -z \$mac ]] && export mac='%s'\n%s" "$MAC" "$2")"
        unset isdebug shutdown taskinfo
        bash "$SANDBOX/S99fog.test" </dev/null > "$SANDBOX/s99.screen" 2>&1
    )
    tr '\n' ',' < "$SANDBOX/s99.log" 2>/dev/null
}
S99_DEBUG="[[ -z \$isdebug ]] && export isdebug='yes'"
S99_SHUT="[[ -z \$shutdown ]] && export shutdown='1'"

got=$(s99 "taskinfo=1" "$S99_DEBUG")
err=""
[[ $got == *"fog.debug"* ]] || err="fog.debug did not run with isdebug=yes from the server: $got"
[[ $got == *"fog ,"* || $got == *"reboot"* || $got == *"poweroff"* ]] && err="$err; the task path ran: $got"
[[ $(wc -l < "$SANDBOX/s99.hostinfo" 2>/dev/null) == 1 ]] || err="$err; hostinfo was not asked exactly once"
note "18. S99fog: isdebug=yes from the server runs fog.debug, with one hostinfo request" "$err"

got=$(s99 "taskinfo=1" "$S99_SHUT")
err=""
[[ $got == *"poweroff"* ]] || err="poweroff did not run with shutdown=1 from the server: $got"
[[ $got == *"reboot"* ]] && err="$err; reboot ran: $got"
[[ $got == *"fog ,"* ]] || err="$err; fog did not run: $got"
[[ $(wc -l < "$SANDBOX/s99.hostinfo" 2>/dev/null) == 1 ]] || err="$err; hostinfo was not asked exactly once"
note "18b. S99fog: shutdown=1 from the server powers off" "$err"

got=$(s99 "taskinfo=1" "")
err=""
[[ $got == *"reboot -f"* && $got != *"poweroff"* && $got != *"fog.debug"* ]] || err="a plain task did not reboot: $got"
note "18c. S99fog: a server reply with neither setting reboots" "$err"

got=$(s99 "isdebug=yes" "$S99_SHUT")
err=""
[[ $got == *"fog.debug"* ]] || err="kernel isdebug=yes did not run fog.debug: $got"
[[ -e $SANDBOX/s99.hostinfo ]] && err="$err; hostinfo was asked without taskinfo"
[[ -e $SANDBOX/hinfo.continue ]] && err="$err; hinfo.continue was written"
note "18d. S99fog without taskinfo: kernel isdebug is used, no request" "$err"

got=$(s99 "shutdown=1" "$S99_DEBUG")
err=""
[[ $got == *"poweroff"* && $got != *"fog.debug"* && ! -e $SANDBOX/s99.hostinfo ]] \
    || err="kernel shutdown=1 without taskinfo did not power off alone: $got"
note "18e. S99fog without taskinfo: kernel shutdown is used, no request" "$err"

# A registration goes on into a deploy, and S99fog ends the boot with the settings
# of that deploy (fos#388). "fog" is the registration here. $FAKE_OLD is a hinfo.end
# from before the deploy. The deploy fails, or it queues a firmware update that fails.
cat > "$S99BIN/fog" <<'EOF'
#!/bin/bash
[[ -z $FAKE_OLD ]] || printf '%s\n' "$FAKE_OLD" > "$SANDBOX/hinfo.end"
. "$SANDBOX/funcs99.sh" >/dev/null 2>&1
continueIntoTask
EOF
cat > "$S99BIN/fog.download" <<'EOF'
#!/bin/bash
. "$SANDBOX/funcs99.sh" >/dev/null 2>&1
echo "${0##*/}" >> "$SANDBOX/s99.log"
if [[ -n $FAKE_NEXT && ${0##*/} == fog.download ]]; then
    echo firmware > "$SANDBOX/next.fog"
    echo 0 > "$SANDBOX/shutdown.fog"
    exit 0
fi
handleError "It failed" > "$SANDBOX/s99.box"
EOF
cp "$S99BIN/fog.download" "$S99BIN/fog.fwupdate"
printf '#!/bin/bash\nexit 0\n' > "$S99BIN/umount"
chmod +x "$S99BIN/fog.download" "$S99BIN/umount"
S99_SAME="[[ -z \$samebootok ]] && export samebootok='1'"
S99_FORCED="[[ -z \$shutdownforced ]] && export shutdownforced='1'"
# regend <kernel args> <reply lines>: the commands, the box and the lines of hinfo.end
regend() {
    local ran
    rm -f "$SANDBOX/shutdown.fog" "$SANDBOX/next.fog" "$SANDBOX/s99.box"
    ran=$(s99 "$@" | sed 's/mdadm [^,]*,//g')
    echo "$ran$(sed -n 's/^# *Computer will \(.*\) in 1 minute *#$/\1/p' "$SANDBOX/s99.box" 2>/dev/null),$(paste -sd , "$SANDBOX/hinfo.end" 2>/dev/null)"
}
same() { [[ $1 == "$2" ]] || echo "got '$1', want '$2'"; }

for mode in manreg autoreg replacehost; do
    got=$(regend "mode=$mode" "$S99_SAME"$'\n'"$S99_SHUT")
    note "18f. mode=$mode, then a deploy with shutdown=1 that fails: the computer powers off, and the box says so" \
        "$(same "$got" "fog.download,poweroff ,power off,shutdown=1,shutdownforced=0")"
    note "18f. mode=$mode: hinfo.end is 0600" "$(same "$(modeof "$SANDBOX/hinfo.end")" 600)"
done

export FAKE_OLD=$'shutdown=1\nshutdownforced=1'
got=$(regend "mode=manreg shutdown=1 shutdownforced=1" "$S99_SAME")
note "18g. a deploy with no shutdown setting restarts, whatever the kernel line and an older hinfo.end say" \
    "$(same "$got" "fog.download,reboot -f,reboot,shutdown=0,shutdownforced=0")"
unset FAKE_OLD

got=$(regend "mode=manreg" "$S99_SAME"$'\n'"$S99_SHUT"$'\n'"$S99_FORCED"$'\n'"$S99_DEBUG")
note "18h. a forced shutdown is kept, and isdebug of the deploy opens no debug shell" \
    "$(same "${got##*,shutdown=1}" ",shutdownforced=1")$([[ $got == *"poweroff ,"* && $got != *fog.debug* ]] || echo " got '$got'")"

got=$(regend "mode=manreg" "$S99_SHUT")
note "18i. a registration that does not go on into a deploy ends as before, with no hinfo.end" "$(same "$got" "reboot -f,,")"
got=$(regend "mode=manreg shutdown=1" "$S99_SHUT")
note "18i. also with shutdown=1 on the kernel line" "$(same "$got" "poweroff ,,")"

# The end that the message names is the one that S99fog runs (fos#390)
for end in "restarts|reboot -f|" "powers off|poweroff |shutdown=1"; do
    IFS='|' read -r word command line <<< "$end"
    got=$(FAKE_KEY="Invalid Tasking" regend "mode=manreg $line" "$S99_SAME")
    note "18k. a refused key: the screen says that the computer $word, and it does" \
        "$(same "$got" "$command,,")$(grep -Fxq " * This computer $word now." "$SANDBOX/s99.screen" || echo " the screen: $(cat "$SANDBOX/s99.screen")")"
done

export FAKE_NEXT=1
got=$(regend "mode=manreg" "$S99_SAME"$'\n'"$S99_SHUT")
note "18j. a firmware update behind that deploy fails, with shutdown=1: the computer powers off" \
    "$(same "$got" "fog.download,fog.fwupdate,poweroff ,power off,shutdown=1,shutdownforced=0")"
got=$(regend "mode=manreg shutdown=1" "$S99_SAME")
note "18j. and without it, the computer restarts" \
    "$(same "$got" "fog.download,fog.fwupdate,reboot -f,reboot,shutdown=0,shutdownforced=0")"
unset FAKE_NEXT
rm -f "$S99BIN/fog.download" "$SANDBOX/shutdown.fog" "$SANDBOX/next.fog"

# --- 19. a firmware update queued behind the deploy (fogproject#3147) -------
# "fog" ends the deploy: fog.imgcomplete left next.fog and shutdown 0. The
# firmware task runs before the final action and leaves the real answer.
cat > "$S99BIN/fog" <<'EOF'
#!/bin/bash
echo "fog $*" >> "$SANDBOX/s99.log"
[[ -n $FAKE_NEXT ]] && echo "$FAKE_NEXT" > "$SANDBOX/next.fog"
echo 0 > "$SANDBOX/shutdown.fog"
EOF
cat > "$S99BIN/fog.fwupdate" <<'EOF'
#!/bin/bash
echo "fog.fwupdate $*" >> "$SANDBOX/s99.log"
cp "$SANDBOX/hinfo.continue" "$SANDBOX/fw.vars"
ls "$SANDBOX/hinfo.txt" "$SANDBOX/next.fog" > "$SANDBOX/fw.left" 2>/dev/null
[[ -n $FAKE_FW_FAIL ]] && exit 1
echo 1 > "$SANDBOX/shutdown.fog"
EOF
# The last statement of a real reply for the firmware task.
S99_FW="[[ -z \$fwdecisions ]] && export fwdecisions='W10='
[[ -z \$hostadpass ]] && export hostadpass='sekrit'"
export FAKE_NEXT=firmware
rm -f "$SANDBOX/next.fog" "$SANDBOX/fw.vars"
got=$(s99 "type=down taskinfo=1" "$S99_FW")
err=""
[[ $got =~ "fog ,".*"fog.fwupdate ,".*"poweroff ," ]] || err="order is '$got'"
[[ $(wc -l < "$SANDBOX/s99.hostinfo" 2>/dev/null) == 2 ]] || err="$err; the variables of the new task were not fetched once"
[[ ! -s $SANDBOX/fw.left ]] || err="$err; left behind: $(tr '\n' ' ' < "$SANDBOX/fw.left")"
vars=$(type=down; fwafter=""; mode=""; . "$SANDBOX/fw.vars"; echo "$type|$mode|$fwafter|$fwdecisions|$hostadpass")
[[ $vars == "|fwupdate|1|W10=|" ]] || err="$err; the variables are '$vars'"
note "19. S99fog: X-FOG-Next runs fog.fwupdate after the deploy, with its own variables, then the final action of that task" "$err"

# handleError ends the firmware task: no answer of its own. The 0 of the deploy
# must not reboot a host that has to power off.
export FAKE_FW_FAIL=1
got=$(s99 "type=down shutdown=1" "$S99_FW")
err=""
[[ $got == *"fog.fwupdate ,"*"poweroff ,"* && $got != *reboot* ]] || err="with shutdown on: '$got'"
got=$(s99 "type=down" "$S99_FW")
[[ $got == *"fog.fwupdate ,"*"reboot -f,"* && $got != *poweroff* ]] || err="$err; with shutdown off: '$got'"
note "19a. S99fog: a firmware update that fails keeps the shutdown choice of the task" "$err"
unset FAKE_FW_FAIL

export FAKE_NEXT=""
got=$(s99 "type=down taskinfo=1 shutdown=1" "$S99_FW")
err=""
[[ $got != *fog.fwupdate* && $got == *"reboot -f"* ]] || err="got '$got'"
note "19b. S99fog: with no firmware update queued, the deploy ends as before" "$err"

# The host cannot get its variables: no firmware work, and a reboot (never a
# power-off) so the waiting task runs at the next network boot.
export FAKE_NEXT=firmware
sed -i 's#^    printf .*KEY.*#    exit 7#' "$S99BIN/fog.curl"
got=$(s99 "type=down shutdown=1" "$S99_FW")
err=""
[[ $got != *fog.fwupdate* && $got == *"reboot -f"* && $got != *poweroff* ]] || err="got '$got'"
note "19c. S99fog: the variables do not arrive, so the host reboots into the waiting task" "$err"

# --- 20. the MAC of the registered host (fogproject#4550) --------------------
# The network card can belong to another host. The server names the host of the
# registration in X-FOG-Host-MAC, and FOS asks for the task of that one. This
# runs the lines of both scripts that register and that continue, with the real
# callServer(). The double answers for the MAC that FOS sends.
REGBIN="$SANDBOX/regbin"
mkdir -p "$REGBIN"
cp "$HERE/../lib/curl-writeout.sh" "$SANDBOX/"
ln -s "$STUBBIN/dmidecode" "$STUBBIN/usleep" "$STUBBIN/ip" "$STUBBIN/fog.download" "$REGBIN/"
cat > "$REGBIN/fog.curl" <<'EOF'
#!/bin/bash
. "$SANDBOX/curl-writeout.sh"
args=("$@")
out="" data="" url=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out="$2"; shift ;;
        -w|--max-time) shift ;;
        --data-binary) data=$(cat); shift ;;
        http*) url="$1" ;;
    esac
    shift
done
[[ $url == */auto.register.php ]] || unset FAKE_HOST_MAC
status=200
case $url in
    */auto.register.php) printf '%s' "${FAKE_REG_REPLY:-Done, with imaging}"; echo register >> "$SANDBOX/asked" ;;
    */hostgetkey.php)
        mac_field=${data%%&*}
        base64 -d <<< "${mac_field#mac=}" | sed 's/^/key /' >> "$SANDBOX/asked"
        [[ -z $FAKE_KEY_CURL ]] || exit "$FAKE_KEY_CURL"
        status="${FAKE_KEY_STATUS:-200}"
        [[ $status == 200 ]] || FAKE_KEY="<h1>Server error</h1>"
        printf '%s' "${FAKE_KEY-$KEY}"
        ;;
    */hostinfo.php) mac=${data#*&mac=}; echo "hostinfo ${mac%%&*}" >> "$SANDBOX/asked"; printf '%s\n' "$FAKE_HINFO" > "$out"; exit 0 ;;
    */inventory.php) printf 'Done' ;;
esac
curl_writeout "$status" "" "${args[@]}"
EOF
chmod +x "$REGBIN/fog.curl"
export KEY
# after <script> <header value>: ASKED is each request with its MAC. FAKE_KEY is
# the answer to the key request, FAKE_KEY_STATUS its HTTP status and FAKE_KEY_CURL
# the exit code of curl for it.
after() {
    # fog.auto.reg shows the message of the server after its loop
    sed -n '/^while \[\[ -z \$res \]\]; do$/,/^done$/p; /^sbRegistrationReply$/p; /^echo "\$sbRegistrationMessage"$/p; /continueIntoTask$/p' "$REPO_BIN/$1" > "$SANDBOX/reglines"
    rm -f "$SANDBOX"/foghost.mac "$SANDBOX"/asked "$SANDBOX"/download.ran "$SANDBOX"/hinfo.* "$SANDBOX"/shutdown.fog "$SANDBOX"/slept
    REGOUT=$(
        set +u
        export PATH="$REGBIN:$PATH" FAKE_HOST_MAC="$2" FAKE_HINFO="$(hinfo 1)"
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        getMACAddresses() { echo "$MAC"; }
        sbRegistrationReply() { sbRegistrationMessage="$serverBody"; }
        res="" count=0 realdoimage=$(echo -n 1 | base64)
        . "$SANDBOX/reglines" 2>&1
        # A later script of this boot
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        echo "later=[$(hostMacs)]"
    )
    ASKED=$(paste -sd ' ' "$SANDBOX/asked")
    RAN=$([[ -f $SANDBOX/download.ran ]] && echo ran)
}
HOSTMAC="0a:45:50:00:00:0f"
for script in fog.auto.reg fog.man.reg; do
    after "$script" "$HOSTMAC"
    err=""
    [[ $ASKED == "register key $HOSTMAC hostinfo $HOSTMAC" ]] || err="asked: $ASKED"
    [[ $RAN == ran ]] || err="$err; the deploy did not run"
    [[ $REGOUT == *"later=[$HOSTMAC]"* ]] || err="$err; $REGOUT"
    note "20. $script asks for the task of the host that the server named, also later in the boot" "$err"

    after "$script" "${HOSTMAC^^}"
    note "20b. $script: the server can write the MAC in capitals" "$([[ $ASKED == *"hostinfo $HOSTMAC" ]] || echo "$ASKED")"

    # Not a MAC: FOS must not go on with the cards, and must not use the text
    for value in none "$HOSTMAC|$MAC" "$HOSTMAC x" 'x$(id)' "${HOSTMAC//:/-}"; do
        after "$script" "$value"
        err=""
        [[ $ASKED == register && -z $RAN ]] || err="asked: $ASKED $RAN"
        [[ $REGOUT == *"No task starts in this boot"*"restarts now"*"check the MAC addresses and the serial number"* ]] || err="$err; the screen: $REGOUT"
        note "20c. $script, '$value': nothing asks for a task, and the screen says what to do" "$err"
    done
    shutdown=1 after "$script" none
    note "20c. $script with shutdown=1: the screen says that the computer powers off (fogproject#4616)" \
        "$([[ $REGOUT == *"This computer powers off now"* && $REGOUT != *"restarts now"* ]] || echo "the screen: $REGOUT")"

    # A refused registration: the server says why, and names no host
    FAKE_REG_REPLY="Hostname already used" after "$script" none
    err=""
    [[ $ASKED == register && -z $RAN ]] || err="asked: $ASKED $RAN"
    [[ $REGOUT == *"Hostname already used"*"named no host for this registration"*"Read the message above."* ]] || err="$err; the screen: $REGOUT"
    [[ $REGOUT != *"network cards"* ]] || err="$err; the screen blames the network cards"
    note "20e. $script, a refused registration: the screen points at the message of the server" "$err"

    # A server before fogproject#4550 sends no header
    after "$script" ""
    err=""
    [[ $ASKED == "register key $MAC hostinfo $MAC" && $RAN == ran ]] || err="asked: $ASKED $RAN"
    note "20d. $script, no header: FOS asks with the network cards, as before" "$err"
done

# --- 21. why no task starts, through the lines of both scripts (fos#390) ------
SETTING=FOG_HOSTKEY_ALLOWED_SOURCES
NEXTBOOT=" * If FOG has a task for this computer, the boot menu starts it at the next network boot."
# screenB <text> [address] [end]: message B
screenB() {
    cat <<EOF
 * No task starts in this boot. The FOG server answered: $1
 * This is normal when FOG has no task for this computer.
 * If FOG has a task for it, the boot menu starts it at the next network boot.
 * To start a task in the same boot, $SETTING in the FOG settings must be empty or include the address of this computer.
EOF
    [[ -z ${2-192.0.2.7} ]] || echo "   IP Address: ${2-192.0.2.7}"
    echo " * This computer ${3:-restarts} now."
}
# screenA <rest of the first line> [end]: messages A, C and D
screenA() {
    printf ' * No task starts in this boot%s\n%s\n * This computer %s now.\n' "$1" "$NEXTBOOT" "${2:-restarts}"
}
KEYURL="http://fog.example/fog/status/hostgetkey.php"
for script in fog.auto.reg fog.man.reg; do
    FAKE_KEY="Invalid Tasking" after "$script" ""
    err=""
    [[ $REGOUT == *"$(screenB "Invalid Tasking")"* ]] || err="the screen: $REGOUT"
    [[ $ASKED == "register key $MAC" && -z $RAN ]] || err="$err; asked: $ASKED $RAN"
    [[ $(tail -n 1 "$SANDBOX/slept") == 10000000 ]] || err="$err; the last wait: $(tail -n 1 "$SANDBOX/slept")"
    note "21. $script, the key is refused: the screen has the answer, both causes and the setting, for 10 seconds" "$err"

    # What the case sets, and the reason of callServer()
    for case in "FAKE_KEY_CURL=7|could not reach $KEYURL (curl exit 7)" \
                "FAKE_KEY_STATUS=500|HTTP 500 from $KEYURL" \
                "FAKE_KEY=|HTTP 200 from $KEYURL with an EMPTY body"; do
        export "${case%%|*}"
        after "$script" ""
        unset "${case%%=*}"
        err=""
        [[ $REGOUT == *" * No task starts in this boot: ${case#*|}"*"$NEXTBOOT"$'\n'" * This computer restarts now."* ]] || err="the screen: $REGOUT"
        [[ $REGOUT != *"$SETTING"* && -z $RAN ]] || err="$err; the screen names the setting, or the deploy ran: $REGOUT"
        [[ $(tail -n 1 "$SANDBOX/slept") == 10000000 ]] || err="$err; the last wait: $(tail -n 1 "$SANDBOX/slept")"
        note "21b. $script, ${case%%|*}: the screen has the reason of callServer(), and not the setting" "$err"
    done
done

# --- 22. each way out of continueIntoTask() (fos#390) --------------------------
noSecret() { ! grep -Eq '[[:xdigit:]]{32}|s3cret|AAAAA-BBBBB|t0ken' "$SANDBOX/screen"; }
# says <name> <screen> <pause> <hinfo text> [var=value ...]: the whole screen, and
# what holds for each way out that starts no task
says() {
    local name="$1" want="$2" pause="$3" rc err="" file got
    shift 3
    rc=$(run "$@")
    got=$(cat "$SANDBOX/screen")
    [[ $got == "$want" ]] || err="the screen: $got"
    [[ $(cat "$SANDBOX/slept" 2>/dev/null) == "$pause" ]] || err="$err; waited '$(cat "$SANDBOX/slept" 2>/dev/null)'"
    [[ $rc == 0 ]] || err="$err; returned $rc"
    for file in hinfo.txt hinfo.end hinfo.continue fog.nohost fog.unfinished download.ran; do
        [[ ! -e $SANDBOX/$file ]] || err="$err; there is a $file"
    done
    noSecret || err="$err; a secret is on the screen"
    note "$name" "$err"
}
TEN=10000000
ANSWERED=". The FOG server answered: "
NOSETTINGS=": the FOG server did not send the task settings."
RESTART=" * FOG has a task for this computer. It starts at the next network boot."
UNKNOWN="an answer that FOS does not know"
CUT="$(hinfo 1)"$'\n'"[[ -z \$hostfoo ]] && export hostfoo='ab"

for end in restarts "powers off"; do
    off=$([[ $end == restarts ]] && echo 0 || echo 1)
    says "22. A, the key request failed: the computer $end" "$(screenA ": stubbed" "$end")" $TEN "" FAKE_KEY= FAKE_KEY_RC=1 shutdown=$off
    says "22. B, the key was refused: the computer $end" "$(screenB "Host Invalid" 192.0.2.7 "$end")" $TEN "" "FAKE_KEY=Host Invalid" shutdown=$off
    FAKE_HINFO_RC=7
    says "22. C, hostinfo.php failed: the computer $end" "$(screenA "$NOSETTINGS" "$end")" $TEN "" shutdown=$off
    FAKE_HINFO_RC=0
    says "22. D, hostinfo.php refused: the computer $end" "$(screenA "${ANSWERED}Invalid tasking!" "$end")" $TEN "Invalid tasking!" shutdown=$off
done
says "22b. B, a computer with no address: no address line, and the rest" "$(screenB "Host Invalid" "")" $TEN "" "FAKE_KEY=Host Invalid" FAKE_ADDR=
says "22c. C, a reply with the password that was cut off" "$(screenA "$NOSETTINGS")" $TEN "$CUT" FAKE_HINFO_CUT_RC=18
says "22d. C, a reply with settings and no mac line" "$(screenA "$NOSETTINGS")" $TEN "$(hinfo 0 | grep -v 'z \$mac')"

says "22e. E, samebootok=0: one line and no pause" "$RESTART" "" "$(hinfo 0)"
says "22e. E, no samebootok line" "$RESTART" "" "$(hinfo 1 | grep -v samebootok)"
says "22e. E, sbEnrollWrote=1" "$RESTART" "" "$(hinfo 1)" sbEnrollWrote=1

for hi in "$(hinfo 1)" "$(hinfo 1 | grep -v 'z \$mac')"; do
    run "$hi" >/dev/null
    err=""
    [[ -f $SANDBOX/download.ran ]] || err="the deploy did not run"
    ! grep -q 'No task starts\|FOG has a task\|This computer' "$SANDBOX/screen" || err="$err; the screen: $(cat "$SANDBOX/screen")"
    [[ ! -e $SANDBOX/slept ]] || err="$err; it waited"
    noSecret || err="$err; a secret is on the screen"
    note "22f. samebootok=1 starts the deploy with none of the texts ($(grep -c 'z \$mac' <<< "$hi") mac line)" "$err"
done

# The server named no host (fogproject#4550): the older message, with its 5 seconds
NOHOST=" * No task starts in this boot: the FOG server named no host for this registration."
CHECKHOST=" * Read the message above. If there is none, check the MAC addresses and the serial number of the host in FOG."
export OLD_HINFO="$(hinfo 1)" HOST_NONE=1
says "22g. no host: the message is unchanged, and an older hinfo.txt goes" "$NOHOST
 * This computer restarts now. If FOG has a task for it, the boot menu starts the task.
$CHECKHOST" 5000000 ""
says "22g. no host, shutdown=1" "$NOHOST
 * This computer powers off now. If FOG has a task for it, the boot menu starts the task at the next network boot.
$CHECKHOST" 5000000 "" shutdown=1
unset OLD_HINFO HOST_NONE

# --- 23. a text of the server on the screen (fos#390) --------------------------
# both <name> <text> <screen text>: as the answer to the key request and as that of
# hostinfo.php
both() {
    says "23. B, $1" "$(screenB "$3")" $TEN "" "FAKE_KEY=$2"
    says "23. D, $1" "$(screenA "$ANSWERED$3")" $TEN "$2"
}
typed='\n \e[31m \x41 $(touch '"$SANDBOX/x"') `touch '"$SANDBOX/x"'` %s '
long=$(printf 'z%.0s' {1..1000})
shown="A B C  D $typed$long"
both "control characters, typed escapes, a command and 1000 characters: one line of 300" $'A\001B\nC\r\033D '"$typed$long" "${shown:0:300}"
note "23b. nothing in that text runs" "$([[ -e $SANDBOX/x ]] && echo "the command ran")"
both "nothing printable" $'\001\033\t\002' nothing
says "23c. D, an empty answer" "$(screenA "${ANSWERED}nothing")" $TEN ""
says "23c. D, NUL bytes go" "$(screenA "${ANSWERED}Invalid tasking!")" $TEN "Inv<NUL>alid tasking!<NUL>"
says "23c. D, a key with a NUL byte in it" "$(screenA "$ANSWERED$UNKNOWN")" $TEN "${KEY:0:20}<NUL>${KEY:0:20}"

both "a key with one digit more" "${KEY}0" "$UNKNOWN"
both "a key with one digit less" "${KEY:1}" "$UNKNOWN"
both "290 characters and then a key" "${long:0:290}$KEY" "$UNKNOWN"
both "290 characters and then a key in capitals" "${long:0:290}${KEY^^}" "$UNKNOWN"
both "32 hexadecimal digits" "id ${KEY:0:32}." "$UNKNOWN"
both "31 hexadecimal digits" "id ${KEY:0:31}." "id ${KEY:0:31}."

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
