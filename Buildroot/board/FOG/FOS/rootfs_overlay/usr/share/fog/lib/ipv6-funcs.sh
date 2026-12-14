#!/bin/bash
#
# The IPv6 bring-up of FOS. S40network and funcs.sh both source this file.
#
# The kernel's per-interface IPv6 switches.
ipv6Conf=/proc/sys/net/ipv6/conf
# Seconds to wait for an old udhcpc6 to exit after its release.
udhcpc6StopWait=3
# Seconds a stateful udhcpc6 request may take before FOS gives up on it.
# busybox 1.37 udhcpc6 restarts its count on every status-code reply, for
# example NoAddrsAvail, so -n -t 2 never ends the client. A server that has
# no address for FOS then held boot forever, and the SLAAC fallback never ran
# (fogproject#2195). The normal -T 2 -t 2 exchange is well inside this.
udhcpc6Limit=10

# True when the interface has a usable IPv6 address of scope $2 (global or link).
# An address in duplicate address detection (tentative), or one that failed
# it, is not usable.
hasIPv6Address() {
    /sbin/ip -6 -o addr show dev "$1" scope "$2" 2>/dev/null | grep -qv -e tentative -e dadfailed
}

# Wait until the interface has a usable IPv6 address, for at most $3 seconds.
# $1 = interface, $2 = scope (global or link).
waitForIPv6Address() {
    local waited=0
    until hasIPv6Address "$1" "$2" || [[ $waited -ge $3 ]]; do
        let waited+=1
        sleep 1
    done
    hasIPv6Address "$1" "$2"
}

# Stop a udhcpc6 from an earlier attempt, and wait until it has exited.
# Its exit releases the lease and runs deconfig. A new client that starts
# before that ends can lose its address and DNS lines to the old deconfig.
stopUdhcpc6() {
    local waited=0
    killall udhcpc6 2>/dev/null || return 0
    while pidof udhcpc6 >/dev/null && [[ $waited -lt $udhcpc6StopWait ]]; do
        let waited+=1
        sleep 1
    done
}

# Get an IPv6 address and the DNS servers on one interface. $1 = interface.
# This turns IPv6 on for the interface.
# It first waits a short time for a SLAAC address. With one, it sends only the
# stateless request for the DNS servers. A server that has no address for FOS
# (DHCPv6 for boot only, SLAAC for the address) then prints no NAK lines and
# costs no wait (fogproject#2780). Without one, it runs the stateful udhcpc6,
# with a short time limit, and then waits for SLAAC again. Busybox cannot read
# the router's M flag. So the stateful request is how a DHCPv6-only network is
# found: that network gives no SLAAC address.
getIPv6Address() {
    local iface=$1
    local raWait=10     # seconds to wait for the router advertisement
    local dadWait=5     # seconds to wait for duplicate address detection
    # Seconds to wait for a SLAAC address before the stateful request. The
    # kernel sends a router solicitation when IPv6 comes on. The answer and
    # duplicate address detection usually take 1 to 2 seconds. A DHCPv6-only
    # network pays this wait once per attempt.
    local slaacWait=4
    # -n: give up when the server does not answer. -R: release the lease on exit.
    # -T 2 -t 2: send two requests, two seconds apart.
    local dhcp6Opts="-n -R -T 2 -t 2"
    # A kernel without IPv6 (ipv6.disable=1) has no switch, and no IPv6.
    if [[ ! -e $ipv6Conf/$iface/disable_ipv6 ]]; then
        echo "IPv6 is not available in this kernel."
        return 1
    fi
    echo 0 > "$ipv6Conf/$iface/disable_ipv6"
    # Two clients must never run on one interface.
    stopUdhcpc6
    # udhcpc6 needs the link-local address of the interface to send its requests
    waitForIPv6Address $iface link $dadWait
    if waitForIPv6Address $iface global $slaacWait; then
        echo "Using the SLAAC address on $iface. Not asking DHCPv6 for an address."
        # A global address is what counts. No answer to the stateless DNS request is not fatal.
        timeout $udhcpc6Limit /usr/bin/udhcpc6 -i $iface $dhcp6Opts -l
        return 0
    fi
    # timeout ends a client stuck on NoAddrsAvail (see udhcpc6Limit). After a
    # lease the client forks to the background and this call returns at once,
    # so the limit never touches a held lease.
    if timeout $udhcpc6Limit /usr/bin/udhcpc6 -i $iface $dhcp6Opts; then
        # A lease. Its client keeps running and holds the address, so never
        # stop it here. Wait for duplicate address detection to finish.
        waitForIPv6Address $iface global $((dadWait + raWait)) && return 0
        echo "No global IPv6 address on $iface."
        return 1
    fi
    # No lease. With -n the client has exited, so only SLAAC can give the address.
    if ! waitForIPv6Address $iface global $raWait; then
        echo "No global IPv6 address on $iface."
        return 1
    fi
    # A global address is what counts. No answer to the stateless DNS request is not fatal.
    timeout $udhcpc6Limit /usr/bin/udhcpc6 -i $iface $dhcp6Opts -l
    return 0
}
