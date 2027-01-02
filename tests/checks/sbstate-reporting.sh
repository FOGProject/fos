#!/bin/bash
#
# Assertion harness for the Secure Boot state FOS reports on every run
# (fogproject#3176).
#
#   tests/checks/sbstate-reporting.sh [path/to/rootfs_overlay]
#
# The server records hosts.hostSbState from the word sbState() prints, sent as
# the field sbStateField() builds. Every post that starts a task, or carries
# the inventory, must send it, so every FOS run reports the state:
#
#   - fog.checkin, the check-in of deploy, capture, multicast and the
#     inventory task (fog.inventory sources it when deployed=1);
#   - the other posts to Pre_Stage1.php: five tasks (diskdiag, firmware,
#     netdiscovery, perftest, surfacetest) and fwCheckIn() in fwupd-funcs.sh
#     (fwupdate, fwdbx), and fwStageCheckIn() there, which posts to
#     mc_checkin.php (a multicast deploy). This is a SWEEP over bin/ and lib/, so a
#     new task script that checks in without the field fails here;
#   - fog.inventory, for registration, which makes no check-in.
#
# sbStateField() lives in funcs.sh and loads secureboot-funcs.sh on first
# use, so every script that sources funcs.sh has it. The word is sent plain,
# not base64: the server reads it raw.
#
# Then sbStateField() runs on this machine, with the word checked against the
# five the server accepts. That covers the build host's own state (nonefi in a
# container, or a real UEFI reading), not each branch; the branches are
# tests/checks/secureboot.sh's job.
#
# Pass an older overlay to watch this fail on unfixed code.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${1:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
BIN="$OVERLAY/bin"
FUNCS="$OVERLAY/usr/share/fog/lib/funcs.sh"
SBFUNCS="$OVERLAY/usr/share/fog/lib/secureboot-funcs.sh"
for f in "$BIN/fog.checkin" "$BIN/fog.inventory" "$FUNCS" "$SBFUNCS"; do
    [[ -f $f ]] || { echo "ERROR: cannot find $f" >&2; exit 2; }
done

pass=0
fail=0
check() {
    if [[ $2 == "$3" ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        echo "FAIL: $1"
        echo "      expected: $3"
        echo "      actual:   $2"
    fi
}
count() { grep -cF -- "$1" "$2"; }
# The line number of the first line that holds $1, or 0.
lineof() { grep -nF -- "$1" "$2" | head -n 1 | cut -d: -f1 | grep . || echo 0; }

check "funcs.sh defines sbStateField once" \
    "$(grep -c '^sbStateField() {' "$FUNCS")" "1"
# The top of funcs.sh keeps its source list: 43 harnesses copy it.
check "funcs.sh does not source secureboot-funcs.sh at the top" \
    "$(sed -n '1,10p' "$FUNCS" | grep -c 'secureboot-funcs')" "0"

# fog.checkin builds its poststring, adds the field, then sends it.
field='poststring="${poststring}$(sbStateField)"'
check "fog.checkin adds the field to the check-in post" "$(count "$field" "$BIN/fog.checkin")" "1"
built=$(lineof 'poststring="sysuuid=${sysuuid}&mac=$mac&type=$type$(taskHardwareIdentity)"' "$BIN/fog.checkin")
added=$(lineof "$field" "$BIN/fog.checkin")
sent=$(lineof 'checkin "$poststring" "$php_post"' "$BIN/fog.checkin")
check "fog.checkin adds the field between building and sending the post" \
    "$([[ $built -gt 0 && $built -lt $added && $added -lt $sent ]] && echo yes)" "yes"

check "fog.inventory adds the field to the inventory post" "$(count "$field" "$BIN/fog.inventory")" "1"
added=$(lineof "$field" "$BIN/fog.inventory")
sent=$(lineof 'service/inventory.php' "$BIN/fog.inventory")
check "fog.inventory adds the field before it sends the post" \
    "$([[ $added -gt 0 && $added -lt $sent ]] && echo yes)" "yes"

# The sweep: every other script that posts a check-in sends the field on
# that same line.
direct=0
while IFS= read -r hit; do
    direct=$((direct + 1))
    file=${hit%%:*}
    case $hit in
        *'$(sbStateField)'*) ok=yes ;;
        *) ok=no ;;
    esac
    check "$(basename "$file") sends the field on its own check-in" "$ok" "yes"
done < <(grep -H -E 'service/(Pre_Stage1|mc_checkin)\.php' "$BIN"/* "$OVERLAY"/usr/share/fog/lib/*.sh \
    | grep -v '^[^:]*/fog\.checkin:' | grep -v -E '^[^:]*:[[:space:]]*#' | grep 'callServer')
check "the sweep found the eight other check-ins (five tasks, fwCheckIn, fwStageCheckIn and taskStarted)" "$direct" "8"

# The field itself: sbStateField() cut out of funcs.sh by its braces, with the
# absolute path of secureboot-funcs.sh pointed at this overlay, run on this
# machine.
fn=$(awk '/^sbStateField\(\) \{/,/^\}/' "$FUNCS" \
    | sed "s#/usr/share/fog/lib/secureboot-funcs\.sh#$SBFUNCS#")
out=$(bash -c "$fn"$'\n'"sbStateField" 2>/dev/null)
case $out in
    '&sbstate=nonefi'|'&sbstate=noefivars'|'&sbstate=setup'|'&sbstate=enforcing'|'&sbstate=disabled') ok=yes ;;
    *) ok="no ($out)" ;;
esac
check "sbStateField loads the lib and prints &sbstate= and one of the five words" "$ok" "yes"
# A missing lib prints nothing and does not end a set -e shell.
fn=$(awk '/^sbStateField\(\) \{/,/^\}/' "$FUNCS" \
    | sed "s#/usr/share/fog/lib/secureboot-funcs\.sh#/nonexistent/secureboot-funcs.sh#")
out=$(bash -ec "$fn"$'\n'"f=\$(sbStateField); echo \"[\$f]\"" 2>/dev/null)
check "sbStateField prints nothing when the lib is missing, under set -e" "$out" "[]"

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
