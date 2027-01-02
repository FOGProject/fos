#!/bin/bash
# Run the init caller with synthetic console input and no host power commands.
set -eu
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OVERLAY="$ROOT/Buildroot/board/FOG/FOS/rootfs_overlay"
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

sed -n '/^captureFailureHold() {/,/^}/p' "$OVERLAY/usr/share/fog/lib/funcs.sh" |
    sed "s@/dev/console@$SANDBOX/console@" > "$SANDBOX/funcs"
cat >> "$SANDBOX/funcs" <<'STUBS'
loadTaskInfo() { :; }
setTaskMac() { :; }
mdadm() { :; }
usbDebugTask() { return 1; }
readEndSettings() { :; }
continueIntoFirmware() { echo firmware; }
resolveShutdown() { :; }
fog() {
    if [[ $outcome == completed ]]; then
        touch "$SANDBOX/fog.capture-complete"
    fi
    [[ -z ${usbTask-} ]] || touch "$SANDBOX/fog.clientcapture"
    [[ $outcome != failed ]]
}
poweroff() { echo "poweroff $*"; [[ ${powerWorks:-1} == 1 ]]; }
reboot() { echo reboot; }
# Stop a hold loop when the fake console closes or poweroff has returned.
sleep() { exit 42; }
STUBS
printf 'captureOsAtBoot() { echo detection; }\ncaptureOsFirst() { :; }\n' > "$SANDBOX/capture-os"
sed -e '/^\[\[ ! -h /d' \
    -e "s@/tmp/@$SANDBOX/@g" \
    -e "s@/usr/share/fog/lib/funcs.sh@$SANDBOX/funcs@" \
    -e "s@/usr/share/fog/lib/capture-os.sh@$SANDBOX/capture-os@" \
    "$OVERLAY/etc/init.d/S99fog" > "$SANDBOX/init"

run() {
    local result=0
    printf '%s' "$4" > "$SANDBOX/console"
    SANDBOX="$SANDBOX" type=up fogtaskid="${5-41}" isdebug= mdraid=false keymap= shutdown=0 \
        clientcapture="$1" outcome="$2" powerWorks="$3" \
        bash "$SANDBOX/init" > "$SANDBOX/output" 2>&1 || result=$?
    return "$result"
}

contains() {
    grep -Fxq "$1" "$SANDBOX/output" || {
        cat "$SANDBOX/output" >&2
        echo "Expected: $1" >&2
        exit 1
    }
}

noReboot() {
    if grep -Eq '^(reboot|firmware)$' "$SANDBOX/output"; then
        cat "$SANDBOX/output" >&2
        exit 1
    fi
}

run '' failed 1 ''
contains reboot
run 41 completed 1 ''
contains reboot
contains detection

for id in '' 42; do
    result=0
    run 41 completed 1 '' "$id" || result=$?
    [[ $result == 42 ]]
    contains "FOG did not identify an active capture task for this boot."
    noReboot
done

# The previous run wrote a completion marker. A new run must discard it.
result=0
run 41 unconfirmed 1 '' || result=$?
[[ $result == 42 ]]
contains "FOG could not confirm that the capture completed."
noReboot

result=0
run 41 failed 1 $'wrong\nretry\n' || result=$?
[[ $result == 42 ]]
contains 'Type retry or cancel.'
contains 'Check the previous task in FOG if its result is uncertain. Start from network boot and choose Capture Image again.'
contains 'poweroff -f'
noReboot

result=0
run 41 failed 0 $'cancel\n' || result=$?
[[ $result == 42 ]]
contains 'poweroff -f'
contains 'Power-off failed. The computer will stay here.'
noReboot

result=0
run 41 failed 1 $'cancel\n' || result=$?
[[ $result == 42 ]]
contains 'poweroff -f'
noReboot

# A USB boot: S99fog has no clientcapture, and fog says that the menu started it.
for outcome in failed unconfirmed; do
    result=0
    usbTask=1 run '' "$outcome" 1 '' '' || result=$?
    [[ $result == 42 ]]
    contains "FOG could not confirm that the capture completed."
    noReboot
done
usbTask=1 run '' completed 1 '' ''
contains reboot
# The file of that run does not hold the next task.
run '' failed 1 '' ''
contains reboot
grep -Fq ': > /tmp/fog.clientcapture' "$OVERLAY/bin/fog"

sed -n '/^checkin() {/,/^}/p' "$OVERLAY/bin/fog.checkin" > "$SANDBOX/checkin"
checkRequest() (
    . "$SANDBOX/checkin"
    local tokenField="$3" serverCode="${4-200}"
    clientcapture="$1" fogtaskid="$2" web='http://fixture/' type=up fogCaptureSource=''
    dots() { :; }
    debugPause() { :; }
    handleError() { exit 43; }
    reportTokenField() { printf '%s' "$tokenField"; }
    captureOsAssertSource() { :; }
    callServer() {
        printf '%s' "$2" > "$SANDBOX/request"
        serverBody='##@GO'
        serverStatus="$serverCode"
        serverTask=''
    }
    checkin 'type=up' Pre_Stage1.php
)
checkRequest 41 41 '&fogreporttoken=fixture'
[[ $(cat "$SANDBOX/request") == 'type=up&taskid=41&clientcapture=41&fogreporttoken=fixture' ]]
result=0
checkRequest 41 42 '&fogreporttoken=fixture' || result=$?
[[ $result == 43 ]]
result=0
checkRequest 41 41 '' || result=$?
[[ $result == 43 ]]
result=0
checkRequest 41 41 '&fogreporttoken=fixture' 500 || result=$?
[[ $result == 43 ]]
checkRequest '' '' ''
[[ $(cat "$SANDBOX/request") == 'type=up' ]]

echo 'PASS client capture hold'
