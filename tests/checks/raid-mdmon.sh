#!/bin/bash
# Exercise the deploy pre-write check with synthetic sysfs and mdmon state.
set -e

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

mkdir -p "$SANDBOX/bin" "$SANDBOX/run/mdadm" "$SANDBOX/proc/$$"
sed -n '/^verifyRaidMdmon() {$/,/^}$/p' "$OVERLAY/usr/share/fog/lib/funcs.sh" |
    sed -e "s#/sys/block/#$SANDBOX/sys/block/#g" \
    -e "s#/run/mdadm/#$SANDBOX/run/mdadm/#g" \
    -e "s#/proc/\$pid/exe#$SANDBOX/proc/\$pid/exe#g" \
    > "$SANDBOX/funcs.sh"
. "$SANDBOX/funcs.sh"

PATH="$SANDBOX/bin:$PATH"
touch "$SANDBOX/bin/mdmon" "$SANDBOX/not-mdmon"
chmod +x "$SANDBOX/bin/mdmon"
ln -s "$SANDBOX/bin/mdmon" "$SANDBOX/proc/$$/exe"

metadata() {
    mkdir -p "$SANDBOX/sys/block/$1/md"
    printf '%s\n' "$2" > "$SANDBOX/sys/block/$1/md/metadata_version"
}
monitor() {
    printf '%s\n' "$$" > "$SANDBOX/run/mdadm/$1.pid"
}
handleError() { printf '%s\n' "$1"; exit 1; }
verifyImageDisks() { :; }
preparePartitions() { echo 'layout write'; }

# Exercise the actual dispatch through the first imaging write. In particular,
# mpa checks every mapped target even if the earlier ones are healthy.
awk '/^# The last step before the first write$/{emit=1} emit{print} /^.*\|\| preparePartitions$/{if (emit) exit}' \
    "$OVERLAY/bin/fog.download" > "$SANDBOX/prewrite.sh"
deploy() (
    imgType=$1 hd=$2 disks=$3 nombr=0
    . "$SANDBOX/prewrite.sh"
)
allowed() {
    local output
    output=$(deploy "$@") && [[ $output == 'layout write' ]] || {
        printf 'Expected deploy to reach its write, got: %s\n' "$output" >&2
        exit 1
    }
}
blocked() {
    local output
    output=$(deploy "$@") && { echo 'Deploy unexpectedly reached its write' >&2; exit 1; }
    [[ $output == *'mdmon is not running for container /dev/md127'* && $output != *'layout write'* ]] || {
        printf 'Expected a container-specific error before the write, got: %s\n' "$output" >&2
        exit 1
    }
}

metadata md0 1.2
metadata md120 external:ddf
metadata md121 external:/md120/0
metadata md126 external:/md127/0
metadata md127 external:imsm
metadata md125 external:imsm
monitor md125

allowed dd /dev/sda ''
allowed n /dev/md0 ''
allowed mps /dev/md121 ''
blocked dd /dev/md126 ''             # mdmon belongs to a different container
blocked mpa /dev/sda '/dev/sda /dev/md126'
echo raid0 > "$SANDBOX/sys/block/md126/md/level"
allowed dd /dev/md126 ''             # mdadm starts no mdmon for a RAID0 volume
echo raid1 > "$SANDBOX/sys/block/md126/md/level"
blocked dd /dev/md126 ''
monitor md127
allowed mps /dev/md126 ''
allowed mpa /dev/sda '/dev/sda /dev/md126'
metadata md126 external:-md127/0     # read-only external metadata marker
allowed n /dev/md126 ''
ln -sf "$SANDBOX/not-mdmon" "$SANDBOX/proc/$$/exe"
blocked n /dev/md126 ''              # the PID does not identify mdmon
ln -sf "$SANDBOX/bin/mdmon" "$SANDBOX/proc/$$/exe"
echo 0 > "$SANDBOX/run/mdadm/md127.pid"
blocked n /dev/md126 ''              # never signal a process group from a bad PID file
echo '999999999' > "$SANDBOX/run/mdadm/md127.pid"
ln -s "$SANDBOX/proc/$$" "$SANDBOX/proc/999999999"
blocked n /dev/md126 ''              # stale PID even if the executable check succeeds
