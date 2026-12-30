#!/usr/bin/env bash
#
# A task that shows results goes on by itself (fogproject#4438).
#
#  1. resultPause() waits 10 seconds, and in a debug task for a person.
#  2. Each of the seven tasks uses it, and has no wait of its own.
#  3. fog.surfacetest tests every disk without a key press, and the task log
#     gets the bad blocks and a test that did not finish. A good disk gets none.
#     A disk of more than 16 TiB gets larger blocks, or badblocks refuses it.
#  4. fog.testdisk shows its menu, one time for each disk. It was hidden, and
#     waited for a key that nobody could know of.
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

# 2. A read in a while loop, or with a <<<, takes text and is no wait.
own=""
for f in diskdiag firmware fwdbx fwupdate netdiscovery perftest surfacetest; do
    code=$(grep -v '^ *#' "$OVERLAY/bin/fog.$f")
    grep -E '(^|[;&|{(]|then|else|do) *(IFS=[^ ]* +)?read( |$)|Press \[Enter\]' <<< "$code" | grep -Evq 'while .*read|<<<' && own+="$f: own wait "
    [[ $(grep -cE '^ *resultPause$' <<< "$code") -eq 1 ]] || own+="$f: no resultPause "
done
note "each task uses resultPause, and has no wait of its own" "$own" ""

# 3. Three disks: good, two bad blocks, and one that stops with an error.
cat > "$WORK/funcs.sh" <<'S'
clearScreen() { :; }; displayBanner() { :; }; dots() { :; }; debugPause() { :; }; usleep() { :; }
dmidecode() { echo uuid; }; sbStateField() { :; }
handleError() { echo "handleError $1"; exit 1; }
callServer() { serverBody='##@GO'; }
getAllHardDisks() { disks="/dev/good /dev/bad /dev/broken"; }
reportToServer() { echo "REPORT $1 $2"; }
resultPause() { echo PAUSE; }; taskStarted() { :; }
blockdev() { [[ $2 == */bad ]] && echo 24000000000000 || echo 500000000000; }
badblocks() {
    echo "BLOCK $2 $4" >&2
    case $4 in
        */bad) printf '12\n13\n' ;;
        */broken) echo 7; return 1 ;;
    esac
}
S
echo 'echo COMPLETE' > "$WORK/complete"
sed -e "s#/usr/share/fog/lib/funcs.sh#$WORK/funcs.sh#; s#/bin/fog.nonimgcomplete#$WORK/complete#; s#/tmp/badblocks.status#$WORK/status#g" \
    "$OVERLAY/bin/fog.surfacetest" > "$WORK/surfacetest"
out=$(web=x mac=m bash "$WORK/surfacetest" < /dev/null 2>&1)
note "each disk is tested, then the task completes" "$(grep -c '^PAUSE$' <<< "$out") $(tail -1 <<< "$out")" "3 COMPLETE"
note "the bad blocks are on the screen" "$(grep -E '^(7|12|13)$' <<< "$out" | tr '\n' ' ')" "12 13 7 "
note "a large disk gets larger blocks" "$(grep '^BLOCK' <<< "$out" | tr '\n' ' ')" "BLOCK 4096 /dev/good BLOCK 8192 /dev/bad BLOCK 4096 /dev/broken "
note "the task log gets the two disks with a problem" "$(grep '^REPORT' <<< "$out")" \
"REPORT warning Disk Surface Test: bad blocks found on /dev/bad: 2.
REPORT warning Disk Surface Test: the test of /dev/broken did not finish (badblocks exit status 1). Bad blocks found before that: 1."

# 4. A disk with no partition is the reason to run TestDisk, so it gets one too.
{ cat "$WORK/funcs.sh"; echo 'testdisk() { echo "MENU $*"; }; getPartitions() { parts=""; }'; } > "$WORK/funcs2.sh"
sed -e "s#/usr/share/fog/lib/funcs.sh#$WORK/funcs2.sh#; s#/bin/fog.nonimgcomplete#$WORK/complete#" \
    "$OVERLAY/bin/fog.testdisk" > "$WORK/testdisk"
out=$(bash "$WORK/testdisk" < /dev/null 2>&1)
note "TestDisk shows its menu for each disk" "$(grep '^MENU\|^COMPLETE' <<< "$out" | tr '\n' ' ')" "MENU /dev/good MENU /dev/bad MENU /dev/broken COMPLETE "
exit $fails
