# Read the selected capture source before FOS assembles or changes it.

# This capture had its detection. fog.imgcomplete removes it.
captureOsDone=/tmp/fogcaptureos.done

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

# An image that detects its system cannot be captured without a result. For an
# image that has one, the detection is only a check, so the capture goes on.
captureOsUnavailable() {
    unset fogCaptureSource fogCaptureDiskSequence fogCaptureOsID
    [[ $fogcaptureauto != 1 ]] || handleError "$1"
}

# S99fog runs this. handleError() ends the script that calls it, and when S99fog
# ends, init opens a root shell. So an error here still ends as it does in fog: a
# restart or a power-off, or the debug shell of a debug task.
captureOsAtBoot() {
    export endShutdown="${shutdown:-0}" endForced="${shutdownforced:-0}"
    trap captureOsBootFailed EXIT
    prepareCaptureOS
    [[ -z $fogCaptureSource ]] || captureOsAssertSource "$hd"
    trap - EXIT
}

captureOsBootFailed() {
    if [[ $isdebug == [Yy]?([Ee][Ss]) ]]; then
        fog.debug
        return 0
    fi
    resolveShutdown
    if [[ $shutdown -eq 1 ]]; then
        poweroff || reboot -f
    else
        reboot -f
    fi
}

# S99fog runs the detection before it starts a RAID array. This runs it for a
# capture that has none yet: a USB boot, which reads its task later, and a second
# capture from the same debug shell. New settings bring a new report token, and
# the server keeps the result with that token, so they come first.
captureOsBeforeCheckin() {
    [[ $type == up ]] || return 0
    if [[ -e /tmp/fogcontentup.ended ]]; then
        contentUpAskAgain
    elif [[ -e $captureOsDone && ! ( $fogcaptureauto == 1 && -z $fogCaptureOsID ) ]]; then
        return 0
    elif [[ $taskinfo == 1 && $boottype != usb ]]; then
        # Without this, the upload token of the capture before this one is gone
        local up=""
        ! contentUpWanted || up=up
        readTaskInfo "$up" "$(taskIdField up)"
    fi
    [[ ! -f /tmp/hinfo.continue ]] || . /tmp/hinfo.continue
    prepareCaptureOS
}

prepareCaptureOS() {
    unset fogCaptureSource fogCaptureDiskSequence fogCaptureOsID
    [[ $type == up ]] || return 0
    : > "$captureOsDone"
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
    # S99fog starts an Intel RAID array after this, and the capture then reads
    # the array. One of its disks can look like a complete system, and a capture
    # of it can write to it, so the array would no longer match.
    if [[ $(blkid -p -s TYPE -o value -- "$fogCaptureSource" 2>/dev/null) == *_raid_member ]]; then
        captureOsUnavailable "The disk $fogCaptureSource belongs to a RAID array, and FOG cannot find its operating system. Choose the operating system on the image, then start the capture again."
        return 0
    fi
    result=$(fog.osdetect "$fogCaptureSource") || result=''
    captureOsAssertSource "$hd"
    if [[ $fogcaptureauto != 1 ]] && ! jq -e '.status == "detected"' <<< "$result" >/dev/null 2>&1; then
        unset fogCaptureSource fogCaptureDiskSequence
        return 0
    fi
    encoded=$(jq -Rsr @uri <<< "$result") || {
        captureOsUnavailable "Could not encode the capture operating system result."
        return 0
    }
    uuid=$(dmidecode -s system-uuid)
    local +x post="sysuuid=${uuid,,}&mac=$mac&type=up$(captureOsFields prepare)&capturereport=$encoded"
    post+="$(taskIdField debug)"
    [[ -z $fogtoken ]] || post+="&fogtoken=$fogtoken"
    # Every real answer starts with "##@". Anything else is a server that is
    # busy or not there yet.
    local try
    for try in 1 2 3 4 5; do
        callServer "${web}service/Pre_Stage1.php" "$post$(sbStateField)"
        [[ $serverBody != '##@'* && $try -lt 5 ]] || break
        sleep 5
    done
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
        local reason="The server did not accept the operating system detection result. ${serverReason:-}"
        [[ $serverBody != '##@FAIL '* ]] || reason="${serverBody#\#\#@FAIL }"
        captureOsUnavailable "$reason"
        echo " * The operating system was not checked: $reason"
    fi
}
