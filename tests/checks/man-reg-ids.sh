#!/bin/bash
#
# Assertion harness for the typed-ID prompt in bin/fog.man.reg (fos#317).
#
#   tests/checks/man-reg-ids.sh [path/to/fog.man.reg]
#
# The server ignores an ID that it does not know. So a wrong number was
# accepted with no message, and the host was registered without that choice:
#
#   - an ID that is not in the server's listing is asked again;
#   - with several IDs, one unknown ID asks for all of them again;
#   - an ID typed at the pause of a long listing gets the same check;
#   - 0 and Enter still mean none;
#   - with no listing to compare with, the ID is accepted, as before.
#
# The functions are cut out by their own braces, as man-reg-fields.sh does.
# Pass an older fog.man.reg to watch this fail on unfixed code.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${1:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.man.reg}"
[[ -f $SCRIPT ]] || { echo "ERROR: cannot find $SCRIPT" >&2; exit 2; }
LISTING="$(cat "$HERE/fixtures/grouplisting.txt")"

for fn in checkAndSet idsListed setIDs; do
    eval "$(awk -v fn="$fn" '$0 == fn "() {" {on=1} on {print} on && /^\}$/ {exit}' "$SCRIPT")"
done

fails=0
check() {
    [[ $1 == "$2" ]] && return 0
    echo "FAIL: $3"
    echo "      expected: $2"
    echo "      got:      $1"
    fails=$((fails + 1))
}
callServer() {
    serverBody="$LISTING"
    serverReason=""
}
clearScreen() { :; }
OUT=$(mktemp)
trap 'rm -f "$OUT"' EXIT
# $1 the answers, $2 true for several IDs, $3 lines before a listing pauses.
ask() {
    picked=""
    setIDs picked group "$2" "" "${3:-20}" <<< "$1" > "$OUT"
    # Enter and 0 store a plain 0; an ID is stored as base64.
    [[ $picked == 0 ]] && GOT=0 || GOT=$(printf '%s' "$picked" | base64 -d)
    REFUSED=$(grep -c 'There is no group with ID' "$OUT")
}

ask $'22' ""
check "$GOT/$REFUSED" "22/0" 'a listed ID is accepted'
ask $'999\n22' ""
check "$GOT/$REFUSED" "22/1" 'an unknown ID is asked again'
ask $'2\n28' ""
check "$GOT/$REFUSED" "28/1" 'a part of a listed ID is not a listed ID'
ask $'abc\n22' ""
check "$GOT" "22" 'text is asked again, as before'
ask $'022' ""
check "$REFUSED" "0" 'a leading zero names the same ID'
ask $'18446744073709551644\n22' ""
check "$GOT/$REFUSED" "22/1" 'a number that wraps past 64 bits onto a listed ID is asked again'
ask $'28,999\n28,18' true
check "$GOT/$REFUSED" "28,18/1" 'one unknown ID in several asks again'
ask $',28,,18,' true
check "$GOT/$REFUSED" "28,,18/0" 'stray commas are no unknown ID'
ask $'?\n999\n18' "" 2
check "$GOT/$REFUSED" "18/1" 'an unknown ID at the pause of a listing is asked again'
ask $'?\n28,1' true 2
check "$GOT/$REFUSED" "28,1/0" 'listed IDs at the pause of a listing are accepted'
ask '0' ""
check "$GOT/$REFUSED" "0/0" '0 means none'
ask '' ""
check "$GOT/$REFUSED" "0/0" 'Enter means none'
LISTING="There are no groups on this server"
ask '999' ""
check "$GOT/$REFUSED" "999/0" 'with no listing, the ID is accepted'

if [[ $fails -gt 0 ]]; then
    echo "$fails check(s) failed"
    exit 1
fi
echo "OK: man-reg-ids"
