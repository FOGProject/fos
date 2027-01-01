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
    [[ -z ${clientcapture-} ]] || printf '&clientcapture=%s' "$clientcapture"
    reportTokenField
}

captureOsAssertSource() {
    [[ -n $fogCaptureSource ]] || return 0
    [[ $(readlink -f -- "$1") == "$fogCaptureSource" &&
        $(captureOsDiskSequence "$fogCaptureSource") == "$fogCaptureDiskSequence" ]] ||
        handleError "The capture source changed after operating system detection. Reconnect the original disk before starting a new capture." "" no-source-recovery
}

chooseCaptureOS() {
    local choices="$1" menu answer
    menu=$(jq -er '.[] | select(.id > 0) | "\(.id)  \(.name)"' <<< "$choices") ||
        handleError "FOG did not supply the operating system choices." "" no-source-recovery
    printf '\nFOS could not identify one operating system. Select an OS ID or type cancel.\n%s\n' "$menu"
    while IFS= read -r answer </dev/console; do
        [[ $answer != cancel ]] || break
        if [[ $answer =~ ^[1-9][0-9]{0,8}$ ]] &&
            jq -e --arg id "$answer" 'any(.[]; (.id | tostring) == $id)' <<< "$choices" >/dev/null; then
            fogCaptureChoice=$answer
            return 0
        fi
        printf 'Enter an OS ID from the list or type cancel.\n'
    done
    handleError "Operating system selection was canceled." "" no-source-recovery
}

prepareCaptureOS() {
    unset fogCaptureSource fogCaptureDiskSequence fogCaptureOsID
    [[ $type == up ]] || return 0
    local required=0
    [[ $fogcaptureauto != 1 && -z ${clientcapture-} ]] || required=1
    if [[ $fogcaptureos != 1 ]]; then
        [[ $required != 1 ]] || handleError "Could not obtain an operating system detection contract for this capture."
        return 0
    fi
    if [[ $imgType == mpa || $mdraid == true ]]; then
        [[ $required != 1 ]] || handleError "Operating system detection requires one source disk before capture preparation."
        return 0
    fi
    if ! getHardDisk probe; then
        [[ $required != 1 ]] || handleError "Could not resolve a capture disk before operating system detection."
        return 0
    fi
    if [[ $(wc -w <<< "$allDisks") -gt 1 && ( -z $fdrive || $(wc -w <<< "$matchedDisks") -ne 1 ) ]]; then
        [[ $required != 1 ]] || handleError "Select one unambiguous capture source."
        return 0
    fi
    local result='' encoded uuid
    fogCaptureSource=$(readlink -f -- "$hd")
    if [[ ! $fogCaptureSource =~ ^/dev/[a-zA-Z0-9._-]+$ ]] ||
        ! fogCaptureDiskSequence=$(captureOsDiskSequence "$fogCaptureSource"); then
        unset fogCaptureSource fogCaptureDiskSequence
        [[ $required != 1 ]] || handleError "Could not identify the selected capture disk."
        return 0
    fi
    result=$(fog.osdetect "$fogCaptureSource") || result=''
    captureOsAssertSource "$hd"
    if [[ $required != 1 ]] && ! jq -e '.status == "detected"' <<< "$result" >/dev/null 2>&1; then
        unset fogCaptureSource fogCaptureDiskSequence
        return 0
    fi
    encoded=$(jq -Rsr @uri <<< "$result") || handleError "Could not encode the capture operating system result."
    uuid=$(dmidecode -s system-uuid)
    local +x post="sysuuid=${uuid,,}&mac=$mac&type=up$(captureOsFields prepare)&capturereport=$encoded"
    post+="$(taskIdField debug)"
    [[ -z $fogtoken ]] || post+="&fogtoken=$fogtoken"
    callServer "${web}service/Pre_Stage1.php" "$post$(sbStateField)"
    if [[ -n ${clientcapture-} && $serverStatus == 2[0-9][0-9] && $serverBody == '##@OS-CHOOSE '* ]]; then
        local fogCaptureChoice
        chooseCaptureOS "${serverBody#\#\#@OS-CHOOSE }"
        captureOsAssertSource "$hd"
        post="sysuuid=${uuid,,}&mac=$mac&type=up$(captureOsFields choose)&capturechoice=$fogCaptureChoice"
        callServer "${web}service/Pre_Stage1.php" "$post$(taskIdField debug)$(sbStateField)"
    fi
    if [[ -n ${clientcapture-} && $serverStatus != 2[0-9][0-9] && $serverBody != '##@FAIL '* ]]; then
        handleError "FOG did not confirm the operating system for this capture."
    fi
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
