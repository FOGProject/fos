#!/bin/bash
#
# A disk wipe and a password reset ask the server directly before they change
# the disk, and change nothing without its go (fogproject#4443, #4450).
#
#  1. taskStarted: 1 for a task boot whose task the server calls gone three times
#     in a row, 2 for one with no go. One lost answer changes nothing. A boot
#     with no task returns 0, and each request has a time limit.
#  2. It posts the task id when the server gave one.
#  3. fog.wipe asks after the countdown, and erases only after a go.
#  4. fog.chntpw changes a password only after a go.
#  5. A task that stops sends no error report: the server has only the MAC, and
#     would fail the task that replaced this one.
#  6. A go counts only for this task: without a task ID, FOS compares the
#     mode, the kind of wipe and the account with the task the server has now.
#  7. A task that stops leaves /tmp/fog.unfinished, and ends with status 1.
#  8. fog.testdisk and fog.photorec check in, and run with every answer.
#  9. fog.enrollsb and fog.enrollsbforce change a Secure Boot key only after a
#     go. A boot with no task, as from the boot menu, asks nothing
#     (fogproject#4699).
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
    echo 'callServer() { echo "POST $2 LIMIT $3"; serverBody=""; serverTask=""; serverReason=""
        case $ANSWER in go) serverBody="##@GO" ;; gone) serverBody="No active task"; serverTask=none ;;
        old) serverBody="No active task" ;; down) serverReason="no answer" ;;
        esac
        # A list of answers, one for each request; the last one repeats.
        case $ANSWER in *,*) n=$((${n:-0} + 1)); a=$(cut -d, -f$n <<< "$ANSWER"); a=${a:-${ANSWER##*,}}
            case $a in go) serverBody="##@GO" ;; gone) serverBody="No active task"; serverTask=none ;; old) serverBody="text" ;; esac ;; esac; }'
    sed -n '/^taskStarted() {/,/^}/p' "$OVERLAY/usr/share/fog/lib/funcs.sh"
    for f in taskIdField taskKind taskKindIn goIsForThisTask startOrStop hostInfoStatements; do
        sed -n "/^$f() {/,/^}/p" "$OVERLAY/usr/share/fog/lib/funcs.sh"
    done | sed "s#/tmp/#$WORK/#g"
    sed -n '/^sbStartOrStop() {/,/^}/p' "$OVERLAY/usr/share/fog/lib/secureboot-funcs.sh"
    # NOW is what the server has now: mode/wipemode/winuser, or "lost" for no
    # reply. A list works as for ANSWER.
    echo "W='$WORK'"
    cat <<'EOF'
settings() { local IFS=/ n v; set -- $1; for n in mac mode wipemode winuser; do
    if [[ $n == mac ]]; then v=aa; else v=${1-}; shift; fi
    [[ -z $v ]] || printf "[[ -z \$%s ]] && export %s='%s'\n" $n $n "$v"; done; }
