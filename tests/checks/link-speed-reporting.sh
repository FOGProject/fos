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
#     found by its MAC, case-insensitive) is appended to the seven-field line;
#   * an unknown speed (-1, empty, not a number, no matching interface) sends
#     the line unchanged.
#
# Mechanism mirrors tests/checks/status-reporting.sh: a sandbox copy of the
# shipped reporter with its /tmp path and sysfs root rewritten, a PATH-shadowed
# curl behind the real fog.curl, and the shipped loop running for real.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_BIN="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin"
REPORTER="$REPO_BIN/fog.statusreporter"

[[ -f $REPORTER ]] || { echo "ERROR: cannot find fog.statusreporter under $REPO_BIN" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
export SANDBOX
trap 'rm -rf "$SANDBOX"' EXIT

JSONFILE="$SANDBOX/partclone.json"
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
# A document that a real partclone 0.3.56 wrote during a capture, and the line
# FOG's partclone patch wrote for the same counters.
DOC="$HERE/fixtures/partclone-json/capture-running.json"
SEVEN='  2.96GB@00:00:03@00:00:08@141.00 MiB@8.000 GiB@ 26.58@8589934592.000000'

sed -e "s#^jsonfile=.*#jsonfile=\"$JSONFILE\"#" \
    -e "s#^netsys=.*#netsys=\"$NETSYS\"#" \
    -e "s#^minpostsecs=.*#minpostsecs=0#" \
    "$REPORTER" > "$SANDBOX/fog.statusreporter"

# The decoded status of the first post.
firstStatus() {
    awk '/^status=/ { sub(/^status=/, ""); print; exit }' "$POSTLOG" | base64 -d 2>/dev/null
}

# run <speed-file-content|-> [iface mac] [reporter mac]
# A fake sysfs with one interface (eth0) whose address is <iface mac>. A "-"
# for the speed leaves the speed file absent, as a down link does.
run() {
    local speed="$1" ifmac="${2:-$MAC}" repmac="${3:-$MAC}"
    rm -rf "$NETSYS"; mkdir -p "$NETSYS/lo" "$NETSYS/eth0"
    printf '00:00:00:00:00:00\n' > "$NETSYS/lo/address"
    printf '%s\n' "$ifmac" > "$NETSYS/eth0/address"
    [[ $speed != "-" ]] && printf '%s\n' "$speed" > "$NETSYS/eth0/speed"
    : > "$POSTLOG"
    cp "$DOC" "$JSONFILE"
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

run 1000
check "1. speed 1000 appends @1000 to the seven-field line" "$SEVEN@1000"

run 1000 "02:00:00:00:0e:11"
check "2. the interface is matched on its MAC, case-insensitive" "$SEVEN@1000"

run -1
check "3. speed -1 (unknown) leaves the line unchanged" "$SEVEN"

run 0
check "4. speed 0 leaves the line unchanged" "$SEVEN"

run ""
check "5. an empty speed leaves the line unchanged" "$SEVEN"

run fast
check "6. a non-numeric speed leaves the line unchanged" "$SEVEN"

run -
check "7. an unreadable speed leaves the line unchanged" "$SEVEN"

run 1000 "02:00:00:00:99:99"
check "8. no interface with this MAC leaves the line unchanged" "$SEVEN"

# funcs.sh joins every MAC with '|' when the kernel line names none.
run 1000 "$MAC" "aa:bb:cc:dd:ee:ff|$MAC"
check "9. a '|'-joined MAC list matches the interface of any one MAC" "$SEVEN@1000"

run 1000 "$MAC" "02:00:00:00:0E:1"
check "10. a MAC that is only a prefix of the interface's does not match" "$SEVEN"

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
