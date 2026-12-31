#!/bin/bash
#
# Assertion harness for the task ID that FOS sends (fogproject#4576).
#
#   tests/checks/task-id-in-posts.sh   # run all cases, non-zero on failure
#
# A task can be canceled, and another one can take its place, while FOS runs. The
# check-in, the checkout and the error report named only the host, so the server
# took them for the newer task: it started, completed or ended the wrong one. They
# send taskid= now, and a server that knows the field answers X-FOG-Task: none.
#
# The shipped fog.checkin (from checkin() on), fog.imgcomplete, callServer(),
# handleError() and fog.curl run. Only curl is a double. It records the URL, the
# body and the --data-urlencode fields of each call.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
REPO_BIN="$OVERLAY/bin"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
export SANDBOX
mkdir -p "$SANDBOX/bin" "$SANDBOX/tmp"
STUBBIN="$SANDBOX/bin"

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
# /tmp/ first: the path of the sandbox can hold it too.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
# From checkin() to the end: the function, the post string and the call.
awk '/^checkin\(\) \{$/ {on=1} on {print}' "$REPO_BIN/fog.checkin" > "$SANDBOX/fog.checkin"
sed "s#/tmp/#$SANDBOX/tmp/#g" "$REPO_BIN/fog.imgcomplete" > "$SANDBOX/fog.imgcomplete"
[[ -s $SANDBOX/fog.checkin && -s $SANDBOX/fog.imgcomplete ]] || { echo "ERROR: no scripts" >&2; exit 2; }

# fog.curl with its TLS state seeded "verified": no probe call, plain curl.
sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" "$REPO_BIN/fog.curl" > "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"
cp "$HERE/../lib/curl-writeout.sh" "$STUBBIN/curl-writeout.sh"
printf '#!/bin/bash\necho 44454C4C-4C00-1034-8044-C4C04F435431\n' > "$STUBBIN/dmidecode"

# One line for each call. A plan line is "<x-fog-task>|<body>"; the last one
# repeats. A report is not a line of the plan.
cat > "$STUBBIN/curl" <<'STUB'
#!/bin/bash
data="" fields="" prev=""
for a in "$@"; do
    [[ $prev == --data* && $prev != --data-urlencode && $a == @- ]] && data=$(cat)
    [[ $prev == --data* && $prev != --data-urlencode && $a != @- ]] && data=$a
    [[ $prev == --data-urlencode ]] && fields+=" ${a//$'\n'/ }"
    prev=$a url=$a
    [[ $a == http* ]] && seen=$a
done
if [[ $seen == *taskerror.php ]]; then
    echo "$fields" >> "$SANDBOX/reports"
    exit 0
