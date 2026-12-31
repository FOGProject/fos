#!/bin/bash
set -eo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
OVL="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
. "$OVL/usr/share/fog/lib/capture-os.sh"

getHardDisk() {
    [[ $1 == probe && ${resolve:-yes} == yes ]] || return 1
    hd=/dev/vda
    allDisks="$sources"
    matchedDisks="$hd"
}
captureOsDiskSequence() { printf '%s\n' "$sequence"; }
readlink() { printf '%s\n' "${*: -1}"; }
fog.osdetect() { printf '{"schema_version":1,"disk":"/dev/vda","status":"%s"}\n' "${status:-unknown}"; }
dmidecode() { echo 'fixture-uuid'; }
reportTokenField() { echo -n '&fogreporttoken=fixture'; }
taskIdField() { printf '&taskid=%s' "$fogtaskid"; }
handleError() {
    if [[ $1 == 'The capture source changed'* ]]; then
        [[ ${3-} == no-source-recovery ]] || exit 93
    fi
    echo "$*"
    exit 91
}
callServer() {
    [[ $1 == */service/Pre_Stage1.php &&
        $2 == *'&captureos=prepare&capturetask=38&capturesource=/dev/vda&capturediskseq=17'* &&
        $2 == *'&fogreporttoken=fixture&capturereport='*'&taskid=38' ]] || exit 92
    serverBody="$reply"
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
fogcaptureauto=0
prepareCaptureOS
[[ -z $fogCaptureSource ]]
status=detected
prepareCaptureOS
[[ $fogCaptureSource == /dev/vda ]]
resolve=no
prepareCaptureOS
[[ -z $fogCaptureSource ]]
fogcaptureos=0 fogcaptureauto=0
prepareCaptureOS
[[ -z $fogCaptureSource ]]
echo 'Capture OS preflight and source binding checks passed'
