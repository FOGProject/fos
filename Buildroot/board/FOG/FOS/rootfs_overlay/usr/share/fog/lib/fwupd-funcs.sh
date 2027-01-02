#!/bin/bash
#
# What the firmware tasks of fogproject#2457 share: Firmware Update
# (bin/fog.fwupdate) and Secure Boot dbx Update (bin/fog.fwdbx). Both source
# this file after funcs.sh, which holds firmwareScan and firmwareScanPost.
#
# fwupd never reaches the server or the internet. These functions download the
# LVFS metadata and each CAB from the server's cache
# (service/firmware-cache.php) with fog.curl, and fwupd reads the metadata from
# a local remote. fwupdtool install checks no trust itself, and fwupd marks a
# release from a local remote as trusted, so the trust chain is checked here
# (ADR-0025):
#
#   1. one LVFS PKCS#7 signature on the metadata must verify against
#      /etc/pki/fwupd-metadata (lvfsSignatureOk below);
#   2. each CAB must hash to the SHA-256 that the verified metadata gives
#      (fwCabFetch below).

lvfs=/tmp/fog-lvfs
fogremote=/etc/fwupd/remotes.d/fog.conf
# The GPT partition type of an EFI system partition.
fwEspType=c12a7328-f81f-11d2-ba4b-00a0c93ec93b

# jq joins the fields of one record with US (\x1f) and drops control characters
# first, so a name never ends a line or a field early. US, not a tab: read
# collapses a run of tabs, so an empty field (a device with no Plugin) would
# shift every field after it.
us=$'\x1f'
jqfields='map(tostring | gsub("[[:cntrl:]]"; "")) | join("\u001f")'
# The one projection of an fwupd release, shared by fwPickRelease,
# fwPickApprovedRelease and firmwareOfferPost (funcs.sh), so the three never
# disagree on what a release is. It is a jq definition: put it before the
# program. fogrel gives {Version, Url, Sha}. Url is the first https location (LVFS
# also lists a relative one). Sha is the first Checksum entry of 64 hex digits,
# lowercased: the server's cache accepts only lowercase hex. Each is "" when
# the release has none.
jqrelease='def fogrel: {Version: (.Version // ""), Url: ([.Locations[]? | select(startswith("https://"))][0] // ""), Sha: ([.Checksum[]? | select(test("^[0-9a-fA-F]{64}$")) | ascii_downcase][0] // "")};'

# Checks in with the server until it answers ##@GO, as every task does.
# sysuuid stays set for the rest of the task.
#
# A reply that starts with ##@WAIT is a hold: the server keeps the task outside
# its firmware window or over its limit of running updates (fogproject#2457).
# The host waits for it without a limit, as fog.checkin waits in a queue, and
# every wait resets the failure count. Any other reply keeps the 10-try limit.
fwCheckIn() {
    local res="" count=0 waittime=0
    dots "Attempting to checkin"
    sysuuid=$(dmidecode -s system-uuid)
    sysuuid=${sysuuid,,}
    while [[ $res != "##@GO" ]]; do
        local proof=""
        [[ ${fwmaintenance-} != update ]] || proof=$(firmwareMaintenanceProof)
        callServer "${web}service/Pre_Stage1.php" "sysuuid=${sysuuid}&mac=$mac$(sbStateField)$proof$(taskIdField)"
        res="$serverBody"
        if [[ $res == "##@WAIT "* ]]; then
            fwHold "$res" waittime
            count=0
            dots "Attempting to checkin"
            continue
        fi
        if [[ $count -ge 10 ]]; then
            echo "Failed"
            debugPause
            stopIfTaskGone "So FOS stops, and it does not write firmware."
            handleError "Could not checkin: ${serverReason:-last reply was \"$res\"} ($0)\n   Args Passed: $*"
        fi
        let count+=1
        usleep 5000000
    done
    echo "Done"
    debugPause
}

# The check-in for the firmware step of a multicast deploy, before the host
# joins its session (fogproject#3147). Returns 0 when the step runs. Returns 1
# when the server leaves it out, or after 10 failed tries: firmware never stops
# a deploy, and the check-in that joins the session follows either way. Only a
# task that is gone stops here: the server says so in each of the 10 answers.
fwStageCheckIn() {
    local count=0
    local gone=0
    # +x: see contentRefetch().
    local +x verification=""
    [[ $fwVerifyPhase == prepare ]] && verification="&firmware_verification=prepare$(reportTokenField)"
    dots "Asking to update firmware first"
    sysuuid=$(dmidecode -s system-uuid)
    sysuuid=${sysuuid,,}
    while [[ $count -lt 10 ]]; do
        callServer "${web}service/mc_checkin.php" "sysuuid=${sysuuid}&mac=$mac&type=$type$(sbStateField)&fwstage=1$verification$(taskIdField)"
        case $serverBody in
            "##@GO")
                echo "Done"
                debugPause
                return 0
                ;;
            "##@GO nofirmware")
                echo "Skipped"
                debugPause
                return 1
                ;;
            "##@VERIFY"|"##@VERIFY nofirmware")
                [[ $fwVerifyPhase == prepare ]] || handleError "Unexpected firmware verification response from Core"
                fwVerifyRequired=1
                echo "Firmware verification required"
                [[ $serverBody == '##@VERIFY' ]]
                return $?
                ;;
            "##@FAIL "*)
                handleError "${serverBody#\#\#@FAIL }"
                ;;
        esac
        [[ $serverTask == none ]] && gone=$((gone + 1))
        let count+=1
        usleep 5000000
    done
    echo "Failed"
    [[ $gone -lt 10 ]] || stopIfTaskGone "So FOS stops, and it writes no firmware and no image."
    echo " * No firmware updates: ${serverReason:-last reply was \"$serverBody\"}"
    debugPause
    return 1
}

# Downloads $1 from the server's firmware cache into $lvfs. $2 is added to the
# query. Returns 1 and sets fwGetWhy when curl fails or the reply is not HTTP
# 200. curl writes the body of an error reply too, so the file is removed then.
#
# With $3 = node, the file comes from the storage node that fwLoadCacheNode
# found, with the same query. That call is pinned to the node's key
# (fog.curl --node-pin), waits 10 seconds to connect and has no -L: a redirect
# would send the pinned request to a host that the pin does not name. Only
# fwCabFetch passes node. The metadata always comes from the FOG server.
fwCacheGet() {
    local name="$1" query="$2" src="${3:-}" code rc url dlfrom="" httpfrom=""
    local -a opts
    fwGetWhy=""
    rm -f "$lvfs/$name"
    # One request and one check; only the options, the URL and the wording of
    # the reason differ by source.
    if [[ $src == node ]]; then
        opts=(--node-pin "$fwNodePin" -s --connect-timeout 10)
        url=$fwNodeUrl
    else
        opts=(-Ls)
        url="${web}service/firmware-cache.php"
        dlfrom=" from the server"
        httpfrom=" from service/firmware-cache.php"
    fi
    if [[ ${fwInventoryDiscovery-} == 1 ]]; then
        if [[ -n $src || -n $query || ( $name != firmware.xml.zst && $name != firmware.xml.zst.jcat ) ]]; then
            fwGetWhy="Firmware Inventory can fetch only catalog metadata"
            return 1
        fi
        code=$(printf 'mac=%s&action=inventory-metadata&file=%s%s%s' \
            "$(urlEncode "$mac")" "$name" "$(taskIdField)" "$(reportTokenField)" |
            fog.curl -s --data-binary @- -o "$lvfs/$name" -w '%{http_code}' "$url" 2>/dev/null)
    elif [[ ${fwmaintenance-} == update ]]; then
        [[ -z $src ]] || return 1
        code=$(fwMaintenanceRequest "file=$(urlEncode "$name")$query" -o "$lvfs/$name")
    elif [[ -n ${fwmaintenance-} ]]; then
        # The boot proof stays in a POST to the serving server. In particular
        # it cannot follow a redirect or be sent to a storage node.
        if [[ $fwmaintenance != availability || -n $src || -n $query
            || ( $name != firmware.xml.zst && $name != firmware.xml.zst.jcat ) ]]; then
            fwGetWhy="temporary firmware tasks can fetch metadata only"
            return 1
        fi
        code=$(printf 'mac=%s&file=%s%s' "$(urlEncode "$mac")" "$(urlEncode "$name")" "$(firmwareMaintenanceProof)" |
            fog.curl -s --data-binary @- -o "$lvfs/$name" -w '%{http_code}' "$url" 2>/dev/null)
    else
        code=$(fog.curl "${opts[@]}" -o "$lvfs/$name" -w '%{http_code}' "$url?mac=$(urlEncode "$mac")&file=$(urlEncode "$name")$query" 2>/dev/null)
    fi
    rc=$?
    if [[ $rc -ne 0 ]]; then
        fwGetWhy="could not download $name$dlfrom (curl exit $rc)"
    elif [[ $code != 200 ]]; then
        fwGetWhy="HTTP $code$httpfrom for $name"
    fi
    [[ -z $fwGetWhy ]] && return 0
    rm -f "$lvfs/$name"
    return 1
}

