#!/bin/bash
#
# Assertion harness for the Firmware Inventory task (fogproject#2457).
#
#   tests/checks/firmware-inventory.sh   # run all cases, exit non-zero on any failure
#
# Drives the whole of bin/fog.firmware with the real funcs.sh (so the real
# callServer and fog.curl run). fwupdtool, timeout, curl, usleep and dmidecode
# are doubles on PATH; jq and base64 are the real ones. The curl double answers
# by URL and records every call, so a case can read what the server would have
# received. The /tmp paths in the script and in funcs.sh (firmwareScanPost),
# and the script's two sourced paths, are rewritten into the sandbox, so a run
# never touches the real /tmp.
#
# The fixture under fixtures/firmware-inventory is the shape fwupdtool 2.0.4
# writes for `get-devices --json` ({"Devices":[...]}, fu-tool.c
# fu_util_get_devices_as_json). One name in it is non-ASCII and holds the bytes
# that make base64 print "+" and "/", which a form body must percent-encode.
#
# Red-proof hook: FIRMWARE_SCRIPT points a case at a modified copy of
# fog.firmware.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
FW="${FIRMWARE_SCRIPT:-$OVERLAY/bin/fog.firmware}"

[[ -f $REPO_LIB/funcs.sh && -f $FW ]] || { echo "ERROR: cannot find funcs.sh or fog.firmware" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

FIX="$SANDBOX/fx"
mkdir -p "$FIX" "$SANDBOX/tmp"
cp "$HERE"/fixtures/firmware-inventory/*.json "$FIX/"
echo '{"Devices":[]}' > "$FIX/empty.json"
echo '{}' > "$FIX/nodevices.json"
echo 'No hardware detected with firmware update capability' > "$FIX/text.txt"
# What fwupd 2.0.4 really printed on stdout in a QEMU lab boot: a notice line
# before the JSON, on a machine without UEFI capsule support (#2457 lab run).
{
    echo 'See https://github.com/fwupd/fwupd/wiki/PluginFlag:capsules-unsupported for more information.'
    cat "$FIX/devices.json"
} > "$FIX/leadingline.txt"

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
cp "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/ipv6-funcs.sh"
# The scan and the post are firmwareScanPost() in funcs.sh, so its /tmp files
# move into the sandbox too. The /tmp rule goes first: the sandbox itself lives
# under /tmp.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
# What a task needs from the machine: no screen, no key press.
cat >> "$SANDBOX/funcs.sh" <<'EOF'
clearScreen() { :; }
displayBanner() { :; }
debugPause() { :; }
resultPause() { :; }
dots() { printf '%s... ' "$*"; }
EOF
# The /tmp rule goes first: the sandbox itself lives under /tmp.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs.sh#" \
    -e "s#^    \. /usr/share/fog/lib/fwupd-funcs\.sh#    . $SANDBOX/fwupd-funcs.sh#" \
    -e "s#^\. /bin/fog\.nonimgcomplete#. $SANDBOX/nonimgcomplete.sh#" \
    "$FW" > "$SANDBOX/fog.firmware"
echo 'echo "COMPLETE" >> "$SANDBOX/complete.marker"' > "$SANDBOX/nonimgcomplete.sh"
cat > "$SANDBOX/fwupd-funcs.sh" <<'EOF'
fwLoadMetadata() {
    fwMetaWhy="the metadata could not be verified"
    fwCatalogHash=$(printf '%064d' 1)
    FWUPD_UEFI_ESP_PATH="$SANDBOX/unmounted-esp"
    [[ $FAKE_META == verified ]]
}
jqrelease='def fogrel: {Version, Url: .Locations[0], Sha: .Checksum[0]};'
EOF

STUBBIN="$SANDBOX/bin"
FWBIN="$SANDBOX/fwbin"
MINBIN="$SANDBOX/minbin"
mkdir -p "$STUBBIN" "$FWBIN" "$MINBIN"
sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" "$OVERLAY/bin/fog.curl" > "$STUBBIN/fog.curl"
chmod +x "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"

# curl: one line per call in curl.log, "<url> <data>". FAKE_FWPOST picks the
# answer of service/firmware.php: ok (##), bad (200 and another body), 404.
# Pre_Stage1 always sends the go.
cat > "$STUBBIN/curl" <<'EOF'
#!/bin/bash
data="" url="" prev=""
for a in "$@"; do
    [[ $prev == --data ]] && data="$a"
    [[ $prev == --data-binary && $a == @- ]] && data=$(cat)
    prev="$a"
    url="$a"
done
echo "$url $data" >> "$SANDBOX/curl.log"
echo "${*//$'\n'/ }" >> "$SANDBOX/curl.args"
body="##" code=200
case $url in
    *Pre_Stage1.php) body="##@GO" ;;
    *service/firmware.php)
        case ${FAKE_FWPOST:-ok} in
            observed) body="##@OBSERVED" ;;
            bad) body="NOPE" ;;
            404) body="Not Found" code=404 ;;
        esac ;;
