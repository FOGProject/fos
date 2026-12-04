#!/bin/bash
#
# Assertion harness for S40network: IPv6 storage after an IPv4 boot.
#
#   tests/checks/network-ipv6-storage-v4boot.sh
#
# IPv6 stays off on an IPv4 boot. A dual-stack storage node can still serve the
# task over IPv6, and then the server sends storage=[<IPv6 address>]:/images/...
# Without an IPv6 address the NFS mount fails with "Network is unreachable".
# So S40network must bring IPv6 up on the IPv4 interface when storage= is an
# IPv6 literal. It must change nothing for an IPv4 or a host name storage=.
#
# Mechanism: run the WHOLE S40network (a copy with its absolute paths pointed
# into a sandbox) as a child process. ip, udhcpc, udhcpc6, fog.curl, sleep,
# killall and pidof are stubs. The kernel command line and the IPv6 switches
# are files in the sandbox. Every call is logged.
#
# S40NETWORK=<path> reads another copy of the script. It is how this harness
# was made to fail with the fix reverted.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${S40NETWORK:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/etc/init.d/S40network}"

[[ -f $SCRIPT ]] || { echo "ERROR: cannot find S40network at $SCRIPT" >&2; exit 2; }

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/bin" "$SANDBOX/net/eth0"
echo 1 > "$SANDBOX/net/eth0/carrier"

sed -e "s#/sbin/ip #$SANDBOX/bin/ip #g" \
    -e "s#/sbin/udhcpc #$SANDBOX/bin/udhcpc #g" \
    -e "s#/usr/bin/udhcpc6 #$SANDBOX/bin/udhcpc6 #g" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    -e "s#/etc/network/interfaces#$SANDBOX/interfaces#g" \
    -e "s#/sys/class/net/#$SANDBOX/net/#g" \
    -e "s#^ipv6Conf=.*#ipv6Conf=$SANDBOX/conf#" "$SCRIPT" > "$SANDBOX/S40network"

for path in /sbin/ip /sbin/udhcpc /usr/bin/udhcpc6 /proc/ /etc/network /sys/class; do
    if grep -v '^ *#' "$SANDBOX/S40network" | grep -Fq -- "$path"; then
        echo "ERROR: $path survived the sandbox rewrite" >&2
        exit 2
    fi
done

# ip stub. One interface, eth0. A link-local address is always there. The
# global address appears once udhcpc6 has run.
cat > "$SANDBOX/bin/ip" <<EOF
#!/bin/bash
echo "ip \$*" >> "$SANDBOX/calls"
case "\$*" in
    "-0 addr show")
        echo '2: eth0: <BROADCAST,MULTICAST> mtu 1500 qdisc fq_codel state UP'
        echo '    link/ether aa:bb:cc:dd:ee:01 brd ff:ff:ff:ff:ff:ff' ;;
    "link show eth0")
        echo '2: eth0: <BROADCAST,MULTICAST,UP> mtu 1500'
        echo '    link/ether aa:bb:cc:dd:ee:01 brd ff:ff:ff:ff:ff:ff' ;;
    *"scope link"*)
        echo '2: eth0    inet6 fe80::1/64 scope link \\       valid_lft forever preferred_lft forever' ;;
    *"scope global"*)
        [[ -f "$SANDBOX/global" ]] && echo '2: eth0    inet6 2001:db8::5/64 scope global \\       valid_lft forever preferred_lft forever' ;;
esac
exit 0
EOF
cat > "$SANDBOX/bin/udhcpc" <<EOF
#!/bin/bash
echo "udhcpc \$*" >> "$SANDBOX/calls"
exit 0
EOF
# A stateful request gives the global address and a lease.
cat > "$SANDBOX/bin/udhcpc6" <<EOF
#!/bin/bash
echo "udhcpc6 \$*" >> "$SANDBOX/calls"
touch "$SANDBOX/global"
exit 0
EOF
for n in sleep killall; do
    printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/$n"