# Use the existing strict FOS TLS transport. A grant must come from the
# serving server and its proof must never be redirected or sent to a node.
fwMaintenanceRequest() {
    local form="$1"
    shift
    [[ $web == https://* && ${fogtoken-} =~ ^[0-9a-f]{64}$ ]] || return 1
    printf 'mac=%s&%s%s' "$(urlEncode "$mac")" "$form" "$(firmwareMaintenanceProof)" |
        fog.curl --strict --proto '=https' -s --data-binary @- "$@" -w '%{http_code}' "${web}service/firmware-cache.php"
}

# Read the native decision list for advisory selection. The server rechecks
# the current approval on both CAB delivery and the one-time write grant.
fwMaintenancePolicy() {
    local policy="$lvfs/approval.json" code
    fwApproval=required
    fwDecisions='[]'
    fwDecisionsBad=1
    fwRecoveryProtocol=""
    fwNvramTask=""
    code=$(fwMaintenanceRequest 'action=policy' -o "$policy") || return
    [[ $code == 200 ]] || return
    fwDecisions=$(jq -er 'select(.recovery == 1 and .fwapproval == "required") | .fwdecisions | @base64d | fromjson | select(type == "array")' "$policy") || return
    fwDecisionsBad=""
    fwRecoveryProtocol=1
    fwNvramTask=$(jq -r 'select(.nvramScope == 1) | .nvramTask // empty' "$policy")
}

# Returns 1 when the server did not give the grant. fwGrantLost is then set if no
# HTTP reply came: the server can have given it. fwGrantAsked says the same for
# the whole run, so only a 404, the server's no, leaves it as it was.
fwGrantWrite() {
    local cab="$1" sha="$2" version="$3" device="$4" delivery="${5-}" code asked="${fwGrantAsked-}"
    fwGrantLost=""
    [[ -n ${fwmaintenance-} ]] || return 0
    [[ $fwmaintenance == update && ${fwRecoveryProtocol-} == 1 ]] || return 1
    local request="action=grant&file=$(urlEncode "$cab")&sha256=$sha&version=$(urlEncode "$version")&device=$(urlEncode "$device")"
    [[ -z $delivery ]] || request+="&delivery=$(urlEncode "$delivery")"
    if [[ $delivery == nvram ]]; then
        [[ ${fwNvramScopeHash-} =~ ^[0-9a-f]{64}$ ]] || return 1
        request+="&nvramScopeHash=$fwNvramScopeHash"
    fi
    fwGrantAsked=1
    code=$(fwMaintenanceRequest "$request" -o /dev/null) || code=000
    [[ $code != 000 ]] || fwGrantLost=1
    [[ $code != 404 ]] || fwGrantAsked=$asked
    [[ $code == 204 ]]
}

# The server owns the target versions. A verification boot only scans and
# submits the evidence. NVRAM verification cleans its EFI scope first in
# fog.fwupdate. This scan does not install firmware.
#
# The server refuses the whole report when one device has no version, and fwupd
# lists such devices (a CPU, a hub). So they are left out. A device that got a
# write and then shows no version is missing from the report, and the server
# refuses that too.
fwMaintenanceReadback() {
    local attempt fw
    serverStatus=""
    if ! firmwareScan; then
        echo " * Firmware readback unavailable: $fwScanWhy"
        return 1
    fi
    if ! fw=$(printf '%s' "$fwScan" | jq -ce 'del(.Devices[].Releases) | .Devices |= map(select((.Version // "") != ""))'); then
        echo " * Firmware readback unavailable: the device list is not readable"
        return 1
    fi
    fwMaintenanceStatus=readback
    dots "Sending firmware readback"
    for attempt in 1 2 3; do
        firmwareSend "$fw"
        [[ $serverStatus == 200 && $serverBody == '##' ]] && return 0
        [[ $serverStatus == 000 || $serverStatus == 5?? ]] || break
    done
    return 1
}

# Returns 0 when one LVFS PKCS#7 signature verifies the metadata file itself,
# else 1 with fwSigWhy set.
#
# Today's LVFS metadata carries two PKCS#7 signatures. GnuTLS cannot check the
# post-quantum one (LVFS CA 2025PQ), so jcat-tool fails it, and a genuine file
# gives exit 1 with one FAILED line and one PASSED line. So jcat-tool's exit
# code alone cannot be the test.
#
# Its output alone cannot be the test either. jcat-tool prints each item's Id
# as is, and a FAILED line carries the signer's name from the signature. Both
# come from the .jcat file, which is not signed, so a forged .jcat can print a
# "PASSED pkcs7:" line of its own. A build without GnuTLS prints SKIPPED and
# exits 0.
#
# So each PKCS#7 signature is checked on its own. For each one, a .jcat of our
# own holds one item, with the Id firmware.xml.zst, and that one signature.
# The Id makes jcat-tool check $lvfs/firmware.xml.zst, the file fwupd reads.
# With one signature, a FAILED result means exit 1. Exit 0 and a PASSED line
# together therefore mean that this signature verified. A signature with a
# Target signs another blob (a checksum), not the file, so it is not used.
#
# Only the first $maxsigs signatures are checked. LVFS sends two. The .jcat is
# not signed, so a forged one can hold thousands, and each costs a jcat-tool run.
lvfsSignatureOk() {
    local sigs n i out ok=1 maxsigs=8
    fwSigWhy=""
    if ! command -v jcat-tool >/dev/null 2>&1; then
        fwSigWhy="this FOS build has no jcat-tool"
        return 1
    fi
    # A .jcat file is gzip-compressed JSON. Kind 3 is PKCS#7 (JcatBlobKind in
    # libjcat), and Flags says how Data is encoded, so it is copied as is.
    sigs=$(gzip -dc "$lvfs/firmware.xml.zst.jcat" 2>/dev/null | jq -c '[.Items[]?.Blobs[]? | select(.Kind == 3 and (.Target // 0) == 0) | {Kind, Flags, Timestamp, Data} | with_entries(select(.value != null))]' 2>/dev/null)
    n=$(printf '%s' "$sigs" | jq 'length' 2>/dev/null)
    if [[ ! $n =~ ^[1-9][0-9]*$ ]]; then
        fwSigWhy="the signature file holds no PKCS#7 signature"
        return 1
    fi
    for ((i = 0; i < n && i < maxsigs; i++)); do
        printf '%s' "$sigs" | jq -c --argjson i "$i" '{JcatVersionMajor: 0, JcatVersionMinor: 1, Items: [{Id: "firmware.xml.zst", Blobs: [.[$i]]}]}' | gzip -c > "$lvfs/check.jcat"
        out=$(jcat-tool --public-keys /etc/pki/fwupd-metadata --prefix "$lvfs" --kind pkcs7 verify "$lvfs/check.jcat" < /dev/null 2>/dev/null) && grep -q '^ *PASSED pkcs7:' <<< "$out" && { ok=0; break; }
    done
    rm -f "$lvfs/check.jcat"
    [[ $ok -eq 0 ]] && return 0
    fwSigWhy="no LVFS signature on the metadata verified"
    return 1
}

# Reads the storage node that the server offers for the firmware CABs
# (fogproject#2874, slice 5c). Sets fwNodeUrl and fwNodePin, both empty unless
# both values are well formed.
#
# The values come only from /tmp/hinfo.continue, read in a subshell with both
# names unset first, as fwLoadApproval() does: a kernel argument cannot set
# them. Each name is read in its own subshell, so a newline in one value cannot
# shift the other. The URL must be https, a host name, an IPv4 address or a
# bracketed IPv6 address with an optional port, a path of plain segments, and
# end in /service/firmware-cache.php. A query, a quote, a space, a ".", ".."
# segment or another scheme fails it. The pin is 43 base64 characters and one
# "=", the shape of the SHA-256 that fog.curl --node-pin takes. A value that
# fails, or a missing one, means no node: the FOG server serves the CABs.
fwLoadCacheNode() {
    local hinfo=/tmp/hinfo.continue url="" pin=""
    local urlre='^https://([A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(:[0-9]{1,5})?(/[A-Za-z0-9._~-]+)*/service/firmware-cache\.php$'
    local pinre='^[A-Za-z0-9+/]{43}=$'
    fwNodeUrl=""
    fwNodePin=""
    [[ -f $hinfo ]] || return 0
    url=$(unset fwcacheurl fwcachepin; . "$hinfo" >/dev/null 2>&1; printf '%s' "$fwcacheurl")
    pin=$(unset fwcacheurl fwcachepin; . "$hinfo" >/dev/null 2>&1; printf '%s' "$fwcachepin")
    # Both empty is an older server or no node: say nothing. Anything else that
    # fails is one console line, and it never prints the pin.
    [[ -z $url && -z $pin ]] && return 0
    if ! [[ $url =~ $urlre && $url != */./* && $url != */../* ]]; then
        echo " * Storage node offer ignored: fwcacheurl is not valid; using the FOG server"
        return 0
    fi
    if ! [[ $pin =~ $pinre ]]; then
        echo " * Storage node offer ignored: fwcachepin is not valid; using the FOG server"
        return 0
    fi
    fwNodeUrl=$url
    fwNodePin=$pin
}

# Downloads the metadata and its signature from the server's cache, checks the
# signature, and only then writes the local remote that makes fwupd read it.
# Prints the two dots lines. Returns 1 with fwMetaWhy set when a step fails;
# the metadata files are removed then, so nothing reaches fwupd.
fwLoadMetadata() {
    fwMetaWhy=""
    fwCatalogHash=""
    # The storage node is found here, once per task. It serves CABs only: both
    # metadata files below come from the FOG server in every case.
    [[ -n ${fwmaintenance-} || ${fwInventoryDiscovery-} == 1 ]] || fwLoadCacheNode
    # A local remote is written only after the signature check passes, so no
    # metadata reaches fwupd before then.
    rm -f "$fogremote"
    mkdir -p "$lvfs"
    dots "Downloading firmware metadata"
    if ! fwCacheGet firmware.xml.zst || ! fwCacheGet firmware.xml.zst.jcat; then
        echo "Failed"
        debugPause
        fwMetaWhy=$fwGetWhy
        rm -f "$lvfs/firmware.xml.zst" "$lvfs/firmware.xml.zst.jcat"
        return 1
    fi
    echo "Done"
    debugPause
    dots "Checking the metadata signature"
    if ! lvfsSignatureOk; then
        echo "Failed"
        debugPause
        fwMetaWhy=$fwSigWhy
        rm -f "$lvfs/firmware.xml.zst" "$lvfs/firmware.xml.zst.jcat"
        return 1
    fi
    echo "Done"
    debugPause
    if [[ ${fogfirmwarev1-} == 1 ]]; then
        fwCatalogHash=$(sha256sum "$lvfs/firmware.xml.zst")
        fwCatalogHash=${fwCatalogHash%% *}
    fi
    # A file:// MetadataURI makes this a local remote: fwupd reads the file
    # and never downloads (fu-remote.c in fwupd). lvfs.conf and
    # lvfs-testing.conf are off in this init.
    cat > "$fogremote" <<EOF
[fwupd Remote]
Enabled=true
Title=FOG server
MetadataURI=file://$lvfs/firmware.xml.zst
ApprovalRequired=false
EOF
    return 0
}

# Picks the release to install on device $1 from the scan in $fwScan, and sets
# relversion, relurl and relsha (all empty when there is none).
#
# get-devices lists releases in no order (fu-tool.c). Of the releases fwupd
# marks as an upgrade, take the one whose Version sorts last under sort -V.
# sort -V is close to fwupd's own version compare. A wrong pick still installs
# a signed release that fwupd calls an upgrade. The CAB URL is the first https
# location; LVFS also lists a relative one. The SHA-256 is the Checksum entry
# of 64 hex digits, lowercased: the server's cache accepts only lowercase hex.
fwPickRelease() {
    local release
    release=$(printf '%s' "$fwScan" | jq -r --arg id "$1" "$jqrelease"'.Devices[] | select(.DeviceId == $id) | .Releases[]? | select(any(.Flags[]?; . == "is-upgrade")) | fogrel | [.Version, .Url, .Sha] | '"$jqfields" | sort -t "$us" -k1,1V | tail -n 1)
    IFS=$us read -r relversion relurl relsha <<< "$release"
}

# Reads the firmware approval mode and the decision list that the server sent
# for a Firmware Update task (fogproject#2457, phase 3). Sets fwApproval (off or
# required), fwDecisions (a JSON array, [] when there is none) and fwDecisionsBad
# (1 when the list does not decode to a JSON array).
#
# The values come only from /tmp/hinfo.continue, read in a subshell with both
# unset first, as installDebugSshKeys() reads debugsshkeys: a kernel argument
# cannot set them. With no file, or no fwapproval line (an older server), the
# mode is off and the list is empty. The server writes fwapproval as off or
# required; any other value is read as required, as the server reads its own
# setting, so a value that is not off fails closed. fwdecisions is the base64 of
# the list.
fwLoadApproval() {
    local hinfo=/tmp/hinfo.continue
    local vals="" mode="" encoded="" list=""
    if [[ ${fwmaintenance-} == update ]]; then
        fwMaintenancePolicy
        return
    fi
    fwApproval=off
    fwDecisions='[]'
    fwDecisionsBad=""
    [[ -f $hinfo ]] || return 0
    vals=$(unset fwapproval fwdecisions; . "$hinfo" >/dev/null 2>&1; printf '%s\n%s' "$fwapproval" "$fwdecisions")
    mode=${vals%%$'\n'*}
    encoded=${vals#*$'\n'}
    [[ -z $mode ]] && return 0
    [[ $mode == off ]] || fwApproval=required
    # Only a JSON array is a list. An empty value, text that is not base64 and a
    # JSON value of another type all end here. With off, such a value is an empty
    # list; with required, it stops the task.
    if list=$(printf '%s' "$encoded" | base64 -d 2>/dev/null | jq -ce 'select(type == "array")' 2>/dev/null) && [[ -n $list ]]; then
        fwDecisions=$list
    elif [[ $fwApproval == required ]]; then
        fwDecisionsBad=1
    fi
}

# Picks the release to install on device $1, as fwPickRelease does, but only from
# the releases that the approval allows. Sets relversion, relurl and relsha (all
# empty when there is none) and fwPickWhy, which is empty when a release was
# picked or the device has no is-upgrade release, and otherwise says why none
# was picked. Reads fwApproval, fwDecisions and fwDecisionsBad from
# fwLoadApproval, and the device's Guid list from $fwScan.
#
# A release is excluded when any Guid of the device has an excluded decision for
# its Version. It is approved when any Guid has an approved one and none is
# excluded. With off, the newest is-upgrade release that is not excluded is
# picked. With required, the newest one that is approved. With required and a
# list that does not decode, nothing is picked.
fwPickApprovedRelease() {
    local rows row version url sha state count=0
    relversion="" relurl="" relsha="" fwPickWhy=""
    rows=$(printf '%s' "$fwScan" | jq -r --arg id "$1" --argjson dec "$fwDecisions" "$jqrelease"'
        first(.Devices[] | select(.DeviceId == $id)) as $d
        | ($d.Guid // [] | map(ascii_downcase)) as $g
        | $d.Releases[]? | select(any(.Flags[]?; . == "is-upgrade"))
        | fogrel as $r | $r.Version as $v
        | [$dec[] | select(type == "object" and .version == $v and (.guid | type == "string") and ((.guid | ascii_downcase) as $x | any($g[]; . == $x))) | .state] as $s
        | [$v, $r.Url, $r.Sha,
           (if any($s[]; . == "excluded") then "excluded" elif any($s[]; . == "approved") then "approved" else "none" end)]
        | '"$jqfields" | sort -t "$us" -k1,1Vr)
    while IFS=$us read -r version url sha state; do
        [[ -z $state ]] && continue
        count=$((count + 1))
        [[ $state == excluded ]] && continue
        [[ $fwApproval == required && $state != approved ]] && continue
        relversion=$version relurl=$url relsha=$sha
        break
    done <<< "$rows"
    # The list that does not decode allows nothing, whatever the rows say.
    if [[ $fwApproval == required && -n $fwDecisionsBad ]]; then
        relversion="" relurl="" relsha=""
    fi
    [[ -n $relversion || $count -eq 0 ]] && return 0
    if [[ $fwApproval == required && -n $fwDecisionsBad ]]; then
        fwPickWhy="the approval list from the server is not readable"
    elif [[ $fwApproval == required ]]; then
        fwPickWhy="no approved release"
    else
        fwPickWhy="every release is excluded"
    fi
}

# Downloads CAB $1 into $lvfs and checks that it hashes to $2, the SHA-256 that
# the verified metadata gives. fwupdtool install does not check it. Prints the
# dots line and, on a failure, one reason line. Returns 1 with fwCabWhy set; a
# CAB that does not match is removed.
fwCabFetch() {
    local cab="$1" sha="$2" host
    local fwCandidateVersion="${3-}"
    fwCabWhy=""
    # With a storage node, try it first. Any failure, a CAB that does not hash
    # to the signed SHA-256 included, prints one line and falls back to the FOG
    # server once, through the same fwCabGet and so the same hash check.
    if [[ -n ${fwNodeUrl:-} && -n ${fwNodePin:-} ]]; then
        dots "Downloading the update"
        if fwCabGet "$cab" "$sha" node; then
            echo "Done"
            debugPause
            host=${fwNodeUrl#https://}
            host=${host%%/*}
            echo " * Firmware files from storage node $host"
            return 0
        fi
        echo "Failed"
        debugPause
        echo " * Storage node: $fwCabWhy; using the FOG server"
        fwCabWhy=""
    fi
    dots "Downloading the update"
    if ! fwCabGet "$cab" "$sha"; then
        echo "Failed"
        debugPause
        echo " * $fwCabWhy"
        return 1
    fi
    echo "Done"
    debugPause
    return 0
}

# Downloads CAB $1 from the source in $3 (node, else the FOG server) and checks
# that it hashes to $2, the SHA-256 from the verified metadata. This is the one
# place a CAB is checked against it, whatever its source. Returns 1 with
# fwCabWhy set; a CAB that does not match is removed.
fwCabGet() {
    local cab="$1" sha="$2" src="${3:-}" cabsha
    local query="&sha256=$sha"
    fwCabWhy=""
    if [[ ${fwmaintenance-} == update ]]; then
        query+="&version=$(urlEncode "${fwCandidateVersion-}")"
    fi
    if ! fwCacheGet "$cab" "$query" "$src"; then
        fwCabWhy=$fwGetWhy
        return 1
    fi
    cabsha=$(sha256sum "$lvfs/$cab" | cut -d' ' -f1)
    if [[ ${cabsha,,} != "${sha,,}" ]]; then
        rm -f "$lvfs/$cab"
        fwCabWhy="$cab does not match the SHA-256 in the signed metadata"
        return 1
    fi
    return 0
}

# Installs CAB file $1 on device $2. Sets fwInstallRc to fwupdtool's exit code
# (124: it did not finish in 30 minutes) and fwInstallWhy to the reason or to
# the last line of its output. The CAB is removed after: /tmp is RAM.
#
# install takes a file and a device. The two flags and the empty stdin stop
# every prompt: a prompt that reads end of file asks again forever
# (fu-console.c in fwupd). --force is never passed: it skips fwupd's own checks,
# among them the dbx check of the ESP (fu-uefi-dbx-device.c).
fwInstall() {
    dots "Installing the update"
    fwGrantDenied=""
    if ! fwGrantWrite "${1##*/}" "${3-}" "${4-}" "$2" "${5-}"; then
        echo "Skipped"
        fwGrantDenied=1
        fwInstallRc=1
        fwInstallWhy="the server did not authorize this firmware write"
        [[ -z $fwGrantLost ]] || fwInstallWhy="FOS got no answer to its request to write this firmware"
        rm -f "$1"
        return
    fi
    [[ ${fwmaintenance-} != update ]] || fwWriteGranted=1
    if [[ ${5-} == nvram ]]; then
        fwNvramStage "$1" "$2" > "$lvfs/install.log" 2>&1
    else
        timeout 1800 fwupdtool install "$1" "$2" --no-safety-check --no-reboot-check < /dev/null > "$lvfs/install.log" 2>&1
    fi
    fwInstallRc=$?
    if [[ $fwInstallRc -eq 124 ]]; then
        echo "Failed"
        fwInstallWhy="fwupdtool install did not finish in 30 minutes"
        echo " * $fwInstallWhy"
    else
        echo "Finished"
        fwInstallWhy=$(tail -n 1 "$lvfs/install.log" 2>/dev/null)
        fwInstallWhy=${fwInstallWhy//[[:cntrl:]]/}
    fi
    if [[ ${5-} == nvram ]]; then
        if [[ $fwInstallRc -eq 0 ]]; then
            fwNvramSay "Native NVRAM capsule staged with the task-owned BootNext and unchanged BootOrder."
        else
            fwNvramSay "Native NVRAM capsule staging failed (exit $fwInstallRc): ${fwInstallWhy:-no diagnostic from fwupd}"
        fi
    fi
    debugPause
    rm -f "$1"
}

# Prints the Version, the UpdateState and the VersionFormat of device $1 in the
# scan that firmwareScanPost left in $fwScanFile, joined by US. Returns 1 when there is
# no scan.
fwScanState() {
    [[ -n $fwScanFile && -s $fwScanFile ]] || return 1
    jq -r --arg id "$1" 'first(.Devices[] | select(.DeviceId == $id)) // {} | [(.Version // ""), (.UpdateState // 0), (.VersionFormat // "")] | '"$jqfields" "$fwScanFile" 2>/dev/null
}

# Returns 0 when version $1 of a scan is release version $2. $3 is the
# VersionFormat of the device. A release can write a section with zeros in front:
# LVFS names a ThinkPad P53 BIOS 0.2.01, and the computer reports 0.2.1. fwupd
# compares the sections as numbers, except in a plain or a hex version.
fwSameVersion() {
    local dotted='^[0-9]+(\.[0-9]+)*$'
    [[ -n $1 && $1 == "$2" ]] && return 0
    [[ $3 != plain && $3 != hex && -n $3 && $1 =~ $dotted && $2 =~ $dotted ]] || return 1
    [[ $(sed -E 's/(^|\.)0+([0-9])/\1\2/g' <<< "$1") == "$(sed -E 's/(^|\.)0+([0-9])/\1\2/g' <<< "$2")" ]]
}

# Prints the result of an install of version $2 on device $1, from the fresh
# scan, never from fwupdtool's exit code. UpdateState is a number in the JSON,
# and 4 is FWUPD_UPDATE_STATE_NEEDS_REBOOT; a new fwupd process reads it back
# from its history. $3 is the reason to give when the version did not change.
fwVerdict() {
    local state nowversion nowstate nowformat
    if ! state=$(fwScanState "$1"); then
        echo "not confirmed: no scan after the install"
        return
    fi
    IFS=$us read -r nowversion nowstate nowformat <<< "$state"
    if [[ -n ${fwRegisteredResult-} && $nowstate == 4 ]]; then
        echo "pending reboot"
    elif fwSameVersion "$nowversion" "$2" "$nowformat"; then
        echo "Done"
    elif [[ $nowstate == 4 ]]; then
        echo "pending reboot"
    else
        echo "failed: ${3:-the version did not change}"
    fi
}

# Prints each block device whose lsblk TYPE is one of $@ (disk, part), one
# path per line. The majors are the ones getHardDisk lists.
fwBlockDevices() {
    lsblk -lpno KNAME,TYPE -I 3,8,9,179,202,253,259 2>/dev/null | awk -v want=" $* " 'index(want, " " $2 " ") {print $1}' | sort -u
}

# Returns 0 when this host has a BitLocker volume, and names it in
# fwBitLockerDev. A BitLocker volume carries "-FVE-FS-" at byte offset 3 (the
# OEM ID of its volume header). dd reads those 8 bytes itself; blkid is not
# relied on. A suspended volume carries the same signature, and FOS does not
# read BitLocker metadata, so every BitLocker volume counts, suspended or not.
# Whole disks are read as well as partitions: a volume can sit on a disk with
# no partition table.
#
# Why it matters: a capsule or a dbx update changes what the TPM measures, and
# BitLocker then asks for its recovery key at the next boot. Windows suspends
# BitLocker before its own firmware updates; FOS cannot.
fwHasBitLocker() {
    local dev sig
    fwBitLockerDev=""
    while read -r dev; do
        [[ -n $dev ]] || continue
        # tr drops NUL bytes, which bash would warn about. With a NUL removed
        # the string is shorter than 8 and cannot match.
        sig=$(dd if="$dev" bs=1 skip=3 count=8 2>/dev/null | tr -d '\000')
        if [[ $sig == "-FVE-FS-" ]]; then
            fwBitLockerDev=$dev
            return 0
        fi
    done <<< "$(fwBlockDevices disk part)"
    return 1
}

# Prints every partition, on any disk, whose GPT type is the EFI system
# partition, one per line. getHardDisk is not used: it calls handleError when
# it finds no disk, which would end the task.
fwFindEsps() {
    local dev type
    while read -r dev; do
        [[ -n $dev ]] || continue
        type=$(blkid -po udev "$dev" 2>/dev/null | awk -F= '$1 == "ID_PART_ENTRY_TYPE" {print tolower($2)}')
        [[ $type == "$fwEspType" ]] && echo "$dev"
    done <<< "$(fwBlockDevices part)"
}

#
# The dbx checks (bin/fog.fwdbx). They need the openssl command-line tool
# (BR2_PACKAGE_LIBOPENSSL_BIN) for the certificate check; openssl does all the
# ASN.1 and crypto work, and FOS reads only fixed PE offsets.
#

# Prints the filename of the target="content" checksum of the release in the
# signed metadata whose CAB has SHA-256 $1: the payload inside that CAB. One
# line per distinct name, so the caller can refuse anything but exactly one.
#
# The metadata is LVFS's firmware.xml (fwupd's data/tests/fwupd-tests.xml has
# the shape): each <release> holds <checksum target="container"> lines or an
# <artifacts> block with the CAB's checksums, and <checksum filename="..."
# target="content"> lines for the payload. awk reads it one tag at a time
# (RS="<") as it streams out of zstd, so the whole file is never held in RAM.
fwContentName() {
    zstd -dcq "$lvfs/firmware.xml.zst" 2>/dev/null | awk -v want="$1" '
        BEGIN { RS = "<"; want = tolower(want) }
        /^release[ \t\r\n>\/]/ { inrel = 1; hit = 0; n = 0; split("", names); next }
        /^\/release[ \t\r\n>]/ {
            if (inrel && hit) for (i = 1; i <= n; i++) print names[i]
            inrel = 0
            next
        }
        inrel && /^checksum[ \t\r\n>\/]/ {
            end = index($0, ">")
            if (end == 0) next
            head = substr($0, 1, end - 1)
            text = substr($0, end + 1)
            gsub(/[ \t\r\n]/, "", text)
            if (tolower(text) == want) hit = 1
            if (head ~ /target=("content"|\047content\047)/ && match(head, /filename=("[^"]*"|\047[^\047]*\047)/)) {
                name = substr(head, RSTART + 10, RLENGTH - 11)
                for (i = 1; i <= n; i++) if (names[i] == name) name = ""
                if (name != "") names[++n] = name
            }
        }'
}

# Reads the XML that "fwupdtool firmware-export <file> efi-signature-list"
# prints (file $1) and prints "offset <hex>" for the list itself, then one line
# per signature: "entry <kind> <checksum> <base64 data>", "-" for an empty
# field. fwupd prints a FuEfiSignatureList <firmware> with one FuEfiSignature
# <firmware> child per entry, and each child's <data> is the whole entry in
# base64 (the bytes branch of fu_firmware_export() has no size cap).
fwSiglistParse() {
    awk '
        BEGIN { RS = "<"; depth = 0; off = "" }
        {
            closing = (substr($0, 1, 1) == "/")
            rec = closing ? substr($0, 2) : $0
            end = index(rec, ">")
            if (end == 0) next
            head = substr(rec, 1, end - 1)
            text = substr(rec, end + 1)
            tag = head
            sub(/[ \t\r\n\/].*/, "", tag)
            if (tag == "firmware") {
                if (closing) {
                    if (depth == 2) print "entry", (kind == "" ? "-" : kind), (sum == "" ? "-" : sum), (data == "" ? "-" : data)
                    depth--
                } else if (substr(head, length(head)) != "/") {
                    depth++
                    if (depth == 2) { kind = ""; sum = ""; data = "" }
                }
                next
            }
            if (closing) next
            gsub(/[ \t\r\n]/, "", text)
            if (depth == 1 && tag == "offset") off = text
            if (depth == 2 && tag == "kind") kind = text
            if (depth == 2 && tag == "checksum") sum = text
            if (depth == 2 && tag == "data") data = text
        }
        END { print "offset", (off == "" ? "0x0" : off) }' "$1"
}

# Prints the Authenticode hash of file $1 that fwupd computes, the hash a dbx
# SHA256 entry lists (fu-pefile-firmware.c exports it as authenticode_hash).
# Prints nothing when fwupd cannot parse the file as a PE file.
#
# --no-search: firmware loads a program from its first byte. Without the flag,
# fwupd searches the whole file for a PE header (fu-firmware.c) and would
# hash a PE image found further in.
fwAuthenticodeHash() {
    local out
    out=$(fwupdtool firmware-export "$1" pefile --no-search < /dev/null 2>/dev/null) || return 1
    sed -n 's#^[[:space:]]*<authenticode_hash>\([0-9a-fA-F]\{64\}\)</authenticode_hash>.*#\1#p' <<< "$out" | head -n 1 | tr 'A-F' 'a-f'
}

# Prints the unsigned little-endian integer of $3 bytes at offset $2 of file
# $1. Returns 1 when the file is too short. Byte by byte, so the host's own
# byte order does not matter.
fwLe() {
    od -An -tu1 -v -j "$2" -N "$3" "$1" 2>/dev/null | awk -v want="$3" '
        { for (i = 1; i <= NF; i++) b[n++] = $i }
        END { if (n != want) exit 1; v = 0; for (i = n - 1; i >= 0; i--) v = v * 256 + b[i]; printf "%d\n", v }'
}

# Prints $3 bytes at offset $2 of file $1 as lowercase hex, with no spaces.
fwHex() {
    od -An -tx1 -v -j "$2" -N "$3" "$1" 2>/dev/null | tr -d ' \n'
}

# Writes each Authenticode signature (PKCS#7) of PE file $1 to $2/sig<n>.p7
# and sets fwPeSigCount. Returns 0 (a count of 0 means unsigned) or 2 when the
# certificate table cannot be read.
#
# These fixed offsets are the only PE structure FOS reads. The data-directory
# array starts at PE-signature offset 24+96 (PE32, optional-header magic
# 0x10b) or 24+112 (PE32+, magic 0x20b), after NumberOfRvaAndSizes at 24+92 or
# 24+108. Entry 4, the security directory, is 32 bytes further: a 4-byte file
# offset, then a 4-byte size. With fewer than 5 entries, or size 0, the file is
# unsigned, as EDK2 treats it (DxeImageVerificationLib.c). The directory is a
# run of WIN_CERTIFICATE entries (dwLength 4 bytes, wRevision 2,
# wCertificateType 2), each starting at the 8-byte-aligned end of the last.
# Type 0x0002 holds the PKCS#7 after its 8-byte header. Type 0x0EF1 holds it
# after a 24-byte header when its GUID is EFI_CERT_TYPE_PKCS7_GUID
# (4aafd29d-68df-49ee-8aa9-347d375665a7), which an EFI_GUID stores
# mixed-endian: the bytes 9d d2 af 4a df 68 ee 49 8a a9 34 7d 37 56 65 a7.
# Other types are not signatures firmware checks against dbx, so they are
# skipped. A table that runs past its directory or the file is refused.
fwPeSignatures() {
    local f="$1" out="$2" size peoff magic nrvaoff ddoff nrva secoff secsize end off len type
    fwPeSigCount=0
    size=$(wc -c < "$f" 2>/dev/null) || return 2
    [[ $(fwHex "$f" 0 2) == 4d5a ]] || return 2
    peoff=$(fwLe "$f" 60 4) || return 2
    [[ $(fwHex "$f" "$peoff" 4) == 50450000 ]] || return 2
    magic=$(fwLe "$f" $((peoff + 24)) 2) || return 2
    case $magic in
        267) nrvaoff=$((peoff + 24 + 92)); ddoff=$((peoff + 24 + 128)) ;;
        523) nrvaoff=$((peoff + 24 + 108)); ddoff=$((peoff + 24 + 144)) ;;
        *) return 2 ;;
    esac
    nrva=$(fwLe "$f" "$nrvaoff" 4) || return 2
    [[ $nrva -ge 5 ]] || return 0
    secoff=$(fwLe "$f" "$ddoff" 4) || return 2
    secsize=$(fwLe "$f" $((ddoff + 4)) 4) || return 2
    [[ $secsize -eq 0 ]] && return 0
    end=$((secoff + secsize))
    [[ $end -le $size ]] || return 2
    off=$secoff
    while [[ $off -lt $end ]]; do
        [[ $((end - off)) -ge 8 ]] || return 2
        len=$(fwLe "$f" "$off" 4) || return 2
        type=$(fwLe "$f" $((off + 6)) 2) || return 2
        [[ $len -ge 8 && $((off + len)) -le $end ]] || return 2
        case $type in
            2)
                tail -c +$((off + 9)) "$f" | head -c $((len - 8)) > "$out/sig$fwPeSigCount.p7"
                fwPeSigCount=$((fwPeSigCount + 1))
                ;;
            3825)
                [[ $len -ge 24 ]] || return 2
                if [[ $(fwHex "$f" $((off + 8)) 16) == 9dd2af4adf68ee498aa9347d375665a7 ]]; then
                    tail -c +$((off + 25)) "$f" | head -c $((len - 24)) > "$out/sig$fwPeSigCount.p7"
                    fwPeSigCount=$((fwPeSigCount + 1))
                fi
                ;;
        esac
        off=$((off + (len + 7) / 8 * 8))
    done
    return 0
}

