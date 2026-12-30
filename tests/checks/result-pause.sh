#!/usr/bin/env bash
#
# A task that shows results goes on by itself (fogproject#4438).
#
#  1. resultPause() waits 10 seconds, and in a debug task for a person.
#  2. No bin/fog.* script of such a task has a wait of its own.
#  3. fog.surfacetest tests every disk without a key press, and the task log
#     gets the bad blocks and a test that did not finish. A good disk gets none.
#
# Usage: bash tests/checks/result-pause.sh
# Exit status 0 = pass, 1 = fail.

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OVERLAY="$ROOT/Buildroot/board/FOG/FOS/rootfs_overlay"
FUNCS="$OVERLAY/usr/share/fog/lib/funcs.sh"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
fails=0
note() {
    if [[ $2 == "$3" ]]; then
        echo "ok   $1"
    else
        echo "FAIL $1: got '$2', want '$3'"
        fails=1
    fi
}

# 1. The two functions as they ship, with a read that only says how it waits.
sed -n '/^debugPause() {/,/^}/p; /^resultPause() {/,/^}/p' "$FUNCS" > "$WORK/pause.sh"
waits() {
    isdebug="$1" bash -c '. "$1"; read() { echo "read $1 $2"; return 1; }; resultPause; echo "status $?"' - "$WORK/pause.sh" | grep -v Press | tr '\n' ' '
}
note "a normal task waits 10 seconds and goes on" "$(waits "")" "read -t 10 status 0 "
note "a debug task waits for a person" "$(waits yes | cut -d' ' -f1-2)" "read -p"

# 2. sysinfo and man.reg are used by a person at the keyboard.
own=""
for f in "$OVERLAY"/bin/fog.*; do
    case ${f##*/} in fog.sysinfo|fog.man.reg) continue ;; esac
    grep -q 'Press \[Enter\]' "$f" && own+="${f##*/} "
done
note "no task has a wait of its own" "$own" ""

# 3. Three disks: good, two bad blocks, and one that stops with an error.
cat > "$WORK/funcs.sh" <<'S'
clearScreen() { :; }; displayBanner() { :; }; dots() { :; }; debugPause() { :; }; usleep() { :; }
dmidecode() { echo uuid; }; sbStateField() { :; }
handleError() { echo "handleError $1"; exit 1; }
callServer() { serverBody='##@GO'; }
getAllHardDisks() { disks="/dev/good /dev/bad /dev/broken"; }
reportToServer() { echo "REPORT $1 $2"; }
resultPause() { echo PAUSE; }
badblocks() {
    case $2 in
        */bad) printf '12\n13\n' ;;
        */broken) echo 7; return 1 ;;
    esac
}
S
echo 'echo COMPLETE' > "$WORK/complete"
sed -e "s#/usr/share/fog/lib/funcs.sh#$WORK/funcs.sh#; s#/bin/fog.nonimgcomplete#$WORK/complete#; s#/tmp/badblocks.found#$WORK/found#g" \
    "$OVERLAY/bin/fog.surfacetest" > "$WORK/surfacetest"
out=$(web=x mac=m bash "$WORK/surfacetest" < /dev/null 2>&1)
note "each disk is tested, then the task completes" "$(grep -c '^PAUSE$' <<< "$out") $(tail -1 <<< "$out")" "3 COMPLETE"
note "the task log gets the two disks with a problem" "$(grep '^REPORT' <<< "$out")" \
"REPORT warning Disk Surface Test: bad blocks found on /dev/bad: 2.
REPORT warning Disk Surface Test: the test of /dev/broken did not finish (badblocks exit status 1). Bad blocks found before that: 1."
exit $fails
