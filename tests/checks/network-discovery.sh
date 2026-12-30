#!/bin/bash
#
# Assertion harness for the Network Discovery task (fogproject#2477).
#
#   tests/checks/network-discovery.sh   # run all cases, exit non-zero on any failure
#
# Drives the whole of bin/fog.netdiscovery with the real funcs.sh (so the real
# callServer and fog.curl run). lldpd, lldpcli, ip, sleep, curl, usleep and
# dmidecode are doubles on PATH; jq and base64 are the real ones. The sleep
# double records every call and returns at once, so a case can read how long
# the task waited. The sysfs files (/sys/class/net/<if>/address, speed, duplex,
# carrier and the device link) are a tree in the sandbox. The /tmp and
# /sys/class/net paths in the script and in funcs.sh are rewritten into the
# sandbox, so a run never touches the real ones.
#
# The lldpcli double only replays files from fixtures/network-discovery/. They
# are real `lldpcli -f json0 show neighbors details` output from the lldpd that
# FOS builds (1.0.20), captured in two network namespaces joined by a veth
# pair, never typed from memory. neighbors-autoneg-true.json is an edited copy
# of neighbors-vlansubif.json with the auto-negotiation flag set to true.
#
# Red-proof hook: NETDISCOVERY_SCRIPT points a case at a modified copy of
# fog.netdiscovery.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
ND="${NETDISCOVERY_SCRIPT:-$OVERLAY/bin/fog.netdiscovery}"

[[ -f $REPO_LIB/funcs.sh && -f $ND ]] || { echo "ERROR: cannot find funcs.sh or fog.netdiscovery" >&2; exit 2; }

REALSLEEP="$(command -v sleep)"
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