# Returns 0 when a dbx X.509 entry (the PEM files $3...) blocks PE file $1, 1
# when none does, and 2 when the file cannot be checked. $2 is an empty work
# directory.
#
# Firmware blocks a signed program when its Authenticode signature verifies up
# to the dbx certificate as a trust anchor: the certificate can be the signer,
# an embedded intermediate, or an issuer that is not embedded at all. EDK2's
# IsForbiddenByDbx (SecurityPkg/Library/DxeImageVerificationLib/
# DxeImageVerificationLib.c) calls AuthenticodeVerify with only the dbx
# certificate in the store, and Pkcs7Verify (CryptoPkg/Library/BaseCryptLib/
# Pk/CryptPkcs7VerifyCommon.c) sets X509_V_FLAG_PARTIAL_CHAIN,
# X509_V_FLAG_NO_CHECK_TIME and X509_PURPOSE_ANY. fwupd 2.0.4 does not check
# this. openssl verify reproduces it, with each embedded certificate as the
# leaf, the dbx certificate as the only trusted one, and the embedded ones as
# untrusted helpers. -no-CApath and -no-CAstore keep the system CA bundle out:
# FOS ships one (BR2_PACKAGE_CA_CERTIFICATES), and with it an unrelated entry
# would block every program that chains to a public root.
#
# The image digest and the SignerInfo are not checked. Either failure makes
# firmware refuse the program anyway, so skipping them can only over-refuse.
# A signature with no certificate is refused, as EDK2 treats a signature with
# no signers as forbidden.
fwCertBlocked() {
    local f="$1" dir="$2" sig cert entry
    shift 2
    fwPeSignatures "$f" "$dir" || return 2
    for sig in "$dir"/sig*.p7; do
        [[ -e $sig ]] || continue
        openssl pkcs7 -inform DER -in "$sig" -print_certs -out "$sig.pem" > /dev/null 2>&1 || return 2
        # awk, not csplit: busybox on arm64 has no csplit.
        awk -v p="$sig.cert" '/-----BEGIN CERTIFICATE-----/ {out = p (++n) ".pem"} out != "" {print > out} /-----END CERTIFICATE-----/ {close(out); out = ""}' "$sig.pem"
        [[ -e $sig.cert1.pem ]] || return 2
        # openssl verify exits 2 for a leaf it cannot load, the same code as
        # for a chain that does not verify. So each certificate must load
        # first, or the program would pass unchecked.
        for cert in "$sig".cert*.pem; do
            openssl x509 -noout -in "$cert" > /dev/null 2>&1 || return 2
        done
        for entry; do
            for cert in "$sig".cert*.pem; do
                # openssl verify exits 0 when the chain verifies and 2 when it
                # does not. Any other code (1: an entry file it cannot load,
                # an option it does not know) means nothing was checked.
                openssl verify -no-CApath -no-CAstore -partial_chain -no_check_time -purpose any -CAfile "$entry" -untrusted "$sig.pem" "$cert" > /dev/null 2>&1
                case $? in
                    0) return 0 ;;
                    2) ;;
                    *) return 2 ;;
                esac
            done
        done
    done
    return 1
}

