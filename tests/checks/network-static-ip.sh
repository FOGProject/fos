#!/bin/bash
#
# Assertion harness for the fixed IPv4 address in S40network (fos#297).
#
#   tests/checks/network-static-ip.sh
#
# staticip=, staticgw= and staticdns= on the kernel command line set the
# address without DHCP. The order matters here (address before the server
# check, a failed card cleared before the next one), so this harness runs the
# whole script and not one function.
#
# Mechanism: a copy of S40network with its paths moved into a sandbox. ip,
# udhcpc, udhcpc6 and fog.curl are stubs that log every call to one file. The
# kernel command line is a file, so the real parser runs too.
#
# S40NETWORK=<path> reads another copy of the script. It is how this harness
# was made to fail with a deliberately broken script.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
SCRIPT="${S40NETWORK:-$OVERLAY/etc/init.d/S40network}"
LIB="$OVERLAY/usr/share/fog/lib/ipv6-funcs.sh"
[[ -f $SCRIPT && -f $LIB ]] || { echo "ERROR: cannot find S40network or ipv6-funcs.sh" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/bin" "$SANDBOX/etc/network" "$SANDBOX/net/eth0" "$SANDBOX/net/eth1"
echo 1 > "$SANDBOX/net/eth0/carrier"
echo 1 > "$SANDBOX/net/eth1/carrier"
echo 00:11:22:33:44:00 > "$SANDBOX/net/eth0/address"
echo 00:11:22:33:44:01 > "$SANDBOX/net/eth1/address"
typed=""
initEnv=""

sed -e "s#^ipv6Conf=.*#ipv6Conf=$SANDBOX/noipv6#" "$LIB" > "$SANDBOX/ipv6-funcs.sh"
sed -e "s#/usr/share/fog/lib/ipv6-funcs.sh#$SANDBOX/ipv6-funcs.sh#g" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    -e "s#/etc/network/interfaces#$SANDBOX/etc/network/interfaces#g" \
    -e "s#/etc/resolv.conf#$SANDBOX/etc/resolv.conf#g" \
    -e "s#/sys/class/net/#$SANDBOX/net/#g" \
    -e "s#/bin/cat #cat #g" \
    "$SCRIPT" > "$SANDBOX/S40network"
sed -i -e "s#/sbin/ip #ip #g" -e "s#/sbin/udhcpc #udhcpc #g" -e "s#/usr/bin/udhcpc6 #udhcpc6 #g" \
    "$SANDBOX/S40network" "$SANDBOX/ipv6-funcs.sh"

# Every rewrite has to land, or a case would change the host's own network.
for path in /sbin/ip /sbin/udhcpc /usr/bin/udhcpc6 /proc/cmdline /proc/sys/net /sys/class/net; do
    if grep -vE '^[[:space:]]*#' "$SANDBOX/S40network" "$SANDBOX/ipv6-funcs.sh" | grep -Fq -- "$path"; then
        echo "ERROR: $path survived the sandbox rewrite" >&2
        exit 2
    fi
done

# ip stub. The link list is the two-line form of "ip -0 addr show".
cat > "$SANDBOX/bin/ip" <<STUB
#!/bin/bash
echo "ip \$*" >> "$SANDBOX/calls"
case "\$*" in
    "-0 addr show")
        echo '2: eth0: <BROADCAST> mtu 1500 state UP qlen 1000'
        echo '    link/ether 00:11:22:33:44:00 brd ff:ff:ff:ff:ff:ff'
        echo '3: eth1: <BROADCAST> mtu 1500 state UP qlen 1000'
        echo '    link/ether 00:11:22:33:44:01 brd ff:ff:ff:ff:ff:ff' ;;
    "link show "*) echo '    link/ether 00:11:22:33:44:00 brd ff:ff:ff:ff:ff:ff' ;;
    "route replace"*) [[ -f "$SANDBOX/badgw" ]] && exit 2 ;;
