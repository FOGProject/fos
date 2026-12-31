#!/bin/bash
#
# Assertion harness for ensureStorageFamily(): IPv6 storage after an IPv4 boot.
#
#   tests/checks/network-ipv6-storage-v4boot.sh
#
# IPv6 stays off on an IPv4 boot. A dual-stack storage node can still serve the
# task over IPv6, and then storage=[<IPv6 address>]:/images/... reaches FOS.
# Without an IPv6 address the NFS mount fails with "Network is unreachable".
# storage= can arrive on the kernel line, from loadTaskInfo, or from
# continueIntoTask. So each NFS mount calls ensureStorageFamily just before it.
#
# Mechanism: run the real bin/fog.mount, the first mount site, in a child shell
# that sources a sandbox copy of funcs.sh. The later-storage case first runs the
# real loadTaskInfo in its own shell. Then a fresh shell reads its
# hinfo.continue, as every FOS script does. ip, udhcpc6, mount, sleep, killall
# and pidof are stubs. Every call is logged.
#
# FOG_MOUNT=<path> reads another copy of fog.mount. It is how this harness was
# made to fail with the call removed.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
FOG_MOUNT="${FOG_MOUNT:-$OVERLAY/bin/fog.mount}"

[[ -f $REPO_LIB/funcs.sh && -f $REPO_LIB/ipv6-funcs.sh && -f $FOG_MOUNT ]] \
    || { echo "ERROR: cannot find the FOS files under $OVERLAY" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
export SANDBOX
trap 'rm -rf "$SANDBOX"' EXIT
STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"

# The IPv6 file and funcs.sh point at the sandbox, so no case touches the host.
sed -e "s#/sbin/ip #$STUBBIN/ip #g" \
    -e "s#/usr/bin/udhcpc6 #$STUBBIN/udhcpc6 #g" \
    -e "s#^ipv6Conf=.*#ipv6Conf=$SANDBOX/conf#" \
    "$REPO_LIB/ipv6-funcs.sh" > "$SANDBOX/ipv6-funcs.sh"
cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/sbin/ip #$STUBBIN/ip #g" \
    -e "s#/sbin/udhcpc #$STUBBIN/udhcpc #g" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    -e "s#/tmp/hinfo\.#$SANDBOX/hinfo.#g" \
    -e "s#/tmp/fogreport\.#$SANDBOX/fogreport.#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
sed -e "s#/images#$SANDBOX/images#g" "$FOG_MOUNT" > "$SANDBOX/fog.mount"

# Every rewrite has to land, or a case would use the host's own network.
for path in /sbin/ip /sbin/udhcpc /usr/bin/udhcpc6 /proc/cmdline /tmp/hinfo /tmp/fogreport /usr/share/fog/lib/ipv6; do
    if grep -v '^ *#' "$SANDBOX/funcs.sh" "$SANDBOX/ipv6-funcs.sh" | grep -Fq -- "$path"; then
        echo "ERROR: $path survived the sandbox rewrite" >&2
        exit 2
    fi
done

# ip stub. The IPv4 default route is on eth0. The file "ipv4" is the IPv4
# address: "addr del", "addr flush" and "link set down" remove it. A link-local
# address is always there. The global address is there when the file "global" is.
cat > "$STUBBIN/ip" <<EOF
#!/bin/bash
echo "ip \$*" >> "$SANDBOX/calls"
case "\$*" in
    "-4 route show default")
        [[ -f "$SANDBOX/ipv4" && ! -f "$SANDBOX/noroute" ]] && echo 'default via 192.168.0.1 dev eth0' ;;
    "-4 route get "*)
        [[ -f "$SANDBOX/ipv4" ]] || exit 2
        echo "\${3} via 192.168.0.1 dev eth0" ;;
    "-6 route show default")
        [[ -f "$SANDBOX/global" ]] && echo 'default via fe80::1 dev eth0' ;;
    "-4 -o addr show scope global")
        [[ -f "$SANDBOX/ipv4" ]] && echo '2: eth0    inet 192.168.0.5/24 brd 192.168.0.255 scope global eth0' ;;
    *"addr del"*|*"addr flush"*|*"link set"*" down"*) rm -f "$SANDBOX/ipv4" ;;
    *"scope link"*)
        echo '2: eth0    inet6 fe80::1/64 scope link \\       valid_lft forever preferred_lft forever' ;;
    *"scope global"*)
        [[ -f "$SANDBOX/global" ]] && echo '2: eth0    inet6 2001:db8::5/64 scope global \\       valid_lft forever preferred_lft forever' ;;
