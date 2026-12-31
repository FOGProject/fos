#!/bin/bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
overlay="$root/Buildroot/board/FOG/FOS/rootfs_overlay"
scratch=$(mktemp -d) || exit 1
trap 'rm -rf -- "$scratch"' EXIT

sed "s|^\. /usr/share/fog/lib/funcs.sh$|. \"$scratch/funcs.sh\"|" \
    "$overlay/bin/fog.biosprofile" >"$scratch/task"
cat >"$scratch/funcs.sh" <<'STUB'
fogtaskid=34
web=http://fixture.invalid/
mac=02:00:00:00:00:01
reportTokenField() { printf '&fogreporttoken=fixture'; }
sbStateField() { printf '&sbstate=noefivars'; }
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
            [[ $2 == *'&sbstate=noefivars' ]] || return 1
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
    return 0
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

# Run the real init and dispatcher with disks, network and power actions stubbed.
for script in bin/fog etc/init.d/S99fog; do
    dispatcher="$scratch/${script##*/}"
    # Redirect native temp paths before inserting the resolved stub path,
    # which may itself begin with /tmp/.
    sed "/^\[\[ ! -h \/dev\//d; s|/tmp/|$scratch/|g; s|^\. /usr/share/fog/lib/funcs.sh$|. \"$scratch/boot-funcs\"|" \
        "$overlay/$script" >"$dispatcher"
    if ! grep -Fxq ". \"$scratch/boot-funcs\"" "$dispatcher"; then
        echo "$script does not source the dispatcher stub in $scratch" >&2
        exit 1
    fi
    chmod +x "$dispatcher"
done
cat >"$scratch/boot-funcs" <<'STUB'
mode=${mode-}
type=''
web=http://fixture.invalid/
shutdown=0
keymap=''
isdebug=''
loadTaskInfo() {
    if [[ $boottype != usb ]]; then mode=biosprofile; export mode; fi
}
fetchHostInfo() {
    hostInfoMac=02:00:00:00:00:02
    printf '%s\n' '[[ -z $mac ]] && export mac=02:00:00:00:00:02' \
        'mode=biosprofile' 'shutdown=1' >"$fixture_dir/hinfo.txt"
}
setTaskMac() { mac=02:00:00:00:00:01; export mac; }
hostNotConfirmed() { [[ ${fixture_wrong_host:-0} == 1 ]]; }
resultPause() { echo PAUSE >> "$fixture_trace"; }
clearCmdlineContentNames() { :; }
prepareFogRaid() { echo RAID >> "$fixture_trace"; }
fetchFosSecrets() { echo CREDENTIAL >> "$fixture_trace"; }
continueIntoFirmware() { :; }
resolveShutdown() {
    [[ ! -f $fixture_dir/shutdown.fog ]] || read -r shutdown <"$fixture_dir/shutdown.fog"
}
STUB
[[ -r "$scratch/boot-funcs" ]]
cat >"$scratch/fog.biosprofile" <<'STUB'
#!/bin/bash
expected=02:00:00:00:00:01
[[ $boottype != usb ]] || expected=02:00:00:00:00:02
[[ $mac == "$expected" ]] || exit 1
echo COMPARE >> "$fixture_trace"
[[ ${fixture_failed:-0} == 0 ]]
STUB
cat >"$scratch/poweroff" <<'STUB'
#!/bin/bash
echo POWEROFF >> "$fixture_trace"
STUB
cat >"$scratch/reboot" <<'STUB'
#!/bin/bash
echo REBOOT >> "$fixture_trace"
STUB
chmod +x "$scratch/fog.biosprofile" "$scratch/poweroff" "$scratch/reboot"
export fixture_dir=$scratch PATH="$scratch:$PATH"
: >"$fixture_trace"
boottype=pxe bash "$scratch/S99fog"
[[ $(cat "$fixture_trace") == $'COMPARE\nREBOOT' ]]
rm -f -- "$scratch/shutdown.fog"
: >"$fixture_trace"
boottype=usb bash "$scratch/S99fog"
[[ $(cat "$fixture_trace") == $'COMPARE\nPOWEROFF' ]]
rm -f -- "$scratch/shutdown.fog"
: >"$fixture_trace"
boottype=usb fixture_failed=1 bash "$scratch/S99fog" | grep -q 'after an error'
[[ $(cat "$fixture_trace") == $'COMPARE\nREBOOT' ]]
rm -f -- "$scratch/fog.error"
: >"$fixture_trace"
boottype=usb fixture_wrong_host=1 bash "$scratch/S99fog" | grep -q 'after an error'
[[ $(cat "$fixture_trace") == REBOOT ]]
echo "PASS BIOS profile dispatcher and final action fixture"