esac
printf '%s\n\n%s' "$body" "$code"
EOF
chmod +x "$STUBBIN/curl"

# fwupdtool: records its arguments, writes FAKE_FW_ERR to stderr and the file
# FAKE_FW_OUT to stdout, and exits FAKE_FW_RC.
cat > "$FWBIN/fwupdtool" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/fwupdtool.calls"
[[ -n $FAKE_FW_ERR ]] && echo "$FAKE_FW_ERR" >&2
[[ -n $FAKE_FW_OUT ]] && cat "$FIX/$FAKE_FW_OUT"
exit "${FAKE_FW_RC:-0}"
EOF
chmod +x "$FWBIN/fwupdtool"

# timeout: records its arguments, runs the command after the number of seconds,
# or gives up with 124 like the real one when FAKE_TIMEOUT is set.
cat > "$STUBBIN/timeout" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/timeout.calls"
[[ -n $FAKE_TIMEOUT ]] && exit 124
shift
exec "$@"
EOF
chmod +x "$STUBBIN/timeout"

printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/usleep"
printf '#!/bin/bash\necho 4c4c4544-0044-0000-8000-000000000000\n' > "$STUBBIN/dmidecode"
chmod +x "$STUBBIN/usleep" "$STUBBIN/dmidecode"

# A PATH with no fwupdtool on it, whatever this machine has installed: the
# tools the task and funcs.sh use, linked in one by one.
for t in bash sh jq base64 tail tr cat sed grep head cut date env dirname basename mktemp rm mkdir sleep awk gawk wc sort uniq printf cp mv ls id; do
    p=$(command -v "$t" 2>/dev/null) && [[ -x $p ]] && ln -sf "$p" "$MINBIN/$t"
done

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"
        FAIL=$((FAIL + 1))
        echo "      out: $(tr '\n' '|' <<< "$OUT" | cut -c1-600)"
    fi
}

