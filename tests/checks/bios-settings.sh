#!/bin/bash
#
# Assertion harness for bin/fog.biossettings (fogproject#3137).
#
#   tests/checks/bios-settings.sh
#
# Runs the real script on a fake /sys tree, with its three paths rewritten into
# a sandbox. The tree has the files the kernel documents in
# Documentation/ABI/testing/sysfs-class-firmware-attributes. jq is the real one.
#
# Red-proof hook: BIOS_SCRIPT points at a modified copy of the script.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${BIOS_SCRIPT:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.biossettings}"
[[ -f $SCRIPT ]] || { echo "ERROR: cannot find $SCRIPT" >&2; exit 2; }

BOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$BOX"' EXIT
sed -e "s#^ATTRDIR=.*#ATTRDIR=\"$BOX/fwattr\"#" \
    -e "s#^DMIDIR=.*#DMIDIR=\"$BOX/dmi\"#" \
    -e "s#^OUT=.*#OUT=\"$BOX/out.json\"#" "$SCRIPT" > "$BOX/tool"

fails=0
check() {
    if [[ $2 == "$3" ]]; then
        echo "  ok: $1"
    else
        echo "FAIL: $1"; echo "    want: $2"; echo "    got:  $3"
        fails=$((fails + 1))
    fi
}
# setting <driver> <name> <field=value>...
setting() {
    local d="$BOX/fwattr/$1/attributes/$2" kv
    mkdir -p "$d"
    for kv in "${@:3}"; do printf '%s\n' "${kv#*=}" > "$d/${kv%%=*}"; done
}
password() {
    local d="$BOX/fwattr/$1/authentication/$2"
    mkdir -p "$d"
    echo "$3" > "$d/role"; echo password > "$d/mechanism"; echo "$4" > "$d/is_enabled"
    echo HUNTER2 > "$d/current_password"
}

mkdir -p "$BOX/dmi"
echo LENOVO > "$BOX/dmi/sys_vendor"; echo 21XX > "$BOX/dmi/product_name"
echo "ThinkPad Test" > "$BOX/dmi/product_version"; echo N1 > "$BOX/dmi/bios_version"
echo SERIAL123 > "$BOX/dmi/product_serial"; echo UUID123 > "$BOX/dmi/product_uuid"

echo "no interface:"
out=$(bash "$BOX/tool" 2>&1); check "exit 1" 1 $?
check "says so" 1 "$(grep -c 'No BIOS settings interface' <<< "$out")"
check "writes no file" no "$([[ -e $BOX/out.json ]] && echo yes || echo no)"

setting thinklmi WakeOnLAN type=enumeration current_value=Enable "possible_values=Disable;Enable"
# A name with a space and a value with quotes, a tab and a comma.
setting thinklmi "Custom Text" type=string $'current_value=a "b",\tc'
# A driver file that only root's write bit opens reads as empty.
setting thinklmi Broken type=enumeration
setting hp-bioscfg "Boot Order" type=ordered-list "current_value=USB;PXE" "elements=USB;PXE"
setting dell-wmi-sysman Delay type=integer current_value=5 default_value=0 min_value=0 max_value=10
echo 0 > "$BOX/fwattr/thinklmi/attributes/pending_reboot"
password thinklmi Admin bios-admin 1
password thinklmi Power power-on 0
# The driver returns an error for the read.
password dell-wmi-sysman System power-on 0
rm "$BOX/fwattr/dell-wmi-sysman/authentication/System/is_enabled"
mkdir "$BOX/fwattr/dell-wmi-sysman/authentication/System/is_enabled"
# hp-bioscfg: other names for the range, a directory that is not a setting, and
# identifiers published as settings.
setting hp-bioscfg Delay type=integer current_value=5 lower_bound=0 upper_bound=60
mkdir -p "$BOX/fwattr/hp-bioscfg/attributes/Sure_Start"
echo 1 > "$BOX/fwattr/hp-bioscfg/attributes/Sure_Start/audit_log_entry_count"
setting hp-bioscfg "Serial Number" type=string current_value=SERIAL123
setting hp-bioscfg "Universally Unique Identifier (UUID)" type=string current_value=UUID123
setting hp-bioscfg "Asset Tracking Number" type=string current_value=ASSET123
# The CT number is the serial number HP gives a part.
setting hp-bioscfg "System Board CT Number" type=string current_value=CT123
setting hp-bioscfg "Serial Port A" type=enumeration current_value=Enable "possible_values=Disable;Enable"

echo "json:"
out=$(bash "$BOX/tool" --json); check "exit 0" 0 $?
q() { jq -c "$1" <<< "$out"; }
check "ten settings; pending_reboot and Sure_Start are not" 11 "$(q '.settings | length')"
check "choices" '["Disable","Enable"]' "$(q '.settings[] | select(.name == "WakeOnLAN").possible')"
check "odd characters survive" '"a \"b\",\tc"' "$(q '.settings[] | select(.name == "Custom Text").value')"
check "a missing value does not shift the fields" '["enumeration","",[]]' \
    "$(q '.settings[] | select(.name == "Broken") | [.type, .value, .possible]')"
check "HP ordered list" '["USB","PXE"]' "$(q '.settings[] | select(.name == "Boot Order").possible')"
check "Dell integer range" '["5","0","0","10"]' \
    "$(q '.settings[] | select(.driver == "dell-wmi-sysman") | [.value, .default, .min, .max]')"