esac
exit 0
EOF
# udhcpc6 stub. Logs the call. With the file "lease" it gives the global address.
cat > "$STUBBIN/udhcpc6" <<EOF
#!/bin/bash
echo "udhcpc6 \$*" >> "$SANDBOX/calls"
[[ -f "$SANDBOX/lease" ]] || exit 1
touch "$SANDBOX/global"
exit 0
EOF
# udhcpc stub (IPv4). With the file "lease4" it gives the IPv4 address.
cat > "$STUBBIN/udhcpc" <<EOF
#!/bin/bash
echo "udhcpc \$*" >> "$SANDBOX/calls"
[[ -f "$SANDBOX/lease4" ]] || exit 1
touch "$SANDBOX/ipv4"
exit 0
EOF
cat > "$STUBBIN/mount" <<EOF
#!/bin/bash
echo "mount \$*" >> "$SANDBOX/calls"
exit 0
EOF
for n in umount sleep killall usleep; do
    printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/$n"
done
printf '#!/bin/bash\nexit 1\n' > "$STUBBIN/pidof"
# hostinfo reply for the later-storage case, written by the fog.curl double.
cat > "$STUBBIN/fog.curl" <<'EOF'
#!/bin/bash
out=""
while [[ $# -gt 0 ]]; do
    [[ $1 == -o ]] && { out="$2"; shift; }
    shift
done
[[ -n $out ]] && printf '%s\n' "$FAKE_HINFO" > "$out"
exit 0
EOF
printf '#!/bin/bash\nprintf "%%s" "44454C4C-4C00-1034-8044-C4C04F435431"\n' > "$STUBBIN/dmidecode"
chmod +x "$STUBBIN/"*

MAC="02:00:00:00:0E:11"
KEY="$(printf 'ab%.0s' {1..64})"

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

# setup <kernel line extras> <state words> -- a fresh sandbox state. State
# words: global (the interface has a global IPv6 address), lease (udhcpc6 gives
# one).
setup() {
    rm -rf "$SANDBOX/calls" "$SANDBOX/global" "$SANDBOX/lease" "$SANDBOX/lease4" "$SANDBOX/noroute" "$SANDBOX/conf" "$SANDBOX/hinfo."*
    mkdir -p "$SANDBOX/conf/eth0"
    echo 1 > "$SANDBOX/conf/eth0/disable_ipv6"
    touch "$SANDBOX/ipv4"
    [[ $2 == *noroute* ]] && touch "$SANDBOX/noroute"
    [[ $2 == *noipv4* ]] && rm -f "$SANDBOX/ipv4"
    [[ $2 == *global* ]] && touch "$SANDBOX/global"
    [[ $2 == *lease* ]] && touch "$SANDBOX/lease"
    [[ $2 == *lease4* ]] && touch "$SANDBOX/lease4"
    [[ $2 == *v6only* ]] && rm -f "$SANDBOX/ipv4"
    echo "loglevel=3 web=http://fog.example/fog/ mac=$MAC ftp= type=down $1" > "$SANDBOX/cmdline"
}

# mount_site -- runs the real fog.mount after funcs.sh. Prints its output, then
# "rc=N".
mount_site() {
    PATH="$STUBBIN:$PATH" bash -c '. "$SANDBOX/funcs.sh"; . "$SANDBOX/fog.mount"' 2>&1
    echo "rc=$?"
}

# later_storage <storage value> -- the server sends storage= in the hostinfo
# reply. The real loadTaskInfo writes hinfo.continue. A fresh shell reads it.
later_storage() {
    export FAKE_HINFO="[[ -z \$mac ]] && export mac='$MAC'
[[ -z \$storage ]] && export storage='$1'"
    PATH="$STUBBIN:$PATH" bash -c '
        . "$SANDBOX/funcs.sh"
        getMACAddresses() { echo "'"$MAC"'"; }
        callServer() { serverBody="'"$KEY"'"; serverReason=stubbed; return 0; }
        loadTaskInfo' >/dev/null 2>&1
    mount_site
}

calls_of() { grep -c "^$1" "$SANDBOX/calls" 2>/dev/null; }
# The IPv4 address stays: nothing removed it, and the default route is there.
ipv4_kept() { [[ -f $SANDBOX/ipv4 ]] && ! grep -Eq 'addr (del|flush)' "$SANDBOX/calls"; }

# 1. IPv4 boot, IPv6 storage on the kernel line: IPv6 comes up on eth0, and
# the mount runs after it.
setup "storage=[2001:db8::10]:/images/dev/" lease
out="$(mount_site)"
why=""
[[ $(calls_of "udhcpc6 -i eth0") -lt 1 ]] && why="no IPv6 bring-up on eth0"
[[ $(cat "$SANDBOX/conf/eth0/disable_ipv6") != 0 ]] && why="IPv6 is still off on eth0"
[[ $(calls_of "mount ") -ne 1 || $out != *"rc=0" ]] && why="the mount did not run: $out"
ipv4_kept || why="IPv4 was removed"
note "kernel-line IPv6 storage after an IPv4 boot: IPv6 comes up, IPv4 stays" "$why"

# 2. storage= arrives later, through loadTaskInfo and hinfo.continue.
setup "taskinfo=1" lease
out="$(later_storage "[2001:db8::10]:/images/")"
why=""
[[ $(calls_of "udhcpc6 -i eth0") -lt 1 ]] && why="no IPv6 bring-up on eth0: $out"
grep -q '^mount .*\[2001:db8::10\]:/images/' "$SANDBOX/calls" || why="$why; the mount did not use the task storage"
ipv4_kept || why="IPv4 was removed"
note "storage= from loadTaskInfo: IPv6 comes up before the mount" "$why"

# 3-5. Storage that is not an IPv6 address changes nothing.
for case_ in "IPv4 storage|storage=192.168.0.1:/images/dev/" \
             "host name storage|storage=fogserver.example:/images/dev/" \
             "no storage=|"; do
    name=${case_%%|*}
    setup "${case_#*|}" lease
    out="$(mount_site)"
    why=""
    [[ $(calls_of udhcpc6) -ne 0 ]] && why="ran DHCPv6"
    [[ $(cat "$SANDBOX/conf/eth0/disable_ipv6") != 1 ]] && why="IPv6 was turned on"
    note "$name: no IPv6 bring-up" "$why"
done

# 6. ipv6boot=1: the interface already has a global address, so there is no
# second bring-up.
setup "ipv6boot=1 storage=[2001:db8::10]:/images/dev/" "global lease"
out="$(mount_site)"
why=""
[[ $(calls_of udhcpc6) -ne 0 ]] && why="ran DHCPv6 again"
[[ $(calls_of "mount ") -ne 1 ]] && why="the mount did not run: $out"
note "ipv6boot=1 with a global address: no second bring-up" "$why"

# 7. IPv6 does not come up: one line, the mount still runs, rc 0, IPv4 stays.
setup "storage=[2001:db8::10]:/images/dev/" ""
out="$(mount_site)"
why=""
[[ $(grep -c 'IPv6' <<<"$out") -ne 1 ]] && why="expected one IPv6 line, got: $out"
[[ $out != *"IPv6 is not available for the IPv6 storage address on eth0."* ]] && why="$why; wrong line: $out"
[[ $out != *"rc=0" ]] && why="$why; the exit status is not 0"
[[ $(calls_of "mount ") -ne 1 ]] && why="$why; the mount did not run"
ipv4_kept || why="$why; IPv4 was removed"
note "IPv6 fails: one line, the mount runs, IPv4 stays" "$why"

# 8. An IPv4 lease with no router option: no default route. IPv6 comes up on
# the interface that holds the global IPv4 address.
setup "storage=[2001:db8::10]:/images/dev/" "noroute lease"
out="$(mount_site)"
why=""
[[ $(calls_of "udhcpc6 -i eth0") -lt 1 ]] && why="no IPv6 bring-up on eth0: $out"
[[ $(calls_of "mount ") -ne 1 ]] && why="$why; the mount did not run"
note "no IPv4 default route: IPv6 comes up on the IPv4 interface" "$why"

# 9. No IPv4 interface at all: one line says why, and the mount still runs.
setup "storage=[2001:db8::10]:/images/dev/" "noroute noipv4"
out="$(mount_site)"
why=""
[[ $(grep -c 'IPv6' <<<"$out") -ne 1 ]] && why="expected one IPv6 line, got: $out"
[[ $out != *"no network interface is up."* ]] && why="$why; wrong line: $out"
[[ $(calls_of udhcpc6) -ne 0 ]] && why="$why; ran DHCPv6 with no interface"
[[ $(calls_of "mount ") -ne 1 ]] && why="$why; the mount did not run"
note "no IPv4 interface: one line, the mount runs" "$why"

# 10. IPv6 boot, IPv4 storage, no IPv4 address: a lease is requested on the
# IPv6 interface, the mount runs after it, and IPv6 stays.
setup "ipv6boot=1 storage=192.168.0.1:/images/dev/" "global v6only lease4"
out="$(mount_site)"
why=""
[[ $(calls_of "udhcpc -i eth0") -lt 1 ]] && why="no IPv4 lease request on eth0: $out"
[[ $(calls_of "mount ") -ne 1 || $out != *"rc=0" ]] && why="$why; the mount did not run: $out"
[[ $(calls_of udhcpc6) -ne 0 ]] && why="$why; touched DHCPv6"
[[ ! -f $SANDBOX/global ]] && why="$why; IPv6 was removed"
note "IPv6 boot, IPv4 storage: IPv4 comes up, IPv6 stays" "$why"

# 11. The IPv4 lease fails: one line and the report, and the mount still runs.
setup "ipv6boot=1 storage=192.168.0.1:/images/dev/" "global v6only"
out="$(mount_site)"
why=""
[[ $out != *"IPv4 is not available for the IPv4 storage address on eth0"* ]] && why="wrong line: $out"
[[ $out != *"Network state:"* ]] && why="$why; no network report"
[[ $(calls_of "mount ") -ne 1 || $out != *"rc=0" ]] && why="$why; the mount did not run"
note "IPv4 lease fails: one line, a report, the mount runs" "$why"

# 12. IPv4 boot, IPv4 storage: a route exists, so no lease request.
setup "storage=192.168.0.1:/images/dev/" ""
out="$(mount_site)"
why=""
[[ $(calls_of udhcpc) -ne 0 ]] && why="requested a lease"
[[ $(calls_of "mount ") -ne 1 ]] && why="$why; the mount did not run"
note "IPv4 boot, IPv4 storage: nothing changes" "$why"

# 13. IPv6 boot with IPv4 already up keeps both and asks for nothing.
setup "ipv6boot=1 storage=192.168.0.1:/images/dev/" "global"
out="$(mount_site)"
why=""
[[ $(calls_of udhcpc) -ne 0 ]] && why="requested a lease"
ipv4_kept || why="$why; IPv4 was removed"
note "IPv6 boot with an IPv4 route: no lease request" "$why"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
