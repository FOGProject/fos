#!/bin/bash
#
# Assertion harness for the client's IP address on the screen (fogproject#4012).
#
#   tests/checks/client-ip.sh   # run all cases, exit non-zero on any failure
#
# clientAddresses() prints the addresses a technician reads to somebody on the
# phone: those of the interface that reaches the server, else of every
# interface. The banner, handleError() and handleWarning() show them.
#
# A PATH-shadowed ip answers from fixtures. The fixture lines are copied from
# BusyBox 1.38 "ip -o addr show" and "ip -o route get" on a real machine, and
# FOS uses the BusyBox ip.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# A red-proof run points FOS_TEST_ROOT at an older overlay.
ROOT="${FOS_TEST_ROOT:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
REPO_LIB="$ROOT/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
export SANDBOX

cp "$REPO_LIB/partition-funcs.sh" "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/"
sed -e "s#^\. /usr/share/fog/lib/#. $SANDBOX/#" "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/usleep"

# The server calls: record the arguments, and answer as getversion.php does.
cat > "$STUBBIN/fog.curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$SANDBOX/curl.argv"
# callServer() reads four header lines and the status below the body.
printf '1.9.0\n\n\n\n\n200'
EOF

# ip double. $SANDBOX/addr holds "addr show", $SANDBOX/route holds "route get".
# No route file means an unreachable network. $SANDBOX/ipfails breaks it all.
cat > "$STUBBIN/ip" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/ip.calls"
if [[ -e $SANDBOX/ipfails ]]; then
    echo "ip: RTNETLINK answers: Network unreachable" >&2
    exit 2
