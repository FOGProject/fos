#!/bin/bash
# Compare the readers' transport decisions with synthetic hostinfo replies.
set -e

lib="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib" && pwd)"
sandbox=$(mktemp -d)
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

printf 'PASS content-vars-fallback\n'