# Reboots so the firmware applies a staged capsule. No fog.nonimgcomplete: the
# task stays open, so the host returns to it after the capsule applies. reboot,
# not S99fog's shutdown choice: a power-off would not come back to the task.
fwReboot() {
    if [[ ${confirmreboot:-} == 1 ]]; then
        confirmIntermediateReboot "A firmware capsule has been staged and will apply at the next boot.

$1"
    fi
    echo " * Rebooting so the firmware applies the capsule; the task stays open"
    sync
    reboot -f
    exit 0
}

# Keep the marker until Core has acknowledged the result. A dropped checkout
# or another PXE boot can then verify the same devices without flashing again.
fwClearResultMarker() {
    local esp=/tmp/esp marker line
    [[ -n ${fwResultEsp-} ]] || return 0
    marker=$esp/EFI/fog/fwupdate-staged
    if ! mount -t vfat -o rw "$fwResultEsp" "$esp" > /dev/null 2>&1; then
        echo " * Could not mount the EFI system partition to remove this task's marker."
        return 0
    fi
    if [[ -f $marker ]] && IFS= read -r line < "$marker" && [[ $line == "#task $fogtaskid" ]]; then
        rm -f -- "$marker" || echo " * Could not remove this task's firmware marker."
    fi
    umount "$esp" || echo " * Could not unmount the EFI system partition."
}

