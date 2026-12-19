#!/bin/bash
#
# Assertion harness for fog.statusreporter -- what actually reaches
# service/progress.php while a task is imaging.
#
#   tests/checks/status-reporting.sh   # run all cases, non-zero on failure
#
# fog.statusreporter is the only producer of imaging progress. partclone writes
# /tmp/status.fog whole on every UI tick (FOG's own partclone patch, see
# Buildroot/package/partclone/), this forwards it, and service/progress.php
# turns it into the percentage and the elapsed/remaining columns on the task
# list. Nothing else posts there.
#
# It treated that snapshot file as a stream, and three defects came out of that
# single misreading. Each case below drives one of them, because all three are
# invisible from the console -- the imaging screen looks identical whether the
# server is being told anything or not, which is how they survived.
#
#   Truncation. The reporter did `cat /dev/null > /tmp/status.fog` after every
#   read. partclone rewrites the file itself with fopen(..., "w"), so this
#   bought nothing, and a read landing between the truncation and the next tick
#   found it EMPTY and posted an empty status -- which the server then discarded
#   silently, because progress.php requires six @-separated fields and says
#   nothing when it does not get them. Case 3 pins that the file survives a
#   read; cases 5 and 6 pin that a payload the server would discard is not sent
#   at all.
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

export SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT

STATUSFILE="$SANDBOX/status.fog"
REPORTFILE="$SANDBOX/fogreport.vars"
RAWFILE="$SANDBOX/status.fog.raw"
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

