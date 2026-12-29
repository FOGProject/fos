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
#
# With FWUPD_FOS_ONESHOT set, install stages one NVRAM capsule as FOS's fwupd
# patch does (Buildroot/package/fwupd/0001-*.patch): the folder on the ESP, and
# the variables in $SANDBOX/efi/efivars. FAKE_MODIFY_BOOTORDER gives the device
# fwupd's modify-bootorder flag, FAKE_STAGE_CUT stops after half of the writes
# (foreign: with a file that is not from FOG in the folder),
# FAKE_NO_SCOPE is a fwupd without the patch, and FAKE_NO_CHECK one that does not
# know FWUPD_FOS_CHECK_ONLY (0004-*.patch) and stages.

write_fwupdtool_double() {
    cat > "$1/fwupdtool" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/fwupdtool.calls"
# Every call of every case, never reset: the --force case reads it at the end.
echo "$*" >> "$SANDBOX/fwupdtool.all"
echo "$1 ESP=${FWUPD_UEFI_ESP_PATH-unset}" >> "$SANDBOX/fwupdtool.env"
# A version per device from a list of "<DeviceId> <version>" lines.
asjson() { jq -Rn '[inputs | split(" ") | {key: .[0], value: .[1]}] | from_entries' < "$1" 2>/dev/null; }
# The one-shot NVRAM mode that FOS's fwupd patch adds. The refusals have the order
# and the text of fu_uefi_bootmgr_fos_plan_new() in that patch, and come before
# the first write. nvram.log gets one line for each call that passed them.
nvram_install() {
    local vars="$SANDBOX/efi/efivars" global=8be4df61-93ca-11d2-aa0d-00e098032b8c
    local vendor=0abba7dc-e516-4167-bbf5-4d9d1c739416 f path
    refuse() { echo "$1" >&2; exit 1; }
    utf16() { printf '%s' "$1" | LC_ALL=C sed 's/./&\x00/g'; }
    # What decides how fwupd stages, one line for each call. FWUPD_FUNCS and
    # FWUPD_NVRAM belong to the check that runs this double.
    { env -u FWUPD_FUNCS -u FWUPD_NVRAM | LC_ALL=C sort | grep -E '^(FWUPD_|STATE_DIRECTORY=)' | tr '\n' ' '; echo; } >> "$SANDBOX/nvram.calls"
    [[ -z $FAKE_MODIFY_BOOTORDER || ${FWUPD_FOS_BOOTNEXT_TESTED-} == 1 ]] ||
        refuse "FOS one-shot mode refused: BootNext has not been tested for this device; changing BootOrder remains prohibited"
    [[ ! -e $vars/BootNext-$global ]] || refuse "FOS one-shot mode refused: BootNext is already set"
    for f in "$vars"/*-"$vendor"; do
        [[ -e $f ]] || continue
        f=${f##*/}
        refuse "another fwupd capsule transaction owns EFI variable ${f%-"$vendor"}"
    done
    [[ -e $vars/BootOrder-$global ]] || refuse "cannot read BootOrder: No such variable"
    [[ -s $FWUPD_EFIAPPDIR/fwupdx64.efi.signed ]] || refuse "fwupdx64.efi.signed cannot be found"
    [[ ${FWUPD_FOS_DIRECT_DB-} == 1 || -s $FWUPD_EFIAPPDIR/shimx64.efi.signed ]] ||
        refuse "without FWUPD_FOS_DIRECT_DB=1 the shim is required: shimx64.efi.signed cannot be found"
    path=$(printf '%s' "$FWUPD_FOS_ONESHOT" | sha256sum)
    path="EFI/fog-fwupd/${path%% *}"
    if [[ ${FWUPD_FOS_CHECK_ONLY-} == 1 && -z $FAKE_NO_CHECK ]]; then
        [[ -d ${STATE_DIRECTORY-} ]] || refuse "the check has no state directory of its own"
        return 0
    fi
    echo "stage direct=${FWUPD_FOS_DIRECT_DB-} grants=$(grep -c 'action=grant' "$SANDBOX/curl.log")" >> "$SANDBOX/nvram.log"
    mkdir -p "$FWUPD_UEFI_ESP_PATH/$path/fw"
    printf 'capsule' > "$FWUPD_UEFI_ESP_PATH/$path/fw/fwupd-6f9d591d-0000-5000-8000-d3c5f2400476.cap"
    cp "$FWUPD_EFIAPPDIR/fwupdx64.efi.signed" "$FWUPD_UEFI_ESP_PATH/$path/fwupdx64.efi"
    [[ ${FWUPD_FOS_DIRECT_DB-} == 1 ]] || cp "$FWUPD_EFIAPPDIR/shimx64.efi.signed" "$FWUPD_UEFI_ESP_PATH/$path/shimx64.efi"
    [[ $FAKE_STAGE_CUT != foreign ]] || echo x > "$FWUPD_UEFI_ESP_PATH/$path/not-from-fog"
    path="\\${path//\//\\}\\"
    { printf '\7\0\0\0'; utf16 "${path}fw\\fwupd-6f9d591d-0000-5000-8000-d3c5f2400476.cap"; } \
        > "$vars/fwupd-6f9d591d-0000-5000-8000-d3c5f2400476-0-$vendor"
    # A run that is killed here has no rollback of its own.
    [[ -z $FAKE_STAGE_CUT ]] || refuse "the write was cut"
    { printf '\7\0\0\0\1\0\0\0\0\0'; utf16 'FOG Firmware Maintenance'; printf '\0\0'; utf16 "${path}fwupdx64.efi"; } > "$vars/Boot0009-$global"
    printf '\7\0\0\0\11\0' > "$vars/BootNext-$global"
}
case $1 in
    firmware-export)
        # The Authenticode hash of the small PE32+ image that mkhelper() in
        # firmware-update.sh builds: no byte of the checksum, of the certificate
        # entry or of the signatures counts.
        [[ $3 == pefile && $4 == --no-search && $(head -c 2 "$2") == MZ ]] || exit 1
        end=$(od -An -tu4 -j 232 -N 4 "$2" | tr -d ' ')
        [[ $end -gt 0 ]] || end=$(wc -c < "$2")
        hash=$({ head -c 152 "$2"; tail -c +157 "$2" | head -c 76; head -c "$end" "$2" | tail -c +241; } | sha256sum)
        printf '<firmware gtype="FuPefileFirmware">\n  <authenticode_hash>%s</authenticode_hash>\n</firmware>\n' "${hash%% *}"
        ;;
    get-report-metadata)
        [[ -z $FAKE_NO_SCOPE ]] && echo "  FosNvramTransactionScope:     1"
        [[ -z $FAKE_NO_CHECK ]] && echo "  FosNvramCheckOnly:            1"
        ;;
    get-devices)
        [[ -n $ORDER_LOG ]] && echo scan >> "$ORDER_LOG"
        [[ -n $FAKE_SCAN_RC ]] && { echo "Failed to load: scan broke" >&2; exit "$FAKE_SCAN_RC"; }
        # After an install, or after a request for the write grant.
        [[ -n $FAKE_RESCAN_RC ]] && { [[ -s $SANDBOX/installed.list ]] || grep -qs 'action=grant' "$SANDBOX/curl.log"; } && { echo "Failed to load: rescan broke" >&2; exit "$FAKE_RESCAN_RC"; }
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
        if [[ -n ${FWUPD_FOS_ONESHOT-} ]]; then
            nvram_install
            [[ ${FWUPD_FOS_CHECK_ONLY-} == 1 ]] || echo "$3 $version" >> "$SANDBOX/staged.list"
        elif [[ $plugin == uefi_capsule ]]; then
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
