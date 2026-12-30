#!/bin/bash
#
# A disk wipe and a password reset ask the server directly before they change
# the disk, and stop when the task was canceled (fogproject#4443).
#
#  1. taskStarted: 1 only for a task boot whose task the server calls gone three
#     times. No answer, an old server and a boot with no task return 0.
#  2. It posts the task id when the server gave one.
#  3. fog.wipe asks after the countdown, and erases nothing for a canceled task.
#  4. fog.chntpw changes nothing for a canceled task.
#  5. fog.testdisk and fog.photorec check in, and run with every answer.
#
# Usage: bash tests/checks/task-started.sh
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT
fails=0
note() {
    if [[ $2 == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=1; fi
}

{
    echo 'dots() { :; }; debugPause() { :; }; usleep() { echo "SLEEP $1"; }; dmidecode() { echo UUID; }; sbStateField() { :; }'
    echo 'reportTokenField() { printf %s "$TOKEN"; }'
    echo 'callServer() { echo "POST $2"; serverBody=""; serverTask=""; serverReason=""
        case $ANSWER in go) serverBody="##@GO" ;; gone) serverBody="No active task"; serverTask=none ;;
        old) serverBody="No active task" ;; down) serverReason="no answer" ;;
        late) serverBody="No active task"; serverTask=none; late=$((late + 1)); [[ $late -lt 3 ]] || serverBody="##@GO" ;; esac; }'
    sed -n '/^taskStarted() {/,/^}/p' "$OVERLAY/usr/share/fog/lib/funcs.sh"
} > "$WORK/lib.sh"

# 1. answer, taskinfo, token -> return value
check() { (ANSWER=$1 taskinfo=$2 TOKEN=$3; . "$WORK/lib.sh"; taskStarted >/dev/null; echo $?); }
note "a running task goes on" "$(check go 1 x)" 0
note "a canceled task stops" "$(check gone 1 '')" 1
note "a canceled task of a USB boot stops" "$(check gone '' '&fogreporttoken=x')" 1
note "a boot with no task goes on" "$(check gone '' '')" 0
note "a server that does not answer does not stop the task" "$(check down 1 x)" 0
note "an old server does not stop the task" "$(check old 1 x)" 0
note "one bad answer does not stop the task" "$(check late 1 x)" 0
# 2.
post() { (ANSWER=go; mac=aa; . "$WORK/lib.sh"; taskStarted | awk '/^POST/ { print $2 }'); }
note "the post has the task id" "$(fogtaskid=7 post)" "sysuuid=uuid&mac=aa&taskid=7"
note "the post has no empty task id" "$(fogtaskid='' post)" "sysuuid=uuid&mac=aa"

# 3 to 5. The real scripts, with doubles for the tools.
cat > "$WORK/funcs.sh" <<EOF
clearScreen() { :; }; displayBanner() { :; }; ensureStorageFamily() { :; }
getHardDisk() { hd=/dev/zz; }; getAllHardDisks() { disks="/dev/zz"; }; getPartitions() { parts="/dev/zz1"; }
getSAMLoc() { sam="$WORK/sam"; }; mount() { :; }; umount() { :; }
wipeDisk() { echo "CHANGE wipe"; }; chntpw() { echo "CHANGE password" >&3; }
testdisk() { echo "TOOL testdisk"; }; photorec() { echo "TOOL photorec"; }
handleError() { echo "STOP \$1"; exit 1; }
. "$WORK/lib.sh"
EOF
: > "$WORK/sam"
echo 'echo COMPLETE' > "$WORK/complete"
run() {
    sed -e "s#/usr/share/fog/lib/funcs.sh#$WORK/funcs.sh#; s#/bin/fog.nonimgcomplete#$WORK/complete#; s#/usr/share/fog/lib/EOFCHNTPW#/dev/null#" \
        -e "s#/ntfs#$WORK/ntfs#g; s#/images#$WORK/images#g; s#/tmp/mount-output#$WORK/mount-output#g" "$OVERLAY/bin/$1" > "$WORK/run"
    ANSWER=$2 taskinfo=1 TOKEN='' winuser=x wipemode=fast seconds=60 bash "$WORK/run" 3>&1 2>&1 |
        grep -oE '^(CHANGE [a-z]*|STOP This task was canceled|TOOL [a-z]*|COMPLETE|POST|SLEEP 60000000)' | uniq | tr '\n' ' '
}
note "a wipe asks after the countdown" "$(run fog.wipe go)" "SLEEP 60000000 POST CHANGE wipe COMPLETE "
note "a canceled wipe erases nothing" "$(run fog.wipe gone)" "SLEEP 60000000 POST STOP This task was canceled "
note "a password reset asks first" "$(run fog.chntpw go)" "POST CHANGE password COMPLETE "
note "a canceled password reset changes nothing" "$(run fog.chntpw gone)" "POST STOP This task was canceled "
note "Test Disk checks in" "$(run fog.testdisk go)" "POST TOOL testdisk COMPLETE "
note "File Recovery checks in" "$(run fog.photorec go)" "POST TOOL photorec COMPLETE "
note "Test Disk runs with every answer" "$(run fog.testdisk gone)" "POST TOOL testdisk COMPLETE "
exit $fails