# curl double. Records one line per argument and a terminator, so a case can
# count posts and read back exactly what was sent.
cat > "$STUBBIN/curl" <<'EOF'
#!/bin/bash
{
    printf '%s\n' "$@"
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

VALID1='108.53MB/min@00:01:23@00:04:17@12.50 GiB@44.20 GiB@ 28.28@47458910208'
VALID2='131.07MB/min@00:02:31@00:03:02@21.80 GiB@44.20 GiB@ 49.32@47458910208'

# A sandbox copy of the reporter with the /tmp path and the three timing
# constants rewritten. Everything else -- the loop, the guards, the curl line --
# is the shipped code.
#
# $1 minpostsecs  $2 keepalivesecs
buildReporter() {
    sed -e "s#^statusfile=.*#statusfile=\"$STATUSFILE\"#" \
        -e "s#^reportfile=.*#reportfile=\"$REPORTFILE\"#" \
        -e "s#^rawfile=.*#rawfile=\"$RAWFILE\"#" \
        -e "s#^minpostsecs=.*#minpostsecs=$1#" \
        -e "s#^keepalivesecs=.*#keepalivesecs=$2#" \
        "$REPORTER" > "$SANDBOX/fog.statusreporter"
}

REPORTER_PID=""
startReporter() {
    local mac="${1-00:11:22:33:44:55}"
    : > "$POSTLOG"
    PATH="$STUBBIN:$PATH" bash "$SANDBOX/fog.statusreporter" "$mac" "http://fog.example/fog/" &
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
printf '%s\n' "$VALID1" > "$STATUSFILE"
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

onfile=$(cat "$STATUSFILE")
[[ $onfile == "$VALID1" ]] \
    && note "3. the producer's file is not truncated by the read" "" \
    || note "3. the producer's file is not truncated by the read" "file now '$onfile'"

printf '%s\n' "$VALID2" > "$STATUSFILE"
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
# A partial line -- what a read that lands mid-write returns.
buildReporter 0 999
printf '108.53MB/min@00:01:23@00:04' > "$STATUSFILE"
startReporter
sleep 2
[[ $(postCount) -eq 0 ]] \
    && note "5. a short line the server would discard is not sent" "" \
    || note "5. a short line the server would discard is not sent" "posts=$(postCount)"
stopReporter

# ------------------------------------------------------------------ case 6
buildReporter 0 999
: > "$STATUSFILE"
startReporter
sleep 2
[[ $(postCount) -eq 0 ]] \
    && note "6. an empty producer file posts nothing" "" \
    || note "6. an empty producer file posts nothing" "posts=$(postCount)"
stopReporter

# ------------------------------------------------------------------ case 7
# Keepalive: the value has not changed, but the client is still alive and the
# server's log has to show it.
buildReporter 0 2
printf '%s\n' "$VALID1" > "$STATUSFILE"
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
printf '%s\n' "$VALID1" > "$STATUSFILE"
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
# The value of the fogreporttoken argument of the first post, or nothing.
postReportToken() {
    awk '/^fogreporttoken=/ { sub(/^fogreporttoken=/, ""); print; exit }
         /^--end--$/ { exit }' "$POSTLOG"
}
runWithTokenFile() {
    buildReporter 0 999
    printf '%s\n' "$VALID1" > "$STATUSFILE"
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
# POST /fos/v1/task/progress. With the partclone patch's number line and the
# report token, the numbers go to the route as JSON. A server older than the
# route answers 404, and the reporter posts the status line to progress.php
# from then on. With no token, or a number line that is not exactly the set,
# only the status line goes.
RAW='bytes_done=13421772800 bytes_total=47458910208 rate_bps=1808833 elapsed_s=83 remaining_s=257 percent=28.28'
WANT='{"mac":"00:11:22:33:44:55","fogreporttoken":"'"$TOKEN"'","bytes_done":13421772800,"bytes_total":47458910208,"rate_bps":1808833,"elapsed_s":83,"remaining_s":257,"percent":28.28,"partition_bytes":47458910208}'
# Posts to a URL ending in $1.
urlCount() {
    local n
    n=$(grep -c -- "$1\$" "$POSTLOG" 2>/dev/null)
    echo "${n:-0}"
}
# runRaw <code> <raw line> [notoken] [body] [url]: the status, the number line,
# any word to drop the report token, the body (default the route's ok), and
# the URL the request ends on (default the one asked).
OKBODY='{"status":"ok"}'
runRaw() {
    rm -f "$SANDBOX/fail"
    buildReporter 0 999
    printf '%s\n' "$VALID1" > "$STATUSFILE"
    printf '%s\n' "$2" > "$RAWFILE"
    printf '%s' "$1" > "$SANDBOX/code"
    printf '%s' "${4-$OKBODY}" > "$SANDBOX/body"
    if [[ -n $5 ]]; then printf '%s' "$5" > "$SANDBOX/url"; else rm -f "$SANDBOX/url"; fi
    printf "export fogreporttoken='%s'\n" "$TOKEN" > "$REPORTFILE"
    [[ -n $3 ]] && rm -f "$REPORTFILE"
}
runRaw 200 "$RAW"
startReporter
sleep 2
stopReporter
grep -qxF -- "$WANT" "$POSTLOG" \
    && note "11a. the numbers go to the route as JSON" "" \
    || note "11a. the numbers go to the route as JSON" "$(grep '^{' "$POSTLOG" | head -1)"
[[ $(urlCount 'fos/v1/task/progress') -ge 1 && $(urlCount 'service/progress.php') -eq 0 ]] \
    && note "11b. a stored post sends no status line" "" \
    || note "11b. a stored post sends no status line" "api=$(urlCount 'fos/v1/task/progress') legacy=$(urlCount 'service/progress.php')"

runRaw 404 "$RAW"
startReporter
sleep 2
printf '%s\n' "$VALID2" > "$STATUSFILE"
sleep 2
stopReporter
[[ $(urlCount 'fos/v1/task/progress') -eq 1 && $(urlCount 'service/progress.php') -ge 2 ]] \
    && note "11c. after a 404 the route is not asked again" "" \
    || note "11c. after a 404 the route is not asked again" "api=$(urlCount 'fos/v1/task/progress') legacy=$(urlCount 'service/progress.php')"

for spec in "no report token|$RAW|notoken" \
    "a missing field|${RAW/ elapsed_s=83/}|" \
    "a value that is not digits|${RAW/rate_bps=1808833/rate_bps=1e9}|" \
    "an unknown key|$RAW extra=1|"; do
    IFS='|' read -r what raw notoken <<< "$spec"
    runRaw 200 "$raw" "$notoken"
    startReporter
    sleep 2
    stopReporter
    [[ $(urlCount 'fos/v1/task/progress') -eq 0 && $(urlCount 'service/progress.php') -ge 1 ]] \
        && note "11d. $what sends only the status line" "" \
        || note "11d. $what sends only the status line" "api=$(urlCount 'fos/v1/task/progress') legacy=$(urlCount 'service/progress.php')"
done

# A server older than the route with the API off answers 308 to its login
# page, and -L ends there with a 200. That is not a stored post: the route is
# not asked again, and every tick posts the status line.
runRaw 200 "$RAW" "" '<html>login</html>' 'https://fog/fog/management/index.php'
startReporter
sleep 2
printf '%s\n' "$VALID2" > "$STATUSFILE"
sleep 2
stopReporter
[[ $(urlCount 'fos/v1/task/progress') -eq 1 && $(urlCount 'service/progress.php') -ge 2 ]] \
    && note "11e. a redirect to the login page is not a stored post" "" \
    || note "11e. a redirect to the login page is not a stored post" "api=$(urlCount 'fos/v1/task/progress') legacy=$(urlCount 'service/progress.php')"

# A 200 on the route with a body that does not say ok is not stored either.
runRaw 200 "$RAW" "" '{"status":"other"}'
startReporter
sleep 2
stopReporter
[[ $(urlCount 'fos/v1/task/progress') -ge 1 && $(urlCount 'service/progress.php') -ge 1 ]] \
    && note "11f. a 200 that does not say ok also sends the status line" "" \
    || note "11f. a 200 that does not say ok also sends the status line" "api=$(urlCount 'fos/v1/task/progress') legacy=$(urlCount 'service/progress.php')"

# No answer at all (a timeout) is not "no route": the route is asked again on
# the next tick, and that tick also posts the status line.
runRaw 200 "$RAW"
touch "$SANDBOX/fail"
startReporter
sleep 2
printf '%s\n' "$VALID2" > "$STATUSFILE"
sleep 2
stopReporter
[[ $(urlCount 'fos/v1/task/progress') -ge 2 && $(urlCount 'service/progress.php') -ge 2 ]] \
    && note "11g. no answer at all asks the route again" "" \
    || note "11g. no answer at all asks the route again" "api=$(urlCount 'fos/v1/task/progress') legacy=$(urlCount 'service/progress.php')"
rm -f "$SANDBOX/fail"

echo
echo "passed: $PASS, failed: $FAIL"
[[ $FAIL -eq 0 ]]
