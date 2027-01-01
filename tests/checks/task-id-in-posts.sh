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
# The same holds for the check-ins of the other tasks, their end and the blame.
#
# The shipped fog.checkin (from checkin() on), fog.imgcomplete,
# fog.nonimgcomplete, fog.checkmount, the check-in loops of the other tasks and
# of the firmware step, callServer(), handleError() and fog.curl run. Only curl
# is a double. It records the URL, the body and the --data-urlencode fields of
# each call.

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
cp "$REPO_LIB/capture-os.sh" "$SANDBOX/capture-os.sh"
# /tmp/ first: the path of the sandbox can hold it too.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
# From checkin() to the end: the function, the post string and the call.
awk '/^checkin\(\) \{$/ {on=1} on {print}' "$REPO_BIN/fog.checkin" > "$SANDBOX/fog.checkin"
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/capture-os\.sh#. $SANDBOX/capture-os.sh#" \
    "$REPO_BIN/fog.imgcomplete" > "$SANDBOX/fog.imgcomplete"
[[ -s $SANDBOX/fog.checkin && -s $SANDBOX/fog.imgcomplete ]] || { echo "ERROR: no scripts" >&2; exit 2; }
sed "s#/tmp/#$SANDBOX/tmp/#g" "$REPO_BIN/fog.nonimgcomplete" > "$SANDBOX/fog.nonimgcomplete"
# There is no .mntcheck, so it blames the node.
sed "s#/images/#$SANDBOX/no-images/#g" "$REPO_BIN/fog.checkmount" > "$SANDBOX/fog.checkmount"
# The check-in loop alone, without the disks before it and the test after it.
for name in firmware surfacetest perftest diskdiag netdiscovery; do
    awk '/^dots "Attempting to checkin"$/ {on=1} on {print} on && /^done$/ {exit}' "$REPO_BIN/fog.$name" > "$SANDBOX/fog.$name"
    [[ $(tail -n 1 "$SANDBOX/fog.$name") == done ]] || { echo "ERROR: no check-in in fog.$name" >&2; exit 2; }
done
sed -n -e '/^fwCheckIn() {$/,/^}$/p' -e '/^fwStageCheckIn() {$/,/^}$/p' \
    "$REPO_LIB/fwupd-funcs.sh" > "$SANDBOX/fwcheckin.sh"
[[ $(grep -c '() {$' "$SANDBOX/fwcheckin.sh") -eq 2 ]] || { echo "ERROR: no firmware check-in" >&2; exit 2; }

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
echo "${seen##*/} $data$fields" >> "$SANDBOX/calls"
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
        . "$SANDBOX/capture-os.sh"
        . "$SANDBOX/fwcheckin.sh"
        dots() { :; }
        debugPause() { :; }
        usleep() { [[ $(wc -l < "$SANDBOX/calls") -lt 60 ]] || exit 8; }
        web=http://fog.example/fog/ mac=02:46:00:00:33:88 type=down
        for setting in "$@"; do
            printf -v "${setting%%=*}" '%s' "${setting#*=}"
        done
        # A sourced script reads the arguments of its caller.
        set --
        eval "$cmd"
    )
    RC=$?
    CALLS=$(wc -l < "$SANDBOX/calls")
    REPORTS=$(wc -l < "$SANDBOX/reports")
}
LINE="" CONTINUE="" EXPORTED=""
CHECKIN='. "$SANDBOX/fog.checkin"'
CHECKOUT='. "$SANDBOX/fog.imgcomplete"'
FINISH='. "$SANDBOX/fog.nonimgcomplete"'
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
[[ $OUT == *"This task is no longer active in FOG: it was canceled, or FOG has another task for this computer now. So FOS stops, and it does not write the image. If FOG has another task, it starts at the next network boot. The server answered: $GONE"* ]] \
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

# --- 11. a server that ignores the number ------------------------------------
# It completes, or refuses, by host alone, and sends no X-FOG-Task.
err=""
echo '|##' > "$SANDBOX/plan"
for cmd in "$CHECKOUT" "$FINISH"; do
    run "$cmd; echo WENT ON" fogtaskid=41
    [[ $RC -eq 0 && $CALLS -eq 1 && $REPORTS -eq 0 && $OUT == *"WENT ON" ]] || err="$err [$cmd: rc=$RC calls=$CALLS]"
done
echo '|No Active Task found' > "$SANDBOX/plan"
for cmd in "$CHECKOUT" "$FINISH"; do
    run "$cmd" fogtaskid=41
    [[ $RC -eq 1 && $CALLS -eq 11 && $REPORTS -eq 1 && $OUT == *"Could not complete tasking"* ]] || err="$err [$cmd refused: rc=$RC calls=$CALLS reports=$REPORTS]"
done
note "11. a server that ignores the number: every checkout is as before" "$err"

