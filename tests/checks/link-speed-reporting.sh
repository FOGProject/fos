#!/bin/bash
#
# Assertion harness for the NIC link speed that fog.statusreporter adds to each
# progress post (fogproject#2391).
#
#   tests/checks/link-speed-reporting.sh   # run all cases, non-zero on failure
#
# The server stores the link speed with the task so a slow imaging rate can be
# told apart from a slow link. FOS sends it as an optional eighth @-field on the
# status line. Three things have to hold:
#
#   * a known speed (read from /sys/class/net/<iface>/speed, the interface
#     found by its MAC, case-insensitive) is appended to a seven-field line;
#   * an unknown speed (-1, empty, not a number, no matching interface) sends
#     the line unchanged;
#   * a line that is not exactly seven fields is never altered, speed or not.
#
# Mechanism mirrors tests/checks/status-reporting.sh: a sandbox copy of the
# shipped reporter with its /tmp path and sysfs root rewritten, a PATH-shadowed
# curl behind the real fog.curl, and the shipped loop running for real.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_BIN="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin"
REPORTER="$REPO_BIN/fog.statusreporter"

[[ -f $REPORTER ]] || { echo "ERROR: cannot find fog.statusreporter under $REPO_BIN" >&2; exit 2; }

export SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT

STATUSFILE="$SANDBOX/status.fog"
POSTLOG="$SANDBOX/posts"
NETSYS="$SANDBOX/net"
STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" "$REPO_BIN/fog.curl" > "$STUBBIN/fog.curl"
chmod +x "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"

cat > "$STUBBIN/curl" <<'EOF'
#!/bin/bash
{
    printf '%s\n' "$@"
    printf -- '--end--\n'
} >> "$SANDBOX/posts"
exit 0
EOF
chmod +x "$STUBBIN/curl"
printf '#!/bin/bash\nprintf "%%s" "44454C4C-4C00-1034-8044-C4C04F435431"\n' > "$STUBBIN/dmidecode"
printf '#!/bin/bash\nexec sleep "$(( ${1:-0} / 1000000 ))"\n' > "$STUBBIN/usleep"
chmod +x "$STUBBIN/dmidecode" "$STUBBIN/usleep"

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"; PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"; FAIL=$((FAIL + 1))
    fi
}

MAC="02:00:00:00:0E:11"
SEVEN='108.53MB/min@00:01:23@00:04:17@12.50 GiB@44.20 GiB@ 28.28@47458910208'
SIX='108.53MB/min@00:01:23@00:04:17@12.50 GiB@44.20 GiB@ 28.28'
EIGHT="$SEVEN@5"

sed -e "s#^statusfile=.*#statusfile=\"$STATUSFILE\"#" \
    -e "s#^netsys=.*#netsys=\"$NETSYS\"#" \
    -e "s#^minpostsecs=.*#minpostsecs=0#" \
    "$REPORTER" > "$SANDBOX/fog.statusreporter"

# The decoded status of the first post.
firstStatus() {
    awk '/^status=/ { sub(/^status=/, ""); print; exit }' "$POSTLOG" | base64 -d 2>/dev/null
}

# run <speed-file-content|-> <status line> [iface mac]
# A fake sysfs with one interface (eth0) whose address is <iface mac>. A "-"
# for the speed leaves the speed file absent, as a down link does.
run() {
    local speed="$1" line="$2" ifmac="${3:-$MAC}" repmac="${4:-$MAC}"
    rm -rf "$NETSYS"; mkdir -p "$NETSYS/lo" "$NETSYS/eth0"
    printf '00:00:00:00:00:00\n' > "$NETSYS/lo/address"
    printf '%s\n' "$ifmac" > "$NETSYS/eth0/address"
    [[ $speed != "-" ]] && printf '%s\n' "$speed" > "$NETSYS/eth0/speed"
    : > "$POSTLOG"
    printf '%s\n' "$line" > "$STATUSFILE"
    PATH="$STUBBIN:$PATH" bash "$SANDBOX/fog.statusreporter" "$repmac" "http://fog.example/fog/" &
    local pid=$!
    sleep 2
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
}

check() {
    # $1 name  $2 expected decoded status
    local got
    got=$(firstStatus)
    [[ $got == "$2" ]] && note "$1" "" || note "$1" "got '$got'"
}

run 1000 "$SEVEN"
check "1. speed 1000 appends @1000 to a seven-field line" "$SEVEN@1000"

run 1000 "$SEVEN" "02:00:00:00:0e:11"
check "2. the interface is matched on its MAC, case-insensitive" "$SEVEN@1000"

run -1 "$SEVEN"
check "3. speed -1 (unknown) leaves the line unchanged" "$SEVEN"

run 0 "$SEVEN"
check "4. speed 0 leaves the line unchanged" "$SEVEN"

run "" "$SEVEN"
check "5. an empty speed leaves the line unchanged" "$SEVEN"

run fast "$SEVEN"
check "6. a non-numeric speed leaves the line unchanged" "$SEVEN"

run - "$SEVEN"
check "7. an unreadable speed leaves the line unchanged" "$SEVEN"

run 1000 "$SEVEN" "02:00:00:00:99:99"
check "8. no interface with this MAC leaves the line unchanged" "$SEVEN"

run 1000 "$SIX"
check "9. a six-field line is never altered" "$SIX"

run 1000 "$EIGHT"
check "10. an eight-field line is never altered" "$EIGHT"

# funcs.sh joins every MAC with '|' when the kernel line names none.
run 1000 "$SEVEN" "$MAC" "aa:bb:cc:dd:ee:ff|$MAC"
check "11. a '|'-joined MAC list matches the interface of any one MAC" "$SEVEN@1000"

run 1000 "$SEVEN" "$MAC" "02:00:00:00:0E:1"
check "12. a MAC that is only a prefix of the interface's does not match" "$SEVEN"

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
