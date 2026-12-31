#!/bin/bash
# fog.inventory shows what the server answered (fos#375). It printed "Done"
# for a refusal too, so nobody saw that the inventory was missing.
cd "$(dirname "$0")/../.." || exit 1
script=Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.inventory
part="$(sed -n '/^count=0$/,/^debugPause$/p' "$script")"
[[ -n $part ]] || { echo "FAIL: the send loop was not found"; exit 1; }

fails=0
check() { # name, answer of the server, text that must show, text that must not
    local out
    out="$(
        answer="$2"
        dots() { :; }
        debugPause() { :; }
        usleep() { :; }
        reportTokenField() { :; }
        callServer() { serverBody="$answer"; serverReason="no reply"; }
        eval "$part"
    )"
    if [[ $out == *"$3"* && ( -z $4 || $out != *"$4"* ) ]]; then
        echo "ok: $1"
    else
        echo "FAIL: $1: $out"
        fails=$((fails + 1))
    fi
}
check "a stored inventory says Done" "Done" "Done" ""
check "a refusal shows its reason" "Invalid Host" "Invalid Host" "Done"
check "a translated answer shows as it is" "Fertig" "Fertig" "Done"
check "control characters do not reach the screen" $'Invalid\e[2JHost' "Invalid [2JHost" $'\e'
check "no answer says that it goes on" "" "Continuing without inventory" "Done"
exit $((fails > 0))