esac
exit 0
STUB
# fog.curl stub. The server answers on the card named in the file "answers",
# which is the card that got the last address. A failed call prints 000 and
# exits 28, as curl does on a connect timeout.
cat > "$SANDBOX/bin/fog.curl" <<STUB
#!/bin/bash
echo "fog.curl \$*" >> "$SANDBOX/calls"
last=\$(grep -E '^(ip addr add .* dev eth|udhcpc -i)' "$SANDBOX/calls" | tail -n 1)
if [[ \$last == *"\$(cat "$SANDBOX/answers")"* ]]; then
    # An HTTP error is exit 22 with curl -f, and exit 0 without it.
    if [[ -f "$SANDBOX/http404" ]]; then
        [[ \$* == *http_code* ]] && printf 404
        [[ \$1 == -*f* ]] && exit 22
        exit 0
    fi
    [[ \$* == *http_code* ]] && printf 200
    exit 0
fi
[[ \$* == *http_code* ]] && printf 000
exit 28
STUB
for name in loadkeys udhcpc udhcpc6 lspci lshw reboot sleep killall pidof; do
    printf '#!/bin/bash\necho "%s $*" >> "%s"\nexit 0\n' "$name" "$SANDBOX/calls" > "$SANDBOX/bin/$name"
done
printf '#!/bin/bash\nexit 1\n' > "$SANDBOX/bin/pidof"
chmod +x "$SANDBOX/bin/"*

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"
        FAIL=$((FAIL + 1))
    fi
}

# boot <card that reaches the server> <kernel words...> -- runs the script.
# Sets rc, out (the screen) and calls (the logged commands).
boot() {
    echo "$1" > "$SANDBOX/answers"
    shift
    rm -f "$SANDBOX/calls" "$SANDBOX/etc/resolv.conf"
    echo "web=http://192.168.1.2/fog/ $*" > "$SANDBOX/cmdline"
    # typed = what the person at the screen types. timeout ends a question that
    # repeats without an end.
    # initEnv = the variables init exports. The kernel gives it each word it
    # does not know, the empty ones too.
    out=$(printf '%b' "$typed" | timeout 20 env -i PATH="$SANDBOX/bin:$PATH" $initEnv bash "$SANDBOX/S40network" 2>&1)
    rc=$?
    calls=$(cat "$SANDBOX/calls")
}
count() { grep -cE -- "$1" <<<"$calls"; }
line() { grep -nE -m1 -- "$1" <<<"$calls" | cut -d: -f1; }

# 1. The full set of options. No DHCP request of either family.
boot eth0 staticip=192.168.1.50/24 staticgw=192.168.1.1 staticdns=192.168.1.1,1.1.1.1
why=""
[[ $rc -ne 0 ]] && why="exit $rc: $out"
[[ $(count '^udhcpc') -ne 0 ]] && why="sent a DHCP request"
[[ $(count '^ip addr add 192\.168\.1\.50/24 .*dev eth0$') -ne 1 ]] && why="the address was not set once"
[[ $(count '^ip route replace default via 192\.168\.1\.1 dev eth0$') -ne 1 ]] && why="no default route"
[[ $(line '^ip addr add 192') -lt $(line '^fog.curl') ]] || why="the server check ran before the address"
[[ $(cat "$SANDBOX/etc/resolv.conf") == $'nameserver 192.168.1.1\nnameserver 1.1.1.1' ]] || why="wrong resolv.conf"
note "staticip=, staticgw= and staticdns= set the network with no DHCP" "$why"

# 2. The gateway and the DNS servers are optional.
boot eth0 staticip=192.168.1.50/24
why=""
[[ $rc -ne 0 ]] && why="exit $rc"
[[ $(count '^ip route replace') -ne 0 ]] && why="set a route"
[[ -e $SANDBOX/etc/resolv.conf ]] && why="wrote resolv.conf"
note "staticip= works alone" "$why"

# 2b. A later empty word does not erase a value.
boot eth0 staticip=192.168.1.50/24 staticgw=192.168.1.1 staticdns=1.1.1.1 staticip= staticgw= staticdns=
why=""
[[ $rc -ne 0 ]] && why="exit $rc"
[[ $(count '^udhcpc') -ne 0 ]] && why="sent a DHCP request"
[[ $(count '^ip route replace default via 192\.168\.1\.1 dev eth0$') -ne 1 ]] && why="lost the gateway"
[[ $(cat "$SANDBOX/etc/resolv.conf" 2>/dev/null) == "nameserver 1.1.1.1" ]] || why="lost the DNS server"
note "a later empty word does not erase a value" "$why"

