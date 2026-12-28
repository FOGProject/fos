#!/bin/bash
#
# Assertion harness for the memory-module serials FOS posts (fogproject#2329).
#
#   tests/checks/memory-serials.sh [path/to/funcs.sh]
#
# iPXE sends the serial of each SMBIOS type 17 memory device as
# ${smbios/N.17.24.0}: the string that the byte at offset 0x18 points to. The
# server fingerprints the first 8. FOS must send the same list, so one
# machine gets one fingerprint on every path:
#
#   - one line per memory device, in table order (17-0, 17-1, ... 17-10);
#   - the string at offset 0x18 even on an empty slot, where dmidecode hides
#     it, and an empty line where the index is 0, past the string table, or
#     past the end of a short structure, where dmidecode prints "<BAD INDEX>";
#   - a byte outside 0x20-0x7E as '.', as the server maps it;
#   - base64 on one line, the lines kept (an unquoted echo would join them);
#   - every registration and inventory POST carries memserials=.
#
# The functions are cut out of funcs.sh by their braces, with the absolute
# /sys/firmware/dmi/entries path rewritten to a sandbox of raw structures
# built here byte by byte, in the layout the kernel's dmi-sysfs exposes.
#
# Pass an older funcs.sh to watch this fail on unfixed code.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
FUNCS="${1:-$OVERLAY/usr/share/fog/lib/funcs.sh}"
[[ -f $FUNCS ]] || { echo "ERROR: cannot find $FUNCS" >&2; exit 2; }
# Absolute, because the check works from inside the sandbox below.
FUNCS="$(realpath "$FUNCS")"

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
ENTRIES="$SANDBOX/entries"
# getMemSerials sorts the entry paths with sort -t- -k2 -n, which is right
# for /sys/firmware/dmi/entries/17-N because the only '-' is the one in
# 17-N. A sandbox under a TMPDIR with a '-' in it (/tmp/claude-1000/...)
# shifts that field and sorts 17-10 after 17-1. So the functions read a
# relative ./entries from inside the sandbox, which has no other '-'.
cd "$SANDBOX" || exit 2

pass=0
fail=0
check() {
    if [[ $2 == "$3" ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n  want: %q\n  got:  %q\n' "$1" "$3" "$2"
    fi
}

# Cut a function out of funcs.sh: from "name() {" to the first line that is
# a lone closing brace. The sysfs path is pointed at the sandbox.
extract() {
    awk -v name="$1" '$0 ~ "^" name "\\(\\) \\{" { on = 1 } on { print } on && /^}$/ { exit }' "$FUNCS" |
        sed "s#/sys/firmware/dmi/entries#./entries#g"
}
eval "$(extract getMemSerials)"
eval "$(extract getMemSerials64)"
declare -F getMemSerials >/dev/null || { echo "FAIL getMemSerials is missing from $FUNCS"; exit 1; }
declare -F getMemSerials64 >/dev/null || { echo "FAIL getMemSerials64 is missing from $FUNCS"; exit 1; }

# Write entry 17-<n>: a formatted area of <len> bytes with <idx> at offset
# 0x18 (when it fits), then the strings, each NUL-ended, then the final NUL.
# A string is written with printf %b, so it may carry \xNN escapes.
entry() {
    local n=$1 len=$2 idx=$3 s i
    shift 3
    mkdir -p "$ENTRIES/17-$n"
    {
        printf '\x11'
        printf "\\x$(printf '%02x' "$len")"
        for ((i = 2; i < len; i++)); do
            if ((i == 24)); then
                printf "\\x$(printf '%02x' "$idx")"
            else
                printf '\0'
            fi
        done
        for s in "$@"; do printf '%b\0' "$s"; done
        (($# == 0)) && printf '\0'
        printf '\0'
    } > "$ENTRIES/17-$n/raw"
}

# Empty slot, index 0 (what a Dell's firmware writes): no serial.
entry 0 84 0 'DIMM A' 'BANK 0' '9876543210'
# A module: the serial is string 3.
entry 1 84 3 'DIMM A' 'BANK 1' '4A1B2C3D'
# Empty slot whose firmware still names a serial string: iPXE reads it, so
# FOS must too. dmidecode hides it behind "Size: No Module Installed".
entry 2 84 2 'DIMM B' 'SerNum2'
# Index past the string table: iPXE reads nothing, dmidecode "<BAD INDEX>".
entry 3 84 9 'DIMM B' 'BANK 3'
# A structure too short to hold offset 0x18 (SMBIOS 2.0 era): nothing.
entry 4 21 0
# A non-printable byte and a UTF-8 character, one '.' per byte.
entry 5 84 1 'AB\x01CD\xc3\xa9'
# No strings at all.
entry 6 84 1
entry 7 84 1 'S7'
entry 8 84 1 'S8'
entry 9 84 1 'S9'
# 17-10 sorts after 17-9, not after 17-1.
entry 10 84 1 'S10'

want=$'\n4A1B2C3D\nSerNum2\n\n\nAB.CD..\n\nS7\nS8\nS9\nS10\n'
got="$(getMemSerials; printf x)"
check "one line per device, in table order, as iPXE reads offset 0x18" "${got%x}" "$want"

b64="$(getMemSerials64)"
check "base64 is one line" "$(printf '%s' "$b64" | wc -l | tr -d ' ')" "0"
check "base64 decodes to the device lines" "$(printf '%s' "$b64" | base64 -d; printf x)" "${want%$'\n'}x"

# No type 17 entries, or no sysfs at all.
rm -rf "$ENTRIES"
check "no type 17 entry, no output" "$(getMemSerials)" ""
check "no type 17 entry, empty base64" "$(getMemSerials64)" ""

# Every POST that carries the firmware identity carries memserials.
count() { grep -c "$1" "$2"; }
check "doInventory sets memserials64" "$(count 'memserials64=$(getMemSerials64)' "$FUNCS")" "1"
check "fog.inventory posts memserials" "$(count '&memserials=${memserials64}&' "$OVERLAY/bin/fog.inventory")" "1"
check "fog.auto.reg posts memserials" "$(count '&memserials=${memserials}&' "$OVERLAY/bin/fog.auto.reg")" "1"
check "fog.man.reg posts memserials on both calls" "$(count '&memserials=${memserials}&' "$OVERLAY/bin/fog.man.reg")" "2"

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
