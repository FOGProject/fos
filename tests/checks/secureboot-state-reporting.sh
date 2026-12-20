#!/bin/bash
# Run the shipped inventory and check-in scripts with fixture EFI variables.
set -u

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
overlay="$root/Buildroot/board/FOG/FOS/rootfs_overlay"
sandbox="$(mktemp -d)" || exit 1
trap 'rm -rf "$sandbox"' EXIT

sed -e "s#/usr/share/fog/lib/#$sandbox/#g" \
    -e "s#/proc/cmdline#$sandbox/cmdline#g" \
    -e "s#/bin/fog\.#$sandbox/fog.#g" \
    "$overlay/bin/fog.inventory" > "$sandbox/fog.inventory"
sed -e "s#/usr/share/fog/lib/#$sandbox/#g" \
    -e "s#/proc/cmdline#$sandbox/cmdline#g" \
    "$overlay/bin/fog.checkin" > "$sandbox/fog.checkin"
sed -e "s#/sys/firmware/efi#$sandbox/efi#g" \
    -e "s#/proc/mounts#$sandbox/mounts#g" \
    "$overlay/usr/share/fog/lib/secureboot-funcs.sh" > "$sandbox/secureboot-funcs.sh"

touch "$sandbox/cmdline"
printf 'efivarfs %s/efi/efivars efivarfs rw 0 0\n' "$sandbox" > "$sandbox/mounts"
printf 'echo completed >> %q\n' "$sandbox/calls" > "$sandbox/fog.nonimgcomplete"
cat > "$sandbox/funcs.sh" <<'STUBS'
clearScreen() { :; }
displayBanner() { :; }
debugPause() { :; }
verifyNetworkConnection() { :; }
determineOS() { :; }
dots() { :; }
getHardDisk() { :; }
usleep() { :; }
dmidecode() { echo 12345678-0000-0000-0000-000000000000; }
doInventory() { graphics_vendors_array=(); }
reportTokenField() { echo '&fogreporttoken=inventory-token'; }
callServer() {
    printf '%s %s\n' "${1##*/}" "$2" >> "$sandbox/calls"
    case "$1" in
        */inventory.php) serverBody=Done ;;
        */Pre_Stage1.php|*/mc_checkin.php) serverBody='##@GO' ;;
    esac
}
STUBS

sed -n '/^sbStateField() {$/,/^}$/p' "$overlay/usr/share/fog/lib/funcs.sh" |
    sed "s#/usr/share/fog/lib/#$sandbox/#g" >> "$sandbox/funcs.sh"

run() (
    # FOS allows kernel arguments and unused inventory fields to be unset.
    set +u
    web=http://fog.example/fog/
    mac=02:00:00:00:00:01
    type="$2"
    mc="$3"
    deployed="$4"
    fogtoken="$5"
    . "$sandbox/$1" true
)

assert_call() {
    if ! grep -Fx "$*" "$sandbox/calls" >/dev/null; then
        printf 'FAIL: expected %s\n' "$*" >&2
        cat "$sandbox/calls" >&2
        exit 1
    fi
}

for state in nonefi setup enforcing disabled noefivars; do
    if [[ $state != nonefi ]]; then
        vars="$sandbox/efi/efivars"
        mkdir -p "$vars"
        guid=8be4df61-93ca-11d2-aa0d-00e098032b8c
        setup=0
        enabled=0
        [[ $state == setup ]] && setup=1
        [[ $state == enforcing ]] && enabled=1
        printf "\\0\\0\\0\\0\\$setup" > "$vars/SetupMode-$guid"
        printf "\\0\\0\\0\\0\\$enabled" > "$vars/SecureBoot-$guid"
        [[ $state == noefivars ]] && rm "$vars/SecureBoot-$guid"
    fi

    : > "$sandbox/calls"
    run fog.inventory '' no 0 '' >/dev/null
    run fog.inventory '' no 1 '' >/dev/null
    run fog.checkin up no 0 '' >/dev/null
    run fog.checkin down no 0 boot-token >/dev/null
    run fog.checkin down yes 0 '' >/dev/null

    inventory_posts="$(awk -v suffix="&sbstate=$state&fogreporttoken=inventory-token" '
        $1 == "inventory.php" && substr($0, length($0) - length(suffix) + 1) == suffix { n++ }
        END { print n+0 }
    ' "$sandbox/calls")"
    if [[ $inventory_posts != 2 ]]; then
        echo "FAIL: registration and inventory task must both report $state" >&2
        cat "$sandbox/calls" >&2
        exit 1
    fi
    assert_call completed
    checkin='sysuuid=12345678-0000-0000-0000-000000000000&mac=02:00:00:00:00:01'
    assert_call "Pre_Stage1.php $checkin&type=up&sbstate=$state"
    assert_call "Pre_Stage1.php $checkin&type=down&sbstate=$state&fogtoken=boot-token"
    assert_call "mc_checkin.php $checkin&type=down&sbstate=$state"
done

echo 'PASS: FOS sends Secure Boot state on inventory, capture, unicast and multicast'