# 3. The second card reaches the server. The first one loses the address first.
boot eth1 staticip=192.168.1.50/24 staticgw=192.168.1.1
why=""
[[ $rc -ne 0 ]] && why="exit $rc"
add1=$(line '^ip addr add 192.*dev eth1$')
flush0=$(grep -nE '^ip -4 addr flush dev eth0$' <<<"$calls" | tail -n 1 | cut -d: -f1)
last0=$(grep -nE '^ip addr add 192.*dev eth0$' <<<"$calls" | tail -n 1 | cut -d: -f1)
[[ -n $add1 && $flush0 -gt $last0 && $flush0 -lt $add1 ]] || why="eth0 kept the address"
note "a card that fails loses the address before the next card gets it" "$why"

# 4. The card that mac= names goes first.
boot eth1 mac=00:11:22:33:44:01 staticip=192.168.1.50/24
why=""
[[ $rc -ne 0 || $(count '^ip addr add 192.*dev eth0$') -ne 0 ]] && why="eth0 was tried"
note "the card that mac= names goes first" "$why"

# 5. No card reaches the server: no DHCP, three attempts a card, a diagnosis.
for words in "" "ipv6boot=1"; do
    boot none staticip=192.168.1.50/24 $words
    why=""
    [[ $rc -ne 1 ]] && why="exit $rc"
    [[ $(count '^udhcpc') -ne 0 ]] && why="fell back to DHCP"
    [[ $(count '^ip addr add 192') -ne 6 ]] && why="$(count '^ip addr add 192') attempts, expected 6"
    [[ $out != *"HTTP status: 000, curl exit code: 28"* ]] && why="no HTTP status and curl exit code"
    [[ $out != *"with the static address 192.168.1.50/24! Tried on interface(s)"* ]] && why="no static failure text"
    [[ $out == *DHCP* ]] && why="the text names DHCP"
    [[ $(count '^sleep 27$') -ne 2 ]] && why="no spanning tree wait on each card"
    note "a static address that fails never falls back to DHCP ${words:+($words)}" "$why"
done

# 6. A gateway the kernel refuses is a failure, though the server answers.
touch "$SANDBOX/badgw"
boot eth0 staticip=192.168.1.50/24 staticgw=10.0.0.1
rm -f "$SANDBOX/badgw"
why=""
[[ $rc -ne 1 ]] && why="exit $rc"
[[ $out != *"Address setup exit code: 1"* ]] && why="the failed address setup is not shown"
note "a refused gateway fails the boot" "$why"

# 6b. An HTTP error is a failure, and the screen shows the status.
touch "$SANDBOX/http404"
boot eth0 staticip=192.168.1.50/24
rm -f "$SANDBOX/http404"
why=""
[[ $rc -ne 1 ]] && why="exit $rc"
[[ $out != *"HTTP status: 404, curl exit code: 22"* ]] && why="the HTTP status is not shown"
note "an HTTP error fails the boot and shows its status" "$why"

# 6c. setmacto= takes the link down, which drops the default route. The address
# and the route are set again after the link is up.
boot eth0 staticip=192.168.1.50/24 staticgw=192.168.1.1 setmacto=00:11:22:33:44:99
why=""
[[ $rc -ne 0 ]] && why="exit $rc"
up=$(line '^ip link set dev eth0 up$')
again=$(grep -nE '^ip route replace default' <<<"$calls" | tail -n 1 | cut -d: -f1)
[[ -n $up && $again -gt $up ]] || why="the route was not set again after the link came up"
note "setmacto= keeps the gateway" "$why"