fi
case "$*" in
    "-o route get "*)
        [[ -f $SANDBOX/route ]] && exec cat "$SANDBOX/route"
        echo "ip: RTNETLINK answers: Network unreachable" >&2
        exit 2
        ;;
    "-o addr show") exec cat "$SANDBOX/addr" ;;
    "-o addr show dev "*) awk -v dev="${@: -1}" '$2 == dev' "$SANDBOX/addr" ;;
    *) echo "ip double: unexpected: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$STUBBIN"/*

LO4='1: lo    inet 127.0.0.1/8 scope host lo\       valid_lft forever preferred_lft forever'
LO6='1: lo    inet6 ::1/128 scope host noprefixroute \       valid_lft forever preferred_lft forever'
BR4='5: br0    inet 10.255.20.1/8 brd 10.255.255.255 scope global noprefixroute br0\       valid_lft forever preferred_lft forever'
BR6='5: br0    inet6 fd93:98c0:5460:8a58:38bc:900b:e674:6a44/64 scope global dynamic noprefixroute \       valid_lft 1725sec preferred_lft 1725sec'
BRLL='5: br0    inet6 fe80::7885:901a:9a36:ba9d/64 scope link noprefixroute \       valid_lft forever preferred_lft forever'
WL4='3: wlo1    inet 10.255.0.1/8 brd 10.255.255.255 scope global noprefixroute wlo1\       valid_lft forever preferred_lft forever'
VNLL='9: vnet0    inet6 fe80::fc00:27ff:fe08:326b/64 scope link \       valid_lft forever preferred_lft forever'
ROUTE4='10.255.22.2 dev br0  src 10.255.20.1 \    cache '
ROUTEGW='8.8.8.8 via 10.20.0.0 dev br0  src 10.255.20.1 \    cache '
ROUTE6='fd93:98c0:5460:8a58::1 from :: dev br0  src fd93:98c0:5460:8a58:38bc:900b:e674:6a44  metric 100 '
V4=10.255.20.1
V6=fd93:98c0:5460:8a58:38bc:900b:e674:6a44

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; [[ -n $2 ]] && echo "      $2"; FAIL=$((FAIL + 1)); }
check() { if [[ $2 == "$3" ]]; then pass "$1"; else fail "$1" "wanted '$3', got '$2'"; fi; }

# net <route line or ""> <addr line>... -- sets what the double answers.
net() {
    rm -f "$SANDBOX/route" "$SANDBOX/addr" "$SANDBOX/ipfails" "$SANDBOX/ip.calls" "$SANDBOX/curl.argv"
    [[ -n $1 ]] && printf '%s\n' "$1" > "$SANDBOX/route"
    shift
    printf '%s\n' "$@" > "$SANDBOX/addr"
}

# run <web> <body> -- runs the body with funcs.sh sourced, in a subshell because
# handleError exits. Sets OUT (stdout and stderr) and RC.
run() {
    OUT="$(
        set +u
        export PATH="$STUBBIN:$PATH"
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        web="$1"
        mac="02:00:00:00:0E:11"
        isdebug=""
        debugPause() { :; }
        eval "$2"
    2>&1)"
    RC=$?
}

# addresses <name> <web> <expected output>
addresses() {
    run "$2" 'clientAddresses'
    check "$1" "$OUT" "$3"
    check "$1: returns 0" "$RC" 0
}

WEB="http://10.255.22.2/fog/"

net "$ROUTE4" "$LO4" "$BR4"
addresses "IPv4 only" "$WEB" "$V4"

net "$ROUTE6" "$LO6" "$BR6" "$BRLL"
addresses "IPv6 only" "https://[fd93:98c0:5460:8a58::1]:8443/fog/" "$V6"
grep -qx -- '-o route get fd93:98c0:5460:8a58::1' "$SANDBOX/ip.calls" \
    && pass "a bracketed IPv6 web= is looked up without brackets and port" \
    || fail "a bracketed IPv6 web= is looked up without brackets and port" "$(cat "$SANDBOX/ip.calls")"

net "$ROUTE4" "$LO4" "$LO6" "$BR4" "$BR6" "$BRLL"
addresses "both families, on one line" "$WEB" "$V4, $V6"

net "$ROUTE4" "$LO4" "$WL4" "$BR4"
addresses "two interfaces: only the one that reaches the server" "$WEB" "$V4"

net "$ROUTEGW" "$LO4" "$WL4" "$BR4"
addresses "a server behind a gateway" "http://8.8.8.8/fog/" "$V4"

net "" "$LO4" "$WL4" "$BR4"
addresses "no route to the server: every interface" "$WEB" "10.255.0.1, $V4"

net "$ROUTE4" "$LO4" "$WL4" "$BR4"
addresses "a server given by name: every interface" "http://fog.example/fog/" "10.255.0.1, $V4"
grep -q 'route' "$SANDBOX/ip.calls" \
    && fail "a name is never looked up" "$(cat "$SANDBOX/ip.calls")" \
    || pass "a name is never looked up"

net "" "$LO4" "$LO6"
addresses "no address" "$WEB" ""

net "" "$LO4" "$VNLL" "$BRLL"
addresses "link-local only" "$WEB" ""

net "$ROUTE4" "$BR4"
: > "$SANDBOX/ipfails"
addresses "a failing ip" "$WEB" ""

# A client that has the server's own address by mistake: the route is local.
net '10.255.22.2 dev lo  src 10.255.22.2 \    cache ' "$LO4" "$BR4"
addresses "the route points at lo: every interface" "$WEB" "$V4"

# An admin's own script can source funcs.sh with these set.
net "$ROUTE4" "$LO4" "$WL4" "$BR4"
run "$WEB" "IFS=\$'\\n'; clientAddresses"
check "IFS without a space" "$OUT" "$V4"
net "" "$LO4" "$LO6"
run "$WEB" 'shopt -s inherit_errexit; set -e -o pipefail; printClientAddresses; echo after'
check "no route with set -e: the screen goes on" "$OUT" after
net "$ROUTE4" "$BR4"
: > "$SANDBOX/ipfails"
run "$WEB" 'shopt -s inherit_errexit; set -e -o pipefail; printClientAddresses; echo after'
check "a failing ip with set -e: the screen goes on" "$OUT" after

# The three screens.
LINE="   IP Address: $V4, $V6"

net "$ROUTE4" "$LO4" "$BR4" "$BR6"
run "$WEB" 'displayBanner'
check "banner: the address line is after the version lines" "$(printf '%s\n' "$OUT" | tail -n 1)" "$LINE"

net "$ROUTE4" "$LO4" "$BR4" "$BR6"
run "$WEB" 'handleError "it broke"'
after="$(printf '%s\n' "$OUT" | sed -n '/^Kernel variables and settings:/,$p')"
printf '%s\n' "$after" | grep -qxF -- "$LINE" \
    && pass "handleError: the address line is below the kernel variables" \
    || fail "handleError: the address line is below the kernel variables" "$after"
if grep -q '^text=it broke$' "$SANDBOX/curl.argv" && ! grep -qF -e "$V4, " -e 'IP Address' "$SANDBOX/curl.argv"; then
    pass "handleError: the address is not in the report to the server"
else
    fail "handleError: the address is not in the report to the server" "$(tr '\n' '|' < "$SANDBOX/curl.argv")"
fi

net "$ROUTE4" "$LO4" "$BR4" "$BR6"
run "$WEB" 'handleWarning "be careful"'
check "handleWarning: the address line is below the message" \
    "$(printf '%s\n' "$OUT" | grep -A1 -x 'be careful' | tail -n 1)" "$LINE"
if grep -q '^text=be careful$' "$SANDBOX/curl.argv" && ! grep -qF 'IP Address' "$SANDBOX/curl.argv"; then
    pass "handleWarning: the address is not in the report to the server"
else
    fail "handleWarning: the address is not in the report to the server" "$(tr '\n' '|' < "$SANDBOX/curl.argv")"
fi

# Before the network is up: no line, and no error text from the lookup.
for screen in displayBanner 'handleError x' 'handleWarning x'; do
    net "" "$LO4" "$LO6"
    run "$WEB" "$screen"
    if printf '%s\n' "$OUT" | grep -e 'IP Address' -e 'RTNETLINK' >/dev/null; then
        fail "$screen with no network: no line and no error" "$OUT"
    else
        pass "$screen with no network: no line and no error"
    fi
done
net "" "$LO4"
run "$WEB" 'displayBanner'
check "banner with no address still returns 0" "$RC" 0

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
