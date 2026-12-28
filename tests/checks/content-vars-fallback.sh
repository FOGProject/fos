#!/bin/bash
# Compare the readers' transport decisions with synthetic hostinfo replies.
set -e

lib="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib" && pwd)"
sandbox=$(mktemp -d) && [[ -n $sandbox ]] || exit 1
trap 'rm -rf "$sandbox"' EXIT
mkdir "$sandbox/tmp"
cp "$lib/partition-funcs.sh" "$lib/ipv6-funcs.sh" "$sandbox/"
sed -e "s#/tmp/#$sandbox/tmp/#g" \
    -e "s#/usr/share/fog/lib/#$sandbox/#g" \
    -e "s#/proc/cmdline#$sandbox/cmdline#g" \
    -e "s#/imagesinit#$sandbox/imagesinit#g" \
    "$lib/funcs.sh" >"$sandbox/funcs.sh"
printf 'loglevel=3 web=https://fog.example/fog/\n' >"$sandbox/cmdline"
export sandbox

deploy="$sandbox/tmp/fogcontent.vars"
upload="$sandbox/tmp/fogcontentup.vars"
pin="$(printf 'A%.0s' {1..43})="
token="$(printf 'ab%.0s' {1..32})"
url=https://node.example/fog/service/content.php

offer() {
    local prefix="$1" pinValue="$2"
    printf "export %surl='%s'\nexport %spin='%s'\nexport %stoken='%s'\n" \
        "$prefix" "$url" "$prefix" "$pinValue" "$prefix" "$token"
}

decision() {
    local result
    result=$(bash -c '
        . "$sandbox/funcs.sh" >/dev/null 2>&1
        handleError() { printf "stop\n"; exit 0; }
        boottype=$2
        if "$1"; then
            printf "https\n"
        else
            printf "nfs\n"
        fi
    ' _ "$1" "${2:-pxe}")
    printf '%s' "$result"
}

expect() {
    if [[ $1 != "$2" ]]; then
        printf 'FAIL: %s (got %s, expected %s)\n' "$3" "$1" "$2" >&2
        exit 1
    fi
}

offer fogcontent '' >"$deploy"
printf "export fogcontentmanifest='%s'\n" "$token" >>"$deploy"
offer fogcontentup '' >"$upload"
expect "$(decision readContentVars)" nfs 'partial deploy offer'
expect "$(decision readContentUpVars)" stop 'partial upload offer'

offer fogcontentup "$pin" >"$upload"
printf "export fogcontentmanifest='%s'\n" "$token" >>"$upload"
expect "$(decision readContentUpVars)" stop 'deploy-only field in an upload offer'

offer fogcontentup "$pin" >"$sandbox/valid"
rm "$upload"
ln -s "$sandbox/valid" "$upload"
expect "$(decision readContentUpVars)" stop 'upload symlink to a valid reply'
expect "$(decision readContentUpVars usb)" nfs 'USB ignores a reply on disk'
rm "$sandbox/valid"
expect "$(decision readContentUpVars)" nfs 'dangling upload symlink has no reply'
touch "$sandbox/tmp/fogcontentup.asked"
expect "$(decision readContentUpVars)" stop 'a pending upload request overrides a missing reply'
expect "$(decision readContentUpVars usb)" nfs 'USB ignores the pending upload marker'
rm "$sandbox/tmp/fogcontentup.asked"

# A capture that is started again in the same boot. contentCleanup() removed the
# settings, and the server can still hold the token, so a missing file must not
# read as "nothing offered".
# again <offer|empty|fail> [type] [boottype]: the decision of the second run,
# and the number of requests it made.
again() {
    rm -f "$sandbox/asks" "$sandbox/tmp/fogcontentup".*
    bash -c '
        . "$sandbox/funcs.sh" >/dev/null 2>&1
        handleError() { printf "stop"; exit 0; }
        fetchHostInfo() {
            [[ $2 == *"&contentup=1"* ]] && echo ask >> "$sandbox/asks"
            [[ $answer != fail ]] || return 1
            printf "[[ -z \$mac ]] && export mac=%s\n" "'"'02:00:00:00:0e:11'"'" > "$sandbox/tmp/hinfo.txt"
            cp "$sandbox/$answer" "$sandbox/tmp/fogcontentup.vars"
        }
        answer=$1 type=$2 boottype=$3 fogpin=abc taskinfo=1
        contentCleanup
        contentUpAskAgain
        if readContentUpVars; then printf https; else printf nfs; fi
    ' _ "$1" "${2:-up}" "${3:-pxe}" 2>/dev/null
    printf ' %s' "$(cat "$sandbox/asks" 2>/dev/null | wc -l)"
}
offer fogcontentup "$pin" >"$sandbox/offer"
printf "export fogcontentup%s=''\n" url pin token >"$sandbox/empty"
expect "$(again offer)" 'https 1' 'second capture with a new offer'
expect "$(again empty)" 'nfs 1' 'second capture with an empty offer'
expect "$(again fail)" 'stop 1' 'second capture with a failed request'
expect "$(again offer up usb)" 'nfs 0' 'USB asks for nothing on a second capture'
expect "$(again offer down)" 'nfs 0' 'a deploy leaves no marker'

printf 'PASS content-vars-fallback\n'
