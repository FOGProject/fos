#!/bin/bash
#
# Assertion harness for the hostname question of bin/fog.man.reg (fogproject#4315).
#
#   tests/checks/man-reg-hostname.sh [path/to/fog.man.reg]
#
# Enter alone went on with an empty name, and the server refused the registration
# after the last question. What has to hold:
#
#   - the question shows the first MAC address without the colons, and Enter takes it;
#   - a typed name is sent as it was typed;
#   - a name that the server refuses is asked again, with the reason of the server;
#   - with no MAC address, the question has no default.
#
# The question is cut out of the script and runs alone. callServer is a double.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${1:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.man.reg}"
[[ -f $SCRIPT ]] || { echo "ERROR: cannot find $SCRIPT" >&2; exit 2; }
QUESTION=$(awk '/^realdoimage=""$/ {on=1} on {print} on && /^done$/ {exit}' "$SCRIPT")
[[ $QUESTION == *"Enter hostname"* ]] || { echo "ERROR: cannot read the question from $SCRIPT" >&2; exit 2; }
fails=0
check() {
    if [[ $1 == "$2" ]]; then echo "ok    $3"; return; fi
    echo "FAIL  $3"; echo "      expected: $2"; echo "      got:      $1"
    fails=$((fails + 1))
}
# ask <MAC list> <typed lines>: sets OUT, and SENT to the names that the server got
ask() {
    local log=$(mktemp) || exit 1
    OUT=$(
        mac=$(echo "$1" | base64)
        web="http://server/fog/"
        usleep() { :; }
        callServer() {
            local name=$(base64 -d <<< "${2#host=}")
            echo "<$name>" >> "$log"
            serverReason=""
            serverBody="#!ok"
            [[ -n $name && $name != *" "* ]] || serverBody="REFUSED"
            # The old server let an empty name pass, so stop a loop that has no input
            [[ $(wc -l < "$log") -lt 5 ]] || serverBody="#!ok"
        }
        eval "$QUESTION" <<< "$2"
    )
    SENT=$(tr '\n' ' ' < "$log")
    rm -f "$log"
}
ask "aa:bb:cc:dd:ee:ff|00:11:22:33:44:55" ""
check "$SENT" "<aabbccddeeff> " "Enter takes the first MAC address"
check "$OUT" " * Enter hostname for this computer [aabbccddeeff]: " "the question shows it"
ask "aa:bb:cc:dd:ee:ff" "   "
check "$SENT" "<aabbccddeeff> " "spaces alone count as Enter"
ask "aa:bb:cc:dd:ee:ff" "PC-01"
check "$SENT" "<PC-01> " "a typed name wins"
ask "aa:bb:cc:dd:ee:ff" $'my pc\nPC-02'
check "$SENT" "<my pc> <PC-02> " "a refused name is asked again"
check "$(grep -c REFUSED <<< "$OUT")" 1 "... with the reason of the server"
ask "aa:bb:cc:dd:ee:ff" "abcdefghijklmnopq"
check "$SENT" "<abcdefghijklmno> " "a long name is cut to 15 characters"
ask "" "PC-03"
check "$OUT" " * Enter hostname for this computer: " "no MAC address: no default"
[[ $fails -eq 0 ]]