# --- 12-14. every other check-in, the end of a task and the blame ------------
# "<command>|<calls until it stops>|<text>|<old error>"
declare -A LOOPS=(
    [fwCheckIn]="fwCheckIn|11|So FOS stops, and it does not write firmware.|Could not checkin"
    [fog.firmware]=". $SANDBOX/fog.firmware|11|So FOS stops, and it does not read the firmware.|Could not checkin"
    [fog.surfacetest]=". $SANDBOX/fog.surfacetest|11|So FOS stops, and it does not run the test.|Could not checkin"
    [fog.perftest]=". $SANDBOX/fog.perftest|11|So FOS stops, and it does not run the test.|Could not checkin"
    [fog.diskdiag]=". $SANDBOX/fog.diskdiag|11|So FOS stops, and it does not run the test.|Could not checkin"
    [fog.netdiscovery]=". $SANDBOX/fog.netdiscovery|11|So FOS stops, and it does not run the discovery.|Could not checkin"
    [fog.nonimgcomplete]="$FINISH|11|FOS finished its work, but FOG did not confirm that the task is complete. Look at the task in FOG.|Could not complete tasking"
    [fog.checkmount]=". $SANDBOX/fog.checkmount|10|FOS also did not find .mntcheck in the image folder of the storage node. So FOS stops, and it does not write the image.|Error during failure notification"
)
sent="" gone="" old=""
for name in "${!LOOPS[@]}"; do
    IFS='|' read -r cmd calls text before <<< "${LOOPS[$name]}"
    case $name in
        fog.nonimgcomplete) echo '|##' ;;
        fog.checkmount) echo '|##' ;;
        *) echo '|##@GO' ;;
    esac > "$SANDBOX/plan"
    run "$cmd" fogtaskid=41
    # Only the blame ends with an error when the server took it.
    want=0
    [[ $name != fog.checkmount ]] || want=1
    [[ $RC -eq $want && $CALLS -eq 1 && $(ids) == "taskid=41 " && $REPORTS -eq $want ]] || sent="$sent [$name: rc=$RC $(< "$SANDBOX/calls")]"
    run "$cmd" fogtaskid=
    [[ $RC -eq $want && $CALLS -eq 1 && -z $(ids) ]] || sent="$sent [$name, no number: rc=$RC $(< "$SANDBOX/calls")]"
    run "$cmd" fogtaskid=41 isdebug=yes
    [[ $CALLS -eq 1 && -z $(ids) ]] || sent="$sent [$name, debug: $(< "$SANDBOX/calls")]"
    echo "none|$GONE" > "$SANDBOX/plan"
    run "$cmd; echo WENT ON" fogtaskid=41
    [[ $RC -eq 1 && $CALLS -eq $calls && $REPORTS -eq 0 && $OUT != *"WENT ON"*
        && $OUT == *"FOG has another task for this computer now. $text If FOG has another task, it starts at the next network boot. The server answered: $GONE"* ]] \
        || gone="$gone [$name: rc=$RC calls=$CALLS reports=$REPORTS]"
    run "$cmd; echo WENT ON" fogtaskid=
    [[ $RC -eq 1 && $CALLS -eq $calls && $REPORTS -eq 1 && $OUT == *"$before"* ]] || old="$old [$name: rc=$RC calls=$CALLS reports=$REPORTS]"
done
note "12. every check-in, the end of a task and the blame send the task ID" "$sent"
note "13. each one stops when the task is gone, with no report" "$gone"
note "14. without a number each one fails as before" "$old"

# --- 15. the check-in of the firmware step of a multicast deploy -------------
STAGE='fwStageCheckIn; echo "ANSWER $?"'
err=""
echo '|##@GO' > "$SANDBOX/plan"
run "$STAGE" fogtaskid=41
[[ $CALLS -eq 1 && $(ids) == "taskid=41 " && $OUT == *"ANSWER 0" ]] || err="go: $(< "$SANDBOX/calls")"
echo "none|$GONE" > "$SANDBOX/plan"
run "$STAGE" fogtaskid=41
[[ $RC -eq 1 && $CALLS -eq 10 && $REPORTS -eq 0 && $OUT == *"So FOS stops, and it writes no firmware and no image."* && $OUT != *ANSWER* ]] \
    || err="$err gone: rc=$RC calls=$CALLS reports=$REPORTS"
run "$STAGE" fogtaskid=
[[ $RC -eq 0 && $CALLS -eq 10 && $OUT == *"ANSWER 1" ]] || err="$err gone, no number: rc=$RC calls=$CALLS"
# Firmware never stops a deploy: the check-in that follows decides.
{ echo '|busy'; echo "none|$GONE"; } > "$SANDBOX/plan"
run "$STAGE" fogtaskid=41
[[ $RC -eq 0 && $CALLS -eq 10 && $OUT == *"ANSWER 1" ]] || err="$err one other answer: rc=$RC calls=$CALLS"
note "15. the firmware step of a multicast deploy stops only when the task is gone" "$err"

