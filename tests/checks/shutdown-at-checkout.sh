#!/bin/bash
#
# Assertion harness for the shutdown flag that is read when the task completes
# (fogproject#2286).
#
#   tests/checks/shutdown-at-checkout.sh   # run all cases, non-zero on failure
#
# shutdown=1 used to arrive on the kernel command line at PXE boot, so turning
# "Shutdown after deploy" on or off in the web UI while the task ran changed
# nothing. Now the server answers the completion POST with an X-FOG-Shutdown
# header holding the task's current flag, and three pieces carry it:
#
#   callServer()       reads the header into serverShutdown (0, 1 or "")
#   fog.imgcomplete    writes it to /tmp/shutdown.fog once the server says "##"
#   resolveShutdown()  S99fog's decision: the file wins over shutdown=, unless
#                      shutdownforced=1 says something else asked for the
#                      shutdown, and with no file shutdown= stands
#
# An old server sends neither the header nor shutdownforced=, and must behave
# exactly as before.
#
# Cases, in one sequence:
#    1-2   callServer reads header 1 and header 0
#    3     callServer with no header (an old server)
#    4     callServer drops a header that is not 0 or 1
#    5-6   callServer with a multi-line body, and a body that ends in "1"
#    7-9   callServer's old behavior: newline strip, empty 200, HTTP 500
#    10-11 resolveShutdown: the truth table, and the four cases of the issue
#    12    S99fog calls resolveShutdown before it powers off or reboots
#    13    S99fog falls back to reboot -f when poweroff fails
#    14-15 fog.imgcomplete writes the file, or writes nothing
#    16-17 X-FOG-Next: firmware (fogproject#3147): callServer reads it beside the
#          shutdown header, and fog.imgcomplete leaves next.fog for a deploy only
#
# Mechanism mirrors tests/checks/server-post-reporting.sh: source a sandbox copy
# of funcs.sh and PATH-shadow curl. The curl double does not hardcode the reply
# shape. tests/lib/curl-writeout.sh builds it from the -w string callServer
# really passed, so a change to that string changes what the double prints, as
# it would change what real curl prints.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
REPO_BIN="$OVERLAY/bin"
S99="$OVERLAY/etc/init.d/S99fog"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
# fog.curl with its TLS state seeded "verified": no probe call, plain curl.
sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" "$REPO_BIN/fog.curl" > "$STUBBIN/fog.curl"
chmod +x "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"
cp "$HERE/../lib/curl-writeout.sh" "$STUBBIN/curl-writeout.sh"

# curl double. FAKE_SHUTDOWN is the response header's value (empty when unset,
# which is what real curl prints for an absent header), FAKE_BODY the body,
# FAKE_CODE the status.
cat > "$STUBBIN/curl" <<'EOF'
#!/bin/bash
printf '%s' "${FAKE_BODY-}"
. "$(dirname "$0")/curl-writeout.sh"
curl_writeout "${FAKE_CODE:-200}" "${FAKE_SHUTDOWN-}" "$@"
exit $?
EOF
chmod +x "$STUBBIN/curl"

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"; PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"; FAIL=$((FAIL + 1))
    fi
}

# Runs callServer in THIS shell and prints what the caller would see.
drive() {
    (
        set +u
        export PATH="$STUBBIN:$PATH"
        export FAKE_BODY FAKE_CODE
        [[ -n ${FAKE_SHUTDOWN+x} ]] && export FAKE_SHUTDOWN
        [[ -n ${FAKE_NEXT+x} ]] && export FAKE_NEXT
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        # A stale value from an earlier call must be reset, not inherited.
        serverShutdown=stale serverNext=stale
        callServer "http://fog.example/service/Post_Stage3.php" "mac=00:11:22:33:44:55"
        printf 'RC=%s\n' "$?"
        printf 'STATUS=%s\n' "$serverStatus"
        printf 'SHUT=%s\n' "$serverShutdown"
        printf 'NEXT=%s\n' "$serverNext"
        printf 'BODYQ=%q\n' "$serverBody"
    )
}
# What `printf %q` makes of the sentinel body, whichever way this bash quotes it.
HASHES=$(printf '%q' '##')
field() { sed -n "s/^$1=//p" <<<"$2" | head -1; }