reset() {
    rm -f "$SANDBOX"/curl.log "$SANDBOX"/curl.args "$SANDBOX"/fwupdtool.calls "$SANDBOX"/timeout.calls \
          "$SANDBOX"/complete.marker "$SANDBOX"/tmp/*
    FAKE_FW_OUT="" FAKE_FW_RC="" FAKE_FW_ERR="" FAKE_TIMEOUT="" FAKE_FWPOST=ok NOFW=""
    fwmaintenance="" fogtoken="" FAKE_META=""
}

# run_fw : runs the task in a subshell with the doubles on PATH and the FOS
# variables a task has. OUT is its output. NOFW=1 leaves fwupdtool off PATH.
run_fw() {
    OUT="$(
        set +u
        if [[ -n $NOFW ]]; then
            export PATH="$STUBBIN:$MINBIN"
        else
            export PATH="$FWBIN:$STUBBIN:$PATH"
        fi
        export SANDBOX FIX FAKE_FW_OUT FAKE_FW_RC FAKE_FW_ERR FAKE_TIMEOUT FAKE_FWPOST
        export fwmaintenance fogtoken FAKE_META
        export web="http://fog.example/fog/" mac="02:00:00:00:0E:11" isdebug=""
        # No stdin: the task waits for a key press at the end.
        bash "$SANDBOX/fog.firmware" < /dev/null
    )" 2>&1
}

fwposts() { local n; n=$(grep -cF 'service/firmware.php' "$SANDBOX/curl.log" 2>/dev/null); echo "${n:-0}"; }
completed() { [[ -f $SANDBOX/complete.marker ]]; }
# Every case ends the same way: the task completes, whatever the scan did.
needs_complete() { completed || echo "the task did not call nonimgcomplete"; }

# 1. No fwupdtool in the init: one skip line, no POST, the task still completes.
reset
NOFW=1
run_fw
why=""
[[ $OUT == *"Collecting firmware inventory... Skipped"* ]] || why="no Skipped"
[[ $OUT == *"No firmware inventory: this FOS build has no fwupdtool"* ]] || why="${why:+$why; }no reason line"
[[ $(fwposts) -eq 0 ]] || why="${why:+$why; }posted"
why="${why:+$why; }$(needs_complete)"
note "no fwupdtool on PATH: Skipped with the reason, no POST, the task completes" "${why%; }"

# 2. fwupdtool does not finish: timeout exits 124.
reset
FAKE_TIMEOUT=1
run_fw
why=""
[[ $OUT == *"Skipped"* && $OUT == *"No firmware inventory: fwupdtool did not finish in 90 seconds"* ]] || why="no timeout reason"
[[ $(fwposts) -eq 0 ]] || why="${why:+$why; }posted"
why="${why:+$why; }$(needs_complete)"
note "timeout (exit 124): Skipped with the reason, no POST, the task completes" "${why%; }"

# 3. fwupdtool fails: its last stderr line is the reason.
reset
FAKE_FW_RC=3 FAKE_FW_ERR=$'first line\nFailed to load: no plugins'
run_fw
why=""
[[ $OUT == *"Skipped"* && $OUT == *"fwupdtool exited with status 3: Failed to load: no plugins"* ]] || why="no status and stderr reason"
[[ $OUT != *"first line"* ]] || why="${why:+$why; }printed more than the last stderr line"
[[ $(fwposts) -eq 0 ]] || why="${why:+$why; }posted"
why="${why:+$why; }$(needs_complete)"
note "non-zero exit: Skipped with the status and the last stderr line, no POST, the task completes" "${why%; }"

# 4. Output that is not a device list: text, and JSON with no Devices array.
for f in text.txt nodevices.json; do
    reset
    FAKE_FW_OUT=$f
    run_fw
    why=""
    [[ $OUT == *"Skipped"* && $OUT == *"No firmware inventory: fwupdtool did not return a device list"* ]] || why="no reason"
    [[ $(fwposts) -eq 0 ]] || why="${why:+$why; }posted"
    why="${why:+$why; }$(needs_complete)"
    note "unusable output ($f): Skipped with the reason, no POST, the task completes" "${why%; }"
done

# 5. A host with no device: the empty list is a result, so it posts.
reset
FAKE_FW_OUT=empty.json
run_fw
why=""
[[ $OUT == *"No device reported firmware."* ]] || why="no no-device line"
[[ $(fwposts) -eq 1 ]] || why="${why:+$why; }posts: $(fwposts)"
[[ $OUT == *"Sending firmware inventory... Done"* ]] || why="${why:+$why; }no Done"
why="${why:+$why; }$(needs_complete)"
note "empty Devices list: prints the no-device line, posts once, the task completes" "${why%; }"

# 6. A normal run: the scan flags, the summary, and the POST.
reset
FAKE_FW_OUT=devices.json
run_fw
why=""
[[ $(cat "$SANDBOX/fwupdtool.calls") == "get-devices --json" ]] || why="fwupdtool called with '$(cat "$SANDBOX/fwupdtool.calls" 2>/dev/null)'"
[[ $(cat "$SANDBOX/timeout.calls") == "90 fwupdtool get-devices --json" ]] || why="${why:+$why; }timeout called with '$(cat "$SANDBOX/timeout.calls" 2>/dev/null)'"
[[ $OUT == *"System Firmware"*"1.2.3"* ]] || why="${why:+$why; }no System Firmware line"
[[ $OUT == *"KXG60ZNV512G NVMe KIOXIA 512GB"*"AGGA4102"* ]] || why="${why:+$why; }no NVMe line"
[[ $OUT == *"no version"* ]] || why="${why:+$why; }a device with no Version is not shown as 'no version'"
# The fixture has five devices; three have both a Name and a DeviceId. One
# has a Name and no DeviceId, and one has neither, so a filter on only one of
# the two fields lists four or five. A summary line is indented three spaces
# and is not part of the box.
devlines=$(grep -c '^   [^+| ]' <<< "$OUT")
[[ $devlines -eq 3 ]] || why="${why:+$why; }$devlines device lines, want 3 (a device with no Name or DeviceId is listed)"
[[ $OUT == *"Sending firmware inventory... Done"* ]] || why="${why:+$why; }no Done"
why="${why:+$why; }$(needs_complete)"
note "normal run: scan flags, one line per device, Done" "${why%; }"

# 7. What the server receives. The data argument is "@<file>", never the body.
post="$SANDBOX/tmp/fog.firmware.post"
line=$(grep -F 'service/firmware.php' "$SANDBOX/curl.log")
why=""
[[ $(fwposts) -eq 1 ]] || why="posts: $(fwposts)"
[[ $line == "http://fog.example/fog/service/firmware.php @$post" ]] || why="${why:+$why; }curl got '$line'"
[[ -f $post ]] || why="${why:+$why; }no post file"
[[ $(stat -c %a "$post") == 600 ]] || why="${why:+$why; }others can read the post file, and it holds a token"
[[ $(tr -cd '\n' < "$post" | wc -c) -eq 0 ]] || why="${why:+$why; }the post file holds a newline"
body=$(cat "$post")
[[ $body == mac=02%3A00%3A00%3A00%3A0E%3A11\&firmware=* ]] || why="${why:+$why; }body starts '${body:0:40}'"
[[ ${body#*firmware=} != *[+/=\ ]* ]] || why="${why:+$why; }the firmware value holds an unencoded + / = or space"
note "POST data is @file, the file is one line, and it holds only encoded characters" "$why"

# 8. Decoding it gives the compact device list, byte for byte.
enc=${body#*firmware=}
dec=$(printf '%b' "${enc//%/\\x}" | base64 -d 2>/dev/null)
want=$(jq -c . < "$FIX/devices.json")
why=""
[[ $dec == "$want" ]] || why="decoded '${dec:0:80}'"
[[ $enc == *%2B* || $enc == *%2F* ]] || why="${why:+$why; }the fixture does not exercise + or /"
note "the body decodes (urldecode, base64 -d) to the compact JSON, byte for byte" "$why"

# 8b. The report token from hostinfo.php rides on the post, after the
# firmware value (fogproject#2549). The cases above have no token file, so
# they post without the field, as to an older server.
reset
FAKE_FW_OUT=devices.json
REPORT_TOKEN=$(printf 'c3%.0s' {1..32})
printf "export fogreporttoken='%s'\n" "$REPORT_TOKEN" > "$SANDBOX/tmp/fogreport.vars"
run_fw
body=$(cat "$post" 2>/dev/null)
enc=${body#*firmware=}
enc=${enc%&fogreporttoken=*}
why=""
[[ $body == mac=02%3A00%3A00%3A00%3A0E%3A11\&firmware=*\&fogreporttoken=$REPORT_TOKEN ]] || why="body ends '${body: -80}'"
[[ $(printf '%b' "${enc//%/\\x}" | base64 -d 2>/dev/null) == "$want" ]] || why="${why:+$why; }the firmware value no longer decodes"
note "the post carries the report token after the firmware value" "$why"

# 9. A server that answers anything but ## did not record it.
reset
FAKE_FW_OUT=devices.json FAKE_FWPOST=bad
run_fw
why=""
[[ $OUT == *"Sending firmware inventory... Skipped"* ]] || why="no Skipped"
[[ $OUT == *'The server did not record the firmware inventory: the reply was "NOPE"'* ]] || why="${why:+$why; }no reply line"
[[ $(fwposts) -eq 1 ]] || why="${why:+$why; }retried: $(fwposts) posts"
why="${why:+$why; }$(needs_complete)"
note "a reply other than ##: Skipped with the reply, one attempt, the task completes" "${why%; }"

# 10. A server without service/firmware.php: callServer fails with a reason.
reset
FAKE_FW_OUT=devices.json FAKE_FWPOST=404
run_fw
why=""
[[ $OUT == *"Sending firmware inventory... Skipped"* ]] || why="no Skipped"
[[ $OUT == *"The server did not record the firmware inventory: HTTP 404 from http://fog.example/fog/service/firmware.php"* ]] || why="${why:+$why; }no 404 reason"
[[ $(fwposts) -eq 1 ]] || why="${why:+$why; }retried: $(fwposts) posts"
why="${why:+$why; }$(needs_complete)"
note "404 (an older server): Skipped with the HTTP reason, one attempt, the task completes" "${why%; }"

# 11. bin/fog dispatches mode=firmware to an executable fog.firmware.
why=""
grep -A1 -E '^\s+firmware\)' "$OVERLAY/bin/fog" | grep -q 'fog.firmware' || why="bin/fog has no firmware arm"
[[ -x $OVERLAY/bin/fog.firmware ]] || why="${why:+$why; }fog.firmware is not executable"
note "bin/fog dispatches mode=firmware to an executable fog.firmware" "$why"

# A notice line on stdout before the JSON, as fwupd 2.0.4 prints it on a
# machine without capsule support. The scan still reads the device list, and
# the server gets the same compact JSON as from clean output.
reset
FAKE_FW_OUT=leadingline.txt
run_fw
why=""
[[ $OUT == *"Collecting firmware inventory... Done"* ]] || why="the scan did not report Done"
[[ $OUT == *"System Firmware"*"1.2.3"* ]] || why="${why:+$why; }no System Firmware line"
post="$SANDBOX/tmp/fog.firmware.post"
enc=$(cat "$post" 2>/dev/null); enc=${enc#*firmware=}
dec=$(printf '%b' "${enc//%/\\x}" | base64 -d 2>/dev/null)
[[ $dec == "$(jq -c . < "$FIX/devices.json")" ]] || why="${why:+$why; }the posted JSON differs from the clean device list"
why="${why:+$why; }$(needs_complete)"
note "a notice line before the JSON on stdout: scan Done, same JSON posted" "${why%; }"

PROOF=$(printf 'd%.0s' {1..64})
for metadata in verified unavailable; do
    reset
    FAKE_FW_OUT=devices.json fwmaintenance=availability fogtoken=$PROOF FAKE_META=$metadata
    run_fw
    why=""
    grep -q "Pre_Stage1.php .*&fogtoken=$PROOF" "$SANDBOX/curl.log" || why="proof missing at check-in"
    grep -q "&fogtoken=$PROOF&maintenance_status=metadata-$metadata" "$SANDBOX/tmp/fog.firmware.post" ||
        why="${why:+$why; }missing proof or metadata outcome in report"
    [[ $(cat "$SANDBOX/fwupdtool.calls") == "get-devices --json" ]] || why="${why:+$why; }called more than the scanner"
    # The proof is in no argument list, and no request follows a redirect.
    grep -q "$PROOF" "$SANDBOX/curl.args" && why="${why:+$why; }the proof is in the arguments of curl"
    grep -v 'service/' "$SANDBOX/curl.args" | grep -q . && why="${why:+$why; }an unexpected request"
    grep -qE -- '(^| )(-[a-zA-Z]*L[a-zA-Z]*|--location)( |$)' "$SANDBOX/curl.args" && why="${why:+$why; }a request follows redirects"
    why="${why:+$why; }$(needs_complete)"
    note "temporary availability with $metadata metadata reports through Inventory" "${why%; }"
done

# A negotiated registered Inventory sends explicit discovery evidence. The
# tests exercise the task entry point and keep the system firmware conservative.
for metadata in verified unavailable; do
    reset
    FAKE_FW_OUT=covered.json FAKE_META=$metadata
    jq '.Devices[0].Releases = [{Version:"1.2.3", Flags: []}]' "$FIX/devices.json" > "$FIX/covered.json"
    printf "export fogfirmwarev1='1'\nexport fogtaskid='42'\n" > "$SANDBOX/tmp/hinfo.continue"
    printf "export fogreporttoken='%s'\n" "$REPORT_TOKEN" > "$SANDBOX/tmp/fogreport.vars"
    run_fw
    body=$(cat "$post" 2>/dev/null)
    enc=${body#*firmware=}
    enc=${enc%%&*}
    dec=$(printf '%b' "${enc//%/\\x}" | base64 -d 2>/dev/null)
    why=""
    [[ $body == *"&fogreporttoken=$REPORT_TOKEN&taskid=42" ]] || why="report not bound to Inventory task"
    if [[ $metadata == verified ]]; then
        jq -e '.Discovery.result == "success" and (.Discovery.hash | length == 64)
            and .Devices[0].FogCoverage == false' <<< "$dec" >/dev/null ||
            why="${why:+$why; }missing discovery evidence or unsafe system firmware coverage"
    else
        jq -e '.Discovery.result == "failed" and .Devices[0].Version == "1.2.3"' <<< "$dec" >/dev/null ||
            why="${why:+$why; }failed discovery lost the installed version"
    fi
    [[ $(cat "$SANDBOX/fwupdtool.calls") == "get-devices --json" ]] || why="${why:+$why; }called more than the scanner"
    why="${why:+$why; }$(needs_complete)"
    note "registered Inventory with $metadata metadata reports evidence and completes" "${why%; }"
done

# Final deployment observation uses the same scan and report credential.
# An advisory acknowledgment from an older server cannot acknowledge it.
jq '.Devices[0].Releases = [{Version:"offered"}]' "$FIX/devices.json" > "$FIX/with-releases.json"
run_final() {
    OUT="$(
        export PATH="$FWBIN:$STUBBIN:$PATH"
        export SANDBOX FIX FAKE_FW_OUT FAKE_FW_RC FAKE_FW_ERR FAKE_TIMEOUT FAKE_FWPOST
        export web="http://fog.example/fog/" mac="02:00:00:00:0E:11" isdebug=""
        . "$SANDBOX/funcs.sh"
        serverReason="left by an earlier call"
        if firmwareVerificationPost; then
            echo 'verification=observed'
        else
            echo 'verification=failed'
            # As bin/fog.download words its error.
            echo "why=${serverReason:-${fwScanWhy:-verification failed}}"
        fi
    )" 2>&1
}
reset
FAKE_FW_OUT=with-releases.json FAKE_FWPOST=observed
printf "export fogreporttoken='%s'\n" "$REPORT_TOKEN" > "$SANDBOX/tmp/fogreport.vars"
run_final
why=""
body=$(cat "$post" 2>/dev/null)
[[ $OUT == *"verification=observed"* && $(fwposts) -eq 1 ]] || why="no successful final post"
[[ $body == *"&fogreporttoken=$REPORT_TOKEN&firmware_verification=final" ]] || why="${why:+$why; }missing credential or final marker"
enc=${body#*firmware=}
enc=${enc%%&*}
dec=$(printf '%b' "${enc//%/\\x}" | base64 -d 2>/dev/null)
[[ $dec == "$(jq -c . < "$FIX/devices.json")" ]] || why="${why:+$why; }the final post did not preserve the devices without offers"
note "final report carries the current token and device list without offers" "$why"

reset
FAKE_FW_OUT=devices.json FAKE_FWPOST=ok
run_final
why=""
[[ $OUT == *"verification=failed"* && $(fwposts) -eq 1 ]] || why="the advisory ACK should not confirm the final report"
[[ $OUT == *"why=the server's reply was \"##\""* ]] || why="${why:+$why; }the error does not name the reply: $OUT"
note "an older Core's advisory reply does not confirm the final report" "$why"

reset
FAKE_FW_OUT=empty.json FAKE_FWPOST=observed
run_final
why=""
[[ $OUT == *"verification=failed"* && $(fwposts) -eq 0 ]] || why="the empty scan must not post final evidence"
[[ $OUT == *"why=fwupd found no device with firmware"* ]] || why="${why:+$why; }the error does not name the empty scan: $OUT"
note "an empty scan supplies no final observation" "$why"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
exit 0