# --- 16. a firmware result keeps its number ----------------------------------
echo '|##' > "$SANDBOX/plan"
err=""
for value in isdebug= isdebug=yes; do
    run "$FINISH" fogtaskid=41 fwOutcome=updated fwOutcomeText=x "$value"
    [[ $(grep -c '&taskid=41&firmware_result=updated&' "$SANDBOX/calls") -eq 1 && $(grep -o 'taskid=' "$SANDBOX/calls" | wc -l) -eq 1 ]] \
        || err="$err [$value: $(< "$SANDBOX/calls")]"
done
note "16. a firmware result has the task ID one time, also in a debug task" "$err"

# --- 17. a deploy that goes on into the firmware update ----------------------
# The server names the new task, or an older one names none. The number of the
# deploy must not go to the firmware task.
cat > "$STUBBIN/fog.fwupdate" <<'STUB'
#!/bin/bash
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
echo "FIRMWARE [${fogtaskid-}] mode=$mode"
STUB
chmod +x "$STUBBIN/fog.fwupdate"
# The lines have the form that hostinfo.php prints.
NEXT='fetchHostInfo() { for f in $ANSWERED; do echo "[[ -z \$${f%%=*} ]] && export ${f%%=*}='"'"'${f#*=}'"'"'"; done > "$SANDBOX/tmp/hinfo.txt"; }; : > "$SANDBOX/tmp/next.fog"; continueIntoFirmware'
err=""
CONTINUE="export fogtaskid='41'" run "$NEXT" "ANSWERED=osid=9"
[[ $OUT == *"FIRMWARE [] mode=fwupdate"* ]] || err="no number in the reply: $OUT"
CONTINUE="export fogtaskid='41'" run "$NEXT" "ANSWERED=osid=9 fogtaskid=42"
[[ $OUT == *"FIRMWARE [42] mode=fwupdate"* ]] || err="$err a number in the reply: $OUT"
note "17. the firmware update after a deploy never uses the number of the deploy" "$err"

# --- 18-19. the progress of a transfer ---------------------------------------
# The lines of fog.download and fog.upload that start the reporter run, with the
# shipped reporter. It posts at each poll here.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" -e 's#^minpostsecs=.*#minpostsecs=0#' -e 's#^keepalivesecs=.*#keepalivesecs=0#' \
    "$REPO_BIN/fog.statusreporter" > "$STUBBIN/fog.statusreporter"
printf '#!/bin/bash\nexec sleep 0.2\n' > "$STUBBIN/usleep"
chmod +x "$STUBBIN/fog.statusreporter" "$STUBBIN/usleep"
# progress <script> [name=value]...: until three posts, or for ten seconds
progress() {
    local script="$1"
    shift
    sed -n -e '/^export taskidpost=/p' -e '/^fog\.statusreporter /p' "$REPO_BIN/$script" > "$SANDBOX/start"
    run 'cp "$DOC" "$SANDBOX/tmp/partclone.json"; . "$SANDBOX/start"; pid=$!
        for ((i = 0; i < 100; i++)); do [[ $(wc -l < "$SANDBOX/calls") -lt 3 ]] || break; sleep 0.1; done
        kill -0 "$pid" 2>/dev/null && echo ALIVE; kill "$pid" 2>/dev/null' "$@" 2>&1
}
export DOC="$HERE/fixtures/partclone-json/capture-running.json"
sent="" refused=""
for script in fog.download fog.upload; do
    echo '|' > "$SANDBOX/plan"
    progress "$script" fogtaskid=41
    [[ $CALLS -ge 3 && $(ids) == "taskid=41 " && $(grep -vc '^progress.php .* taskid=41$' "$SANDBOX/calls") -eq 0 ]] \
        || sent="$sent [$script: $(head -n 1 "$SANDBOX/calls")]"
    for setting in fogtaskid= isdebug=yes; do
        progress "$script" fogtaskid=41 "$setting"
        [[ $CALLS -ge 3 && -z $(ids) ]] || sent="$sent [$script $setting: $(head -n 1 "$SANDBOX/calls")]"
    done
    echo "none|$GONE" > "$SANDBOX/plan"
    progress "$script" fogtaskid=41
    [[ $CALLS -ge 3 && $OUT == ALIVE && $REPORTS -eq 0 ]] || refused="$refused [$script: calls=$CALLS reports=$REPORTS out=$OUT]"
done
note "18. the progress of a deploy and a capture sends the task ID" "$sent"
note "19. a refused progress post stops nothing, and shows and reports nothing" "$refused"

