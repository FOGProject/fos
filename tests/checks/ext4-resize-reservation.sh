#!/bin/bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib/funcs.sh"
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

source <(sed -n '/^prepareExtfsResize() {$/,/^}$/p' "$LIB" |
    sed -e "s#/tmp/ext4-resize-prep.txt#$SANDBOX/prep.log#g" \
        -e "s#/tmp/e2fsck.txt#$SANDBOX/check.log#g")

fixtureFeatures='resize_inode extent 64bit flex_bg'
targetSize=0
checkCode=0
tuneCode=0

dumpe2fs() {
    cat <<EOF
Filesystem features: $fixtureFeatures
Block count: 2078
Block size: 4096
First block: 0
Blocks per group: 32768
Group descriptor size: 64
Reserved GDT blocks: 7
EOF
}
blockdev() { printf '%s\n' "$targetSize"; }
tune2fs() {
    [[ $* == '-O ^resize_inode /dev/fake1' ]] || return 99
    echo tune >>"$SANDBOX/calls"
    return "$tuneCode"
}
checkExtfs() {
    [[ $1 == /dev/fake1 ]] || return 99
    echo check >>"$SANDBOX/calls"
    echo 'check detail' >"$SANDBOX/check.log"
    return "$checkCode"
}

expect() {
    local name="$1" wanted="$2" calls="$3" rc=0
    : >"$SANDBOX/calls"
    prepareExtfsResize /dev/fake1 || rc=$?
    if [[ $rc != "$wanted" || $(paste -sd' ' "$SANDBOX/calls") != "$calls" ]]; then
        printf 'FAIL: %s: rc=%s, calls=%s\n' "$name" "$rc" "$(cat "$SANDBOX/calls")" >&2
        exit 1
    fi
    printf 'PASS: %s\n' "$name"
}

targetSize=4294967296
expect 'ordinary 4 GiB growth keeps the feature' 0 ''
targetSize=68719476736
expect 'largest target within the existing descriptor reservation' 0 ''
targetSize=68853694464
expect 'first full group above the descriptor reservation' 0 'tune check'
targetSize=256059375616
expect 'T580 partition size' 0 'tune check'
targetSize=512109051904
expect 'P53 partition size without an exact-size rule' 0 'tune check'

fixtureFeatures='extent 64bit flex_bg'
expect 'filesystem already lacks resize_inode' 0 ''
fixtureFeatures='resize_inode extent 64bit'
expect 'filesystem outside the affected flex_bg layout' 0 ''
fixtureFeatures='resize_inode extent 64bit flex_bg'
targetSize=unknown
expect 'unknown device size refuses preparation' 1 ''

targetSize=256059375616
tuneCode=1
expect 'cannot remove resize_inode' 1 'tune'
tuneCode=0
checkCode=1
expect 'cannot check changed metadata' 1 'tune check'
grep -q 'check detail' "$SANDBOX/prep.log"