# --- 1-2. the header, with each value ---------------------------------------
for pair in 1:1 2:0; do
    case_no=${pair%%:*} want=${pair##*:}
    out=$(FAKE_BODY="##" FAKE_SHUTDOWN=$want drive)
    err=""
    [[ $(field SHUT "$out") == "$want" ]] || err="serverShutdown=$(field SHUT "$out")"
    [[ $(field RC "$out") == 0 && $(field STATUS "$out") == 200 ]] || err="$err rc/status wrong"
    [[ $(field BODYQ "$out") == "$HASHES" ]] || err="$err body=$(field BODYQ "$out")"
    note "$case_no. callServer: header X-FOG-Shutdown: $want gives serverShutdown=$want, body and status intact" "$err"
done

# --- 3. no header -----------------------------------------------------------
out=$(FAKE_BODY="##" drive)
err=""
[[ $(field SHUT "$out") == "" ]] || err="serverShutdown=$(field SHUT "$out")"
[[ $(field RC "$out") == 0 && $(field BODYQ "$out") == "$HASHES" ]] || err="$err body/rc wrong"
note "3. callServer: no header (old server) gives serverShutdown empty" "$err"

# --- 4. a header that is not 0 or 1 is ignored ------------------------------
err=""
for bad in 2 yes " 1" "10" "-1"; do
    out=$(FAKE_BODY="##" FAKE_SHUTDOWN="$bad" drive)
    [[ $(field SHUT "$out") == "" ]] || err="$err [$bad]->$(field SHUT "$out")"
done
note "4. callServer: any header value but 0 or 1 becomes empty" "$err"

# --- 5-6. a multi-line body is not eaten by the two trailing fields ---------
out=$(FAKE_BODY=$'line one\nline two\nline three' FAKE_SHUTDOWN=1 drive)
err=""
[[ $(field SHUT "$out") == 1 ]] || err="serverShutdown=$(field SHUT "$out")"
[[ $(field BODYQ "$out") == *'line one'*'line two'*'line three'* ]] || err="$err body=$(field BODYQ "$out")"
[[ $(field STATUS "$out") == 200 ]] || err="$err status=$(field STATUS "$out")"
note "5. callServer: a multi-line body keeps every line and the header still parses" "$err"

# A body that ends in "1" on its own line must not be mistaken for the header
# when the header is absent.
out=$(FAKE_BODY=$'text\n1' drive)
err=""
[[ $(field SHUT "$out") == "" ]] || err="serverShutdown=$(field SHUT "$out")"
[[ $(field BODYQ "$out") == *text*1* ]] || err="$err body=$(field BODYQ "$out")"
note "6. callServer: a body whose last line is 1 is not read as the header" "$err"

# --- 7-9. the old behaviors still hold --------------------------------------
out=$(FAKE_BODY=$'##\n\n' FAKE_SHUTDOWN=0 drive)
err=""
[[ $(field BODYQ "$out") == "$HASHES" ]] || err="trailing newlines kept: $(field BODYQ "$out")"
[[ $(field SHUT "$out") == 0 ]] || err="$err serverShutdown=$(field SHUT "$out")"
note "7. callServer: trailing newlines are still stripped from the body" "$err"

out=$(FAKE_BODY="" FAKE_SHUTDOWN=1 drive)
err=""
[[ $(field RC "$out") == 2 ]] || err="rc=$(field RC "$out")"
note "8. callServer: an empty 200 still returns 2" "$err"

out=$(FAKE_BODY="nope" FAKE_CODE=500 FAKE_SHUTDOWN=1 drive)
err=""
[[ $(field RC "$out") == 1 ]] || err="rc=$(field RC "$out")"
note "9. callServer: HTTP 500 still returns 1" "$err"

# --- 10-11. resolveShutdown(): the S99fog decision --------------------------
# shutdown= x file (0, 1, absent, junk) x shutdownforced= (unset, 0, 1).
# Expected: a file holding 0 or 1 sets shutdown unless shutdownforced=1; every
# other combination leaves shutdown= alone.
NO_FILE=NO_FILE            # the file does not exist
FORCED_UNSET=FORCED_UNSET  # shutdownforced is not on the command line
decide() {  # $1 shutdown=  $2 file content or NO_FILE  $3 shutdownforced= or FORCED_UNSET
    local kernel_shutdown="$1" file_content="$2" forced="$3"
    (
        set +u
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        shutdown="$kernel_shutdown"
        [[ $forced == "$FORCED_UNSET" ]] && unset shutdownforced || shutdownforced="$forced"
        f="$SANDBOX/shutdown.fog"
        rm -f "$f"
        [[ $file_content != "$NO_FILE" ]] && printf '%s\n' "$file_content" > "$f"
        resolveShutdown "$f"
        printf '%s' "$shutdown"
    )
}
err=""
for kernel_shutdown in 0 1; do
    for file_content in 0 1 "$NO_FILE" 2 abc; do
        for forced in "$FORCED_UNSET" 0 1; do
            exp=$kernel_shutdown
            if [[ $file_content == [01] && $forced != 1 ]]; then exp=$file_content; fi
            got=$(decide "$kernel_shutdown" "$file_content" "$forced")
            [[ $got == "$exp" ]] || err="$err [shutdown=$kernel_shutdown file=$file_content forced=$forced: got $got want $exp]"
        done
    done
done
note "10. resolveShutdown: 2 x 5 x 3 truth table (file wins unless forced; no file or junk file leaves shutdown=)" "$err"

# The named cases from the issue, spelled out so a failure reads plainly.
err=""
[[ $(decide 1 0 "$FORCED_UNSET") == 0 ]] || err="UI turned shutdown off mid-task: not honored"
[[ $(decide 0 1 "$FORCED_UNSET") == 1 ]] || err="$err UI turned shutdown on mid-task: not honored"
[[ $(decide 1 0 1) == 1 ]] || err="$err forced shutdown was canceled by the task flag"
[[ $(decide 1 "$NO_FILE" "$FORCED_UNSET") == 1 && $(decide 0 "$NO_FILE" "$FORCED_UNSET") == 0 ]] \
    || err="$err no file changed today's behavior"
note "11. resolveShutdown: the four cases of fogproject#2286" "$err"

# --- 12. S99fog uses it, before it acts, and says what it does --------------
err=""
awk '/resolveShutdown/ {r=NR} /poweroff/ {p=NR} /reboot -f/ {b=NR} END {exit !(r && p && b && r < p && r < b)}' "$S99" \
    || err="resolveShutdown is not called before poweroff and reboot"
grep -q 'Powering off system' "$S99" || err="$err no truthful power-off message"
note "12. S99fog calls resolveShutdown before poweroff/reboot and names the power-off" "$err"

# --- 13. a failed poweroff still ends in a reboot ---------------------------
# The old line was `[[ $shutdown -eq 1 ]] && poweroff || reboot -f`, so a
# poweroff that failed fell through to reboot -f. Run the real decision block
# from S99fog with poweroff and reboot as recording functions. resolveShutdown
# is stubbed out: it is covered by cases 10-11 and reads /tmp by default.
block=$(sed -n '/^        resolveShutdown$/,/^        fi$/p' "$S99")
end_of_task() {  # $1 shutdown=  $2 poweroff's exit status
    local poweroff_status="$2"
    (
        set +u
        resolveShutdown() { :; }
        poweroff() { echo "poweroff"; return "$poweroff_status"; }
        reboot() { echo "reboot $*"; }
        shutdown="$1"
        eval "$block"
    ) | grep -E '^(poweroff|reboot)' | tr '\n' ' '
}
err=""
if [[ -z $block ]]; then
    # One failure, not a second misleading one from running an empty block.
    note "13. S99fog: shutdown=1 powers off, a failed poweroff falls back to reboot -f, shutdown=0 reboots" "S99fog's decision block was not found"
else
    [[ $(end_of_task 1 0) == "poweroff " ]] || err="shutdown=1, poweroff ok: '$(end_of_task 1 0)'"
    [[ $(end_of_task 1 1) == "poweroff reboot -f " ]] || err="$err shutdown=1, poweroff fails: '$(end_of_task 1 1)'"
    [[ $(end_of_task 0 0) == "reboot -f " ]] || err="$err shutdown=0: '$(end_of_task 0 0)'"
    note "13. S99fog: shutdown=1 powers off, a failed poweroff falls back to reboot -f, shutdown=0 reboots" "$err"
fi

# --- 14-15. fog.imgcomplete writes the file, only on "##", only for 0 or 1 --
# Run the real script with its helpers stubbed and its one /tmp path moved into
# the sandbox. callServer is a function here, so serverShutdown is what the
# stub says it is.
NO_HEADER=NO_HEADER      # the server sent no X-FOG-Shutdown header
NO_STALE=NO_STALE        # no leftover /tmp/shutdown.fog from an earlier run
sed "s#/tmp/\(shutdown\|next\)\.fog#$SANDBOX/\1.fog#g" "$REPO_BIN/fog.imgcomplete" > "$SANDBOX/imgcomplete.sh"
printf '#!/bin/bash\necho 0123\n' > "$STUBBIN/dmidecode"
chmod +x "$STUBBIN/dmidecode"
imgcomplete() {  # $1 task type  $2 header value or NO_HEADER  $3 leftover file content or NO_STALE
    local task_type="$1" header="$2" stale="$3"
    rm -f "$SANDBOX/shutdown.fog"
    [[ $stale != "$NO_STALE" ]] && printf '%s\n' "$stale" > "$SANDBOX/shutdown.fog"
    (
        set +u
        export PATH="$STUBBIN:$PATH"
        type="$task_type" mac=aa web=http://x/ fogtoken=
        dots() { :; }
        debugPause() { :; }
        handleError() { echo "handleError: $*"; exit 9; }
        usleep() { :; }
        callServer() {
            serverBody="##"
            serverShutdown=""
            [[ $header != "$NO_HEADER" ]] && serverShutdown="$header"
            serverNext="${NEXT-}"
            return 0
        }
        . "$SANDBOX/imgcomplete.sh" >/dev/null 2>&1
    )
    [[ -f $SANDBOX/shutdown.fog ]] && tr -d '\n' < "$SANDBOX/shutdown.fog"
    return 0
}
err=""
[[ $(imgcomplete down 1 "$NO_STALE") == 1 ]] || err="deploy, header 1: file is '$(imgcomplete down 1 "$NO_STALE")'"
[[ $(imgcomplete down 0 1) == 0 ]] || err="$err deploy, header 0 over stale 1: file is '$(imgcomplete down 0 1)'"
[[ $(imgcomplete up 1 "$NO_STALE") == 1 ]] || err="$err capture, header 1: file is '$(imgcomplete up 1 "$NO_STALE")'"
note "14. fog.imgcomplete writes the header's 0 or 1 to shutdown.fog (deploy and capture)" "$err"

err=""
[[ -z $(imgcomplete down "$NO_HEADER" "$NO_STALE") ]] || err="header absent wrote '$(imgcomplete down "$NO_HEADER" "$NO_STALE")'"
[[ -z $(imgcomplete down "$NO_HEADER" 1) ]] || err="$err stale file survived an absent header: '$(imgcomplete down "$NO_HEADER" 1)'"
note "15. fog.imgcomplete writes nothing without a header, and removes a stale file" "$err"

# --- 16. callServer reads X-FOG-Next beside the shutdown header -------------
out=$(FAKE_BODY=$'line one\nfirmware' FAKE_SHUTDOWN=0 FAKE_NEXT=firmware drive)
err=""
[[ $(field NEXT "$out") == firmware && $(field SHUT "$out") == 0 && $(field STATUS "$out") == 200 ]] \
    || err="next=$(field NEXT "$out") shut=$(field SHUT "$out") status=$(field STATUS "$out")"
[[ $(field BODYQ "$out") == *'line one'*firmware* ]] || err="$err body=$(field BODYQ "$out")"
out=$(FAKE_BODY=firmware FAKE_SHUTDOWN=1 drive)
[[ $(field NEXT "$out") == "" && $(field SHUT "$out") == 1 && $(field BODYQ "$out") == firmware ]] \
    || err="$err no header: next=$(field NEXT "$out") body=$(field BODYQ "$out")"
for bad in Firmware 'firmware x' 1 'fog.wipe'; do
    out=$(FAKE_BODY="##" FAKE_NEXT="$bad" drive)
    [[ $(field NEXT "$out") == "" ]] || err="$err [$bad] was taken"
done
note "16. callServer: X-FOG-Next gives serverNext, only for firmware, and the body and shutdown flag stay intact" "$err"

# --- 17. fog.imgcomplete leaves next.fog, for a deploy only -----------------
next_of() {  # $1 task type  $2 X-FOG-Next value
    echo firmware > "$SANDBOX/next.fog"
    NEXT="$2" imgcomplete "$1" 0 "$NO_STALE" > /dev/null
    [[ -f $SANDBOX/next.fog ]] && cat "$SANDBOX/next.fog"
}
err=""
[[ $(next_of down firmware) == firmware ]] || err="a deploy with the header left no next.fog"
[[ -z $(next_of down "") ]] || err="$err a stale next.fog survived"
[[ -z $(next_of up firmware) ]] || err="$err a capture left next.fog"
note "17. fog.imgcomplete leaves next.fog for a deploy with X-FOG-Next: firmware, and removes a stale one" "$err"

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