# --- 20-23. the settings that FOS asks for again during the task --------------
# hostinfo.php can answer for another task of the host (fogproject#4587). A plan
# line goes to the key request and the next one to hostinfo.php.
KEY="|$(printf 'ab%.0s' {1..32})"
# asked: the taskid= and the type= of each hostinfo.php request, "-" for none
asked() {
    local call got=""
    while IFS= read -r call; do
        [[ $call == hostinfo.php* ]] || continue
        [[ $call == *"&taskid="* || $call == *"&type="* ]] || got+="- "
        [[ $call =~ \&taskid=([^\&\ ]*) ]] && got+="${BASH_REMATCH[1]} "
        [[ $call =~ \&type=([^\&\ ]*) ]] && got+="${BASH_REMATCH[1]} "
    done < "$SANDBOX/calls"
    echo "$got"
}
# The server that FOS asks: settings for the number $ACTIVE or for no number.
# fetchHostInfo() writes the reply with -o, which the double of curl does not do.
SERVER='curlReply() {
    local id=""
    [[ $* =~ \&taskid=([^\&\ ]*) ]] && id=${BASH_REMATCH[1]}
    if [[ -z $id || $id == "$ACTIVE" ]]; then
        printf "%s\n" "[[ -z \$mac ]] && export mac='"'02:46:00:00:33:88'"'" "[[ -z \$fogcontentuptoken ]] && export fogcontentuptoken='"''"'"
    else
        printf "%s" "$GONE"
    fi > "$SANDBOX/tmp/hinfo.txt"
}
fetchHostInfo() { echo "hostinfo.php $2" >> "$SANDBOX/calls"; curlReply "$2"; }
'
export GONE
err=""
echo "$KEY" > "$SANDBOX/plan"
for want in "41:41 " ":- " "4x:- "; do
    run "$SERVER"'contentRefetch' "fogtaskid=${want%%:*}" ACTIVE=41
    [[ $(asked) == "${want#*:}" ]] || err="$err [fogtaskid=${want%%:*}: $(asked)]"
done
run "$SERVER"'fwContentAdmission=1; contentRefetch' fogtaskid=41 ACTIVE=41
[[ $(asked) == "41 " ]] || err="$err [firmware: $(asked)]"
run "$SERVER"'contentRefetch; echo "rc=$?"' fogtaskid=41 ACTIVE=42
[[ $(asked) == "41 " && $OUT == *rc=3* ]] || err="$err [gone: $(asked) $OUT]"
# A debug task asks for a deploy, with or without a number.
for debug in isdebug=yes isdebug=Y mode=debug; do
    for id in 41 ""; do
        run "$SERVER"'contentRefetch' "fogtaskid=$id" ACTIVE=42 "$debug"
        [[ $(asked) == "down " ]] || err="$err [$debug fogtaskid=$id: $(asked)]"
    done
done
note "20. a new request for the content values names the task, and a refusal is no value" "$err"

AGAIN='echo sent > "$SANDBOX/tmp/fogcontentup.ended"; contentUpAskAgain; echo "went on"'
err=""
for debug in isdebug=yes isdebug=Y mode=debug; do
    for id in 41 ""; do
        run "$SERVER$AGAIN" "fogtaskid=$id" ACTIVE=42 "$debug"
        [[ $(asked) == "up " && $OUT == *"went on"* ]] || err="$err [$debug fogtaskid=$id: $(asked) $OUT]"
    done
done
for want in "41:41 " ":- "; do
    run "$SERVER$AGAIN" "fogtaskid=${want%%:*}" ACTIVE=41
    [[ $(asked) == "${want#*:}" && $OUT == *"went on"* ]] || err="$err [fogtaskid=${want%%:*}: $(asked) $OUT]"
done
note "21. a capture that starts again names the task, and a debug task asks for a capture" "$err"

err=""
STOP='handleError() { echo "STOP $1"; exit 1; }; '
run "$SERVER$STOP$AGAIN" fogtaskid=41 ACTIVE=42
[[ $(asked) == "41 " && $OUT == *"STOP FOG could not get new upload settings"*"the task is still active"* && $OUT != *"went on"* ]] || err="$(asked) $OUT"
# An answer with no settings, as from a proxy, in a debug task
run "$SERVER"'curlReply() { echo "Bad Gateway" > "$SANDBOX/tmp/hinfo.txt"; }; '"$STOP$AGAIN" fogtaskid=41 isdebug=yes
[[ $(asked) == "up " && $OUT == *"STOP FOG could not get new upload settings"* && $OUT != *"went on"* ]] || err="$err [debug: $(asked) $OUT]"
note "22. an answer with no settings stops the capture, with no second request" "$err"

run "$SERVER"'loadTaskInfo' fogtaskid=41 ACTIVE=41 taskinfo=1
err=""
[[ $(asked) == "- " ]] || err="$(asked)"
note "23. the first request of the boot has no number" "$err"

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
