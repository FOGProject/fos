#!/bin/bash
#
# Assertion harness for fog.statusreporter -- what actually reaches
# service/progress.php while a task is imaging.
#
#   tests/checks/status-reporting.sh   # run all cases, non-zero on failure
#
# fog.statusreporter is the only producer of imaging progress. partclone writes
# /tmp/partclone.json (--json-status) while it images, this turns it into the
# post, and the server turns that into the percentage and the elapsed/remaining
# columns on the task list. Nothing else posts there.
#
# The documents here are ones a real partclone 0.3.56 wrote, in
# fixtures/partclone-json/.
#
# It once treated the producer's snapshot file as a stream, and three defects
# came out of that single misreading. Each case below drives one of them,
# because all three are invisible from the console -- the imaging screen looks
# identical whether the server is being told anything or not, which is how they
# survived.
#
#   Truncation. The reporter emptied the file after every read. The producer
#   rewrites it itself, so this bought nothing, and a read landing between the
#   truncation and the next tick found it EMPTY and posted an empty status --
#   which the server then discarded silently. Case 3 pins that the file survives
#   a read; cases 5 and 6 pin that nothing is sent from a document that is not
#   whole or not usable.
#
#   Unconditional posting. A post went out every three seconds whether or not
#   the value had changed, and each one costs the server a host lookup, a task
#   load, an image load and a save. Multiplied by every client in a multicast.
#   Case 4 pins that an unchanged value is not re-sent; case 7 pins that it is
#   still re-sent eventually, because a client that has gone quiet and one that
#   has stalled have to be distinguishable in the server's log. That is not
#   hypothetical: forum topic 18247 is a deploy that ends 48 seconds after its
#   last progress post, and the gap is the whole diagnosis.
#
#   The `continue` that skipped the sleep. `[[ -z $mac ]] && continue` jumped
#   past the usleep at the bottom of the loop, so a task that reached it span at
#   100% CPU for its whole duration. funcs.sh recovers the MAC now
#   (fogproject#1767) so nothing reaches it, which is exactly why the shape has
#   to be pinned rather than left to be rediscovered: case 8 drives an empty MAC
#   and case 9 refuses a `continue` anywhere in the loop at all.
#
# Mechanism mirrors tests/checks/server-post-reporting.sh: a sandbox copy of the
# script with its hardcoded /tmp path rewritten, PATH-shadowed curl, dmidecode
# and usleep. The timing constants are rewritten per run so the assertions take
# seconds rather than the half-minute the shipped values would need; the loop
# itself is the shipped one, running for real.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_BIN="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin"
REPORTER="$REPO_BIN/fog.statusreporter"

