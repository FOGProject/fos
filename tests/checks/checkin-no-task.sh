#!/bin/bash
#
# Assertion harness for the check-in of a task that is gone.
#
#   tests/checks/checkin-no-task.sh   # run all cases, non-zero on failure
#
# checkin() in fog.checkin asks again every 5 seconds until ##@GO. That is right
# for a queue. A task that was canceled, a host that was deleted and a boot token
# that ended never answer ##@GO, so FOS asked for good. The server names that
# case in X-FOG-Task: none, and 12 such replies in a row stop the loop.
#
# The shipped checkin() runs with the shipped callServer() and fog.curl. Only
# curl is a double. It answers one line of a plan for each call. The write-out
# comes from tests/lib/curl-writeout.sh.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
REPO_BIN="$OVERLAY/bin"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
sed -n '/^checkin() {$/,/^}$/p' "$REPO_BIN/fog.checkin" > "$SANDBOX/checkin.sh"
[[ -s $SANDBOX/checkin.sh ]] || { echo "ERROR: no checkin() in fog.checkin" >&2; exit 2; }

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
# fog.curl with its TLS state seeded "verified": no probe call, plain curl.
sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" "$REPO_BIN/fog.curl" > "$STUBBIN/fog.curl"
chmod +x "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"
cp "$HERE/../lib/curl-writeout.sh" "$STUBBIN/curl-writeout.sh"

# A plan line is "<status>|<x-fog-task>|<body>". The status "down" is a failed
# connection. A call after the last line repeats the last line.
cat > "$STUBBIN/curl" <<'EOF'
#!/bin/bash
echo x >> "$SANDBOX/calls"
n=$(wc -l < "$SANDBOX/calls")
line=$(sed -n "${n}p" "$SANDBOX/plan")
[[ -n $line ]] || line=$(tail -n 1 "$SANDBOX/plan")
IFS='|' read -r code task body <<< "$line"
[[ $code != down ]] || exit 7
printf '%s' "$body"
. "$(dirname "$0")/curl-writeout.sh"
FAKE_TASK="$task" curl_writeout "$code" "" "$@"
EOF
chmod +x "$STUBBIN/curl"
export SANDBOX

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"; PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"; FAIL=$((FAIL + 1))
    fi
}

GONE='No Active Task found for Host: seat (02:46:00:00:33:88)'
NONE="200|none|$GONE"
QUEUE='200||Waiting for a slot, you are number 2'
GO='200||##@GO'

# repeat <count> <plan line>
repeat() {
    local i
    for ((i = 0; i < $1; i++)); do printf '%s\n' "$2"; done
}

# Runs checkin() on $SANDBOX/plan. Sets OUT, RC and CALLS. The call limit ends a
# loop that would not end by itself, with exit 8.
run() {
    : > "$SANDBOX/calls"
    OUT=$(
        set +u
        export PATH="$STUBBIN:$PATH"
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        . "$SANDBOX/checkin.sh"
        dots() { :; }
        debugPause() { :; }
        fwHold() { :; }
        usleep() { [[ $(wc -l < "$SANDBOX/calls") -lt 100 ]] || exit 8; }
        handleError() { printf 'STOPPED: %s\n' "$1"; exit 9; }
        web="http://fog.example/fog/"
        checkin "mac=02:46:00:00:33:88" Pre_Stage1.php
    )
    RC=$?
    CALLS=$(wc -l < "$SANDBOX/calls")
}

# --- 1-2. the limit ---------------------------------------------------------
repeat 1 "$NONE" > "$SANDBOX/plan"
run
err=""
[[ $RC -eq 9 && $CALLS -eq 12 ]] || err="rc=$RC calls=$CALLS"
[[ $OUT == *"STOPPED: The server has no active task for this computer, so FOS stops. It answered: $GONE" ]] \
    || err="$err output: $(tail -n 1 <<< "$OUT")"
note "1. 12 replies with no task in a row stop FOS with the server's text" "$err"

{ repeat 11 "$NONE"; echo "$GO"; } > "$SANDBOX/plan"
run
err=""
[[ $RC -eq 0 && $CALLS -eq 12 && $OUT == *Done ]] || err="rc=$RC calls=$CALLS"
note "2. 11 replies with no task and then ##@GO go on" "$err"

# --- 3. every other reply starts the count again ----------------------------
# 11 before and 11 after: a count that is not set to 0 passes 12.
for pair in \
    "a place in the queue=$QUEUE" \
    '##@WAIT=200||##@WAIT The firmware window is closed' \
    "an error 500 that carries the header=500|none|$GONE" \
    "an empty reply that carries the header=200|none|" \
    'a failed connection=down' \
    "another header value=200|gone|$GONE" \
    "a header with a CR=200|none"$'\r'"|$GONE"
do
    label=${pair%%=*} line=${pair#*=}
    { repeat 11 "$NONE"; echo "$line"; repeat 11 "$NONE"; echo "$GO"; } > "$SANDBOX/plan"
    run
    err=""
    [[ $RC -eq 0 && $CALLS -eq 24 && $OUT == *Done ]] || err="rc=$RC calls=$CALLS"
    note "3. $label starts the count again" "$err"
done

# --- 4. an older server sends no header -------------------------------------
{ repeat 30 "200||$GONE"; echo "$GO"; } > "$SANDBOX/plan"
run
err=""
[[ $RC -eq 0 && $CALLS -eq 31 && $OUT == *Done ]] || err="rc=$RC calls=$CALLS"
note "4. with no header FOS waits as before" "$err"

# --- 5. callServer ----------------------------------------------------------
# serverTask of one call that starts with an old value.
task_of() {
    echo "$1" > "$SANDBOX/plan"
    : > "$SANDBOX/calls"
    (
        set +u
        export PATH="$STUBBIN:$PATH"
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        serverTask=stale
        callServer "http://fog.example/fog/service/Pre_Stage1.php" "mac=02:46:00:00:33:88"
        printf '%s|%s' "$serverTask" "$serverBody"
    )
}
err=""
[[ $(task_of "$NONE") == "none|$GONE" ]] || err="none: $(task_of "$NONE")"
[[ $(task_of "$GO") == "|##@GO" ]] || err="$err no header: $(task_of "$GO")"
[[ $(task_of "500|none|$GONE") == "|$GONE" ]] || err="$err 500: $(task_of "500|none|$GONE")"
[[ $(task_of down) == "|" ]] || err="$err failed connection: $(task_of down)"
note "5. callServer sets serverTask for this call only, and keeps the body" "$err"

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
