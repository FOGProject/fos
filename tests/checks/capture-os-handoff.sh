#!/bin/bash
set -eo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
OVL="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
SANDBOX=$(mktemp -d) || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
# Never the real /tmp of the computer that runs this check
sed "s#/tmp/#$SANDBOX/#g" "$OVL/usr/share/fog/lib/capture-os.sh" > "$SANDBOX/capture-os.sh"
. "$SANDBOX/capture-os.sh"
getHardDisk() {
    [[ $1 == probe && ${resolve:-yes} == yes ]] || return 1
    hd=/dev/vda
    allDisks="$sources"
    matchedDisks="$hd"
}
blkid() { printf '%s' "${member:-}"; }
sleep() { :; }
captureOsDiskSequence() { printf '%s\n' "$sequence"; }
readlink() { printf '%s\n' "${*: -1}"; }
fog.osdetect() {
    printf '{"schema_version":1,"disk":"/dev/vda","status":"%s","candidates":[{"name":"Debian GNU/Linux 12"}]}\n' "${status:-unknown}"
}
dmidecode() { echo 'fixture-uuid'; }
reportTokenField() { echo -n '&fogreporttoken=fixture'; }
taskIdField() { printf '&taskid=%s' "$fogtaskid"; }
sbStateField() { printf '&sbstate=enforcing'; }
handleError() {
    if [[ $1 == 'The capture source changed'* ]]; then
        [[ ${3-} == no-source-recovery ]] || exit 93
    fi
    echo "$*"
    exit 91
}
callServer() {
    serverStatus=200
    if [[ $2 == *'&captureos=choose&'* ]]; then
        [[ $2 == *'&capturediskseq=17&clientcapture=38&fogreporttoken=fixture&capturechoice=9&taskid=38&sbstate=enforcing' ]] || exit 92
        serverBody='##@OS 9'
        return
    fi
    [[ $1 == */service/Pre_Stage1.php &&
        $2 == *'&captureos=prepare&capturetask=38&capturesource=/dev/vda&capturediskseq=17'* &&
        $2 == *'&fogreporttoken=fixture&capturereport='*'&taskid=38&sbstate=enforcing' ]] || exit 92
    calls=$((calls + 1))
    serverBody="$reply"
    [[ $calls -gt ${silent:-0} ]] || serverBody=''
}

type=up imgType=n mdraid=false fdrive='' sources=/dev/vda sequence=17
fogcaptureos=1 fogcaptureauto=1 fogtaskid=38 reply='##@OS 50'
web=http://fixture/ mac=02:00:00:00:00:01 fogtoken=''
prepareCaptureOS
[[ $fogCaptureOsID == 50 && $fogCaptureSource == /dev/vda && $fogCaptureDiskSequence == 17 ]]
[[ $(captureOsFields admit) == *'&captureos=admit&capturetask=38&capturesource=/dev/vda&capturediskseq=17'* ]]
captureOsAssertSource /dev/vda
rc=0
( sequence=18; captureOsAssertSource /dev/vda ) >/dev/null || rc=$?
[[ $rc == 91 ]]
rc=0
( captureOsAssertSource /dev/vdb ) >/dev/null || rc=$?
[[ $rc == 91 ]]
rc=0
( sources='/dev/vda /dev/vdb'; prepareCaptureOS ) >/dev/null || rc=$?
[[ $rc == 91 ]]
rc=0
( fogcaptureos=0; prepareCaptureOS ) >/dev/null || rc=$?
[[ $rc == 91 ]]
rc=0
( reply='##@FAIL No reliable choice'; prepareCaptureOS ) >/dev/null || rc=$?
[[ $rc == 91 ]]
rc=0
( resolve=no; prepareCaptureOS ) >/dev/null || rc=$?
[[ $rc == 91 ]]
(
    clientcapture=38
    reply='##@OS-CHOOSE [{"id":9,"name":"Windows 10"}]'
    chooseCaptureOS() {
        [[ $1 == '[{"id":9,"name":"Windows 10"}]' ]]
        fogCaptureChoice=9
    }
    prepareCaptureOS
    [[ $fogCaptureOsID == 9 ]]
)
fogcaptureauto=0
prepareCaptureOS
[[ -z $fogCaptureSource ]]
status=detected
( prepareCaptureOS ) | grep -Fxq 'Detected on the selected disk: Debian GNU/Linux 12'
prepareCaptureOS
[[ $fogCaptureSource == /dev/vda ]]
# An image that has a system: nothing here may stop its capture.
for case in "reply='##@FAIL No'" "reply=''" "silent=9" "member=isw_raid_member"; do
    calls=0 reply='##@OS 9' silent=0 member=''
    eval "$case"
    prepareCaptureOS > /dev/null
    [[ -z $fogCaptureSource && -z $(captureOsFields admit) ]]
done
# A server that answers late is asked again, for every image.
calls=0 reply='##@OS 9' silent=3 member=''
prepareCaptureOS > /dev/null
[[ $fogCaptureOsID == 9 && $calls == 4 ]]
# One disk of an array is never captured as the system (fogproject#4496).
for member in isw_raid_member ddf_raid_member linux_raid_member; do
    rc=0
    output=$(fogcaptureauto=1; prepareCaptureOS) || rc=$?
    [[ $rc == 91 && $output == *'belongs to a RAID array'* ]]