# 7. Bad values stop before any card is touched.
for words in staticip=192.168.1.50 staticip=192.168.1.50/ staticip=192.168.1.50/0 \
    staticip=192.168.1.50/33 staticip=192.168.1.500/24 staticip=192.168.01.5/24 \
    staticip=192.168.1/24 staticip=dhcp staticip=2001:db8::5/64 \
    staticip=192.168.1.50/255.255.255.0 \
    "staticip=192.168.1.50/24 staticgw=192.168.1" \
    "staticip=192.168.1.50/24 staticgw=192.168.1.1/24" \
    "staticip=192.168.1.50/24 staticdns=192.168.1.1," \
    "staticip=192.168.1.50/24 staticdns=192.168.1.1,300.1.1.1" \
    "staticip=192.168.1.50/24 staticdns=dns.example" \
    staticgw=192.168.1.1 staticdns=192.168.1.1 \
    'staticip="192.168.1.50/24"' '"staticip=192.168.1.50/24"' \
    'staticip=192.168.1.50/24)' 'staticip=192.168.1.50/24&' \
    'staticip=192.168.1.50/24 staticgw=192.168.1.1)' \
    'staticip=192.168.1.50/24 staticdns=1.1.1.1;8.8.8.8' \
    'staticip=192.168.1.50/24 staticdns="1.1.1.1 8.8.8.8"'; do
    boot eth0 "$words"
    why=""
    [[ $rc -ne 1 ]] && why="exit $rc"
    [[ $(count '^(udhcpc|ip addr add 192|ip link set eth)') -ne 0 ]] && why="touched a card"
    [[ $out != *"static network settings on the kernel command line are wrong"* ]] && why="no message"
    note "refused: $words" "$why"
done

# 8. Without staticip= the boot is DHCP, as it always was. An empty staticip=
# is the same, as for every other empty kernel word.
for words in "" "staticip="; do
    boot eth0 $words
    why=""
    [[ $rc -ne 0 ]] && why="exit $rc"
    [[ $(count '^udhcpc -i eth0 --now$') -ne 1 ]] && why="no DHCP request"
    [[ $(count '^ip (addr add 192|-4 addr flush|route)') -ne 0 ]] && why="touched the address"
    note "DHCP is the default ${words:+($words)}" "$why"
done
boot none
why=""
[[ $out != *"Either DHCP failed or we were unable to access"* || $out != *"Failed to get an IP via DHCP!"* ]] && why="the DHCP failure text changed"
note "the DHCP failure text is as before" "$why"

# 9. staticip=ask: the person picks the card and types the values.
typed='2\n192.168.1.50/24\n192.168.1.1\n192.168.1.1, 1.1.1.1\n'
boot eth1 staticip=ask
why=""
[[ $rc -ne 0 ]] && why="exit $rc: $out"
[[ $(count '^udhcpc') -ne 0 ]] && why="sent a DHCP request"
[[ $(count '^ip addr add 192.*dev eth0$') -ne 0 ]] && why="used the card that was not picked"
[[ $(count '^ip addr add 192\.168\.1\.50/24 .*dev eth1$') -ne 1 ]] && why="the address was not set on eth1"
[[ $(count '^ip route replace default via 192\.168\.1\.1 dev eth1$') -ne 1 ]] && why="no default route"
[[ $(cat "$SANDBOX/etc/resolv.conf" 2>/dev/null) == $'nameserver 192.168.1.1\nnameserver 1.1.1.1' ]] || why="wrong resolv.conf"
[[ $out == *"2) eth1  00:11:22:33:44:01  link"* ]] || why="the card list is wrong"
note "staticip=ask sets the typed values on the picked card" "$why"

# 9b. Enter takes the first card, and staticgw= and staticdns= as defaults.
typed='\n192.168.1.50/24\n\n\n'
boot eth0 staticip=ask staticgw=192.168.1.1 staticdns=1.1.1.1 keymap=it
why=""
[[ $rc -ne 0 ]] && why="exit $rc: $out"
# The keyboard layout is loaded before the questions.
[[ $(count '^loadkeys it$') -ne 1 ]] && why="keymap= was not loaded"
[[ $(line '^loadkeys it$') -lt $(line '^ip addr add 192') ]] || why="keymap= was loaded after the questions"
[[ $(count '^ip route replace default via 192\.168\.1\.1 dev eth0$') -ne 1 ]] && why="lost the gateway default"
[[ $(cat "$SANDBOX/etc/resolv.conf" 2>/dev/null) == "nameserver 1.1.1.1" ]] || why="lost the DNS default"
note "staticip=ask: Enter takes the defaults" "$why"

