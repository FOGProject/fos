# Read the selected capture source before FOS assembles or changes it.

captureOsDiskSequence() {
    local device="$1" sequence
    [[ $device == /dev/* && -b $device ]] || return 1
    sequence=$(cat "/sys/class/block/${device##*/}/diskseq") || return 1
    [[ $sequence =~ ^[1-9][0-9]{0,19}$ ]] || return 1
    printf '%s\n' "$sequence"
}

captureOsFields() {
    [[ -n $fogCaptureSource ]] || return 0
    printf '&captureos=%s&capturetask=%s&capturesource=%s&capturediskseq=%s' \
        "$1" "$fogtaskid" "$fogCaptureSource" "$fogCaptureDiskSequence"
    reportTokenField
}

captureOsAssertSource() {
    [[ -n $fogCaptureSource ]] || return 0
    [[ $(readlink -f -- "$1") == "$fogCaptureSource" &&
        $(captureOsDiskSequence "$fogCaptureSource") == "$fogCaptureDiskSequence" ]] ||
        handleError "The capture source changed after operating system detection. Reconnect the original disk before starting a new capture." "" no-source-recovery
}

prepareCaptureOS() {
    unset fogCaptureSource fogCaptureDiskSequence fogCaptureOsID
    [[ $type == up ]] || return 0
    if [[ $fogcaptureos != 1 ]]; then
        [[ $fogcaptureauto != 1 ]] || handleError "Could not obtain an operating system detection contract for this capture."
        return 0
    fi
    if [[ $imgType == mpa || $mdraid == true ]]; then
        [[ $fogcaptureauto != 1 ]] || handleError "Choose an operating system on the image for this capture layout."
        return 0
    fi
    if ! getHardDisk probe; then
        [[ $fogcaptureauto != 1 ]] || handleError "Could not resolve a capture disk before operating system detection."
        return 0
    fi
    if [[ $(wc -w <<< "$allDisks") -gt 1 && ( -z $fdrive || $(wc -w <<< "$matchedDisks") -ne 1 ) ]]; then
        [[ $fogcaptureauto != 1 ]] || handleError "Select one unambiguous capture source or choose an operating system on the image."
        return 0
    fi
    local result='' encoded uuid
    fogCaptureSource=$(readlink -f -- "$hd")
    if [[ ! $fogCaptureSource =~ ^/dev/[a-zA-Z0-9._-]+$ ]] ||
        ! fogCaptureDiskSequence=$(captureOsDiskSequence "$fogCaptureSource"); then
        unset fogCaptureSource fogCaptureDiskSequence
        [[ $fogcaptureauto != 1 ]] || handleError "Could not identify the selected capture disk."
        return 0
    fi
    result=$(fog.osdetect "$fogCaptureSource") || result=''
    captureOsAssertSource "$hd"
    if [[ $fogcaptureauto != 1 ]] && ! jq -e '.status == "detected"' <<< "$result" >/dev/null 2>&1; then
        unset fogCaptureSource fogCaptureDiskSequence
        return 0
    fi
    encoded=$(jq -Rsr @uri <<< "$result") || handleError "Could not encode the capture operating system result."
    uuid=$(dmidecode -s system-uuid)
    local +x post="sysuuid=${uuid,,}&mac=$mac&type=up$(captureOsFields prepare)&capturereport=$encoded"
    post+="$(taskIdField debug)"
    [[ -z $fogtoken ]] || post+="&fogtoken=$fogtoken"
    callServer "${web}service/Pre_Stage1.php" "$post$(sbStateField)"
    if [[ $serverBody =~ ^'##@OS '([1-9][0-9]*)$ ]]; then
        fogCaptureOsID=${BASH_REMATCH[1]}
        export fogCaptureSource fogCaptureDiskSequence fogCaptureOsID
        local detectedName
        detectedName=$(jq -er 'select(.status == "detected") | .candidates[0].name | strings' <<< "$result") ||
            detectedName=''
        if [[ -n $detectedName && $detectedName != *[[:cntrl:]]* ]]; then
            printf 'Detected on the selected disk: %s\n' "$detectedName"
        fi
    else
        [[ $serverBody == '##@FAIL '* ]] ||
            handleError "The server did not authorize the operating system detection result."
        handleError "${serverBody#\#\#@FAIL }"
    fi
}