# The firmware work that bin/fog.fwupdate (a Firmware Update task) and
# bin/fog.download (a deploy with fwfirst=1, fogproject#2457 phase 4) share. It
# runs after the caller's check-in: the scan, the installs, the staging of
# capsules, the second pass after a capsule reboot, the results table and the
# unmount of the ESP. It never reboots and always returns 0, whatever the
# per-device results are. It sets these globals for the caller:
#
#   fwRebootNow     a capsule is staged and its marker is on the ESP
#   fwCapsuleStaged a capsule is staged, with or without the marker
#   fwEspBusy       /tmp/esp did not unmount
#   fwReport        what did not work, one line each, for the log of a deploy or
#                   of a temporary update
#                   (fogproject#3147); empty when nothing went wrong
#   fwGrantAsked    the server gave a write grant, or can have given one
#
# For a registered Firmware Update task (fwRegisteredResult=1) also:
#
#   fwConfirmed     the updates that a scan proved, one line each
#   fwUnchecked     an update needs a restart, and no later boot can check it
#   fwPolicyReport  the devices that the approval policy left out
#   fwAwaitingVerification  the result is not clear yet, so the task stays open
#   fwResultEsp     the ESP that holds this task's marker, to remove it after
#                   the server has the result
#
# A Firmware Update task prompts, then reboots on fwRebootNow (fwReboot). A
# deploy reboots on fwCapsuleStaged before it images, and stops on fwEspBusy:
# it must not write the disk under a mounted or staged ESP.
fwRunUpdates() {
    local esp=/tmp/esp
    local marker=$esp/EFI/fog/fwupdate-staged
    local cod="(Updated via capsule-on-disk)"
    local nvram="(updated via NVRAM)" delivery
    local id version plugin devname devversion summary cab why state nowversion nowstate nowformat keepMarker=""
    local markerTries="" markerSkip="" holdMarker="" lastCheck="" priorReport="" priorConfirmed="" priorPolicy="" stagedDevice="" markerBad=""
    local -a esps
    # Per device, by DeviceId: the name, the version before, the release chosen,
    # the result, and why an install did not give the new version. A capsule
    # device also keeps its release's URL and SHA-256 and its Summary until it is
    # staged, and fwMarked holds the target version of each device in the marker.
    local -A fwName fwOld fwNew fwResult fwWhy fwUrl fwSha fwSummary fwMarked fwSkip fwMarkedOld fwMarkedName
    local -a fwIds=() capsules=() staged=()
    local updates="" secondPass="" bitlocker="" espWhy="" nvramStaged=""
    fwRebootNow="" fwCapsuleStaged="" fwEspBusy="" fwReport=""
    fwComponentHistory='{"version":1,"components":[]}'
    fwConfirmed="" fwPolicyReport="" fwAwaitingVerification="" fwResultEsp="" fwUnchecked=""

    # The ESP. With exactly one, it is mounted read-write at /tmp/esp, and
    # FWUPD_UEFI_ESP_PATH names it for every fwupdtool call, the scans too. fwupd
    # 2.0.4 finds an ESP only through udisks2, which FOS does not have, and
    # EspLocation only chooses among udisks2 volumes. The variable is its one
    # route from a path (fu-context.c, where it says it is for the test suite).
    # FOS never creates or formats an ESP.
    mapfile -t esps < <(fwFindEsps)
    case ${#esps[@]} in
        0)
            espWhy="no EFI system partition"
            ;;
        1)
            mkdir -p "$esp"
            if mount -t vfat -o rw "${esps[0]}" "$esp" > /dev/null 2>&1; then
                export FWUPD_UEFI_ESP_PATH=$esp
            else
                espWhy="the EFI system partition ${esps[0]} did not mount"
            fi
            ;;
        *)
            espWhy="more than one EFI system partition"
            ;;
    esac

    # A marker on the ESP means this is the second pass after a capsule reboot.
    # Older tasks use DeviceId/version lines. For a registered result marker,
    # the task header and encoded records preserve the exact versions and names.
    #
    # Only the marker of this task counts. A leftover (of a canceled task, of
    # an older FOS, or an interrupted write) is removed, and the run is a first
    # pass: nobody comes back for it, so waiting for it would block every later
    # task and deploy of this computer. A capsule that did apply is no longer
    # offered, so this does not flash it again.
    if [[ ${fwmaintenance-} != update && -n $FWUPD_UEFI_ESP_PATH ]]; then
        rm -f -- "$marker.new" 2>/dev/null
        state=""
        [[ ! -f $marker ]] || IFS= read -r state < "$marker"
        if [[ $state == '#task '* && -n ${fwUpdateTask-} && -z ${fwRegisteredResult-} ]]; then
            # A Firmware Update task whose boot got no task ID or no report
            # token: a request to the server failed. The marker can be its own,
            # so it stays for the next start.
            holdMarker=1
        elif [[ -e $marker && $state != "#task ${fogtaskid-}" &&
            ( -n ${fwRegisteredResult-} || $state == '#task '* || ! -f $marker ) ]]; then
            echo " * Removing the note of an earlier firmware update from the EFI system partition"
            rm -rf -- "$marker" 2>/dev/null || echo ' * Could not remove \EFI\fog\fwupdate-staged from the ESP'
            markerSkip=1
        fi
        if [[ -z $markerSkip && $state == '#task '* ]]; then
            # The checks are counted on the ESP, so a result that never becomes
            # clear ends the task and does not restart the computer forever.
            markerTries=$(sed -n 's/^#tries \([0-9]\)$/\1/p' "$marker" 2>/dev/null)
            markerTries=$((${markerTries:-0} + 1))
            if [[ $markerTries -ge 3 ]] || ! { { grep -v '^#tries ' "$marker" && printf '#tries %s\n' "$markerTries"; } > "$marker.new" &&
                mv -fT "$marker.new" "$marker"; } 2>/dev/null; then
                rm -f -- "$marker.new" 2>/dev/null
                lastCheck=1
            fi
        fi
        if [[ -n $holdMarker ]]; then
            if [[ -z $lastCheck ]]; then
                echo " * The server sent no report token, so the firmware result waits for the next start."
                fwAwaitingVerification=1
            else
                # No first pass here: this boot may not know the approvals.
                echo " * The server sent no report token at three starts. The firmware result is not checked."
                rm -f -- "$marker" 2>/dev/null
            fi
            umount "$esp" > /dev/null 2>&1 || fwEspBusy=1
            return 0
        fi
    fi
    if [[ ${fwmaintenance-} != update && -n $FWUPD_UEFI_ESP_PATH && -z $markerSkip && -f $marker ]]; then
        secondPass=1
        echo " * Checking the capsules staged before the reboot"
        while read -r id version state; do
            if [[ -n ${fwRegisteredResult-} ]]; then
                case $id in
                    '#report') priorReport=$(printf '%s' "$version" | base64 -d 2>/dev/null) || markerBad=1; continue ;;
                    '#confirmed') priorConfirmed=$(printf '%s' "$version" | base64 -d 2>/dev/null) || markerBad=1; continue ;;
                    '#policy') priorPolicy=$(printf '%s' "$version" | base64 -d 2>/dev/null) || markerBad=1; continue ;;
                    '#components')
                        if [[ ${fogfirmwarev1-} == 1 ]]; then
                            fwComponentHistory=$(printf '%s' "$version" | base64 -d 2>/dev/null |
                                jq -ce 'select(.version == 1 and (.components | type) == "array")') || {
                                markerBad=1
                                fwComponentHistory='{"version":1,"components":[]}'
                            }
                        fi
                        continue ;;
                esac
            fi
            [[ $id =~ ^[0-9a-f]{40}$ && -n $version ]] || continue
            if [[ -n ${fwRegisteredResult-} ]]; then
                version=$(printf '%s' "$version" | base64 -d 2>/dev/null) || markerBad=1
                stagedDevice=$(printf '%s' "$state" | base64 -d 2>/dev/null) || markerBad=1
                [[ -n $version && $stagedDevice == *$'\t'* ]] || markerBad=1
                fwMarkedOld[$id]=${stagedDevice%%$'\t'*}
                fwMarkedName[$id]=${stagedDevice#*$'\t'}
            fi
            fwMarked[$id]=$version
        done < "$marker"
        if [[ -n ${fwRegisteredResult-} && ( -n $markerBad || ${#fwMarked[@]} -eq 0 ) ]]; then
            # Nothing is flashed again on a damaged note: the task ends with
            # this reason, and the next task looks for updates from the start.
            echo " * The note of the firmware update on the EFI system partition is damaged."
            fwMarked=()
            priorReport+="${priorReport:+$'\n'}FOS could not read its note of the firmware update after the restart, so the result is not known. Run the task again to check it."
        fi
    fi

    [[ ${fwmaintenance-} != update ]] || fwMaintenanceStatus=metadata-unavailable
    if ! fwLoadMetadata; then
        echo " * No firmware updates: $fwMetaWhy"
        fwReport+="No firmware updates: $fwMetaWhy"$'\n'
        if [[ ${fogfirmwarev1-} == 1 && -n ${fwRegisteredResult-} ]]; then
            firmwareDiscoveryPost failed "$fwMetaWhy" ""
        fi
    else
        if [[ ${fwmaintenance-} == update ]]; then
            fwMaintenanceStatus=metadata-verified
            fwLoadApproval
            fwNvramWhy="the EFI system partition is unavailable"
            if [[ -z $espWhy ]]; then
                bitlocker=no
                if fwHasBitLocker; then
                    bitlocker=yes
                elif fwNvramPrepare; then
                    export FWUPD_EFIAPPDIR=$fwNvramAssets
                fi
            fi
        fi
        dots "Looking for firmware updates"
        if ! firmwareScan; then
            echo "Skipped"
            debugPause
            echo " * No firmware updates: $fwScanWhy"
            fwReport+="No firmware updates: $fwScanWhy"$'\n'
            if [[ ${fogfirmwarev1-} == 1 && -n ${fwRegisteredResult-} ]]; then
                firmwareDiscoveryPost failed "$fwScanWhy" ""
            fi
        else
            echo "Done"
            debugPause
            updates=1
            # The offered releases go to the server before any install, so a flash
            # does not erase them. Both passes post them.
            firmwareOfferPost
        fi
    fi

    if [[ -n $updates && ( -z $secondPass || -z ${fwRegisteredResult-} ) ]]; then
        # The approval mode and the decision list (fogproject#2457, phase 3). With
        # required and a list that does not decode, no release is picked.
        [[ ${fwmaintenance-} == update ]] || fwLoadApproval
        if [[ $fwApproval == required && -n $fwDecisionsBad ]]; then
            echo " * The approval list from the server is not readable, so no firmware is flashed"
            fwReport+="The approval list from the server is not readable, so no firmware is flashed"$'\n'
        fi
        # The records come in on fd 3, not stdin. debugPause reads stdin, so in a
        # debug run each pause took the next device's record.
        while IFS=$us read -r -u 3 id plugin devname devversion summary; do
            [[ -z $id ]] && continue
            fwIds+=("$id")
            fwName[$id]=$devname
            fwOld[$id]=$devversion
            fwPickApprovedRelease "$id"
            fwNew[$id]=$relversion
            fwSkip[$id]=$fwPickWhy
            case $plugin in
                uefi_dbx)
                    fwResult[$id]="skipped: $plugin is not part of this task"
                    echo " * $devname: ${fwResult[$id]}"
                    continue
                    ;;
                uefi_capsule)
                    # Staged after every other device, below.
                    capsules+=("$id")
                    fwUrl[$id]=$relurl
                    fwSha[$id]=$relsha
                    fwSummary[$id]=$summary
                    continue
                    ;;
            esac
            if [[ -z $relversion ]]; then
                if [[ -n $fwPickWhy ]]; then
                    fwResult[$id]="skipped: $fwPickWhy"
                    echo " * $devname: ${fwResult[$id]}"
                else
                    fwResult[$id]="No updates"
                fi
                continue
            fi
            if [[ -z $relurl || -z $relsha ]]; then
                fwResult[$id]="failed: the metadata gives no https location or no SHA-256"
                echo " * $devname: ${fwResult[$id]}"
                continue
            fi
            cab=${relurl##*/}
            # The device gets a line of its own. So the dots labels below keep
            # a fixed length, whatever the device name is.
            echo " * $devname: $devversion -> $relversion"
            if [[ ${fwmaintenance-} == update && -n $secondPass ]]; then
                fwResult[$id]="skipped: this pass checks the capsules staged before the reboot"
                continue
            fi
            if ! fwCabFetch "$cab" "$relsha" "$relversion"; then
                fwResult[$id]="failed: $fwCabWhy"
                continue
            fi
            fwInstall "$lvfs/$cab" "$id" "$relsha" "$relversion"
            if [[ -n ${fwGrantDenied-} ]]; then
                fwResult[$id]="skipped: $fwInstallWhy"
                continue
            fi
            fwWhy[$id]=$fwInstallWhy
            fwResult[$id]=installed
        done 3<<< "$(printf '%s' "$fwScan" | jq -r '.Devices[] | select(.Name and .DeviceId) | [.DeviceId, (.Plugin // ""), .Name, (.Version // "no version"), (.Summary // "")] | '"$jqfields")"
    fi

    # The capsules, after every other device. A marked device is judged after the
    # scan below and never staged again.
    for id in "${capsules[@]}"; do
        [[ -n ${fwMarked[$id]+x} ]] && continue
        devname=${fwName[$id]}
        if [[ -z ${fwNew[$id]} ]]; then
            if [[ -n ${fwSkip[$id]} ]]; then
                fwResult[$id]="skipped: ${fwSkip[$id]}"
                echo " * $devname: ${fwResult[$id]}"
            else
                fwResult[$id]="No updates"
            fi
            continue
        fi
        if [[ -z $bitlocker ]]; then
            bitlocker=no
            fwHasBitLocker && bitlocker=yes
        fi
        why=""
        delivery=""
        if [[ -n $secondPass ]]; then
            why="this pass checks the capsules staged before the reboot; run the task again"
        elif [[ -n $nvramStaged ]]; then
            why="one maintenance task stages one capsule. Run a new task for this device after this one"
        elif [[ $bitlocker == yes ]]; then
            why="this host has a BitLocker volume"
        elif [[ -n $espWhy ]]; then
            why=$espWhy
        elif [[ ${fwmaintenance-} == update && ${fwSummary[$id]} == *"$nvram"* ]]; then
            why=$fwNvramWhy
            if [[ -z $why ]]; then
                if [[ -e $sbEfiVarDir/BootNext-$fwNvramGlobal ]]; then
                    why="a one-time start (BootNext) is already set, and its update can still wait. Restart this computer once and try again"
                elif [[ -e $esp/$fwNvramRelative ]]; then
                    why="the folder $fwNvramRelative of this task is already on the EFI system partition. Delete the folder, or cancel the task and make a new one"
                elif [[ -n ${fwWriteGranted-} ]]; then
                    why="this task already wrote other firmware. Run a new task for this device after this one"
                else
                    fwNvramLeftovers "$esp"
                    why=$fwNvramLeft
                    delivery=nvram
                fi
            fi
        elif [[ ${fwSummary[$id]} != *"$cod"* ]]; then
            why="the firmware does not take capsule updates from disk"
        fi
        if [[ -n $why ]]; then
            fwResult[$id]="skipped: $why"
            echo " * $devname: ${fwResult[$id]}"
            continue
        fi
        if [[ -z ${fwUrl[$id]} || -z ${fwSha[$id]} ]]; then
            fwResult[$id]="failed: the metadata gives no https location or no SHA-256"
            echo " * $devname: ${fwResult[$id]}"
            continue
        fi
        cab=${fwUrl[$id]##*/}
        echo " * $devname: ${fwOld[$id]} -> ${fwNew[$id]}"
        if ! fwCabFetch "$cab" "${fwSha[$id]}" "${fwNew[$id]}"; then
            fwResult[$id]="failed: $fwCabWhy"
            continue
        fi
        # The server gives one write grant. A refusal must not use it.
        if [[ $delivery == nvram ]] && ! fwNvramCheck "$lvfs/$cab" "$id"; then
            fwResult[$id]="skipped: $fwNvramRefused"
            echo " * $devname: ${fwResult[$id]}"
            rm -f "$lvfs/$cab"
            continue
        fi
        # fwupd writes the capsule to the ESP and sets the OsIndications bit. Only
        # an install that finished with exit 0 counts as staged; anything else is
        # failed, and no reboot follows for it.
        fwInstall "$lvfs/$cab" "$id" "${fwSha[$id]}" "${fwNew[$id]}" "$delivery"
        if [[ $fwInstallRc -eq 0 ]]; then
            fwResult[$id]="staged: the firmware applies it at the next boot"
            staged+=("$id")
            [[ $delivery != nvram ]] || nvramStaged=1
        else
            fwResult[$id]="failed: $fwInstallWhy"
        fi
    done

    # The marker goes on the ESP before the reboot. If it cannot be written, a
    # Firmware Update task completes instead (fwRebootNow stays empty): a reboot
    # without it would run no second pass. A deploy reboots anyway, on
    # fwCapsuleStaged, because it must not image over a staged capsule. Its next
    # boot runs a first pass, and the fresh scan shows the new version, so the
    # capsule is not staged again. The firmware applies it at that reboot.
    if [[ ${#staged[@]} -gt 0 && ${fwmaintenance-} == update ]]; then
        fwCapsuleStaged=1
        fwRebootNow=1
    elif [[ ${#staged[@]} -gt 0 && -z ${fwRegisteredResult-} ]]; then
        fwCapsuleStaged=1
        dots "Writing the capsule marker"
        if mkdir -p "${marker%/*}" 2>/dev/null && for id in "${staged[@]}"; do printf '%s %s\n' "$id" "${fwNew[$id]}"; done > "$marker" 2>/dev/null; then
            echo "Done"
            fwRebootNow=1
        else
            echo "Failed"
            echo ' * Could not write \EFI\fog\fwupdate-staged on the ESP, so FOS does not check the capsule after it applies'
            for id in "${staged[@]}"; do
                fwResult[$id]="staged, not checked: FOS could not write its marker"
            done
        fi
        debugPause
    fi

    echo
    firmwareScanPost
    if [[ ${fogfirmwarev1-} == 1 && -n ${fwRegisteredResult-} && -n ${fwCatalogHash-} && -n $fwScanFile ]]; then
        firmwareOfferPost
    fi

    # The second pass judges each marked device from this scan, then removes the
    # marker. With no scan the marker stays, so the next run stages nothing and
    # judges them again. fwVerdict is not used here: it calls UpdateState 4
    # "pending reboot", but after the reboot any version other than the target
    # means the firmware did not apply the capsule.
    #
    # Without the metadata fwupd reports the raw number of the version (131073
    # for 0.2.1). The number has no known format then, so it proves nothing, and
    # the marker stays as it does with no scan.
    if [[ -n $secondPass ]]; then
        if [[ -n ${fwRegisteredResult-} ]]; then
            fwReport=${priorReport:+$priorReport$'\n'}
            fwConfirmed=${priorConfirmed:+$priorConfirmed$'\n'}
            fwPolicyReport=${priorPolicy:+$priorPolicy$'\n'}
        fi
        for id in "${!fwMarked[@]}"; do
            if [[ -z ${fwName[$id]+x} ]]; then
                fwIds+=("$id")
                fwName[$id]=$(jq -r --arg id "$id" 'first(.Devices[] | select(.DeviceId == $id) | .Name // empty) // $id | gsub("[[:cntrl:]]"; "")' "$fwScanFile" 2>/dev/null)
                [[ -z ${fwName[$id]} ]] && fwName[$id]=$id
            fi
            if [[ -n ${fwRegisteredResult-} ]]; then
                fwOld[$id]=${fwMarkedOld[$id]:-unknown}
                fwNew[$id]=${fwMarked[$id]}
                fwName[$id]=${fwMarkedName[$id]:-${fwName[$id]}}
            fi
            if ! state=$(fwScanState "$id"); then
                [[ -z ${fwRegisteredResult-} ]] || keepMarker=1
                fwNew[$id]=${fwMarked[$id]}
                fwResult[$id]="not confirmed: no scan after the reboot"
                continue
            fi
            IFS=$us read -r nowversion nowstate nowformat <<< "$state"
            if [[ -n ${fwRegisteredResult-} && $nowstate == 4 ]]; then
                fwResult[$id]="not confirmed: firmware still reports a pending reboot"
                keepMarker=1
            elif fwSameVersion "$nowversion" "${fwMarked[$id]}" "$nowformat"; then
                if [[ -z ${fwRegisteredResult-} ]]; then
                    fwOld[$id]=$nowversion
                    fwNew[$id]=""
                fi
                fwResult[$id]="Done"
            elif [[ $nowformat == number && ${fwMarked[$id]} == *.* ]]; then
                fwNew[$id]=${fwMarked[$id]}
                [[ -n ${fwRegisteredResult-} ]] || fwOld[$id]=$nowversion
                fwResult[$id]="not confirmed: no metadata after the reboot, run the task again"
                keepMarker=1
            else
                [[ -n ${fwRegisteredResult-} ]] || fwOld[$id]=${nowversion:-no version}
                fwNew[$id]=${fwMarked[$id]}
                fwResult[$id]="failed: the firmware did not apply the capsule"
                if [[ -n ${fwRegisteredResult-} ]]; then
                    fwResult[$id]+=" (observed ${nowversion:-no version})"
                fi
            fi
        done
        if [[ -n ${fwRegisteredResult-} ]]; then
            if [[ -n $keepMarker && -z $lastCheck ]]; then
                fwAwaitingVerification=1
            else
                fwResultEsp=${esps[0]}
            fi
        elif [[ -n $fwScanFile && -z $keepMarker ]]; then
            rm -f "$marker" 2>/dev/null || echo ' * Could not remove \EFI\fog\fwupdate-staged from the ESP'
        fi
    fi

    if [[ ${#fwIds[@]} -gt 0 ]]; then
        echo
        echo "   +-----------------------------------------+"
        echo "   |         Firmware Update Results         |"
        echo "   +-----------------------------------------+"
        for id in "${fwIds[@]}"; do
            if [[ ${fwResult[$id]} == installed ]]; then
                fwResult[$id]=$(fwVerdict "$id" "${fwNew[$id]}" "${fwWhy[$id]}")
                if [[ ${fwmaintenance-} == update && ${fwResult[$id]} == "pending reboot" ]]; then
                    fwRebootNow=1
                fi
            fi
            if [[ -n ${fwNew[$id]} ]]; then
                printf '   %s  %s -> %s  %s\n' "${fwName[$id]}" "${fwOld[$id]}" "${fwNew[$id]}" "${fwResult[$id]}"
            else
                printf '   %s  %s  %s\n' "${fwName[$id]}" "${fwOld[$id]}" "${fwResult[$id]}"
            fi
            if [[ ${fogfirmwarev1-} == 1 && -n ${fwRegisteredResult-} && -n ${fwNew[$id]} ]]; then
                fwRecordComponent "$id" "${fwName[$id]}" "${fwOld[$id]}" "${fwNew[$id]}" "${fwResult[$id]}"
            fi
            # A skip counts when a release was chosen and not installed. No
            # approved release, or a dbx update, is not a problem to report.
            case ${fwResult[$id]} in
                Done)
                    fwConfirmed+="${fwName[$id]} ${fwOld[$id]} -> ${fwNew[$id]}: verified"$'\n'
                    ;;
                "pending reboot")
                    if [[ -n ${fwRegisteredResult-} ]]; then
                        staged+=("$id")
                    fi
                    ;;
                "skipped: no approved release"|"skipped: every release is excluded")
                    fwPolicyReport+="${fwName[$id]}: ${fwResult[$id]}"$'\n'
                    ;;
                "skipped: uefi_dbx "*) ;;
                "skipped: "*)
                    [[ -n ${fwNew[$id]} ]] && fwReport+="${fwName[$id]} ${fwOld[$id]} -> ${fwNew[$id]}: ${fwResult[$id]}"$'\n'
                    ;;
                "failed: "*|"not confirmed: "*|"staged, not checked: "*)
                    fwReport+="${fwName[$id]} ${fwOld[$id]} -> ${fwNew[$id]}: ${fwResult[$id]}"$'\n'
                    ;;
            esac
        done
    fi

    if [[ -n ${fwRegisteredResult-} && ${#staged[@]} -gt 0 ]]; then
        if [[ -n $FWUPD_UEFI_ESP_PATH ]] && mkdir -p "${marker%/*}" &&
            {
                printf '#task %s\n' "$fogtaskid"
                printf '#report %s\n' "$(printf '%s' "$fwReport" | base64 -w0)"
                printf '#confirmed %s\n' "$(printf '%s' "$fwConfirmed" | base64 -w0)"
                printf '#policy %s\n' "$(printf '%s' "$fwPolicyReport" | base64 -w0)"
                if [[ ${fogfirmwarev1-} == 1 ]]; then
                    printf '#components %s\n' "$(printf '%s' "$fwComponentHistory" | base64 -w0)"
                fi
                for id in "${staged[@]}"; do
                    printf '%s %s %s\n' "$id" "$(printf '%s' "${fwNew[$id]}" | base64 -w0)" \
                        "$(printf '%s\t%s' "${fwOld[$id]}" "${fwName[$id]}" | base64 -w0)"
                done
            } > "$marker.new" && mv -fT "$marker.new" "$marker"; then
            fwRebootNow=1
        else
            # The capsule applies at the next start all the same. Without the
            # note no later boot can check it, so the task ends now.
            rm -f -- "$marker.new" 2>/dev/null
            echo " * No later start can check the updates that need a restart."
            fwUnchecked=1
            for id in "${staged[@]}"; do
                fwReport+="${fwName[$id]} ${fwOld[$id]} -> ${fwNew[$id]}: staged, not checked: it needs a restart, and FOS could not save a note on an EFI system partition. Run the task again after the restart to check it."$'\n'
                if [[ ${fogfirmwarev1-} == 1 ]]; then
                    fwRecordComponent "$id" "${fwName[$id]}" "${fwOld[$id]}" "${fwNew[$id]}" "staged, not checked: FOS could not save the reboot marker"
                fi
            done
        fi
    fi

    if [[ -n ${fwNvramAssets-} ]]; then
        unset FWUPD_EFIAPPDIR
        rm -f -- "$fwNvramAssets/fwupdx64.efi.signed" "$fwNvramAssets/shimx64.efi.signed" "$fwNvramAssets/anchor.der"
        rmdir -- "$fwNvramAssets"
    fi

    # The ESP is unmounted before the task ends or reboots, and before a deploy
    # writes the disk.
    if [[ -n $FWUPD_UEFI_ESP_PATH ]] && ! umount "$esp" > /dev/null 2>&1; then
        echo " * Could not unmount the EFI system partition"
        fwEspBusy=1
        if [[ -n ${fwRegisteredResult-} && -n $fwResultEsp && -z $lastCheck ]]; then
            fwAwaitingVerification=1
        fi
    fi
    return 0
}

# Store the typed companion to the native result line. Version values come
# from selection and the scan, including when a comparable readback differs.
fwRecordComponent() {
    local id="$1" name="$2" previous="$3" target="$4" reason="$5"
    local result checked="" state format
    case $reason in
        Done) result=updated; reason="" ;;
        "pending reboot"|"staged: "*) result=pending ;;
        "not confirmed: "*|"staged, not checked: "*) result=unverified ;;
        "skipped: uefi_dbx "*) return 0 ;;
        "skipped: "*) result=refused ;;
        *) result=failed ;;
    esac
    if [[ $result == updated || $result == failed ]] && state=$(fwScanState "$id"); then
        IFS=$us read -r checked state format <<< "$state"
    fi
    if [[ $result == updated ]]; then
        if [[ -z $checked || -z $previous || $previous == unknown ]]; then
            result=unverified
            reason="A comparable before and after version could not be recorded"
        elif fwSameVersion "$previous" "$target" "$format"; then
            result=unchanged
        fi
    fi
    fwComponentHistory=$(printf '%s' "$fwComponentHistory" | jq -c \
        --arg device "$id" --arg name "${name:0:128}" --arg previous "${previous:0:128}" \
        --arg target "${target:0:128}" --arg checked "${checked:0:128}" \
        --arg result "$result" --arg reason "${reason:0:255}" --argjson time "$(date +%s)" \
        '.components |= (map(select(.device != $device)) + [
            {$device, $name, $previous, $target, $checked, $result, $reason, $time}
        ])')
}