done
member='' silent=0
# An error in S99fog must not leave the computer at the root shell of init.
bootFails() (
    resolveShutdown() { :; }
    reboot() { echo "reboot $*"; }
    poweroff() { echo poweroff; }
    fogcaptureauto=1 reply='##@FAIL No'
    eval "$1"
    captureOsAtBoot
    echo "goes on"
)
[[ $(bootFails :) == *'reboot -f' ]]
[[ $(bootFails shutdown=1) == *poweroff ]]
# A debug task starts its arrays, and its check-in runs the detection.
[[ $(bootFails isdebug=yes) == 'goes on' ]]
# So does an image that has a system: an array can change which disk is captured.
[[ $(bootFails fogcaptureauto=0) == 'goes on' ]]
[[ $(< "$captureOsDone") == 'at the check-in' ]]
captureOsToken > "$captureOsDone"
# A capture from the boot menu needs a result for its disk, also when the image
# has a system. So it runs before the arrays start, and a member is refused.
[[ $(bootFails 'fogcaptureauto=0 clientcapture=38') == *'reboot -f' ]]
rc=0
output=$(clientcapture=38 member=isw_raid_member; prepareCaptureOS) || rc=$?
[[ $rc == 91 && $output == *'in the FOG web page'* ]]
[[ $(bootFails "reply='##@OS 9'") == *'goes on' ]]
# The check-in runs the detection only for a capture that has none.
[[ -e $captureOsDone ]]
readTaskInfo() { echo "$*" >> "$SANDBOX/asked"; [[ -z $refused ]]; }
contentUpWanted() { [[ -n $https ]]; }
calls=0
captureOsBeforeCheckin
[[ $calls == 0 && ! -e $SANDBOX/asked ]]
rm "$captureOsDone"
unset fogCaptureOsID
boottype=usb captureOsBeforeCheckin > /dev/null
[[ $calls == 1 && $fogCaptureOsID == 9 && ! -e $SANDBOX/asked ]]
rm "$captureOsDone"
taskinfo=1
captureOsBeforeCheckin > /dev/null
[[ $calls == 2 && $(< "$SANDBOX/asked") == ' &taskid=38' ]]
rm "$captureOsDone" "$SANDBOX/asked"
https=1 captureOsBeforeCheckin > /dev/null
[[ $(< "$SANDBOX/asked") == 'up &taskid=38' ]]
unset taskinfo
rm "$captureOsDone"
# A deploy asks for nothing: a new request ends its content token.
(
    type=down taskinfo=1
    rm -f "$SANDBOX/asked"
    contentUpAskAgain() { echo again >> "$SANDBOX/asked"; }
    captureOsBeforeCheckin
    : > "$SANDBOX/fogcontentup.ended"
    captureOsBeforeCheckin
    rm "$SANDBOX/fogcontentup.ended"
    [[ ! -e $captureOsDone && ! -e $SANDBOX/asked ]]
)
rc=0
( taskinfo=1 refused=1; captureOsBeforeCheckin ) > /dev/null || rc=$?
[[ $rc == 91 ]]
# A debug shell, and a new report token, need a new result.
captureOsBeforeCheckin > /dev/null
calls=0
captureOsBeforeCheckin
[[ $calls == 0 ]]
isdebug=yes captureOsBeforeCheckin > /dev/null
[[ $calls == 1 ]]
echo 'another token' > "$captureOsDone"
captureOsBeforeCheckin > /dev/null
[[ $calls == 2 ]]
captureOsBeforeCheckin > /dev/null
resolve=no
prepareCaptureOS
[[ -z $fogCaptureSource ]]
fogcaptureos=0 fogcaptureauto=0
prepareCaptureOS
[[ -z $fogCaptureSource ]]

exerciseErrorRecovery() (
    # Load the real handler with doubles for its system and reporting calls.
    eval "$(sed -n '/^handleError() {$/,/^}$/p' "$OVL/usr/share/fog/lib/funcs.sh")"
    forgetLuksPass() { :; }
    touch() { :; }
    resetTerminal() { :; }
    closeLayer() { :; }
    closeClearKeyPart() { :; }
    closeLuks() { :; }
    contentCleanup() { :; }
    rm() { :; }
    removeFosSecrets() { :; }
    printClientAddresses() { :; }
    debugPause() { :; }
    restoreSourceTableOnError() { echo source-recovery; }
    restoreHybridSourceOnError() { echo source-recovery; }
    growSourceBackOnError() { echo source-recovery; }
    finishSourceRecordOnError() { echo source-recovery; }
    isdebug=yes
    handleError 'Fixture capture stopped' noreport "$1"
)

rc=0
output=$(exerciseErrorRecovery no-source-recovery) || rc=$?
[[ $rc == 1 && $output != *source-recovery* ]]
rc=0
output=$(exerciseErrorRecovery '') || rc=$?
[[ $rc == 1 && $(grep -c '^source-recovery$' <<< "$output") == 4 ]]
echo 'Capture OS preflight and source binding checks passed'