done
printf '#!/bin/bash\nexit 1\n' > "$SANDBOX/bin/pidof"
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/fog.curl"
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

# run_boot <kernel command line extras> -- runs the whole script once.
# Prints the exit status, then the logged calls, then "switch=<eth0 value>".
run_boot() {
    rm -rf "$SANDBOX/calls" "$SANDBOX/global" "$SANDBOX/conf" "$SANDBOX/interfaces"
    mkdir -p "$SANDBOX/conf/all" "$SANDBOX/conf/default" "$SANDBOX/conf/lo" "$SANDBOX/conf/eth0"
    echo 1 > "$SANDBOX/conf/eth0/disable_ipv6"
    echo "mac=aa:bb:cc:dd:ee:01 web=http://192.168.0.1/fog/ $1" > "$SANDBOX/cmdline"
    PATH="$SANDBOX/bin:$PATH" bash "$SANDBOX/S40network" >"$SANDBOX/out" 2>&1
    echo "$?"
    cat "$SANDBOX/calls" 2>/dev/null
    echo "switch=$(cat "$SANDBOX/conf/eth0/disable_ipv6")"
}

calls_of() { sed -n '2,$p' <<<"$1" | grep -c "^$2"; }
status_of() { head -n1 <<<"$1"; }

# 1. IPv4 boot, IPv6 storage: IPv4 DHCP runs, then IPv6 comes up on eth0.
out="$(run_boot "storage=[2001:db8::10]:/images/dev/")"
why=""
[[ $(status_of "$out") -ne 0 ]] && why="the script failed: $out"
[[ $(calls_of "$out" "udhcpc ") -ne 1 ]] && why="expected one IPv4 DHCP call: $out"
[[ $(calls_of "$out" "udhcpc6 -i eth0") -lt 1 ]] && why="no IPv6 bring-up on eth0: $out"
[[ $out != *"switch=0" ]] && why="IPv6 is still off on eth0 at exit: $out"
note "IPv4 boot + IPv6 storage: IPv6 comes up on the IPv4 interface" "$why"

# 2. IPv4 boot, IPv4 storage: no IPv6.
out="$(run_boot "storage=192.168.0.1:/images/dev/")"
why=""
[[ $(calls_of "$out" "udhcpc6") -ne 0 ]] && why="ran DHCPv6: $out"
[[ $out != *"switch=1" ]] && why="IPv6 was turned on: $out"
[[ $(status_of "$out") -ne 0 ]] && why="the script failed: $out"
note "IPv4 boot + IPv4 storage: no IPv6 bring-up" "$why"

# 3. IPv4 boot, host name storage: no IPv6.
out="$(run_boot "storage=fogserver.example:/images/dev/")"
why=""
[[ $(calls_of "$out" "udhcpc6") -ne 0 ]] && why="ran DHCPv6: $out"
[[ $out != *"switch=1" ]] && why="IPv6 was turned on: $out"
note "IPv4 boot + host name storage: no IPv6 bring-up" "$why"

# 4. IPv4 boot, no storage= at all: no IPv6.
out="$(run_boot "")"
why=""
[[ $(calls_of "$out" "udhcpc6") -ne 0 ]] && why="ran DHCPv6: $out"
[[ $out != *"switch=1" ]] && why="IPv6 was turned on: $out"
note "IPv4 boot + no storage=: no IPv6 bring-up" "$why"

# 5. IPv6 storage but the IPv6 step finds no address: the setup still succeeds.
out="$(
    printf '#!/bin/bash\necho "udhcpc6 $*" >> "%s/calls"\nexit 1\n' "$SANDBOX" > "$SANDBOX/bin/udhcpc6"
    run_boot "storage=[2001:db8::10]:/images/dev/"
)"
why=""
[[ $(status_of "$out") -ne 0 ]] && why="a failed IPv6 step failed the network setup: $out"
note "IPv6 storage, IPv6 fails: network setup still succeeds" "$why"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
