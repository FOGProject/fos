#!/bin/bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
overlay="$root/Buildroot/board/FOG/FOS/rootfs_overlay"
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

sed "s|^\. /usr/share/fog/lib/funcs.sh$|. \"$scratch/funcs.sh\"|" \
    "$overlay/bin/fog.biosprofile" >"$scratch/task"
cat >"$scratch/funcs.sh" <<'STUB'
fogtaskid=34
web=http://fixture.invalid/
mac=02:00:00:00:00:01
reportTokenField() { printf '&fogreporttoken=fixture'; }
urlEncode() { printf '%s' "$1"; }
fog.biossettings() {
    [[ $1 == --profile-json ]]
    printf '{"schema":1,"vendor":"Fixture","settings":[]}'
}
callServer() {
    printf '%s\n' "$1" >> "$fixture_trace"
    [[ $2 == *'taskid=34&fogreporttoken=fixture'* ]]
    case "$1" in
        */Pre_Stage1.php)
            serverBody='##@GO'
            ;;
        */bios-profile.php)
            if [[ $2 == operation=start* ]]; then
                serverBody='{"task":34,"revision":7}'
                [[ ${fixture_wrong_task:-0} == 0 ]] || serverBody='{"task":35,"revision":7}'
            else
                [[ $2 == *'revision=7&observation=%7B'* ]]
                serverBody='{"revision":7,"status":"compared","settings":{"Example":{"mode":"required","status":"different"}}}'
            fi
            ;;
        *) return 1 ;;
    esac
}
STUB

export fixture_trace="$scratch/requests"
output=$(bash "$scratch/task")
grep -q 'Example: required, different' <<< "$output"
[[ $(wc -l < "$fixture_trace") == 3 ]]
[[ $(grep -c 'bios-profile.php$' "$fixture_trace") == 2 ]]

: >"$fixture_trace"
if fixture_wrong_task=1 bash "$scratch/task" >/dev/null 2>&1; then
    echo "A different task ID was accepted" >&2
    exit 1
fi
[[ $(wc -l < "$fixture_trace") == 2 ]]
echo "PASS BIOS profile task FOS wire fixture"
