#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
overlay="$root/Buildroot/board/FOG/FOS/rootfs_overlay"
source "$overlay/usr/share/fog/lib/secureboot-funcs.sh"
export FOG_REBOOT_TEST_LIB="$overlay/usr/share/fog/lib/funcs.sh"
# Load only the two functions. The init environment used by the rest of
# funcs.sh does not exist when running this test on a development host.
load_reboot_functions() {
    source <(sed -n '/^rebootConfirmationPrompt() {$/,/^}$/p; /^confirmIntermediateReboot() {$/,/^}$/p' "$FOG_REBOOT_TEST_LIB")
}
export -f load_reboot_functions
load_reboot_functions

if rebootConfirmationPrompt 'Secure Boot enrollment completed.' </dev/null >/dev/null; then
    echo 'FAIL: a missing console permitted a reboot' >&2
    exit 1
fi

# Exercise the real prompt through a pseudoterminal when util-linux is present.
if command -v script >/dev/null 2>&1; then
    for input in '\n' '1\n' '2\n' '\033\n' '\033[D\n' 'yes\n'; do
        result=0
        output=$({ sleep 1; printf '%b' "$input"; } | SHELL=/bin/bash script -q -e \
            -c 'load_reboot_functions; rebootConfirmationPrompt "Secure Boot enrollment completed."' /dev/null) || result=$?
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
        -c 'sleep 1; load_reboot_functions; rebootConfirmationPrompt "Secure Boot enrollment completed."' /dev/null >/dev/null || result=$?
    [[ $result == 1 ]]
    unset FOG_REBOOT_TEST_LIB
fi

for caller in fog.auto.reg fog.man.reg; do
    grep -Fxq 'sbEnrollAtRegistration "$registrationIdentity" && sbConfirmRegistrationReboot' \
        "$overlay/bin/$caller"
done

rebootConfirmationPrompt() { return 99; }
reboot() { exit 90; }
sleep() { exit 91; }
sync() { :; }
resolveShutdown() { :; }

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
rebootConfirmationPrompt() {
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

# Core #3471 only prompted for db. The general flag also handles a pending
# MOK request and a verified write to the trust database on a trusted host.
unset sbregconfirmreboot
confirmreboot=1
sbEnrollWrote=0
sbOutcome=trusted
sbConfirmRegistrationReboot
sbEnrollWrote=1
shutdown=1
sbMaybeConfirmEnrollmentReboot
shutdown=0
isdebug=Yes
sbMaybeConfirmEnrollmentReboot
isdebug=
confirmIntermediateReboot() { printf '%s\n' "$1"; exit 0; }
[[ $(sbMaybeConfirmEnrollmentReboot) == *"firmware trust database"* ]]
sbOutcome=mok
sbMokRebootMessage=$(sbMokInstructions 'fixture-password')
[[ $(sbConfirmRegistrationReboot) == *"ONE-TIME PASSWORD:   fixture-password"* ]]
[[ $(sbConfirmRegistrationReboot) == *"Press a key within 10 seconds"* ]]
echo 'PASS registration reboot confirmation'