fetchHostInfo() { echo "INFO $3"; k=$((${k:-0} + 1)); m=$(cut -d, -f$k <<< "$NOW"); m=${m:-${NOW##*,}}
    [[ $m != lost ]] || return 1; settings "$m" > "$W/hinfo.txt"; }
settings "$BOOT" | sed 's/.*&& //' > "$W/hinfo.continue"
EOF
    echo 'contentCleanup() { :; }; removeFosSecrets() { :; }; resultPause() { :; }'
} > "$WORK/lib.sh"

# 1. answer, taskinfo, token -> return value
check() { (ANSWER=$1 taskinfo=$2 TOKEN=$3; . "$WORK/lib.sh"; taskStarted >/dev/null; echo $?); }
note "a running task goes on" "$(check go 1 x)" 0
note "a canceled task stops" "$(check gone 1 '')" 1
note "a canceled task of a USB boot stops" "$(check gone '' '&fogreporttoken=x')" 1
note "a boot with no task goes on" "$(check gone '' '')" 0
note "a server that does not answer gives no go" "$(check down 1 x)" 2
note "another answer gives no go" "$(check old 1 x)" 2
note "a USB boot without an answer gets no go" "$(check down '' '&fogreporttoken=x')" 2
note "a boot with no task goes on without an answer" "$(check down '' '')" 0
note "two answers of gone do not stop the task" "$(check gone,gone,go 1 x)" 0
note "a lost answer does not let a canceled task run" "$(check down,gone,gone,gone 1 x)" 1
note "a lost answer between two others does not either" "$(check gone,down,gone,down,gone 1 x)" 1
note "another answer starts the count again" "$(check gone,gone,old,gone,go 1 x)" 0
note "no answer after gone, gone: no go" "$(check gone,gone,down,down,down 1 x)" 2
note "each request has a time limit" "$(ANSWER=down; . "$WORK/lib.sh"; taskStarted | grep -c 'LIMIT 30')" 3
# 2.
post() { (ANSWER=go; mac=aa; . "$WORK/lib.sh"; taskStarted | awk '/^POST/ { print $2 }'); }
note "the post has the task id" "$(fogtaskid=7 post)" "sysuuid=uuid&mac=aa&taskid=7"
note "the post has the task id in a debug task too" "$(isdebug=yes fogtaskid=7 post)" "sysuuid=uuid&mac=aa&taskid=7"
note "the post has no empty task id" "$(fogtaskid='' post)" "sysuuid=uuid&mac=aa"

# 3 to 5. The real scripts, with doubles for the tools.
cat > "$WORK/funcs.sh" <<EOF
clearScreen() { :; }; displayBanner() { :; }; ensureStorageFamily() { :; }
getHardDisk() { hd=/dev/zz; }; getAllHardDisks() { disks="/dev/zz"; }; getPartitions() { parts="/dev/zz1"; }
getSAMLoc() { sam="$WORK/sam"; }; mount() { :; }; umount() { :; }
wipeDisk() { echo "CHANGE wipe"; }; chntpw() { echo "CHANGE password" >&3; return 2; }
hasBitlockerSignature() { return 1; }; fsTypeSetting() { fstype=ntfs; }; ntfs-3g() { :; }
testdisk() { echo "TOOL testdisk"; }; photorec() { echo "TOOL photorec"; }
sbEnroll() { echo "CHANGE keys"; }; sbReport() { sbNoTask=\${NOTASK-0}; }; sbMaybeConfirmEnrollmentReboot() { :; }
sbState() { echo setup; }; sbPlatformBits() { echo 64; }; sbFetchCert() { :; }; sbCertFingerprint() { :; }
sbEnrollDb() { echo "CHANGE keys"; }; sbKeptReport() { :; }
handleError() { echo "REPORT \$1"; exit 1; }
. "$WORK/lib.sh"
EOF
: > "$WORK/sam"
echo 'echo COMPLETE' > "$WORK/complete"
run() {
    sed -e "s#/usr/share/fog/lib/secureboot-funcs.sh#/dev/null#" \
        -e "s#/usr/share/fog/lib/funcs.sh#$WORK/funcs.sh#; s#/bin/fog.nonimgcomplete#$WORK/complete#; s#/usr/share/fog/lib/EOFCHNTPW#/dev/null#" \
        -e "s#/ntfs#$WORK/ntfs#g; s#/images#$WORK/images#g; s#/tmp/mount-output#$WORK/mount-output#g" "$OVERLAY/bin/$1" > "$WORK/run"
    command rm -f "$WORK/fog.unfinished"
    ANSWER=$2 taskinfo=${TI-1} fogtaskid=${ID-7} NOW=${NOW-lost} BOOT=${BOOT-${MODE:-wipe}/${KIND:-fast}/${WHO:-x}} mode=${MODE:-wipe} TOKEN=${TK-} winuser=${WHO:-x} wipemode=${KIND:-fast} seconds=60 bash "$WORK/run" 3>&1 2>&1 |
        grep -oE '^(CHANGE [a-z]*| \* This task was canceled| \* The FOG server did not (confirm|give)| \* FOG has another task|REPORT|TOOL [a-z]*|COMPLETE|POST|INFO|SLEEP 60000000)' | uniq | tr '\n' ' '
}
note "a wipe asks after the countdown" "$(run fog.wipe go)" "SLEEP 60000000 POST CHANGE wipe COMPLETE "
note "a canceled wipe erases nothing" "$(run fog.wipe gone)" "SLEEP 60000000 POST  * This task was canceled "
note "a wipe without an answer erases nothing" "$(run fog.wipe down)" "SLEEP 60000000 POST  * The FOG server did not confirm "
note "a wipe with another answer erases nothing" "$(run fog.wipe old)" "SLEEP 60000000 POST  * The FOG server did not confirm "
note "a wipe waits for a server that comes back" "$(run fog.wipe down,down,down,down,down,down,down,down,down,down,down,go)" "SLEEP 60000000 POST CHANGE wipe COMPLETE "
note "a wipe that no task started runs without an answer" "$(TI='' run fog.wipe down)" "SLEEP 60000000 POST CHANGE wipe COMPLETE "
other="SLEEP 60000000 POST INFO  * FOG has another task "
same="SLEEP 60000000 POST INFO CHANGE wipe COMPLETE "
note "without a task ID, the go of the same task counts" "$(ID='' NOW=wipe/fast/x run fog.wipe go)" "$same"
note "fastwipe and fast are the same" "$(ID='' KIND=fastwipe NOW=wipe/fastwipe/x run fog.wipe go)" "$same"
note "the go of a capture that replaced the wipe does not count" "$(ID='' NOW=/ run fog.wipe go)" "$other"
note "the go of another kind of task does not count" "$(ID='' NOW=checkdisk run fog.wipe go)" "$other"
note "the go of another kind of wipe does not count" "$(ID='' NOW=wipe/full/x run fog.wipe go)" "$other"
note "without the task settings the go does not count" "$(ID='' NOW=lost run fog.wipe go)" "SLEEP 60000000 POST INFO  * The FOG server did not give "
note "FOS asks for the task settings again" "$(ID='' NOW=lost,lost,wipe/fast/x run fog.wipe go)" "$same"
note "a wipe that no task started asks for no settings" "$(TI='' ID='' run fog.wipe go)" "SLEEP 60000000 POST CHANGE wipe COMPLETE "
note "a task ID of another task does not count" "$(BOOT=/ run fog.wipe go)" "SLEEP 60000000 POST  * FOG has another task "
note "a USB boot with a task ID compares nothing" "$(boottype=usb BOOT=/ run fog.wipe go)" "SLEEP 60000000 POST CHANGE wipe COMPLETE "
note "a wipe typed in another debug task runs" "$(isdebug=yes MODE=onlydebug run fog.wipe gone)" "SLEEP 60000000 CHANGE wipe COMPLETE "
note "a debug wipe task asks" "$(isdebug=yes run fog.wipe gone)" "SLEEP 60000000 POST  * This task was canceled "
note "a task that is not a debug task asks, whatever its mode" "$(MODE=onlydebug run fog.wipe gone)" "SLEEP 60000000 POST  * This task was canceled "
reset() { MODE=winpassreset run fog.chntpw go; }
note "without a task ID, the go of the same password reset counts" "$(ID='' NOW=winpassreset/fast/x reset)" "POST INFO CHANGE password COMPLETE "
note "the go of another account does not count" "$(ID='' NOW=winpassreset/fast/y reset)" "POST INFO  * FOG has another task "
note "an account with a space is the same" "$(ID='' WHO='a b' NOW='winpassreset/fast/a+_+b' reset)" "POST INFO CHANGE password COMPLETE "
note "FOS asks for longer than a lost key blocks, with a limit" "$(ANSWER=go taskinfo=1 NOW=lost; . "$WORK/lib.sh"; startOrStop x | grep -cE '^(SLEEP 5000000|INFO 30)$')" 51
for a in gone down; do
    run fog.wipe $a >/dev/null
    note "a wipe that stops ($a) is not called complete" "$([[ -e $WORK/fog.unfinished ]] && echo yes)" yes
    note "a wipe that stops ($a) ends with status 1" "$(ANSWER=$a taskinfo=1 bash "$WORK/run" >/dev/null 2>&1; echo $?)" 1
done
run fog.wipe go >/dev/null
note "a wipe that ran leaves no mark" "$([[ -e $WORK/fog.unfinished ]] && echo yes)" ""
note "FOS stops after 12 other answers" "$(ANSWER=old taskinfo=1; . "$WORK/lib.sh"; startOrStop x | grep -c '^POST')" 12
note "FOS stops after 12 requests" "$(ANSWER=down taskinfo=1; . "$WORK/lib.sh"; startOrStop x | grep -c '^POST')" 12
note "a password reset asks first" "$(run fog.chntpw go)" "POST CHANGE password COMPLETE "
note "a canceled password reset changes nothing" "$(run fog.chntpw gone)" "POST  * This task was canceled "
note "a password reset without an answer changes nothing" "$(run fog.chntpw down)" "POST  * The FOG server did not confirm "
note "a password reset with another answer changes nothing" "$(run fog.chntpw old)" "POST  * The FOG server did not confirm "
note "a password reset that no task started runs without an answer" "$(TI='' run fog.chntpw down)" "POST CHANGE password COMPLETE "
note "Test Disk checks in" "$(run fog.testdisk go)" "POST TOOL testdisk COMPLETE "
note "File Recovery checks in" "$(run fog.photorec go)" "POST TOOL photorec COMPLETE "
note "File Recovery runs with every answer" "$(run fog.photorec gone)" "POST TOOL photorec COMPLETE "
note "Test Disk runs with every answer" "$(run fog.testdisk gone)" "POST TOOL testdisk COMPLETE "
note "Test Disk runs without an answer" "$(run fog.testdisk down)" "POST TOOL testdisk COMPLETE "
note "File Recovery runs without an answer" "$(run fog.photorec down)" "POST TOOL photorec COMPLETE "
for s in enrollsb enrollsbforce; do
    enroll() { MODE=$s run fog.$s "$1"; }
    note "$s asks first" "$(enroll go)" "POST CHANGE keys COMPLETE "
    note "$s: a canceled task changes no key" "$(enroll gone)" "POST  * This task was canceled "
    note "$s: no answer changes no key" "$(enroll down)" "POST  * The FOG server did not confirm "
    note "$s: another answer changes no key" "$(enroll old)" "POST  * The FOG server did not confirm "
    note "$s: a canceled task of a USB boot changes no key" "$(TI='' TK='&fogreporttoken=x' boottype=usb enroll gone)" "POST  * This task was canceled "
    note "$s: a canceled debug task changes no key" "$(isdebug=yes enroll gone)" "POST  * This task was canceled "
    note "$s: a boot with no task asks nothing" "$(TI='' ID='' NOTASK=1 enroll down | sed 's/COMPLETE //')" "CHANGE keys "
    enroll gone >/dev/null
    note "$s: a canceled task says that no key changed" "$(ANSWER=gone taskinfo=1 mode=$s bash "$WORK/run" 2>&1 | grep -c 'so no Secure Boot key was changed')" 1
done
exit $fails
