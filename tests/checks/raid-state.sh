#!/bin/bash
set -e

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

sed -n '/^reportRaidState() {$/,/^}$/p' "$LIB/funcs.sh" |
    sed "s#/sys/block/#$SANDBOX/sys/block/#g" > "$SANDBOX/funcs.sh"
. "$SANDBOX/funcs.sh"

md="$SANDBOX/sys/block/md126/md"
mkdir -p "$md" "$SANDBOX/sys/block/md127/md"
echo raid1 > "$md/level"
echo container > "$SANDBOX/sys/block/md127/md/level"

expect() {
    local phase=$1 state=$2 result
    result=$(reportRaidState "$phase" /dev/sda /dev/md126 /dev/md127)
    if [[ $result != " * RAID $phase for /dev/md126: $state" ]]; then
        printf 'Expected %s, got %s\n' "$state" "$result" >&2
        exit 1
    fi
}

echo clean > "$md/array_state"
echo idle > "$md/sync_action"
expect 'before capture' clean
for start in read-auto readonly; do
    echo "$start" > "$md/array_state"
    rm -f "$md/resync_start"
    expect 'before deployment' clean
    echo none > "$md/resync_start"
    expect 'before deployment' clean
    echo 0 > "$md/resync_start"
    expect 'before deployment' dirty
done
echo active > "$md/array_state"
expect 'before deployment' dirty
echo active-idle > "$md/array_state"
expect 'before capture' dirty
echo recover > "$md/sync_action"
echo '257 / 1000' > "$md/sync_completed"
expect 'before deployment' 'synchronizing (recover) 25%'
for completed in none '0 / 0' '1001 / 1000' '35 / broken'; do
    echo "$completed" > "$md/sync_completed"
    expect 'before capture' 'synchronizing (recover)'
done
echo frozen > "$md/sync_action"
expect 'before deployment' dirty
rm "$md/array_state" "$md/sync_action"
expect 'before capture' unknown