fi
echo "${seen##*/} $data" >> "$SANDBOX/calls"
n=$(wc -l < "$SANDBOX/calls")
line=$(sed -n "${n}p" "$SANDBOX/plan")
[[ -n $line ]] || line=$(tail -n 1 "$SANDBOX/plan")
printf '%s' "${line#*|}"
. "$(dirname "$0")/curl-writeout.sh"
FAKE_TASK="${line%%|*}" curl_writeout 200 "" "$@"
STUB
chmod +x "$STUBBIN"/*

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"; PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"; FAIL=$((FAIL + 1))
    fi
}

GONE='The task this machine started is no longer active.'
repeat() {
    local i
    for ((i = 0; i < $1; i++)); do printf '%s\n' "$2"; done
}

# run <command> [name=value]...: one command after the library, with the plan in
# $SANDBOX/plan. Sets OUT, RC, CALLS and REPORTS. The call limit ends a loop that
# would not end by itself, with exit 8.
run() {
    local cmd="$1" setting=""
    shift
    : > "$SANDBOX/calls"
    : > "$SANDBOX/reports"
    rm -f "$SANDBOX/tmp/"*
    echo "loglevel=3 $LINE" > "$SANDBOX/cmdline"
    [[ -z $CONTINUE ]] || echo "$CONTINUE" > "$SANDBOX/tmp/hinfo.continue"
    OUT=$(
        set +u
        unset fogtaskid isdebug mode fogtoken hostless capone mc fwfirst
        export PATH="$STUBBIN:$PATH"
        [[ -z $EXPORTED ]] || export fogtaskid="$EXPORTED"
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        dots() { :; }
        debugPause() { :; }
        usleep() { [[ $(wc -l < "$SANDBOX/calls") -lt 60 ]] || exit 8; }
        web=http://fog.example/fog/ mac=02:46:00:00:33:88 type=down
        for setting in "$@"; do
            printf -v "${setting%%=*}" '%s' "${setting#*=}"
        done
        eval "$cmd"
    )
    RC=$?
    CALLS=$(wc -l < "$SANDBOX/calls")
    REPORTS=$(wc -l < "$SANDBOX/reports")
}
LINE="" CONTINUE="" EXPORTED=""
CHECKIN='. "$SANDBOX/fog.checkin"'
CHECKOUT='. "$SANDBOX/fog.imgcomplete"'
# The taskid values of all calls and reports, each one once.
ids() { grep -oh 'taskid=[^& ]*' "$SANDBOX/calls" "$SANDBOX/reports" | sort -u | tr '\n' ' '; }

# --- 1. the number comes from the server ------------------------------------
echo '|##@GO' > "$SANDBOX/plan"
show='echo "[${fogtaskid-}]"'
err=""
EXPORTED=41 run "$show"
[[ $OUT == '[41]' ]] || err="server reply: $OUT"
LINE="fogtaskid=99 type=down" EXPORTED=99 run "$show"
[[ $OUT == '[]' ]] || err="$err kernel line: $OUT"
LINE="fogtaskid=99" CONTINUE="export fogtaskid='42'" run "$show"
[[ $OUT == '[42]' ]] || err="$err kernel line and a reply: $OUT"
EXPORTED=41 CONTINUE="export fogtaskid='42'" run "$show"
[[ $OUT == '[42]' ]] || err="$err next task in the same boot: $OUT"
note "1. the kernel line names no task, and the newest reply of the server wins" "$err"

# --- 2. the check-in --------------------------------------------------------
err=""
for case in "Pre_Stage1.php|type=down" "Pre_Stage1.php|type=up" "mc_checkin.php|mc=yes" \
    "Pre_Stage1.php|fogtoken=abc" "Pre_Stage1.php|fwVerifyPhase=prepare"; do
    run "$CHECKIN" fogtaskid=41 "${case#*|}"
    [[ $RC -eq 0 && $CALLS -eq 1 && $(ids) == "taskid=41 " && $(< "$SANDBOX/calls") == "${case%%|*} "* ]] \
        || err="$err [${case#*|}: rc=$RC $(< "$SANDBOX/calls")]"
done
note "2. the check-in sends the task ID" "$err"

# --- 3. no number, no field -------------------------------------------------
err=""
for setting in fogtaskid= fogtaskid=0 'fogtaskid=4&type=up' fogtaskid=x; do
    echo '|##@GO' > "$SANDBOX/plan"
    run "$CHECKIN" "$setting"
    [[ $CALLS -eq 1 && -z $(ids) ]] || err="$err [check-in $setting: $(< "$SANDBOX/calls")]"
    echo '|##' > "$SANDBOX/plan"
    run "$CHECKOUT" "$setting"
    [[ $CALLS -eq 1 && -z $(ids) ]] || err="$err [checkout $setting: $(< "$SANDBOX/calls")]"
    run 'handleError "It broke"' "$setting"
    [[ $REPORTS -eq 1 && -z $(ids) ]] || err="$err [report $setting: $(< "$SANDBOX/reports")]"
done
note "3. without a number from the server the posts are as before" "$err"

# In a debug task a person can make a new task and type "fog" again.
err=""
for value in isdebug=yes isdebug=y mode=debug mode=onlydebug; do
    run "$CHECKOUT" fogtaskid=41 "$value"
    [[ $CALLS -eq 1 && -z $(ids) ]] || err="$err [checkout $value: $(ids)]"
    run 'reportToServer error "It broke"' fogtaskid=41 "$value"
    [[ $REPORTS -eq 1 && -z $(ids) ]] || err="$err [report $value: $(ids)]"
    echo '|##@GO' > "$SANDBOX/plan"
    run "$CHECKIN" fogtaskid=41 "$value"
    [[ $CALLS -eq 1 && -z $(ids) ]] || err="$err [check-in $value: $(ids)]"
    echo '|##' > "$SANDBOX/plan"
done
note "4. a debug task sends no number" "$err"

# --- 5-6. the task is gone at the check-in ----------------------------------
echo "none|$GONE" > "$SANDBOX/plan"
run "$CHECKIN; echo WENT ON" fogtaskid=41
err=""
[[ $RC -eq 1 && $CALLS -eq 12 && $OUT != *"WENT ON"* ]] || err="rc=$RC calls=$CALLS"
[[ $OUT == *"This task is no longer active in FOG: it was canceled, or FOG has another task for this computer now. So FOS stops, and it does not change the disk. If FOG has another task, it starts at the next network boot. The server answered: $GONE"* ]] \
    || err="$err wrong text"
[[ $REPORTS -eq 0 ]] || err="$err it sent a report: $(< "$SANDBOX/reports")"
note "5. a task that is gone stops at the check-in, with no report" "$err"

err=""
{ repeat 11 "none|$GONE"; echo '|##@GO'; } > "$SANDBOX/plan"
run "$CHECKIN; echo WENT ON" fogtaskid=41
[[ $RC -eq 0 && $CALLS -eq 12 && $OUT == *"WENT ON" ]] || err="11 and go: rc=$RC calls=$CALLS"
{ repeat 20 "|Waiting for a slot, you are number 2"; echo '|##@GO'; } > "$SANDBOX/plan"
run "$CHECKIN; echo WENT ON" fogtaskid=41
[[ $RC -eq 0 && $CALLS -eq 21 && $OUT == *"WENT ON" ]] || err="$err queue: rc=$RC calls=$CALLS"
echo "none|$GONE" > "$SANDBOX/plan"
run "$CHECKIN" fogtaskid=
[[ $RC -eq 1 && $CALLS -eq 12 && $REPORTS -eq 1 && $OUT == *"The server refused the check-in for one minute"* ]] \
    || err="$err no number: rc=$RC calls=$CALLS reports=$REPORTS"
note "6. a queue still waits, and the stop without a number is as before" "$err"

# --- 7-9. the checkout ------------------------------------------------------
err=""
echo '|##' > "$SANDBOX/plan"
for case in "Post_Stage3.php|down" "Post_Stage2.php|up"; do
    run "$CHECKOUT" fogtaskid=41 "type=${case#*|}" osid=9
    [[ $RC -eq 0 && $CALLS -eq 1 && $(ids) == "taskid=41 " && $(< "$SANDBOX/calls") == "${case%%|*} "* ]] \
        || err="$err [${case#*|}: rc=$RC $(< "$SANDBOX/calls")]"
done
# The facts of a capture come after it, and a try without them keeps the number.
{ repeat 5 '|busy'; echo '|##'; } > "$SANDBOX/plan"
run 'captureFactsField() { echo "&facts=1"; }; '"$CHECKOUT" fogtaskid=41 type=up
[[ $CALLS -eq 6 && $(grep -c 'taskid=41&facts=1$' "$SANDBOX/calls") -eq 5 && $(tail -n 1 "$SANDBOX/calls") == *'&taskid=41' ]] \
    || err="$err [facts: $(tail -n 1 "$SANDBOX/calls")]"
note "7. the checkout sends the task ID" "$err"

echo "none|$GONE" > "$SANDBOX/plan"
run "$CHECKOUT; echo WENT ON" fogtaskid=41
err=""
[[ $RC -eq 1 && $CALLS -eq 11 && $OUT != *"WENT ON"* ]] || err="rc=$RC calls=$CALLS"
[[ $OUT == *"This task is no longer active in FOG: it was canceled, or FOG has another task for this computer now. FOS finished its work, but FOG did not confirm that the task is complete. Look at the task in FOG. If FOG has another task, it starts at the next network boot. The server answered: $GONE"* ]] \
    || err="$err wrong text"
[[ $REPORTS -eq 0 ]] || err="$err it sent a report: $(< "$SANDBOX/reports")"
note "8. a task that is gone ends at the checkout, with no report" "$err"

err=""
echo '|busy' > "$SANDBOX/plan"
run "$CHECKOUT" fogtaskid=41
[[ $RC -eq 1 && $CALLS -eq 11 && $REPORTS -eq 1 && $OUT == *"Could not complete tasking"* && $(ids) == "taskid=41 " ]] \
    || err="another error: rc=$RC calls=$CALLS reports=$REPORTS"
echo "none|$GONE" > "$SANDBOX/plan"
run "$CHECKOUT" fogtaskid=
[[ $RC -eq 1 && $CALLS -eq 11 && $REPORTS -eq 1 && $OUT == *"Could not complete tasking"* ]] \
    || err="$err no number: rc=$RC calls=$CALLS reports=$REPORTS"
note "9. any other failure of the checkout is reported as before" "$err"

# --- 10. the reports --------------------------------------------------------
err=""
for cmd in 'handleError "It broke"' 'handleWarning "It broke"'; do
    run "$cmd" fogtaskid=41 fogtoken=abc
    [[ $REPORTS -eq 1 && $(< "$SANDBOX/reports") == *" fogtoken@- taskid=41" ]] || err="$err [$cmd: $(< "$SANDBOX/reports")]"
done
note "10. an error and a warning name their task" "$err"

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