# 9c. Each bad answer gets a message and the question again.
typed='3\n0\nx\n08\n1\n\n192.168.1.50\n192.168.1.50/24\nbad\n\ndns.example\n\n'
boot eth0 staticip=ask
why=""
[[ $rc -ne 0 ]] && why="exit $rc: $out"
[[ $(grep -o 'is not a number from 1 to 2' <<<"$out" | wc -l) -ne 4 ]] && why="a bad card number was taken"
for text in "An IP address is needed" "staticip=192.168.1.50 is not" "staticgw=bad is not" "staticdns=dns.example is not"; do
    [[ $out == *"$text"* ]] || why="no message: $text"
done
[[ $(count '^ip addr add 192\.168\.1\.50/24 .*dev eth0$') -ne 1 ]] && why="the good answer was not used"
[[ $(count '^ip route replace') -ne 0 ]] && why="a refused gateway was used"
note "staticip=ask repeats a question after a bad answer" "$why"

# 9d. Settings that do not reach the server: ask again, with no reboot.
typed='1\n192.168.1.50/24\n10.0.0.1\n\n2\n192.168.1.51/24\n\n\n'
boot eth1 staticip=ask
why=""
[[ $rc -ne 0 ]] && why="exit $rc: $out"
[[ $(count '^reboot') -ne 0 ]] && why="rebooted"
[[ $(count '^ip addr add 192\.168\.1\.51/24 .*dev eth1$') -ne 1 ]] && why="the second answers were not used"
[[ $(count '^ip route replace default via 10.0.0.1 dev eth1$') -ne 0 ]] && why="kept the old gateway"
flush0=$(grep -nE '^ip -4 addr flush dev eth0$' <<<"$calls" | tail -n 1 | cut -d: -f1)
[[ $flush0 -lt $(line '^ip addr add 192.*dev eth1$') ]] || why="eth0 kept the address"
note "staticip=ask asks again when the server does not answer" "$why"

# 9d2. The failed settings leave nothing behind, also when the kernel line has
# an empty staticgw= and staticdns=, which init exports.
initEnv="staticgw= staticdns="
typed='1\n192.168.1.50/24\n10.0.0.1\n10.9.9.9\n2\n192.168.1.51/24\n\n\n'
boot eth1 staticip=ask staticgw= staticdns=
initEnv=""
why=""
[[ $rc -ne 0 ]] && why="exit $rc: $out"
[[ $(count '^ip route replace default via 10.0.0.1 dev eth1$') -ne 0 ]] && why="kept the old gateway"
[[ -s $SANDBOX/etc/resolv.conf ]] && why="kept the old DNS server"
note "staticip=ask: failed settings leave nothing behind" "$why"

# 9d3. A typing error keeps a good default. A bad default is dropped.
typed='1\n192.168.1.50/24\nbad\n\nbad\n\n'
boot eth0 staticip=ask staticgw=192.168.1.1 staticdns=1.1.1.1
why=""
[[ $rc -ne 0 ]] && why="exit $rc: $out"
[[ $(count '^ip route replace default via 192\.168\.1\.1 dev eth0$') -ne 1 ]] && why="lost the gateway default"
[[ $(cat "$SANDBOX/etc/resolv.conf" 2>/dev/null) == "nameserver 1.1.1.1" ]] || why="lost the DNS default"
note "staticip=ask: a typing error keeps the default" "$why"
typed='1\n192.168.1.50/24\n\n\n\n\n'
boot eth0 staticip=ask staticgw=bad staticdns=bad
why=""
[[ $rc -ne 0 ]] && why="exit $rc: $out"
[[ $(count '^ip route replace') -ne 0 ]] && why="used the bad default"
note "staticip=ask: a bad default is not offered again" "$why"

# 9d4. The input ends in the second round: stop, do not ask without an end.
typed='1\n192.168.1.50/24\n\n\n'
boot none staticip=ask
why=""
[[ $rc -ne 1 || $out != *"staticip=ask needs a keyboard"* ]] && why="exit $rc"
note "staticip=ask stops when the input ends in the second round" "$why"

# 9e. No keyboard input: stop with a message, no DHCP and no endless question.
typed=""
boot eth0 staticip=ask
why=""
[[ $rc -ne 1 ]] && why="exit $rc"
[[ $out == *"staticip=ask needs a keyboard"* ]] || why="no message"
[[ $(count '^(udhcpc|ip addr add 192)') -ne 0 ]] && why="set up a card"
note "staticip=ask stops when there is no input" "$why"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
