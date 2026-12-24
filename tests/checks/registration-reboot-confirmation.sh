#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
overlay="$root/Buildroot/board/FOG/FOS/rootfs_overlay"
source "$overlay/usr/share/fog/lib/secureboot-funcs.sh"

if sbRegistrationRebootPrompt </dev/null >/dev/null; then
    echo 'FAIL: a missing console permitted a reboot' >&2
    exit 1
fi

# Exercise the real prompt through a pseudoterminal when util-linux is present.
if command -v script >/dev/null 2>&1; then
    export FOG_REBOOT_TEST_LIB="$overlay/usr/share/fog/lib/secureboot-funcs.sh"
    for input in '\n' '1\n' '2\n' '\033\n' '\033[D\n' 'yes\n'; do
        result=0
        output=$({ sleep 1; printf '%b' "$input"; } | SHELL=/bin/bash script -q -e \
            -c 'source "$FOG_REBOOT_TEST_LIB"; sbRegistrationRebootPrompt' /dev/null) || result=$?
        [[ $output == *$'\033[H\033[2J''Secure Boot enrollment completed.'* ]]
        if [[ $input == '\n' ]]; then
            [[ $result == 0 ]]
        else
            [[ $result == 1 ]]
        fi
    done
    # An Enter typed before the prompt opens must not confirm it. The "1" that
    # follows is refused, so a result of 0 means the early Enter was used.
    result=0
    { printf '\n'; sleep 2; printf '1\n'; } | SHELL=/bin/bash script -q -e \
        -c 'sleep 1; source "$FOG_REBOOT_TEST_LIB"; sbRegistrationRebootPrompt' /dev/null >/dev/null || result=$?
    [[ $result == 1 ]]
    unset FOG_REBOOT_TEST_LIB
fi

for caller in fog.auto.reg fog.man.reg; do
    grep -Fxq 'sbEnrollAtRegistration "$registrationIdentity" && sbConfirmRegistrationReboot' \
        "$overlay/bin/$caller"
done

sbRegistrationRebootPrompt() { return 99; }
reboot() { exit 90; }
sleep() { exit 91; }

unset sbregconfirmreboot
sbOutcome=db
sbConfirmRegistrationReboot
sbregconfirmreboot=0
sbConfirmRegistrationReboot
sbregconfirmreboot=1
for sbOutcome in '' trusted mok; do
    sbConfirmRegistrationReboot
done

# Simulate Wait, Escape/dialog error, then confirmation. A reboot failure
# must lead to a new confirmation. Success must never return to registration.
sbOutcome=db
attempts=0
reboots=0
sbRegistrationRebootPrompt() {
    attempts=$((attempts + 1))
    case "$attempts" in
        1) return 1 ;;
        2) return 255 ;;
        3|4) return 0 ;;
    esac
    exit 92
}
reboot() {
    [[ "$1" == -f && "$attempts" -ge 3 ]] || exit 93
    reboots=$((reboots + 1))
    [[ "$reboots" == 2 ]]
}
sleep() {
    if [[ "$1" == 60 ]]; then
        [[ "$attempts" == 4 && "$reboots" == 2 ]] || exit 94
        exit 0
    fi
}
(
    sbConfirmRegistrationReboot
    exit 95
)
echo 'PASS registration reboot confirmation'
