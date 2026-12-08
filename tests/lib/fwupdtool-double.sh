# Shared by the firmware harnesses in tests/checks/ (firmware-update.sh and
# firmware-first.sh). Sourced, never run.
#
#   write_fwupdtool_double <bin dir>   writes the fwupdtool double
#
# fwupdtool: get-devices prints the fixture ($FIX/getdevices.json), with Releases
# only while fog.conf names a metadata file that exists, then the effect of each
# install so far. install records its arguments, where its stdin points, and the
# device and version in installed.list. When ORDER_LOG names a file, get-devices
# appends "scan" and install appends "install <plugin>" to it, so a case can read
# the order of a boot's steps.
#
# The effects come from the lists $SANDBOX/installed.list, staged.list and
# applied.list, and from FAKE_AFTER, FAKE_SCAN_RC, FAKE_RESCAN_RC and
# FAKE_CAPSULE_RC. See firmware-update.sh for what each one does.

write_fwupdtool_double() {
    cat > "$1/fwupdtool" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/fwupdtool.calls"
# Every call of every case, never reset: the --force case reads it at the end.
echo "$*" >> "$SANDBOX/fwupdtool.all"
echo "$1 ESP=${FWUPD_UEFI_ESP_PATH-unset}" >> "$SANDBOX/fwupdtool.env"
# A version per device from a list of "<DeviceId> <version>" lines.
asjson() { jq -Rn '[inputs | split(" ") | {key: .[0], value: .[1]}] | from_entries' < "$1" 2>/dev/null; }
case $1 in
    get-devices)
        [[ -n $ORDER_LOG ]] && echo scan >> "$ORDER_LOG"
        [[ -n $FAKE_SCAN_RC ]] && { echo "Failed to load: scan broke" >&2; exit "$FAKE_SCAN_RC"; }
        [[ -n $FAKE_RESCAN_RC && -s $SANDBOX/installed.list ]] && { echo "Failed to load: rescan broke" >&2; exit "$FAKE_RESCAN_RC"; }
        meta=$(sed -n 's#^MetadataURI=file://##p' "$SANDBOX/etc/fwupd/remotes.d/fog.conf" 2>/dev/null)
        filter='.'
        [[ -n $meta && -f $meta ]] || filter='del(.Devices[].Releases)'
        installed=$(asjson "$SANDBOX/installed.list")
        staged=$(asjson "$SANDBOX/staged.list")
        applied=$(asjson "$SANDBOX/applied.list")
        # fwupd 2.0.4 printed this on stdout before the JSON in the lab boot.
        echo 'See https://github.com/fwupd/fwupd/wiki/PluginFlag:capsules-unsupported for more information.'
        jq --argjson inst "${installed:-{\}}" --argjson staged "${staged:-{\}}" --argjson applied "${applied:-{\}}" --arg after "${FAKE_AFTER:-done}" "$filter"' | .Devices |= map(
            (if $applied[.DeviceId // ""] == null then . else .Version = $applied[.DeviceId] end)
            | (if $staged[.DeviceId // ""] == null then . else .UpdateState = 4 end)
            | if $inst[.DeviceId // ""] == null then .
              elif $after == "done" then .Version = $inst[.DeviceId]
              elif $after == "pending" then .UpdateState = 4
              else . end)' "$FIX/getdevices.json"
        ;;
    install)
        echo "stdin=$(readlink /proc/self/fd/0)" >> "$SANDBOX/fwupdtool.calls"
        version=$(jq -r --arg cab "${2##*/}" '[.Devices[].Releases[]? | select(any(.Locations[]?; endswith("/" + $cab))) | .Version][0]' "$FIX/getdevices.json")
        plugin=$(jq -r --arg id "$3" 'first(.Devices[] | select(.DeviceId == $id) | .Plugin) // ""' "$FIX/getdevices.json")
        [[ -n $ORDER_LOG ]] && echo "install $plugin" >> "$ORDER_LOG"
        if [[ $plugin == uefi_capsule ]]; then
            [[ -n $FAKE_CAPSULE_RC ]] && { echo "failed to write capsule"; exit "$FAKE_CAPSULE_RC"; }
            if [[ ! -d ${FWUPD_UEFI_ESP_PATH:-} ]]; then
                echo "failed to get ESP: failed to get system bus"
                exit 1
            fi
            mkdir -p "$FWUPD_UEFI_ESP_PATH/EFI/UpdateCapsule"
            echo "capsule $3" > "$FWUPD_UEFI_ESP_PATH/EFI/UpdateCapsule/fwupd-$3.cap"
            echo "$3 $version" >> "$SANDBOX/staged.list"
        else
            echo "$3 $version" >> "$SANDBOX/installed.list"
        fi
        echo "Writing…"
        echo "Successfully installed firmware"
        ;;
esac
exit 0
EOF
    chmod +x "$1/fwupdtool"
}