FIX="$SANDBOX/fx"
mkdir -p "$FIX" "$SANDBOX/tmp"
cp "$HERE"/fixtures/network-discovery/*.json "$FIX/"
# A switch name with an escape sequence and a tab: both must be stripped before
# anything is printed or sent.
jq '.lldp[0].interface[0].chassis[0].name[0].value = "SW\u001b[31m-\tEVIL"' "$FIX/neighbors-eth0.json" > "$FIX/neighbors-ctrl.json"

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
cp "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/ipv6-funcs.sh"
# The /tmp rule goes first: the sandbox itself lives under /tmp.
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
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#/sys/class/net#$SANDBOX/sys/class/net#g" \
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs.sh#" \
    -e "s#^\. /bin/fog\.nonimgcomplete#. $SANDBOX/nonimgcomplete.sh#" \
    "$ND" > "$SANDBOX/fog.netdiscovery"
echo 'echo "COMPLETE" >> "$SANDBOX/complete.marker"' > "$SANDBOX/nonimgcomplete.sh"

STUBBIN="$SANDBOX/bin"
LLDPBIN="$SANDBOX/lldpbin"
MINBIN="$SANDBOX/minbin"
mkdir -p "$STUBBIN" "$LLDPBIN" "$MINBIN"
sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" "$OVERLAY/bin/fog.curl" > "$STUBBIN/fog.curl"
chmod +x "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"

# curl: one line per call in curl.log, "<url> <data>". FAKE_NDPOST picks the
# answer of service/netdiscovery.php: ok (##), bad (200 and another body), 404.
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
body="##" code=200
case $url in
    *Pre_Stage1.php) body="##@GO" ;;
    *service/netdiscovery.php)
        case ${FAKE_NDPOST:-ok} in
            bad) body="NOPE" ;;
            404) body="Not Found" code=404 ;;
        esac ;;
esac
printf '%s\n\n%s' "$body" "$code"
EOF
chmod +x "$STUBBIN/curl"

# sleep: records its argument and returns at once. The 2 seconds the task gives
# lldpd to start get a real moment, so a double that exits at once is seen as
# not running.
cat > "$STUBBIN/sleep" <<'EOF'
#!/bin/bash
echo "$1" >> "$SANDBOX/sleep.log"
[[ $1 == 2 ]] && exec "$REALSLEEP" 0.3
exit 0
EOF
chmod +x "$STUBBIN/sleep"

# lldpd: records its arguments. FAKE_LLDPD_FAIL makes it print a line to stderr
# and exit, as lldpd does when it cannot start. Otherwise it runs until killed.
cat > "$LLDPBIN/lldpd" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/lldpd.calls"
if [[ -n $FAKE_LLDPD_FAIL ]]; then
    echo "$FAKE_LLDPD_FAIL" >&2
    exit 1
fi
exec "$REALSLEEP" 600
EOF
# lldpcli: records its arguments and prints the next fixture of FAKE_NB (a space
# separated list; the last one repeats).
cat > "$LLDPBIN/lldpcli" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/lldpcli.calls"
n=$(wc -l < "$SANDBOX/lldpcli.calls")
read -ra seq <<< "$FAKE_NB"
i=$((n - 1))
((i >= ${#seq[@]})) && i=$((${#seq[@]} - 1))
cat "$FIX/${seq[$i]}"
EOF
# ip: records its arguments.
cat > "$LLDPBIN/ip" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/ip.calls"
exit 0
EOF
chmod +x "$LLDPBIN/lldpd" "$LLDPBIN/lldpcli" "$LLDPBIN/ip"

printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/usleep"
printf '#!/bin/bash\necho 4c4c4544-0044-0000-8000-000000000000\n' > "$STUBBIN/dmidecode"
chmod +x "$STUBBIN/usleep" "$STUBBIN/dmidecode"

# A PATH with no lldpd on it, whatever this machine has installed.
for t in bash sh jq base64 tail tr cat sed grep head cut date env dirname basename mktemp rm mkdir awk gawk wc sort uniq printf cp mv ls id kill; do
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
        echo "      out: $(tr '\n' '|' <<< "$OUT" | cut -c1-700)"
    fi
}

# setif <name> <mac> <speed|-> <duplex|-> <carrier> [nodevice]: one interface of
# the sandbox sysfs. A "-" leaves the file out (an unreadable value).
setif() {
    local d="$SANDBOX/sys/class/net/$1"
    mkdir -p "$d"
    echo "$2" > "$d/address"
    [[ $3 == - ]] || echo "$3" > "$d/speed"
    [[ $4 == - ]] || echo "$4" > "$d/duplex"
    echo "$5" > "$d/carrier"
    [[ -n $6 ]] || ln -s "$SANDBOX/dev-$1" "$d/device"
}

# Two physical interfaces and one without a device link (a bridge, say).
# CARRIER0 and CARRIER1 are the carrier of eth0 and eth1.
setifs() {
    rm -rf "$SANDBOX/sys"
    setif eth0 52:54:00:24:77:01 1000 full "${1:-1}"
    setif eth1 52:54:00:24:77:11 -1 unknown "${2:-0}"
    setif virbr0 52:54:00:00:00:99 1000 full 1 nodevice
}

reset() {
    rm -f "$SANDBOX"/curl.log "$SANDBOX"/lldpd.calls "$SANDBOX"/lldpcli.calls "$SANDBOX"/ip.calls \
          "$SANDBOX"/sleep.log "$SANDBOX"/complete.marker "$SANDBOX"/tmp/*
    FAKE_NB=neighbors-eth0.json FAKE_NDPOST=ok FAKE_LLDPD_FAIL="" NOLLDPD=""
    setifs 1 0
}

# run_nd : runs the task in a subshell with the doubles on PATH and the FOS
# variables a task has. OUT is its output. NOLLDPD=1 leaves lldpd off PATH.
run_nd() {
    OUT="$(
        set +u
        if [[ -n $NOLLDPD ]]; then
            export PATH="$STUBBIN:$MINBIN"
        else
            export PATH="$LLDPBIN:$STUBBIN:$PATH"
        fi
        export SANDBOX FIX REALSLEEP FAKE_NB FAKE_NDPOST FAKE_LLDPD_FAIL
        export web="http://fog.example/fog/" mac="02:00:00:00:0E:11" isdebug=""
        # No stdin: the task waits for a key press at the end.
        bash "$SANDBOX/fog.netdiscovery" < /dev/null
    )" 2>&1
}

ndposts() { local n; n=$(grep -cF 'service/netdiscovery.php' "$SANDBOX/curl.log" 2>/dev/null); echo "${n:-0}"; }
completed() { [[ -f $SANDBOX/complete.marker ]]; }
needs_complete() { completed || echo "the task did not call nonimgcomplete"; }
# The seconds the task waited for neighbors: every sleep of 5 seconds.
waited() { awk '$1 == 5 { s += 5 } END { print s + 0 }' "$SANDBOX/sleep.log" 2>/dev/null; }
# The JSON the server received, decoded (urldecode, base64 -d), compact.
posted() {
    local body enc
    body=$(cat "$SANDBOX/tmp/fog.netdiscovery.post" 2>/dev/null)
    enc=${body#*netdiscovery=}
    printf '%b' "${enc//%/\\x}" | base64 -d 2>/dev/null | jq -cS . 2>/dev/null
}
# Expected posted JSON for the interfaces of setifs, from the fixture's neighbor
# JSON for eth0 ($1, "[]" for none) and for eth1 ($2).
want() {
    jq -cS -n --argjson n0 "$1" --argjson n1 "${2:-[]}" '{Interfaces: [
        {Name: "eth0", Mac: "52:54:00:24:77:01", SpeedMbps: 1000, Duplex: "full", Neighbors: $n0},
        {Name: "eth1", Mac: "52:54:00:24:77:11", SpeedMbps: null, Duplex: null, Neighbors: $n1}]}'
}
N0_ETH0='[{"Protocol":"LLDP","ChassisId":"52:54:00:24:77:02","SysName":"SW-C0936","MgmtIp":"10.0.30.2","PortId":"Gi1/0/1","PortDescr":"C0936-01","Pvid":30,"Vlans":"1,30,40","Autoneg":false}]'

# 1. lldpd runs receive-only, in the foreground, with its log in a file; the
#    NICs are raised with `ip link set up` and nothing else, only the physical ones.
reset
run_nd
why=""
[[ $(cat "$SANDBOX/lldpd.calls" 2>/dev/null) == "-r -dd" ]] || why="lldpd called with '$(cat "$SANDBOX/lldpd.calls" 2>/dev/null)', want '-r -dd'"
[[ $(sort "$SANDBOX/ip.calls") == $'link set eth0 up\nlink set eth1 up' ]] || why="${why:+$why; }ip called with '$(tr '\n' '|' < "$SANDBOX/ip.calls" 2>/dev/null)'"
grep -q 'addr\|address\|route' "$SANDBOX/ip.calls" 2>/dev/null && why="${why:+$why; }ip assigned an address or route"
[[ $(head -n1 "$SANDBOX/lldpcli.calls") == "-f json0 show neighbors details" ]] || why="${why:+$why; }lldpcli called with '$(head -n1 "$SANDBOX/lldpcli.calls" 2>/dev/null)'"
why="${why:+$why; }$(needs_complete)"
note "lldpd -r -dd, ip link set up on the two physical NICs only, lldpcli -f json0 show neighbors details" "${why%; }"

# 2. The wait ends at the first read when every interface with a link has a
#    neighbor, even though eth1 has no link (and no neighbor).
reset
run_nd
why=""
[[ $(waited) -eq 5 ]] || why="waited $(waited) seconds, want 5"
note "every interface with a link has a neighbor: the wait ends early (5 seconds)" "$why"

# 2b. Both interfaces have a link and both have a neighbor.
reset
setifs 1 1
FAKE_NB=neighbors-two.json
run_nd
why=""
[[ $(waited) -eq 5 ]] || why="waited $(waited) seconds, want 5"
note "two interfaces with a link, both heard: the wait ends early (5 seconds)" "$why"

# 3. An interface with a link and no neighbor holds the wait to the full 65 seconds.
reset
setifs 1 1
run_nd
why=""
[[ $(waited) -eq 65 ]] || why="waited $(waited) seconds, want 65"
[[ $(grep -c . "$SANDBOX/lldpcli.calls") -eq 13 ]] || why="${why:+$why; }$(grep -c . "$SANDBOX/lldpcli.calls") reads, want 13"
why="${why:+$why; }$(needs_complete)"
note "an interface with a link and no neighbor: the wait runs the full 65 seconds" "${why%; }"

# 4. No link on any interface: the full 65 seconds, one reason line, still posts.
reset
setifs 0 0
FAKE_NB=neighbors-empty.json
run_nd
why=""
[[ $(waited) -eq 65 ]] || why="waited $(waited) seconds, want 65"
[[ $OUT == *"No interface has a link"* ]] || why="${why:+$why; }no no-link reason line"
[[ $(grep -c '^ \* No ' <<< "$OUT") -eq 1 ]] || why="${why:+$why; }reason lines: $(grep -c '^ \* No ' <<< "$OUT")"
[[ $(posted) == "$(want '[]')" ]] || why="${why:+$why; }posted '$(posted | cut -c1-200)'"
why="${why:+$why; }$(needs_complete)"
note "no link on any interface: 65 seconds, one reason line, posts every interface with no neighbors" "${why%; }"

# 5. A neighbor that arrives late is picked up, and the wait stops then.
reset
FAKE_NB="neighbors-empty.json neighbors-empty.json neighbors-eth0.json"
run_nd
why=""
[[ $(waited) -eq 15 ]] || why="waited $(waited) seconds, want 15"
[[ $(posted) == "$(want "$N0_ETH0")" ]] || why="${why:+$why; }posted '$(posted | cut -c1-200)'"
note "a neighbor heard on the third read: the wait stops at 15 seconds with it" "$why"

# 6. Link and no neighbor anywhere: one reason line, the table says so.
reset
FAKE_NB=neighbors-empty.json
run_nd
why=""
[[ $OUT == *"No LLDP neighbor was heard on the interfaces with a link"* ]] || why="no no-neighbor reason line"
[[ $(grep -c "No LLDP heard" <<< "$OUT") -eq 2 ]] || why="${why:+$why; }'No LLDP heard' in $(grep -c "No LLDP heard" <<< "$OUT") rows, want 2"
why="${why:+$why; }$(needs_complete)"
note "link and no neighbor: one reason line, both rows say No LLDP heard, the task completes" "${why%; }"

# 7. The table and the posted JSON for the normal run (eth0 heard, eth1 not).
reset
run_nd
why=""
[[ $OUT == *"eth0"*"52:54:00:24:77:01"*"1000 Mbps"*"SW-C0936"*"Gi1/0/1"*"30"* ]] || why="no eth0 row"
[[ $OUT == *"eth1"*"52:54:00:24:77:11"*"unknown"*"No LLDP heard"* ]] || why="${why:+$why; }no eth1 row"
[[ $OUT != *virbr0* ]] || why="${why:+$why; }a non-physical interface is listed"
[[ $(posted) == "$(want "$N0_ETH0")" ]] || why="${why:+$why; }posted '$(posted | cut -c1-300)'"
[[ $OUT == *"Sending network discovery... Done"* ]] || why="${why:+$why; }no Done"
why="${why:+$why; }$(needs_complete)"
note "normal run: table rows, posted JSON has eth1 with no neighbors, null speed and null duplex" "${why%; }"

# 8. What the server receives: "@file", one line, only encoded characters, round trip.
post="$SANDBOX/tmp/fog.netdiscovery.post"
line=$(grep -F 'service/netdiscovery.php' "$SANDBOX/curl.log")
why=""
[[ $(stat -c %a "$post") == 600 ]] || why="others can read the post file, and it holds a token"
[[ $(ndposts) -eq 1 ]] || why="posts: $(ndposts)"
[[ $line == "http://fog.example/fog/service/netdiscovery.php @$post" ]] || why="${why:+$why; }curl got '$line'"
[[ $(tr -cd '\n' < "$post" | wc -c) -eq 0 ]] || why="${why:+$why; }the post file holds a newline"
body=$(cat "$post")
[[ $body == mac=02%3A00%3A00%3A00%3A0E%3A11\&netdiscovery=* ]] || why="${why:+$why; }body starts '${body:0:40}'"
[[ ${body#*netdiscovery=} != *[+/=\ ]* ]] || why="${why:+$why; }the value holds an unencoded + / = or space"
note "POST data is @file, one line, only encoded characters, mac first" "$why"

# 8b. The report token from hostinfo.php rides on the post, after the
# netdiscovery value (fogproject#2549). The other cases have no token file, so
# they post without the field, as to an older server.
reset
REPORT_TOKEN=$(printf 'e5%.0s' {1..32})
printf "export fogreporttoken='%s'\n" "$REPORT_TOKEN" > "$SANDBOX/tmp/fogreport.vars"
run_nd
body=$(cat "$post" 2>/dev/null)
enc=${body#*netdiscovery=}
enc=${enc%&fogreporttoken=*}
why=""
[[ $body == mac=02%3A00%3A00%3A00%3A0E%3A11\&netdiscovery=*\&fogreporttoken=$REPORT_TOKEN ]] || why="body ends '${body: -80}'"
[[ $(printf '%b' "${enc//%/\\x}" | base64 -d 2>/dev/null | jq -cS . 2>/dev/null) == "$(want "$N0_ETH0")" ]] || why="${why:+$why; }the netdiscovery value no longer decodes"
note "the post carries the report token after the netdiscovery value" "$why"

# 9. Auto-negotiation: false stays false (the real capture), true stays true.
reset
FAKE_NB=neighbors-vlansubif.json
run_nd
why=""
[[ $(posted | jq -r '.Interfaces[0].Neighbors[0].Autoneg') == false ]] || why="false became '$(posted | jq -r '.Interfaces[0].Neighbors[0].Autoneg')'"
[[ $(posted | jq -r '.Interfaces[0].Neighbors[0] | [.Pvid, .Vlans] | tostring') == '[null,"30,40"]' ]] || why="${why:+$why; }pvid/vlans '$(posted | jq -c '.Interfaces[0].Neighbors[0] | [.Pvid, .Vlans]')'"
reset
FAKE_NB=neighbors-autoneg-true.json
run_nd
[[ $(posted | jq -r '.Interfaces[0].Neighbors[0].Autoneg') == true ]] || why="${why:+$why; }true became '$(posted | jq -r '.Interfaces[0].Neighbors[0].Autoneg')'"
note "Autoneg false stays false (real capture) and true stays true; no PVID flag is null" "$why"

# 10. Two interfaces heard: PVID is the number of the flagged VLAN, a missing key is null.
reset
setifs 1 1
FAKE_NB=neighbors-two.json
run_nd
why=""
[[ $(posted | jq -c '[.Interfaces[] | .Neighbors[0] | [.Pvid, .Vlans, .PortId]]') == '[[30,"30,40","Gi1/0/1"],[null,null,"eth1"]]' ]] || why="got '$(posted | jq -c '[.Interfaces[] | .Neighbors[0] | [.Pvid, .Vlans, .PortId]]')'"
[[ $(posted | jq -r '.Interfaces[0].Neighbors[0].Pvid | type') == number ]] || why="${why:+$why; }Pvid is not a number"
note "two interfaces heard: Pvid is a number from the pvid flag, Vlans joined, missing keys null" "$why"

# 11. Control characters in a switch name are stripped from the table and the post.
reset
FAKE_NB=neighbors-ctrl.json
run_nd
why=""
[[ $OUT != *$'\033'* && $OUT != *$'\t'* ]] || why="a control character was printed"
[[ $OUT == *"SW[31m-EVIL"* ]] || why="${why:+$why; }the cleaned name is not in the table"
[[ $(posted | jq -r '.Interfaces[0].Neighbors[0].SysName') == "SW[31m-EVIL" ]] || why="${why:+$why; }posted SysName '$(posted | jq -r '.Interfaces[0].Neighbors[0].SysName')'"
note "control characters are stripped from every printed and posted value" "$why"

# 12. No lldpd (the 32-bit x86 build): one line, every interface posted with no neighbors.
reset
NOLLDPD=1
run_nd
why=""
[[ $OUT == *"This FOS build has no lldpd"* ]] || why="no reason line"
[[ $(waited) -eq 0 ]] || why="${why:+$why; }waited $(waited)"
[[ $(posted) == "$(want '[]')" ]] || why="${why:+$why; }posted '$(posted | cut -c1-200)'"
why="${why:+$why; }$(needs_complete)"
note "no lldpd: says so, posts every interface with no neighbors, the task completes" "${why%; }"

# 13. lldpd does not start: its last log line is the reason.
reset
FAKE_LLDPD_FAIL=$'first line\nunable to bind control socket'
run_nd
why=""
[[ $OUT == *"lldpd did not start: unable to bind control socket"* ]] || why="no start reason"
[[ $OUT != *"first line"* ]] || why="${why:+$why; }printed more than the last log line"
[[ ! -s $SANDBOX/lldpcli.calls ]] || why="${why:+$why; }lldpcli ran"
[[ $(posted) == "$(want '[]')" ]] || why="${why:+$why; }posted '$(posted | cut -c1-200)'"
why="${why:+$why; }$(needs_complete)"
note "lldpd fails to start: one reason line with its last log line, posts, the task completes" "${why%; }"

# 14. A reply other than ##, and a 404: Skipped with the reason, one attempt, the task completes.
reset
FAKE_NDPOST=bad
run_nd
why=""
[[ $OUT == *"Sending network discovery... Skipped"* ]] || why="no Skipped"
[[ $OUT == *'The server did not record the network discovery: the reply was "NOPE"'* ]] || why="${why:+$why; }no reply line"
[[ $(ndposts) -eq 1 ]] || why="${why:+$why; }retried: $(ndposts) posts"
why="${why:+$why; }$(needs_complete)"
note "a reply other than ##: Skipped with the reply, one attempt, the task completes" "${why%; }"

reset
FAKE_NDPOST=404
run_nd
why=""
[[ $OUT == *"The server did not record the network discovery: HTTP 404 from http://fog.example/fog/service/netdiscovery.php"* ]] || why="no 404 reason"
[[ $(ndposts) -eq 1 ]] || why="${why:+$why; }retried: $(ndposts) posts"
why="${why:+$why; }$(needs_complete)"
note "404 (an older server): Skipped with the HTTP reason, one attempt, the task completes" "${why%; }"

# 15. bin/fog dispatches mode=netdiscovery to an executable fog.netdiscovery.
why=""
grep -A1 -E '^\s+netdiscovery\)' "$OVERLAY/bin/fog" | grep -q 'fog.netdiscovery' || why="bin/fog has no netdiscovery arm"
[[ -x $OVERLAY/bin/fog.netdiscovery ]] || why="${why:+$why; }fog.netdiscovery is not executable"
note "bin/fog dispatches mode=netdiscovery to an executable fog.netdiscovery" "$why"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
exit 0