check "HP integer range" '["0","60"]' \
    "$(q '.settings[] | select(.driver == "hp-bioscfg" and .name == "Delay") | [.min, .max]')"
check "password state, unknown when the read fails" \
    '[["System","unknown"],["Admin","set"],["Power","not set"]]' "$(q '[.passwords[] | [.name, .state]]')"
check "identifiers are hidden" 4 "$(q '[.settings[] | select(.value == "(hidden)")] | length')"
check "a serial port is not" '"Enable"' "$(q '.settings[] | select(.name == "Serial Port A").value')"
check "no password, serial number or UUID" 0 "$(grep -cE 'HUNTER2|SERIAL123|UUID123|ASSET123|CT123' <<< "$out")"
check "the file holds the same JSON" "$out" "$(cat "$BOX/out.json")"

echo "text:"
out=$(bash "$BOX/tool"); check "exit 0" 0 $?
check "setting line" 1 "$(grep -cxF '  WakeOnLAN = Enable  [Disable, Enable]' <<< "$out")"
check "password line" 1 "$(grep -cxF '  Admin (bios-admin): set' <<< "$out")"

bash "$BOX/tool" --set >/dev/null 2>&1; check "an unknown option exits 2" 2 $?

echo "profile observation:"
rm "$BOX/out.json"
setting thinklmi ReplayDelay type=integer current_value=4 min_value=0 max_value=8 scalar_increment=2
chmod 0444 "$BOX/fwattr/thinklmi/attributes/ReplayDelay/current_value"
setting thinklmi "Supervisor Password" type=string current_value=FIELD_SECRET
out=$(bash "$BOX/tool" --profile-json); check "exit 0" 0 $?
check "exact hardware tuple" '[1,"LENOVO","21XX","ThinkPad Test","N1"]' \
    "$(q '[.schema,.vendor,.model,.variant,.firmware]')"
check "typed integer, bounds, step and access" '["thinklmi",4,0,8,2,"read-only"]' \
    "$(q '.settings[] | select(.id == "ReplayDelay") | [.provider,.current,.min,.max,.step,.access]')"
check "existing enums keep their exact choices" '["Enable",["Disable","Enable"]]' \
    "$(q '.settings[] | select(.id == "WakeOnLAN") | [.current,.choices]')"
check "unreadable value is unknown" null "$(q '.settings[] | select(.id == "Broken") | .current')"
check "unreviewed free text is unknown" null "$(q '.settings[] | select(.id == "Custom Text") | .current')"
check "authentication and sensitive fields are excluded" 0 \
    "$(grep -cE 'HUNTER2|FIELD_SECRET|SERIAL123|UUID123|ASSET123|CT123|passwords' <<< "$out")"
check "profile observation writes no output file" no "$([[ -e $BOX/out.json ]] && echo yes || echo no)"

echo "live profile comparison:"
cat > "$BOX/profile.json" <<'JSON'
{
  "target": {"vendor":"LENOVO","model":"21XX","variant":"ThinkPad Test","firmware":"N1","provider":"thinklmi"},
  "desired": {
    "WakeOnLAN":{"mode":"required","value":"Enable"},
    "ReplayDelay":{"mode":"optional","value":6},
    "Broken":{"mode":"required","value":"Enable"},
    "Other":{}
  }
}
JSON
out=$(bash "$BOX/tool" --compare-profile "$BOX/profile.json"); check "exit 0" 0 $?
check "matches, differences, unsupported and unmanaged" \
    '["match","different","unsupported","unmanaged"]' \
    "$(q '[.WakeOnLAN.status,.ReplayDelay.status,.Broken.status,.Other.status]')"
check "comparison leaves the live enum unchanged" Enable "$(cat "$BOX/fwattr/thinklmi/attributes/WakeOnLAN/current_value")"
check "comparison leaves the live integer unchanged" 4 "$(cat "$BOX/fwattr/thinklmi/attributes/ReplayDelay/current_value")"
echo Disable > "$BOX/fwattr/thinklmi/attributes/WakeOnLAN/current_value"
out=$(bash "$BOX/tool" --compare-profile "$BOX/profile.json")
check "a new read sees the changed live value" '"different"' "$(q '.WakeOnLAN.status')"
echo N2 > "$BOX/dmi/bios_version"
out=$(bash "$BOX/tool" --compare-profile "$BOX/profile.json")
check "a new firmware version retains compatible settings" '"different"' "$(q '.WakeOnLAN.status')"
echo OtherModel > "$BOX/dmi/product_name"
out=$(bash "$BOX/tool" --compare-profile "$BOX/profile.json")
check "a different model is not comparable" '"unknown"' "$(q '.WakeOnLAN.status')"
echo N1 > "$BOX/dmi/bios_version"
printf '["invalid mode"]\n' > "$BOX/invalid-profile.json"
bash "$BOX/tool" --compare-profile "$BOX/invalid-profile.json" >/dev/null 2>&1
check "invalid profile is refused" 5 $?
check "comparison writes no output file" no "$([[ -e $BOX/out.json ]] && echo yes || echo no)"

echo
if [[ $fails -eq 0 ]]; then echo "PASS"; exit 0; fi
echo "FAILED: $fails"
exit 1