[[ -f $REPORTER ]] || { echo "ERROR: cannot find fog.statusreporter under $REPO_BIN" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
export SANDBOX
trap 'rm -rf "$SANDBOX"' EXIT

JSONFILE="$SANDBOX/partclone.json"
FIXTURES="$HERE/fixtures/partclone-json"
REPORTFILE="$SANDBOX/fogreport.vars"
PHASEFILE="$SANDBOX/fog-transfer-phase"
POSTLOG="$SANDBOX/posts"
STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
# fog.curl is shipped code that sits between the call site and the curl double.
# Its TLS state is seeded "verified", so it adds no probe call of its own and
# runs plain curl. tests/checks/tls-trust.sh covers its modes.
sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" \
    "$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.curl" > "$STUBBIN/fog.curl"
chmod +x "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"

# curl double. Records one line per argument, one for the JSON body and one for
# the report token, which come on file descriptors, and a terminator. So a case
# can count posts and read back exactly what was sent.
cat > "$STUBBIN/curl" <<'EOF'
#!/bin/bash
{
    printf '%s\n' "$@"
    [[ " $* " == *" --data-binary @- "* ]] && printf '%s\n' "$(cat)"
    [[ " $* " == *" fogreporttoken@/dev/fd/3 "* ]] && printf 'fogreporttoken=%s\n' "$(cat /dev/fd/3)"
    printf -- '--end--\n'
} >> "$SANDBOX/posts"
# The answer to a call that asks with -w, as curl writes it: the body unless
# -o sends it elsewhere, then the -w text with %{http_code} and
# %{url_effective} filled in. Case 11 sets the body, the status and the URL
# the request ends on; with no files the server answers 404 on the URL asked,
# as one older than the route does. With a "fail" file the server never
# answers: curl writes status 000 on the URL asked and exits 28.
fmt=""; tofile=0; prev=""
for arg in "$@"; do
    [[ $prev == -w ]] && fmt=$arg
    [[ $arg == -o ]] && tofile=1
    prev=$arg
done
if [[ -n $fmt ]]; then
    code=$(cat "$SANDBOX/code" 2>/dev/null || printf 404)
    url=$(cat "$SANDBOX/url" 2>/dev/null || printf '%s' "${@: -1}")
    if [[ -e $SANDBOX/fail ]]; then
        code=000
        url=${@: -1}
    elif ((!tofile)); then
        cat "$SANDBOX/body" 2>/dev/null
    fi
    out=${fmt//'%{http_code}'/$code}
    printf '%b' "${out//'%{url_effective}'/$url}"
    [[ -e $SANDBOX/fail ]] && exit 28
fi
exit 0
EOF
chmod +x "$STUBBIN/curl"

printf '#!/bin/bash\nprintf "%%s" "44454C4C-4C00-1034-8044-C4C04F435431"\n' > "$STUBBIN/dmidecode"
chmod +x "$STUBBIN/dmidecode"

# usleep is not present on every developer machine, and the argument is
# microseconds. Whole seconds are enough: the shipped poll is one second.
cat > "$STUBBIN/usleep" <<'EOF'
#!/bin/bash
exec sleep "$(( ${1:-0} / 1000000 ))"
EOF
chmod +x "$STUBBIN/usleep"

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"; PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"; FAIL=$((FAIL + 1))
    fi
}

# A capture and a restore in progress, and the line FOG's partclone patch wrote
# for the same counters (fixtures/partclone-json/c-golden.txt).
DOC1="$FIXTURES/capture-running.json"
DOC2="$FIXTURES/restore-running.json"
VALID1='  2.96GB@00:00:03@00:00:08@141.00 MiB@8.000 GiB@ 26.58@8589934592.000000'
VALID2='  2.94GB@00:00:03@00:00:08@140.00 MiB@8.000 GiB@ 26.39@8589934592.000000'

# A sandbox copy of the reporter with the /tmp path and the three timing
# constants rewritten. Everything else -- the loop, the guards, the curl line --
# is the shipped code.
#
# $1 minpostsecs  $2 keepalivesecs
buildReporter() {
    sed -e "s#^jsonfile=.*#jsonfile=\"$JSONFILE\"#" \
        -e "s#^reportfile=.*#reportfile=\"$REPORTFILE\"#" \
        -e "s#^phasefile=.*#phasefile=\"$PHASEFILE\"#" \
        -e "s#^minpostsecs=.*#minpostsecs=$1#" \
        -e "s#^keepalivesecs=.*#keepalivesecs=$2#" \
        "$REPORTER" > "$SANDBOX/fog.statusreporter"
}

REPORTER_PID=""
startReporter() {
    local mac="${1-00:11:22:33:44:55}"
    : > "$POSTLOG"
    PATH="$STUBBIN:$PATH" bash "$SANDBOX/fog.statusreporter" "$mac" "http://fog.example/fog/" "" "${2:-}" &
    REPORTER_PID=$!
}
stopReporter() {
    [[ -n $REPORTER_PID ]] && kill "$REPORTER_PID" 2>/dev/null
    wait "$REPORTER_PID" 2>/dev/null
    REPORTER_PID=""
}

postCount() {
    # grep -c prints 0 and exits 1 on no match, so the count is read from the
    # substitution rather than from the exit status.
    local n
    n=$(grep -c -- '--end--' "$POSTLOG" 2>/dev/null)
    echo "${n:-0}"
}
# The decoded status of the Nth post.
postStatus() {
    local n="$1"
    awk -v want="$n" '
        /^status=/ { c++; if (c == want) { sub(/^status=/, ""); print; exit } }
    ' "$POSTLOG" | base64 -d 2>/dev/null
}

# ---------------------------------------------------------------- cases 1-4
# One run covering the normal life of a restore: a first value, a changed
# value, and a value that has not moved.
buildReporter 0 999
cp "$DOC1" "$JSONFILE"
startReporter
sleep 2

count=$(postCount)
[[ $count -ge 1 ]] \
    && note "1. a valid status line is posted" "" \
    || note "1. a valid status line is posted" "posts=$count"

got=$(postStatus 1)
[[ $got == "$VALID1" ]] \
    && note "2. the payload decodes to the producer's line" "" \
    || note "2. the payload decodes to the producer's line" "got '$got'"

cmp -s "$DOC1" "$JSONFILE" \
    && note "3. the producer's file is not truncated by the read" "" \
    || note "3. the producer's file is not truncated by the read" "the file changed"

cp "$DOC2" "$JSONFILE"
sleep 2
after_change=$(postCount)
got=$(postStatus "$after_change")
[[ $got == "$VALID2" ]] \
    && note "4a. a changed value is posted" "" \
    || note "4a. a changed value is posted" "last post was '$got'"

sleep 3
[[ $(postCount) -eq $after_change ]] \
    && note "4b. an unchanged value is not re-posted" "" \
    || note "4b. an unchanged value is not re-posted" "posts went $after_change -> $(postCount)"
stopReporter

# ------------------------------------------------------------------ case 5
# Half a document. partclone renames a whole one into place, so this is a
# broken file rather than a normal read.
buildReporter 0 999
head -c 400 "$DOC1" > "$JSONFILE"
startReporter
sleep 2
[[ $(postCount) -eq 0 ]] \
    && note "5. a partial document is not sent" "" \
    || note "5. a partial document is not sent" "posts=$(postCount)"
kill -0 "$REPORTER_PID" 2>/dev/null
alive=$?
cp "$DOC1" "$JSONFILE"
sleep 2
[[ $alive -eq 0 && $(postCount) -ge 1 ]] \
    && note "5b. the next whole document is sent" "" \
    || note "5b. the next whole document is sent" "alive=$alive posts=$(postCount)"
stopReporter

# ------------------------------------------------------------------ case 6
# Every other document that must send nothing, through the shipped
# readStatus(). "bitmap" is a real capture: partclone is still reading the
# filesystem, and its counters are not the partition's blocks.
eval "$(awk '/^readStatus\(\) \{/,/^}/' "$REPORTER")"
jsonfile="$JSONFILE"
# silent <name>: $JSONFILE holds the case.
silent() {
    status="unset"
    numbers="unset"
    declare -F readStatus >/dev/null && readStatus
    [[ -z $status && -z $numbers ]] \
        && note "6. $1 sends nothing" "" \
        || note "6. $1 sends nothing" "got '$status'"
}
rm -f "$JSONFILE"; silent "no file"
: > "$JSONFILE"; silent "an empty file"
printf '%s\n' "$VALID1" > "$JSONFILE"; silent "a file that is not JSON"
{ cat "$DOC1"; head -c 200 "$DOC1"; } > "$JSONFILE"; silent "a document with half of another after it"
cat "$DOC1" "$DOC1" > "$JSONFILE"; silent "two documents"
cp "$FIXTURES/capture-bitmap.json" "$JSONFILE"; silent "the bitmap state"
for spec in 'another schema version|s/"schema_version": 1/"schema_version": 2/' \
    'an unknown state|s/"running"/"paused"/' \
    'a number in quotes|s/"current_block": 36096/"current_block": "36096"/' \
    'a negative number|s/"current_block": 36096/"current_block": -1/' \
    'an exponent|s/"rate_bytes_per_sec": 49283072/"rate_bytes_per_sec": 4e30/' \
    'a fraction of a block|s/"current_block": 36096/"current_block": 36096.5/' \
    'a null|s/"elapsed_sec": 3/"elapsed_sec": null/' \
    'a missing value|/"remaining_sec"/d;s/"elapsed_sec": 3,/"elapsed_sec": 3/' \
    'shell text for a number|s/"current_block": 36096/"current_block": "$(touch PWNED)"/'; do
    sed "${spec#*|}" "$DOC1" > "$JSONFILE"
    if cmp -s "$DOC1" "$JSONFILE"; then
        note "6. ${spec%%|*} sends nothing" "the case did not change the document"
    else
        silent "${spec%%|*}"
    fi
done

# The last document of a partition. It goes out once as 100 per cent.
cp "$FIXTURES/capture-done.json" "$JSONFILE"
status=""
declare -F readStatus >/dev/null && readStatus
[[ $status == ' 33.38GB@00:00:01@00:00:00@6.129 GiB@8.000 GiB@100.00@8589934592.000000' ]] \
    && note "6b. a finished partition is sent as 100 per cent" "" \
    || note "6b. a finished partition is sent as 100 per cent" "got '$status'"
sed 's/"data_percent": 100.00/"data_percent": 100.40/' "$FIXTURES/capture-done.json" > "$JSONFILE"
status=""
declare -F readStatus >/dev/null && readStatus
[[ $status == *'@100.00@'* && $numbers == *'"percent":100.00'* ]] \
    && note "6c. the percentage is capped at 100.00" "" \
    || note "6c. the percentage is capped at 100.00" "got '$status'"

# ----------------------------------------------------------------- case 6d
# A reader that fails must not end the loop or write on the console: the
# console is partclone's screen.
for tool in jq awk; do
    buildReporter 0 999
    cp "$DOC1" "$JSONFILE"
    printf '#!/bin/bash\necho "%s is broken" >&2\necho junk\nexit 5\n' "$tool" > "$SANDBOX/broken-$tool"
    mkdir -p "$SANDBOX/broken"
    cp "$SANDBOX/broken-$tool" "$SANDBOX/broken/$tool"
    chmod +x "$SANDBOX/broken/$tool"
    : > "$POSTLOG"
    PATH="$SANDBOX/broken:$STUBBIN:$PATH" bash "$SANDBOX/fog.statusreporter" 00:11:22:33:44:55 \
        http://fog.example/fog/ > "$SANDBOX/console" 2>&1 &
    REPORTER_PID=$!
    sleep 2
    kill -0 "$REPORTER_PID" 2>/dev/null
    alive=$?
    stopReporter
    [[ $alive -eq 0 && $(postCount) -eq 0 && ! -s $SANDBOX/console ]] \
        && note "6d. a failing $tool sends nothing, quietly, and the loop goes on" "" \
        || note "6d. a failing $tool sends nothing, quietly, and the loop goes on" \
            "alive=$alive posts=$(postCount) console='$(head -c 200 "$SANDBOX/console")'"
    rm -rf "$SANDBOX/broken"
done

# ------------------------------------------------------------------ case 7
# Keepalive: the value has not changed, but the client is still alive and the
# server's log has to show it.
buildReporter 0 2
cp "$DOC1" "$JSONFILE"
startReporter
sleep 5
[[ $(postCount) -ge 2 ]] \
    && note "7. an unchanged value is re-posted on the keepalive interval" "" \
    || note "7. an unchanged value is re-posted on the keepalive interval" "posts=$(postCount)"
stopReporter

# ------------------------------------------------------------------ case 8
# No MAC: nothing is posted, and -- the part that matters -- the loop is still
# sleeping rather than spinning, so it is alive and has not burned a core.
buildReporter 0 999
cp "$DOC1" "$JSONFILE"
startReporter ""
sleep 2
nomac_posts=$(postCount)
alive=""
kill -0 "$REPORTER_PID" 2>/dev/null && alive=yes
# utime + stime + cutime + cstime, in clock ticks, from /proc rather than from
# `ps -o time=`. ps reports the shell's OWN cpu time, and a spinning loop spends
# nearly all of its time in the `tail` it forks each pass -- a child whose time
# lands in cutime/cstime. Measured against a deliberately reintroduced
# `continue`, ps showed 00:00:00 for a loop burning a core, so the assertion
# passed on the defect it exists to catch.
cputicks=$(awk '{print $14 + $15 + $16 + $17}' "/proc/$REPORTER_PID/stat" 2>/dev/null)
stopReporter
[[ $nomac_posts -eq 0 ]] \
    && note "8a. an empty MAC posts nothing" "" \
    || note "8a. an empty MAC posts nothing" "posts=$nomac_posts"
# 100 ticks is one second of cpu across a two second wait. A loop that sleeps
# spends a handful; a loop that spins spends everything it is given.
[[ $alive == yes && -n $cputicks && $cputicks -lt 100 ]] \
    && note "8b. an empty MAC does not spin the loop" "" \
    || note "8b. an empty MAC does not spin the loop" "alive='$alive' cputicks='$cputicks'"

# ------------------------------------------------------------------ case 9
# Source-level guards. The `continue` is the defect's shape rather than any one
# instance of it, and --max-time is what stops a wedged connection from holding
# the loop with nothing on screen.
loopbody=$(awk '/^while :; do/,/^done/' "$REPORTER")
grep -q '\bcontinue\b' <<< "$loopbody" \
    && note "9a. the poll loop contains no continue" "found one; it would skip the sleep" \
    || note "9a. the poll loop contains no continue" ""

grep -q -- '--max-time' "$REPORTER" \
    && note "9b. the post carries a timeout" "" \
    || note "9b. the post carries a timeout" "no --max-time"

grep -q -- '--data-urlencode "status=' "$REPORTER" \
    && note "9c. the status field is url-encoded" "" \
    || note "9c. the status field is url-encoded" "status is sent raw"

# ----------------------------------------------------------------- case 10
# The report token (fogproject#2549). progress.php records a capture's
# partition size only with it. It comes from the token file as text, never
# from the environment, and a file that is not exactly one valid line sends
# no field: the progress still goes.
TOKEN=a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90
# The value of the first fogreporttoken field sent to progress.php, or
# nothing. With a valid token the route is asked first; this server answers 404.
postReportToken() {
    awk '/^fogreporttoken=/ { sub(/^fogreporttoken=/, ""); print; exit }' "$POSTLOG"
}
runWithTokenFile() {
    buildReporter 0 999
    cp "$DOC1" "$JSONFILE"
    rm -f "$REPORTFILE"
    [[ -n $1 ]] && printf '%s' "$1" > "$REPORTFILE"
    fogreporttoken="$TOKEN" startReporter
    sleep 2
    stopReporter
}
runWithTokenFile "export fogreporttoken='$TOKEN'"$'\n'
got=$(postReportToken)
[[ $got == "$TOKEN" && $(postCount) -ge 1 ]] \
    && note "10a. a valid token file sends fogreporttoken" "" \
    || note "10a. a valid token file sends fogreporttoken" "got '$got'"
for spec in "no file|" "a malformed token|export fogreporttoken='xyz'" \
    "two lines|export fogreporttoken='$TOKEN'"$'\n'"export fogreporttoken='$TOKEN'"; do
    what=${spec%%|*}
    runWithTokenFile "${spec#*|}"
    got=$(postReportToken)
    [[ -z $got && $(postCount) -ge 1 ]] \
        && note "10b. $what sends progress without fogreporttoken" "" \
        || note "10b. $what sends progress without fogreporttoken" "token='$got' posts=$(postCount)"
done

# ----------------------------------------------------------------- case 11
# POST /fos/v1/task/progress. With the report token, the document's numbers go
# to the route as JSON. A server older than the route answers 404, and the
# reporter posts the status line to progress.php from then on. With no token,
# only the status line goes.
WANT='{"mac":"00:11:22:33:44:55","fogreporttoken":"'"$TOKEN"'","bytes_done":147849216,"bytes_total":8589934592,"rate_bps":49283072,"elapsed_s":3,"remaining_s":8,"percent":26.58,"partition_bytes":8589934592}'
# Posts to a URL ending in $1.
urlCount() {
    local n
    n=$(grep -c -- "$1\$" "$POSTLOG" 2>/dev/null)
    echo "${n:-0}"
}
# runApi <code> [notoken] [body] [url]: the status, any word to drop the report
# token, the body (default the route's ok), and the URL the request ends on
# (default the one asked).
OKBODY='{"status":"ok"}'
runApi() {
    rm -f "$SANDBOX/fail"
    buildReporter 0 999
    cp "$DOC1" "$JSONFILE"
    printf '%s' "$1" > "$SANDBOX/code"
    printf '%s' "${3-$OKBODY}" > "$SANDBOX/body"
    if [[ -n $4 ]]; then printf '%s' "$4" > "$SANDBOX/url"; else rm -f "$SANDBOX/url"; fi
    printf "export fogreporttoken='%s'\n" "$TOKEN" > "$REPORTFILE"
    [[ -n $2 ]] && rm -f "$REPORTFILE"
}
runApi 200
startReporter
sleep 2
stopReporter
grep -qxF -- "$WANT" "$POSTLOG" \
    && note "11a. the numbers go to the route as JSON" "" \
    || note "11a. the numbers go to the route as JSON" "got '$(grep '^{' "$POSTLOG" | head -1)'"
[[ $(urlCount 'fos/v1/task/progress') -ge 1 && $(urlCount 'service/progress.php') -eq 0 ]] \
    && note "11b. a stored post sends no status line" "" \
    || note "11b. a stored post sends no status line" "api=$(urlCount 'fos/v1/task/progress') legacy=$(urlCount 'service/progress.php')"

runApi 404
startReporter
sleep 2
cp "$DOC2" "$JSONFILE"
sleep 2
stopReporter
[[ $(urlCount 'fos/v1/task/progress') -eq 1 && $(urlCount 'service/progress.php') -ge 2 ]] \
    && note "11c. after a 404 the route is not asked again" "" \
    || note "11c. after a 404 the route is not asked again" "api=$(urlCount 'fos/v1/task/progress') legacy=$(urlCount 'service/progress.php')"

runApi 200 notoken
startReporter
sleep 2
stopReporter
[[ $(urlCount 'fos/v1/task/progress') -eq 0 && $(urlCount 'service/progress.php') -ge 1 ]] \
    && note "11d. no report token sends only the status line" "" \
    || note "11d. no report token sends only the status line" "api=$(urlCount 'fos/v1/task/progress') legacy=$(urlCount 'service/progress.php')"

# A server older than the route with the API off answers 308 to its login
# page, and -L ends there with a 200. That is not a stored post: the route is
# not asked again, and every tick posts the status line.
runApi 200 "" '<html>login</html>' 'https://fog/fog/management/index.php'
startReporter
sleep 2
cp "$DOC2" "$JSONFILE"
sleep 2
stopReporter
[[ $(urlCount 'fos/v1/task/progress') -eq 1 && $(urlCount 'service/progress.php') -ge 2 ]] \
    && note "11e. a redirect to the login page is not a stored post" "" \
    || note "11e. a redirect to the login page is not a stored post" "api=$(urlCount 'fos/v1/task/progress') legacy=$(urlCount 'service/progress.php')"

# A 200 on the route with a body that does not say ok is not stored either.
runApi 200 "" '{"status":"other"}'
startReporter
sleep 2
stopReporter
[[ $(urlCount 'fos/v1/task/progress') -ge 1 && $(urlCount 'service/progress.php') -ge 1 ]] \
    && note "11f. a 200 that does not say ok also sends the status line" "" \
    || note "11f. a 200 that does not say ok also sends the status line" "api=$(urlCount 'fos/v1/task/progress') legacy=$(urlCount 'service/progress.php')"

# No answer at all (a timeout) is not "no route": the route is asked again on
# the next tick, and that tick also posts the status line.
runApi 200
touch "$SANDBOX/fail"
startReporter
for ((waited=0; waited<12 && $(urlCount 'service/progress.php')<1; waited++)); do
    sleep 1
done
cp "$DOC2" "$JSONFILE"
for ((waited=0; waited<12 && $(urlCount 'service/progress.php')<2; waited++)); do
    sleep 1
done
stopReporter
[[ $(urlCount 'fos/v1/task/progress') -ge 2 && $(urlCount 'service/progress.php') -ge 2 ]] \
    && note "11g. no answer at all asks the route again" "" \
    || note "11g. no answer at all asks the route again" "api=$(urlCount 'fos/v1/task/progress') legacy=$(urlCount 'service/progress.php')"
rm -f "$SANDBOX/fail"

# A negotiated attempt reports phase boundaries on the authenticated route.
# Losing that route does not send an unordered legacy sample for the attempt.
runApi 200
ATTEMPT=12345678123456781234567812345678
rm -f "$JSONFILE" "$PHASEFILE"
startReporter "00:11:22:33:44:55" "$ATTEMPT"
sleep 2
[[ $(postCount) -eq 0 ]] && note "12a. preparation is silent" "" || note "12a. preparation is silent" "posted"
printf '1 running\n' > "$PHASEFILE"
sleep 2
cp "$DOC1" "$JSONFILE"
sleep 2
touch "$SANDBOX/fail"
cp "$DOC2" "$JSONFILE"
sleep 2
rm -f "$SANDBOX/fail"
printf '1 ended\n' > "$PHASEFILE"
sleep 2
rm -f "$JSONFILE"
printf '2 running\n' > "$PHASEFILE"
sleep 2
cp "$DOC2" "$JSONFILE"
sleep 2
stopReporter
if grep '^{' "$POSTLOG" | jq -es --arg attempt "$ATTEMPT" '
    all(.[]; .transfer.attempt == $attempt) and
    (map(.transfer.sequence) as $seq | $seq == ($seq | unique)) and
    any(.[]; .transfer.segment == 1 and (.transfer.ended | not) and (.bytes_done == null)) and
    any(.[]; .transfer.segment == 1 and .bytes_done == 147849216) and
    any(.[]; .transfer.segment == 1 and .transfer.ended and (.bytes_done == null)) and
    any(.[]; .transfer.segment == 2 and .bytes_done > 0)
' >/dev/null && [[ $(urlCount 'service/progress.php') -eq 0 ]]; then
    note "12b. phase-only and measured reports keep attempt, partition and sequence through an outage" ""
else
    note "12b. phase-only and measured reports keep attempt, partition and sequence through an outage" "incorrect wire records"
fi

echo
echo "passed: $PASS, failed: $FAIL"
[[ $FAIL -eq 0 ]]
