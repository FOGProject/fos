#!/bin/bash
#
# Assertion harness for the Firmware Update task (fogproject#2457, phases 2
# and 2b).
#
#   tests/checks/firmware-update.sh      # run all cases, exit non-zero on any failure
#   tests/checks/firmware-update.sh -b   # also diff the overlay remotes against
#                                        # the ones fwupd built in fssource<arch>/
#
# Drives the whole of bin/fog.fwupdate with the real funcs.sh and
# fwupd-funcs.sh (so the real firmwareScanPost, callServer and fog.curl run).
# fwupdtool, jcat-tool, timeout, curl, usleep, dmidecode, lsblk, blkid, dd,
# mount, umount and reboot are doubles on PATH; jq, gzip, sort and sha256sum
# are the real ones. The scripts' /tmp and /etc/fwupd paths are rewritten into
# the sandbox.
#
# The doubles, and where each one comes from:
#
#   fwupdtool get-devices --json  prints fixtures/firmware-update/
#       getdevices.json. That file is real fwupd 2.0.4 output with Releases,
#       captured in a lab boot of the init (see the fixture's README), plus
#       devices built from it for the cases a VM cannot show. Like fwupd, it
#       lists Releases only while a remote with metadata is enabled (fog.conf).
#       After an install, FAKE_AFTER decides what the next scan shows: done
#       (the new Version), pending (UpdateState 4) or same (no change).
#   fwupdtool install  records its arguments and stdin, prints two lines and
#       exits 0 in every case, so the verdict has to come from the re-scan.
#   jcat-tool verify  behaves like libjcat 0.2.3's jcat_tool_verify_item():
#       it prints each item's Id as is, then one line per PKCS#7 blob, then
#       "FAILED: Validation failed" and exit 1 when any blob failed. The lines
#       are copied from real runs on 2026-12-04 against live LVFS metadata
#       (genuine: PQ FAILED and LVFS PASSED; one appended byte: both FAILED;
#       no keys: both "no certificates in trust list"). Without GnuTLS it
#       prints SKIPPED and exits 0 (jcat-context.c). A blob whose Data is
#       "SIGNER:<name>" fails with that name in the message, as a signature
#       made by another signer does.
#   curl  answers by URL: Pre_Stage1 sends the go, firmware.php sends ##, and
#       firmware-cache.php serves the file named by file= from $SANDBOX/cache,
#       or 404. It writes the body to -o when given, and builds the write-out
#       from the -w string (tests/lib/curl-writeout.sh). An https:// URL for
#       firmware-cache.php is a storage node (fogproject#2874, slice 5c): it
#       serves $SANDBOX/nodecache, logs its arguments in node.args, and fails
#       with FAKE_NODE_RC (curl exit code) or FAKE_NODE_CODE (HTTP status).
#
# The capsule cases (phase 2b) add a host with disks, modeled on files in
# $SANDBOX/devs by the lsblk, blkid, dd, mount and umount doubles of
# tests/lib/disk-doubles.sh. umount copies a read-write mount back, so what
# the task writes on the ESP is still there after a "reboot".
#
#   reboot  records its arguments and returns, as if the host restarted.
#   fwupdtool  records FWUPD_UEFI_ESP_PATH for each call. An install on a
#       uefi_capsule device stages it, as fwupd 2.0.4 does for capsule on disk:
#       the capsule file goes to <ESP>\EFI\UpdateCapsule, the device reports
#       UpdateState 4 (needs reboot) and keeps its version. Without
#       FWUPD_UEFI_ESP_PATH it fails. applied.list holds the versions the
#       firmware applied at a "reboot".
#
# The capsule-on-disk Summary text is fwupd 2.0.4's own, from
# plugins/uefi-capsule/fu-uefi-cod-device.c:298-302:
#
#     fu_uefi_cod_device_init(FuUefiCodDevice *self)
#     {
#         fu_device_set_summary(FU_DEVICE(self),
#                       "UEFI System Resource Table device (Updated via capsule-on-disk)");
#     }
#
# and fwupd picks that device type only when OsIndicationsSupported has the
# file-capsule-delivery bit (plugins/uefi-capsule/fu-uefi-capsule-plugin.c:
# 970-976, 998-1006); otherwise the device is the nvram one, whose Summary
# ends "(updated via NVRAM)" (fu-uefi-nvram-device.c:156-159). fwupd finds the
# ESP from a path only through FWUPD_UEFI_ESP_PATH
# (libfwupdplugin/fu-context.c:1516-1522):
#
#     /* for the test suite use local directory for ESP */
#     path_tmp = g_getenv("FWUPD_UEFI_ESP_PATH");
#     if (path_tmp != NULL) {
#         g_autoptr(FuVolume) vol = fu_volume_new_from_mount_path(path_tmp);
#
# Red-proof hooks: FWUPDATE_SCRIPT points the cases at a modified copy of
# fog.fwupdate, FWUPD_FUNCS at a modified copy of fwupd-funcs.sh, and FWUPD_NVRAM
# at a modified copy of fwupd-nvram.sh.
#
# The NVRAM cases (ADR-0027) run a temporary update and its check boot with the
# real fwupd-nvram.sh and secureboot-funcs.sh. $SANDBOX/efi stands for
# /sys/firmware/efi and holds the EFI variables as plain files, and $SANDBOX/dmi
# for /sys/class/dmi/id. The helper that the server sends is a small PE image
# that sbsign really signs, so openssl does the real work.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."
OVERLAY="$REPO/Buildroot/board/FOG/FOS/rootfs_overlay"
checkBuilt=""
[[ ${1:-} == -b ]] && checkBuilt=1
REPO_LIB="$OVERLAY/usr/share/fog/lib"
FWU="${FWUPDATE_SCRIPT:-$OVERLAY/bin/fog.fwupdate}"
FWLIB="${FWUPD_FUNCS:-$REPO_LIB/fwupd-funcs.sh}"
NVLIB="${FWUPD_NVRAM:-$REPO_LIB/fwupd-nvram.sh}"
. "$HERE/../lib/curl-writeout.sh"
. "$HERE/../lib/disk-doubles.sh"
. "$HERE/../lib/fwupdtool-double.sh"

[[ -f $REPO_LIB/funcs.sh && -f $FWU && -f $FWLIB && -f $NVLIB ]] || { echo "ERROR: cannot find funcs.sh, fwupd-funcs.sh, fwupd-nvram.sh or fog.fwupdate" >&2; exit 2; }
for tool in openssl sbsign; do
    command -v "$tool" > /dev/null || { echo "ERROR: this check needs $tool (Debian: openssl, sbsigntool)" >&2; exit 2; }
done
REAL_DD=$(command -v dd)

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

FIX="$SANDBOX/fx"
mkdir -p "$FIX" "$SANDBOX/tmp" "$SANDBOX/etc/fwupd/remotes.d" "$SANDBOX/cache" "$SANDBOX/nodecache"
cp "$HERE"/fixtures/firmware-update/getdevices.json "$FIX/"

# The metadata the server's cache holds. Its bytes do not matter to the
# doubles, only whether they are the bytes LVFS signed.
printf 'LVFS metadata (stand-in)\n' > "$FIX/firmware.xml.zst"
GENUINE_SHA=$(sha256sum "$FIX/firmware.xml.zst" | cut -d' ' -f1)
# A .jcat with the shape LVFS publishes (one item, an alias, SHA-1, SHA-256
# and two PKCS#7 blobs, IS_UTF8), gzip-compressed. $1 is the Items array.
mkjcat() {
    jq -cn --argjson items "$1" '{JcatVersionMajor: 0, JcatVersionMinor: 1, Items: $items}' | gzip -c
}
blob() { jq -cn --argjson k "$1" --arg d "$2" '{Kind: $k, Flags: 1, Timestamp: 1796422640, Data: $d}'; }
LVFS_BLOBS="[$(blob 4 0000000000000000000000000000000000000000),$(blob 1 "$GENUINE_SHA"),$(blob 3 LVFS-PQ-SIGNATURE),$(blob 3 LVFS-SIGNATURE)]"
mkjcat "[{\"Id\":\"firmware-09247-stable.xml.zst\",\"AliasIds\":[\"firmware.xml.zst\"],\"Blobs\":$LVFS_BLOBS}]" > "$FIX/firmware.xml.zst.jcat"

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
cp "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/ipv6-funcs.sh"
# The /tmp rule goes first: the sandbox itself lives under /tmp.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
# What a task needs from the machine: no screen. debugPause stays the real one.
# It returns at once unless isdebug is set. The debug case needs it to read
# stdin, as it does on a host.
cat >> "$SANDBOX/funcs.sh" <<'EOF'
clearScreen() { :; }
displayBanner() { :; }
dots() { printf '%s... ' "$*"; }
EOF
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#/etc/fwupd/#$SANDBOX/etc/fwupd/#g" \
    "$FWLIB" > "$SANDBOX/fwupd-funcs.sh"
sed -e "s#/sys/class/dmi/id/#$SANDBOX/dmi/#g" "$NVLIB" > "$SANDBOX/fwupd-nvram.sh"
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#/sys/firmware/efi#$SANDBOX/efi#g" \
    -e "s#/proc/mounts#$SANDBOX/procmounts#g" \
    "$REPO_LIB/secureboot-funcs.sh" > "$SANDBOX/secureboot-funcs.sh"
echo "efivarfs $SANDBOX/efi/efivars efivarfs rw 0 0" > "$SANDBOX/procmounts"
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#/etc/fwupd/#$SANDBOX/etc/fwupd/#g" \
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/fwupd-funcs\.sh#. $SANDBOX/fwupd-funcs.sh#" \
    -e "s#\. /usr/share/fog/lib/secureboot-funcs\.sh#. $SANDBOX/secureboot-funcs.sh#" \
    -e "s#\. /usr/share/fog/lib/fwupd-nvram\.sh#. $SANDBOX/fwupd-nvram.sh#" \
    -e "s#\. /bin/fog\.nonimgcomplete#. $SANDBOX/nonimgcomplete.sh#g" \
    "$FWU" > "$SANDBOX/fog.fwupdate"
# The real checkout, and a mark that it ran.
{
    echo 'echo "COMPLETE" >> "$SANDBOX/complete.marker"'
    cat "$OVERLAY/bin/fog.nonimgcomplete"
} > "$SANDBOX/nonimgcomplete.sh"

STUBBIN="$SANDBOX/bin"
FWBIN="$SANDBOX/fwbin"
JCATBIN="$SANDBOX/jcatbin"
mkdir -p "$STUBBIN" "$FWBIN" "$JCATBIN"
sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" "$OVERLAY/bin/fog.curl" > "$STUBBIN/fog.curl"
chmod +x "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"
cp "$HERE/../lib/curl-writeout.sh" "$SANDBOX/curl-writeout.sh"

# curl: one line per call in curl.log, "<url> <data>".
cat > "$STUBBIN/curl" <<'EOF'
#!/bin/bash
. "$SANDBOX/curl-writeout.sh"
data="" url="" out="" prev=""
for a in "$@"; do
    [[ $prev == --data ]] && data="$a"
    [[ $prev == --data-binary && $a == @- ]] && data=$(cat)
    [[ $prev == --data-urlencode && $a == fogtoken@- ]] && data="&fogtoken=$(cat)"
    [[ $prev == -o ]] && out="$a"
    prev="$a"
    url="$a"
done
logged=$data
[[ $url == *service/Post_Wipe.php && $data == @* ]] && logged=$(cat "${data#@}")
echo "$url $logged" >> "$SANDBOX/curl.log"
echo "${*//$'\n'/ }" >> "$SANDBOX/curl.args"
body="##" code=200 file=""
case $url in
    *Pre_Stage1.php)
        # The first FAKE_CHECKIN_N check-ins get FAKE_CHECKIN_BODY (a hold or
        # an error); the next gets the go. curl.log already holds this call.
        n=$(grep -c 'Pre_Stage1.php' "$SANDBOX/curl.log")
        body="##@GO"
        [[ -n $FAKE_CHECKIN_N && $n -le $FAKE_CHECKIN_N ]] && body="$FAKE_CHECKIN_BODY" ;;
    *service/Post_Wipe.php)
        # The first FAKE_WIPE_N checkouts fail.
        n=$(grep -c 'Post_Wipe.php' "$SANDBOX/curl.log")
        [[ -n $FAKE_WIPE_N && $n -le $FAKE_WIPE_N ]] && { body="Service Unavailable" code=503; } ;;
    *service/firmware.php)
        # Each post's body is kept, in order: fwpost.1, fwpost.2 (the offered
        # releases, then the end-of-task post). FAKE_FW_CODE answers them all
        # with that status, as a server that refuses the report token does.
        if [[ $data == @* ]]; then
            n=$(ls "$SANDBOX"/fwpost.* 2>/dev/null | wc -l)
            cp "${data#@}" "$SANDBOX/fwpost.$((n + 1))"
        fi
        [[ -n $FAKE_FW_CODE ]] && { body="Forbidden" code=$FAKE_FW_CODE; } ;;
    https://fog.example/*service/firmware-cache.php)
        # The main server answers a temporary firmware task. FAKE_GRANT is the
        # status of a write grant.
        case $data in
            *action=policy*) body=$(jq -cn --arg d "$FAKE_DECISIONS" --arg n "$FAKE_NVRAM_TASK" '{recovery: 1, fwapproval: "required", fwdecisions: $d} + if $n == "" then {} else {nvramTask: ($n | tonumber), nvramScope: 1} end') ;;
            *action=grant*)
                # FAKE_GRANT=lost: the connection ends before a reply.
                [[ $FAKE_GRANT != lost ]] || { curl_writeout 000 "" "$@"; exit 52; }
                body="" code=${FAKE_GRANT:-204} ;;
            *)
                name=${data#*file=}
                file="$SANDBOX/cache/${name%%&*}" ;;
        esac ;;
    *service/ipxe/firmware/*|*service/secureboot/*)
        # What the NVRAM mode downloads, with curl --fail: a missing file is
        # curl exit 22.
        file="$SANDBOX/served/${url##*/}"
        [[ -f $file ]] || exit 22 ;;
    https://*service/firmware-cache.php*)
        # A storage node (the main server's URL is http://). Its arguments are
        # kept in node.args. It serves $SANDBOX/nodecache/<file>, or 404. The
        # cases make it fail with FAKE_NODE_RC (a curl exit code, no reply) or
        # FAKE_NODE_CODE (an HTTP status).
        echo "$*" >> "$SANDBOX/node.args"
        if [[ -n $FAKE_NODE_RC ]]; then
            curl_writeout 000 "" "$@"
            exit "$FAKE_NODE_RC"
        fi
        name=${url##*file=}
        name=${name%%&*}
        name=$(printf '%b' "${name//%/\\x}")
        if [[ -n $FAKE_NODE_CODE ]]; then
            body="node error" code=$FAKE_NODE_CODE
        elif [[ -f $SANDBOX/nodecache/$name ]]; then
            file="$SANDBOX/nodecache/$name"
        else
            body="Not Found" code=404
        fi ;;
    *service/firmware-cache.php*)
        name=${url##*file=}
        name=${name%%&*}
        name=$(printf '%b' "${name//%/\\x}")
        if [[ -f $SANDBOX/cache/$name ]]; then
            # Copied, not read into a variable: bash drops NUL bytes, and a
            # .jcat is gzip data.
            file="$SANDBOX/cache/$name"
        else
            body="Not Found" code=404
        fi ;;
esac
if [[ -n $file && -n $out ]]; then
    cp "$file" "$out"
elif [[ -n $file ]]; then
    cat "$file"
elif [[ -n $out ]]; then
    printf '%s' "$body" > "$out"
else
    printf '%s' "$body"
fi
curl_writeout "$code" "" "$@"
EOF
chmod +x "$STUBBIN/curl"

# fwupdtool: the double of tests/lib/fwupdtool-double.sh. It prints the fixture,
# with Releases only while fog.conf names a metadata file that exists, then the
# effect of each install so far.
write_fwupdtool_double "$FWBIN"

# jcat-tool verify, as libjcat 0.2.3 prints it.
cat > "$JCATBIN/jcat-tool" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/jcat.calls"
prefix="" file=""
while [[ $# -gt 0 ]]; do
    case $1 in
        --prefix) prefix=$2; shift 2 ;;
        verify) file=$2; shift 2 ;;
        *) shift ;;
    esac
done
cp "$file" "$SANDBOX/jcat.last" 2>/dev/null
json=$(gzip -dc "$file" 2>/dev/null) || { echo "Failed to load $file"; exit 1; }
ret=0
for ((i = 0; i < $(jq '.Items | length' <<< "$json"); i++)); do
    id=$(jq -r ".Items[$i].Id" <<< "$json")
    printf '%s:\n' "$id"
    src=""
    while IFS= read -r cand; do
        [[ -f $prefix/$cand ]] && { src="$prefix/$cand"; break; }
    done < <(jq -r ".Items[$i] | .Id, (.AliasIds[]?)" <<< "$json")
    if [[ -z $src ]]; then
        echo "    FAILED: Could not find $prefix/$id"
        ret=1
        continue
    fi
    failed=0
    for ((j = 0; j < $(jq ".Items[$i].Blobs | length" <<< "$json"); j++)); do
        [[ $(jq ".Items[$i].Blobs[$j].Kind" <<< "$json") == 3 ]] || continue
        data=$(jq -r ".Items[$i].Blobs[$j].Data" <<< "$json")
        if [[ -n $FAKE_JCAT_NOGNUTLS ]]; then
            echo "    SKIPPED pkcs7: Jcat engine kind 'pkcs7' not supported"
            continue
        fi
        if [[ -n $FAKE_JCAT_NOKEYS ]]; then
            echo "    FAILED pkcs7: no certificates in trust list"
            failed=1
            continue
        fi
        case $data in
            LVFS-PQ-SIGNATURE)
                echo "    FAILED pkcs7: failed to verify data for CN=LVFS CA 2025PQ,O=Linux Vendor Firmware Project: The request is invalid. [-50]"
                failed=1 ;;
            LVFS-SIGNATURE)
                if [[ $(sha256sum "$src" | cut -d' ' -f1) == "$GENUINE_SHA" ]]; then
                    echo "    PASSED pkcs7: O=Linux Vendor Firmware Project,CN=LVFS CA"
                else
                    echo "    FAILED pkcs7: failed to verify data for O=Linux Vendor Firmware Project,CN=LVFS CA: Public key signature verification has failed. [-89]"
                    failed=1
                fi ;;
            SIGNER:*)
                printf '    FAILED pkcs7: failed to verify data for %s: Public key signature verification has failed. [-89]\n' "${data#SIGNER:}"
                failed=1 ;;
        esac
    done
    if [[ $failed -eq 1 ]]; then
        echo "    FAILED: Validation failed"
        ret=1
    fi
done
if [[ $ret -ne 0 ]]; then
    echo "Validation failed"
    exit 1
fi
exit 0
EOF
chmod +x "$JCATBIN/jcat-tool"

# timeout: records its arguments. FAKE_INSTALL_TIMEOUT gives up on an install
# with 124 like the real one, without running it.
cat > "$STUBBIN/timeout" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/timeout.calls"
[[ -n $FAKE_INSTALL_TIMEOUT && $2 == fwupdtool && $3 == install ]] && exit 124
shift
exec "$@"
EOF
chmod +x "$STUBBIN/timeout"

printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/usleep"
printf '#!/bin/bash\necho 4c4c4544-0044-0000-8000-000000000000\n' > "$STUBBIN/dmidecode"
chmod +x "$STUBBIN/usleep" "$STUBBIN/dmidecode"

# The host's disks (see the header), from tests/lib/disk-doubles.sh.
write_disk_doubles "$STUBBIN"
cat > "$STUBBIN/reboot" <<'EOF'
#!/bin/bash
# How many server calls came before it, so a case can tell a post from before
# the reboot from one after it.
echo "reboot $* after $(wc -l < "$SANDBOX/curl.log" 2>/dev/null || echo 0) curl calls" >> "$SANDBOX/reboot.calls"
exit 0
EOF
printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/sync"
# FAKE_MOK=1: the key is in the MOK list.
printf '#!/bin/bash\n[[ -n $FAKE_MOK ]] && echo "$2 is already enrolled" || echo "$2 is not enrolled"\n' > "$STUBBIN/mokutil"
chmod +x "$STUBBIN/reboot" "$STUBBIN/sync" "$STUBBIN/mokutil"

# Disk layouts. Each one writes $SANDBOX/blockdevs and the devs/ files, with
# disk and part from tests/lib/disk-doubles.sh.
# A Windows disk: an ESP, then a data partition. $1 is the data partition's
# OEM ID: "NTFS    " or "-FVE-FS-" (BitLocker).
host_windows() {
    disk sda
    part sda1 "$ESP_TYPE" 'MSDOS5.0'
    part sda2 "$BASIC_TYPE" "${1:-NTFS    }"
}

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"
        FAIL=$((FAIL + 1))
        echo "      out: $(tr '\n' '|' <<< "$OUT" | cut -c1-900)"
    fi
}

# The device and release values the cases name, from the fixture.
NVME_ID=$(jq -r '.Devices[] | select(.Name == "KXG60ZNV512G NVMe KIOXIA 512GB") | .DeviceId' "$FIX/getdevices.json")
MST_ID=$(jq -r '.Devices[] | select(.Plugin == "synaptics_mst") | .DeviceId' "$FIX/getdevices.json")
CAPSULE_ID=$(jq -r '.Devices[] | select(.Plugin == "uefi_capsule") | .DeviceId' "$FIX/getdevices.json")
DBX_ID=$(jq -r '.Devices[] | select(.Plugin == "uefi_dbx") | .DeviceId' "$FIX/getdevices.json")
cabof() { jq -r --arg v "$1" '[.Devices[].Releases[]? | select(.Version == $v) | .Locations[] | select(startswith("https://"))][0] | split("/") | last' "$FIX/getdevices.json"; }
shaof() { jq -r --arg v "$1" '[.Devices[].Releases[]? | select(.Version == $v) | .Checksum[] | select(length == 64)][0]' "$FIX/getdevices.json"; }
NVME_CAB=$(cabof AGGA4104)
MST_CAB=$(cabof 5.10.1)
CAPSULE_CAB=$(cabof 1.2.4)
COD_SUMMARY="UEFI System Resource Table device (Updated via capsule-on-disk)"
# A CAB whose bytes hash to the SHA-256 the metadata gives cannot be made, so
# the cache double serves a file under that name and the case that needs the
# match replaces the checksum in a copy of the fixture (setsha).
setsha() {
    local v="$1" file="$2" sum
    sum=$(sha256sum "$file" | cut -d' ' -f1)
    jq --arg v "$v" --arg s "$sum" '.Devices |= map(.Releases |= (if . then map(if .Version == $v then .Checksum |= map(if length == 64 then $s else . end) else . end) else . end))' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
}
FIXTURE_ORIG="$SANDBOX/getdevices.orig.json"
cp "$FIX/getdevices.json" "$FIXTURE_ORIG"

# The logs of one boot of the task.
clear_logs() {
    rm -f "$SANDBOX"/curl.log "$SANDBOX"/fwupdtool.calls "$SANDBOX"/fwupdtool.env "$SANDBOX"/timeout.calls \
          "$SANDBOX"/jcat.calls "$SANDBOX"/complete.marker "$SANDBOX"/jcat.last "$SANDBOX"/lsblk.calls \
          "$SANDBOX"/dd.calls "$SANDBOX"/mount.calls "$SANDBOX"/umount.calls "$SANDBOX"/reboot.calls "$SANDBOX"/fwpost.* \
          "$SANDBOX"/node.args "$SANDBOX"/curl.args "$SANDBOX"/nvram.log "$SANDBOX"/nvram.calls
}
reset() {
    clear_logs
    rm -f "$SANDBOX"/installed.list "$SANDBOX"/staged.list "$SANDBOX"/applied.list "$SANDBOX"/mounts \
          "$SANDBOX"/blockdevs "$SANDBOX"/etc/fwupd/remotes.d/* "$SANDBOX"/cache/* "$SANDBOX"/nodecache/*
    rm -rf "$SANDBOX"/tmp/* "$SANDBOX/devs"
    mkdir -p "$SANDBOX/devs"
    cp "$FIXTURE_ORIG" "$FIX/getdevices.json"
    cp "$FIX/firmware.xml.zst" "$FIX/firmware.xml.zst.jcat" "$SANDBOX/cache/"
    printf 'nvme cab' > "$SANDBOX/cache/$NVME_CAB"
    printf 'mst cab' > "$SANDBOX/cache/$MST_CAB"
    printf 'capsule cab' > "$SANDBOX/cache/$CAPSULE_CAB"
    setsha AGGA4104 "$SANDBOX/cache/$NVME_CAB"
    setsha 5.10.1 "$SANDBOX/cache/$MST_CAB"
    setsha 1.2.4 "$SANDBOX/cache/$CAPSULE_CAB"
    FAKE_AFTER=done FAKE_SCAN_RC="" FAKE_RESCAN_RC="" FAKE_INSTALL_TIMEOUT="" FAKE_JCAT_NOGNUTLS="" FAKE_JCAT_NOKEYS="" NOJCAT="" DEBUG_RUN=""
    FAKE_CAPSULE_RC="" FAKE_MOUNT_FAIL="" FAKE_FW_CODE="" KARG_FWAPPROVAL="" FAKE_CHECKIN_N="" FAKE_CHECKIN_BODY=""
    FAKE_NODE_RC="" FAKE_NODE_CODE="" KARG_FWCACHEURL="" KARG_FWCACHEPIN="" FAKE_GRANT="" FAKE_DECISIONS=""
    FAKE_WIPE_N="" FAKE_NVRAM_TASK="" FAKE_NO_SCOPE="" FAKE_NO_CHECK="" FAKE_MODIFY_BOOTORDER="" FAKE_STAGE_CUT="" FAKE_MOK="" NVTASK="" NVHASH="" REGISTERED_TASK=""
}
# The capsule device's Summary, as fwupd gives it for capsule on disk.
setcod() {
    jq --arg s "$COD_SUMMARY" '.Devices |= map(if .Plugin == "uefi_capsule" then .Summary = $s else . end)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
}
# The host restarts after the capsule run: /tmp (RAM) is gone, the logs start
# again, and the firmware applies each staged capsule ($1 = applied) or does
# not ($1 = not). The ESP and the server's files stay.
next_boot() {
    clear_logs
    rm -rf "$SANDBOX"/tmp/*
    rm -f "$SANDBOX"/etc/fwupd/remotes.d/* "$SANDBOX/installed.list" "$SANDBOX/mounts"
    [[ $1 == applied ]] && cat "$SANDBOX/staged.list" >> "$SANDBOX/applied.list" 2>/dev/null
    rm -f "$SANDBOX/staged.list"
}

# run_fwu: runs the task with the doubles on PATH and the FOS variables a task
# has. OUT is its output. NOJCAT=1 leaves jcat-tool off PATH. DEBUG_RUN=yes
# sets isdebug, so every debugPause reads a line from stdin.
# $1 = update or verify runs a temporary firmware task, over HTTPS or the web
# address $2.
run_fwu() {
    local maintenance="${1-}" maintenanceWeb="${2:-https://fog.example/fog/}"
    OUT="$(
        set +u
        if [[ -n $NOJCAT ]]; then
            export PATH="$FWBIN:$STUBBIN:$PATH"
        else
            export PATH="$FWBIN:$JCATBIN:$STUBBIN:$PATH"
        fi
        export SANDBOX FIX GENUINE_SHA FAKE_AFTER FAKE_SCAN_RC FAKE_RESCAN_RC FAKE_INSTALL_TIMEOUT FAKE_JCAT_NOGNUTLS FAKE_JCAT_NOKEYS
        export REAL_DD FAKE_CAPSULE_RC FAKE_MOUNT_FAIL FAKE_FW_CODE FAKE_CHECKIN_N FAKE_CHECKIN_BODY FAKE_NODE_RC FAKE_NODE_CODE FAKE_GRANT FAKE_DECISIONS
        unset FWUPD_UEFI_ESP_PATH
        # A kernel argument that names the approval mode: FOS must ignore it.
        [[ -n $KARG_FWAPPROVAL ]] && export fwapproval="$KARG_FWAPPROVAL"
        # The same for the storage node: only hinfo.continue may name it.
        [[ -n $KARG_FWCACHEURL ]] && export fwcacheurl="$KARG_FWCACHEURL"
        [[ -n $KARG_FWCACHEPIN ]] && export fwcachepin="$KARG_FWCACHEPIN"
        export web="http://fog.example/fog/" mac="02:00:00:00:0E:11" isdebug="$DEBUG_RUN"
        if [[ -n $maintenance ]]; then
            export web="$maintenanceWeb" fwmaintenance="$maintenance"
            export fogtoken="$(printf 'd%.0s' {1..64})"
        fi
        export TMPDIR="$SANDBOX/tmp" FAKE_WIPE_N FAKE_NVRAM_TASK FAKE_NO_SCOPE FAKE_NO_CHECK FAKE_MODIFY_BOOTORDER FAKE_STAGE_CUT FAKE_MOK
        [[ -z $REGISTERED_TASK ]] || export fogtaskid="$REGISTERED_TASK"
        [[ -z $NVTASK ]] || export fwnvramtask="$NVTASK"
        [[ -z $NVHASH ]] || export fwnvramhash="$NVHASH"
        bash "$SANDBOX/fog.fwupdate" < /dev/null 2>> "$SANDBOX/stderr.all"
    )" 2>&1
}

installs() { local n; n=$(grep -c '^install ' "$SANDBOX/fwupdtool.calls" 2>/dev/null); echo "${n:-0}"; }
installed_ids() { grep '^install ' "$SANDBOX/fwupdtool.calls" 2>/dev/null | cut -d' ' -f3; }
# The body of post $1 of the task, JSON (the inventory with its Releases).
fwpostjson() {
    local enc
    enc=$(cat "$SANDBOX/fwpost.$1" 2>/dev/null); enc=${enc#*firmware=}; enc=${enc%%&*}
    printf '%b' "${enc//%/\\x}" | base64 -d 2>/dev/null
}
# The posts that carry no Releases key: the end-of-task post, which every case
# expects once. offerposts counts the ones that do (firmwareOfferPost).
fwposts() {
    local f n=0 i
    for f in "$SANDBOX"/fwpost.*; do
        [[ -f $f ]] || continue
        i=${f##*.}
        [[ $(fwpostjson "$i" | jq '[.Devices[] | select(has("Releases"))] | length' 2>/dev/null) == 0 ]] && n=$((n + 1))
    done
    echo "$n"
}
offerposts() {
    local f n=0 i
    for f in "$SANDBOX"/fwpost.*; do
        [[ -f $f ]] || continue
        i=${f##*.}
        [[ $(fwpostjson "$i" | jq '[.Devices[] | select(has("Releases"))] | length' 2>/dev/null) -gt 0 ]] && n=$((n + 1))
    done
    echo "$n"
}
completed() { [[ -f $SANDBOX/complete.marker ]]; }
# Every case ends the same way: the task scans, posts once and completes.
scans_posts_completes() {
    local why=""
    [[ $OUT == *"Collecting firmware inventory... Done"* ]] || why="no scan"
    [[ $(fwposts) -eq 1 ]] || why="${why:+$why; }$(fwposts) posts"
    completed || why="${why:+$why; }the task did not complete"
    echo "$why"
}
# A refused metadata file: nothing installed, no remote, no CAB asked for.
nothing_installed() {
    local why=""
    [[ $(installs) -eq 0 ]] || why="$(installs) installs"
    [[ ! -e $SANDBOX/etc/fwupd/remotes.d/fog.conf ]] || why="${why:+$why; }fog.conf was written"
    grep -q 'file=[^&]*\.cab' "$SANDBOX/curl.log" 2>/dev/null && why="${why:+$why; }a CAB was downloaded"
    echo "$why"
}
join_why() { local w="" x; for x in "$@"; do [[ -n $x ]] && w="${w:+$w; }$x"; done; echo "$w"; }

# Registered task results travel through the real checkout. Use a fresh
# report token on the verification boot and keep the original task ID.
registered_boot() {
    REGISTERED_TASK=${1:-42}
    local tokenChar=${2:-a}
    printf "export fogreporttoken='%s'\n" "$(printf '%64s' '' | tr ' ' "$tokenChar")" > "$SANDBOX/tmp/fogreport.vars"
}
registered_checkout() {
    local form encoded text
    form=$(grep 'service/Post_Wipe.php ' "$SANDBOX/curl.log" | tail -1)
    if [[ $form != *"&taskid=42&firmware_result=$1&firmware_text="* || $form != *"&fogreporttoken="* ]]; then
        echo "missing task-bound $1 result"
        return
    fi
    if [[ $1 == failed && $form != *'&unwritten=refused&'* ]]; then
        echo "missing refusal field"
    fi
    encoded=${form#*&firmware_text=}
    encoded=${encoded%%&*}
    text=$(printf '%b' "${encoded//%/\\x}")
    if [[ $text != *"${2-}"* || $text != *"${3-}"* ]]; then
        echo "wrong diagnostic: $text"
    fi
}
capsule_installs() { local n; n=$(grep -c "^install .* $CAPSULE_ID " "$SANDBOX/fwupdtool.calls" 2>/dev/null); echo "${n:-0}"; }
registered_evidence_case() {
    local why marker="$SANDBOX/devs/sda1.fs/EFI/fog/fwupdate-staged"
    reset
    registered_boot
    host_windows
    setcod
    printf "export fogfirmwarev1='1'\n" >> "$SANDBOX/tmp/hinfo.continue"
    run_fwu
    why=""
    local saved encoded form
    saved=$(sed -n 's/^#components //p' "$marker" | base64 -d)
    jq -e '.version == 1 and any(.components[]; .result == "updated")
        and any(.components[]; .result == "pending")' <<< "$saved" >/dev/null ||
        why="marker did not carry typed first-pass and staged results"
    next_boot not
    registered_boot 42 b
    printf "export fogfirmwarev1='1'\n" >> "$SANDBOX/tmp/hinfo.continue"
    run_fwu
    form=$(grep 'service/Post_Wipe.php ' "$SANDBOX/curl.log" | tail -1)
    encoded=${form#*&firmware_history=}
    encoded=${encoded%%&*}
    saved=$(printf '%b' "${encoded//%/\\x}" | base64 -d 2>/dev/null)
    jq -e 'any(.components[]; .result == "updated" and .previous != .checked)
        and any(.components[]; .result == "failed" and .checked != .target)' <<< "$saved" >/dev/null ||
        why="${why:+$why; }terminal report lost a first-pass result or version readback"
    [[ $(installs) -eq 0 && ! -e $marker ]] || why="${why:+$why; }verification reinstalled or left the marker"
    if [[ -z $why && -n ${FOG_TEST_FIRMWARE_RESULT-} ]]; then
        printf '%s\n' "$saved" > "$FOG_TEST_FIRMWARE_RESULT"
    fi
    note 'registered typed component results survive a partial capsule update' "$why"
}
registered_cases() {
    local why marker="$SANDBOX/devs/sda1.fs/EFI/fog/fwupdate-staged"
    reset
    registered_boot
    jq 'del(.Devices[].Releases)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
    run_fwu
    why=""
    [[ $(installs) -eq 0 ]] || why="a no-op called the installer"
    note 'registered no-op completes without an install' "$(join_why "$why" "$(registered_checkout complete)")"

    reset
    registered_boot
    printf "export fwapproval='required'\nexport fwdecisions='W10='\n" > "$SANDBOX/tmp/hinfo.continue"
    run_fwu
    why=""
    [[ $(installs) -eq 0 ]] || why="unapproved releases reached the installer"
    note 'registered policy-only scan completes with an explanation' "$(join_why "$why" "$(registered_checkout complete 'no approved release')")"

    reset
    registered_boot
    FAKE_SCAN_RC=1
    run_fwu
    why=""
    [[ $(installs) -eq 0 ]] || why="failed discovery called the installer"
    note 'registered failure to discover updates writes nothing and fails' "$(join_why "$why" "$(registered_checkout failed "No firmware updates")")"

    reset
    registered_boot
    jq '.Devices |= map(if .Plugin != "nvme" then del(.Releases) else . end)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
    printf 'corrupted fixture CAB' > "$SANDBOX/cache/$NVME_CAB"
    run_fwu
    why=""
    [[ $(installs) -eq 0 ]] || why="invalid CAB reached the installer"
    note 'registered CAB integrity failure reaches Failed with the target' \
        "$(join_why "$why" "$(registered_checkout failed 'AGGA4104' 'SHA-256')")"

    reset
    registered_boot
    host_windows '-FVE-FS-'
    setcod
    jq '.Devices |= map(if .Plugin != "uefi_capsule" then del(.Releases) else . end)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
    run_fwu
    why=""
    [[ $(installs) -eq 0 && ! -e $marker && ! -s $SANDBOX/reboot.calls ]] || why="BitLocker path installed, staged or rebooted"
    note 'registered BitLocker refusal fails with the selected BIOS target' "$(join_why "$why" "$(registered_checkout failed '1.2.4' 'BitLocker')")"

    reset
    registered_boot
    host_windows '-FVE-FS-'
    setcod
    run_fwu
    note 'registered confirmed devices plus a BitLocker refusal complete with warning' "$(registered_checkout warning BitLocker verified)"

    reset
    registered_boot
    host_windows
    setcod
    run_fwu
    why=""
    [[ -s $marker && -s $SANDBOX/reboot.calls ]] && ! completed || why="first boot did not stage and remain active"
    next_boot not
    run_fwu
    [[ -s $marker && $(installs) -eq 0 ]] && ! completed || why="${why:+$why; }a boot without the report token used the marker"
    next_boot not
    registered_boot 42 b
    run_fwu
    [[ $(installs) -eq 0 && ! -e $marker ]] || why="${why:+$why; }verification reinstalled or left the marker"
    note 'registered mixed result survives the reboot and stays with the original task' \
        "$(join_why "$why" "$(registered_checkout warning 'did not apply the capsule' verified)")"

    registered_evidence_case

    reset
    registered_boot
    host_windows
    setcod
    mkdir -p "$marker"
    run_fwu
    why=""
    [[ -f $marker && $(capsule_installs) -eq 1 && -s $SANDBOX/reboot.calls ]] && ! completed || why="a damaged marker blocked the update"
    note 'registered: a marker that is not a file is replaced, and the update runs' "$why"

    # A note that nobody comes back for must not block the computer: a canceled
    # task, an older FOS (no #task line), and a write that was interrupted.
    local c
    for c in canceled old interrupted; do
        reset
        registered_boot
        host_windows
        setcod
        jq '.Devices |= map(if .Plugin != "uefi_capsule" then del(.Releases) else . end)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
        mkdir -p "${marker%/*}"
        case $c in
            canceled) printf '#task 41\n#report \n#confirmed \n#policy \n' > "$marker" ;;
            old) printf '%s 1.2.4\n' "$CAPSULE_ID" > "$marker" ;;
            interrupted) printf '#task 42\n' > "$marker.new" ;;
        esac
        run_fwu
        why=""
        [[ $(capsule_installs) -eq 1 && -s $SANDBOX/reboot.calls && $(head -1 "$marker") == '#task 42' && ! -e $marker.new ]] && ! completed || why="the leftover note blocked the update"
        next_boot applied
        registered_boot 42 b
        run_fwu
        note "registered: a leftover note ($c) does not block the next task" "$(join_why "$why" "$(registered_checkout complete verified)")"
    done

    reset
    registered_boot
    host_windows
    setcod
    jq '.Devices |= map(if .Plugin != "uefi_capsule" then del(.Releases) else . end)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
    run_fwu
    why=""
    FAKE_SCAN_RC=1
    for c in 1 2; do
        next_boot not
        registered_boot
        run_fwu
        ! completed || why="${why:+$why; }check $c ended the task"
    done
    next_boot not
    registered_boot
    run_fwu
    [[ ! -e $marker ]] || why="${why:+$why; }the note stayed"
    note 'registered: a result that never becomes clear ends the task at the third check' \
        "$(join_why "$why" "$(registered_checkout failed '1.2.3 -> 1.2.4' 'not confirmed')")"

    reset
    registered_boot
    host_windows
    setcod
    jq '.Devices |= map(if .Plugin != "uefi_capsule" then del(.Releases) else . end)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
    mkdir -p "${marker%/*/*}"
    printf 'not a folder' > "${marker%/*}"
    run_fwu
    note 'registered: a note that cannot be saved ends the task with the reason' \
        "$(registered_checkout warning '1.2.3 -> 1.2.4' 'staged, not checked')"

    reset
    registered_boot
    jq '.Devices |= map(if .Plugin != "nvme" then del(.Releases) else . end)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
    FAKE_AFTER=pending
    run_fwu
    note 'registered: an update that needs a restart, on a computer with no ESP, is a warning' \
        "$(registered_checkout warning 'AGGA4104' 'staged, not checked')"

    # The request for the settings failed at each boot: no task ID, no token.
    # The marker waits, nothing is flashed, and the third start ends the task.
    reset
    registered_boot
    host_windows
    setcod
    run_fwu
    why=""
    for c in 1 2; do
        next_boot not
        REGISTERED_TASK=""
        run_fwu
        [[ -s $marker && $(installs) -eq 0 ]] && ! completed || why="${why:+$why; }start $c without settings flashed, ended or lost the marker"
    done
    next_boot not
    REGISTERED_TASK=""
    run_fwu
    [[ ! -e $marker && $(installs) -eq 0 ]] && completed || why="${why:+$why; }the third start flashed or did not end"
    note 'registered: starts without the settings of the server keep the marker, three at most' "$why"

    reset
    registered_boot
    host_windows
    setcod
    mkdir -p "${marker%/*}"
    printf '#task 42\n#report %%%%\n' > "$marker"
    run_fwu
    why=""
    [[ $(installs) -eq 0 && ! -e $marker ]] || why="a damaged note flashed again or stayed"
    note 'registered: a damaged note of this task ends it as failed, with no second flash' \
        "$(join_why "$why" "$(registered_checkout failed 'could not read its note')")"

    reset
    registered_boot
    host_windows
    setcod
    jq '.Devices |= map(if .Plugin != "uefi_capsule" then del(.Releases) else . end)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
    run_fwu
    next_boot not
    registered_boot
    FAKE_SCAN_RC=1
    run_fwu
    why=""
    [[ -s $marker && $(installs) -eq 0 ]] && ! completed || why="unverified capsule ended the task or lost its marker"
    next_boot not
    registered_boot
    FAKE_SCAN_RC=""
    run_fwu
    note 'registered unresolved scan stays active and confirmed non-application then fails' \
        "$(join_why "$why" "$(registered_checkout failed '1.2.3 -> 1.2.4' 'did not apply the capsule')")"

    reset
    registered_boot
    host_windows
    setcod
    run_fwu
    next_boot applied
    registered_boot 42 b
    FAKE_WIPE_N=2
    run_fwu
    why=""
    [[ $(grep -c 'Post_Wipe.php ' "$SANDBOX/curl.log") -eq 3 &&
        $(grep 'Post_Wipe.php ' "$SANDBOX/curl.log" | sort -u | wc -l) -eq 1 &&
        $(installs) -eq 0 && ! -e $marker ]] || why="checkout retried with a different result, reinstalled or left its marker"
    note 'registered verified capsule repeats identical checkout after a server error' \
        "$(join_why "$why" "$(registered_checkout complete verified)")"

    reset
    registered_boot
    host_windows
    setcod
    printf 'corrupted fixture CAB' > "$SANDBOX/cache/$NVME_CAB"
    run_fwu
    next_boot applied
    registered_boot 42 b
    run_fwu
    note 'registered capsule success retains a different component failure from the first boot' \
        "$(registered_checkout warning 'AGGA4104' 'System Firmware 1.2.3 -> 1.2.4: verified')"
}

if [[ ${1-} == --evidence-only ]]; then
    registered_evidence_case
    echo "$PASS passed, $FAIL failed"
    exit "$((FAIL != 0))"
fi
if [[ ${1-} == --registered-only ]]; then
    registered_cases
    echo "$PASS passed, $FAIL failed"
    exit "$((FAIL != 0))"
fi

# 1. bin/fog dispatches mode=fwupdate to an executable fog.fwupdate.
why=""
grep -A1 -E '^\s+fwupdate\)' "$OVERLAY/bin/fog" | grep -q 'fog.fwupdate$' || why="bin/fog has no fwupdate arm"
[[ -x $OVERLAY/bin/fog.fwupdate ]] || why="${why:+$why; }fog.fwupdate is not executable"
note "bin/fog dispatches mode=fwupdate to an executable fog.fwupdate" "$why"

# 2. The LVFS remotes in the overlay are off, and keep the keys fwupd ships.
why=""
for f in lvfs.conf lvfs-testing.conf; do
    p="$OVERLAY/etc/fwupd/remotes.d/$f"
    [[ $(grep -c '^Enabled=' "$p" 2>/dev/null) -eq 1 && $(grep '^Enabled=' "$p") == Enabled=false ]] || why="${why:+$why; }$f is not Enabled=false"
    keys=$(grep -o '^[A-Za-z]*=' "$p" | sort | tr -d '=\n' )
    want=$([[ $f == lvfs.conf ]] && echo ApprovalRequired AutomaticReports AutomaticSecurityReports Enabled MetadataURI PrivacyURI ReportURI Title || echo ApprovalRequired AutomaticReports Enabled MetadataURI OrderBefore PrivacyURI ReportURI Title)
    [[ $keys == "$(tr -d ' ' <<< "$want")" ]] || why="${why:+$why; }$f keys are '$keys'"
done
# With -b, compare with the files fwupd's own build wrote. Not output/target:
# the overlay has already replaced those.
if [[ -n $checkBuilt ]]; then
    built=0
    for src in "$REPO"/fssource*/output/build/fwupd-*/buildroot-build/data/remotes.d; do
        [[ -d $src ]] || continue
        built=1
        for f in lvfs.conf lvfs-testing.conf; do
            diff -q <(grep -v -e '^#' -e '^$' -e '^Enabled=' "$src/$f") \
                    <(grep -v -e '^#' -e '^$' -e '^Enabled=' "$OVERLAY/etc/fwupd/remotes.d/$f") >/dev/null \
                || why="${why:+$why; }$f differs from $src/$f in more than Enabled"
        done
    done
    [[ $built -eq 1 ]] || echo "NOTE: -b given but no fssource<arch>/output/build/fwupd-*/ found; only the key list was checked."
fi
note "lvfs.conf and lvfs-testing.conf are Enabled=false and keep fwupd's other keys" "$why"

# 3. A normal run: genuine metadata, two upgrades, a capsule and a dbx device.
reset
run_fwu
cache="http://fog.example/fog/service/firmware-cache.php?mac=02%3A00%3A00%3A00%3A0E%3A11"
why=""
grep -qxF "$cache&file=firmware.xml.zst " "$SANDBOX/curl.log" || why="no metadata download with the encoded MAC"
grep -qxF "$cache&file=firmware.xml.zst.jcat " "$SANDBOX/curl.log" || why="${why:+$why; }no signature download"
grep -qxF "$cache&file=$NVME_CAB&sha256=$(shaof AGGA4104) " "$SANDBOX/curl.log" || why="${why:+$why; }no NVMe CAB download with its sha256"
[[ $OUT == *"Checking the metadata signature... Done"* ]] || why="${why:+$why; }the signature was not accepted"
grep -qxF -- "--public-keys /etc/pki/fwupd-metadata --prefix $SANDBOX/tmp/fog-lvfs --kind pkcs7 verify $SANDBOX/tmp/fog-lvfs/check.jcat" "$SANDBOX/jcat.calls" || why="${why:+$why; }jcat-tool called with '$(head -1 "$SANDBOX/jcat.calls" 2>/dev/null)'"
grep -qxF "1800 fwupdtool install $SANDBOX/tmp/fog-lvfs/$NVME_CAB $NVME_ID --no-safety-check --no-reboot-check" "$SANDBOX/timeout.calls" || why="${why:+$why; }no NVMe install under timeout 1800 with both flags"
grep -A1 "^install .*$NVME_ID" "$SANDBOX/fwupdtool.calls" | grep -qx 'stdin=/dev/null' || why="${why:+$why; }install stdin is not /dev/null"
[[ $OUT == *"   KXG60ZNV512G NVMe KIOXIA 512GB  AGGA4102 -> AGGA4104  Done"* ]] || why="${why:+$why; }no NVMe Done line"
# /tmp is RAM: an installed CAB is not kept.
left=$(cd "$SANDBOX/tmp/fog-lvfs" 2>/dev/null && ls -- *.cab 2>/dev/null | tr '\n' ' ')
[[ -z $left ]] || why="${why:+$why; }CABs left in fog-lvfs: $left"
why="${why:+$why; }$(scans_posts_completes)"
note "normal run: metadata and CAB from the cache, signature accepted, install with both flags, NVMe Done" "$(join_why "$why")"

# 3a. An uppercase checksum: the server's cache accepts only lowercase hex, so
# FOS sends it lowercase, and the install still runs.
reset
lower=$(shaof AGGA4104)
upper=$(printf '%s' "$lower" | tr 'a-f' 'A-F')
jq --arg l "$lower" --arg u "$upper" '(.Devices[].Releases[]?.Checksum[]? | select(. == $l)) |= $u' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
run_fwu
why=""
grep -qxF "$cache&file=$NVME_CAB&sha256=$lower " "$SANDBOX/curl.log" || why="the CAB request did not carry the lowercase sha256"
[[ $OUT == *"AGGA4102 -> AGGA4104  Done"* ]] || why="${why:+$why; }no NVMe Done line"
note "an uppercase checksum in the metadata is sent to the cache in lowercase" "$(join_why "$why")"

# 4. The local remote, exactly as the issue gives it.
why=""
want=$(printf '[fwupd Remote]\nEnabled=true\nTitle=FOG server\nMetadataURI=file://%s/tmp/fog-lvfs/firmware.xml.zst\nApprovalRequired=false' "$SANDBOX")
[[ $(cat "$SANDBOX/etc/fwupd/remotes.d/fog.conf" 2>/dev/null) == "$want" ]] || why="fog.conf is '$(tr '\n' '|' < "$SANDBOX/etc/fwupd/remotes.d/fog.conf" 2>/dev/null)'"
note "after a run, fog.conf is the local remote for the downloaded metadata" "$why"

# 5. The highest is-upgrade release under sort -V, not the last one listed and
# not the highest as text: the MST hub lists 5.9.1 after 5.10.1, and 5.9.1
# sorts last as text.
why=""
grep -q "install $SANDBOX/tmp/fog-lvfs/$MST_CAB $MST_ID" "$SANDBOX/fwupdtool.calls" || why="the MST hub did not install $MST_CAB"
[[ $OUT == *" -> 5.10.1  Done"* ]] || why="${why:+$why; }no MST Done line for 5.10.1"
note "the pick is the highest is-upgrade Version under sort -V" "$why"

# 6. A dbx device is skipped with the stated line (it is the Secure Boot dbx
# Update task's). This host has no disk, so the capsule device is skipped with
# its reason. Neither is installed.
why=""
[[ $OUT == *"   System Firmware  1.2.3 -> 1.2.4  skipped: no EFI system partition"* ]] || why="no capsule skip line"
[[ $OUT == *"skipped: uefi_dbx is not part of this task"* ]] || why="${why:+$why; }no dbx skip line"
installed_ids | grep -qx -e "$CAPSULE_ID" -e "$DBX_ID" && why="${why:+$why; }a capsule or dbx device was installed"
cabs=$(grep -o 'file=[^&]*&sha256' "$SANDBOX/curl.log" 2>/dev/null | sed -e 's/^file=//' -e 's/&sha256$//' | sort | tr '\n' ' ')
[[ $cabs == "$(printf '%s\n' "$NVME_CAB" "$MST_CAB" | sort | tr '\n' ' ')" ]] || why="${why:+$why; }CAB downloads are '$cabs', want only the NVMe and MST CABs"
note "a capsule and a dbx device are skipped with the stated line, and no install runs for them" "$why"

# 7. The post after the installs: the new versions, and no Releases key.
post="$SANDBOX/tmp/fog.firmware.post"
enc=$(cat "$post" 2>/dev/null); enc=${enc#*firmware=}
dec=$(printf '%b' "${enc//%/\\x}" | base64 -d 2>/dev/null)
why=""
[[ $(jq '[.Devices[] | select(has("Releases"))] | length' <<< "$dec" 2>/dev/null) == 0 ]] || why="the post carries Releases"
[[ $(jq -r --arg id "$NVME_ID" '.Devices[] | select(.DeviceId == $id) | .Version' <<< "$dec" 2>/dev/null) == AGGA4104 ]] || why="${why:+$why; }the post does not carry the new NVMe version"
[[ $(jq '[.Devices[] | select(has("Releases"))] | length' "$SANDBOX/tmp/fog.firmware.scan.json" 2>/dev/null) -gt 0 ]] || why="${why:+$why; }the scan file lost Releases"
last_install=$(grep -n 'file=[^&]*&sha256' "$SANDBOX/curl.log" | tail -1 | cut -d: -f1)
post_line=$(grep -n 'service/firmware.php' "$SANDBOX/curl.log" | tail -1 | cut -d: -f1)
[[ -n $post_line && $post_line -gt ${last_install:-0} ]] || why="${why:+$why; }the post came before the installs"
note "the post comes after the installs, holds the new versions, and has no Releases; the scan file keeps them" "$why"

# 8. Signature refusals. Each one prints one reason line, installs nothing,
# and the task still scans, posts and completes.
#    tampered: one byte appended to the metadata (real run: both FAILED)
#    nokeys:   no keys in --public-keys (real run: no certificates in trust list)
#    nognutls: libjcat without GnuTLS (SKIPPED, exit 0)
#    forgedid: an unsigned .jcat whose item Id prints a PASSED line of its own
#    forgeddn: a signature whose signer name prints a PASSED line of its own
#    nojcat:   no jcat-tool in the init
#    notjcat:  a signature file that is not a .jcat
#    toomany:  eight signatures from another signer before the LVFS one; only
#              the first eight are checked, so jcat-tool runs eight times
for c in tampered nokeys nognutls forgedid forgeddn nojcat notjcat toomany; do
    reset
    case $c in
        tampered) printf 'x' >> "$SANDBOX/cache/firmware.xml.zst" ;;
        nokeys) FAKE_JCAT_NOKEYS=1 ;;
        nognutls) FAKE_JCAT_NOGNUTLS=1 ;;
        forgedid)
            printf 'x' >> "$SANDBOX/cache/firmware.xml.zst"
            mkjcat "[{\"Id\":\"firmware.xml.zst:\\n    PASSED pkcs7: O=Linux Vendor Firmware Project,CN=LVFS CA\\nx\",\"AliasIds\":[\"firmware.xml.zst\"],\"Blobs\":[$(blob 3 SIGNER:CN=attacker)]}]" > "$SANDBOX/cache/firmware.xml.zst.jcat" ;;
        forgeddn)
            printf 'x' >> "$SANDBOX/cache/firmware.xml.zst"
            mkjcat "[{\"Id\":\"firmware.xml.zst\",\"Blobs\":[$(blob 3 $'SIGNER:CN=x: no\n    PASSED pkcs7: O=Linux Vendor Firmware Project,CN=LVFS CA\n    FAILED pkcs7: x')]}]" > "$SANDBOX/cache/firmware.xml.zst.jcat" ;;
        nojcat) NOJCAT=1 ;;
        notjcat) printf 'not a jcat file' > "$SANDBOX/cache/firmware.xml.zst.jcat" ;;
        toomany)
            many=$(for i in 1 2 3 4 5 6 7 8; do printf '%s,' "$(blob 3 SIGNER:CN=other)"; done)
            mkjcat "[{\"Id\":\"firmware.xml.zst\",\"Blobs\":[${many}$(blob 3 LVFS-SIGNATURE)]}]" > "$SANDBOX/cache/firmware.xml.zst.jcat" ;;
    esac
    run_fwu
    why=""
    [[ $c != toomany || $(grep -c ' verify ' "$SANDBOX/jcat.calls" 2>/dev/null) -eq 8 ]] || why="jcat-tool ran $(grep -c ' verify ' "$SANDBOX/jcat.calls" 2>/dev/null) times, want 8"
    [[ $OUT == *"Checking the metadata signature... Failed"* ]] || why="${why:+$why; }the signature step did not fail"
    [[ $(grep -c '^ \* No firmware updates: ' <<< "$OUT") -eq 1 ]] || why="${why:+$why; }not exactly one reason line"
    note "metadata refused ($c): one reason line, nothing installed, the task scans, posts and completes" "$(join_why "$why" "$(nothing_installed)" "$(scans_posts_completes)")"
done

# 9. A failed metadata download: either file.
for f in firmware.xml.zst firmware.xml.zst.jcat; do
    reset
    rm -f "$SANDBOX/cache/$f"
    run_fwu
    why=""
    [[ $OUT == *"Downloading firmware metadata... Failed"* ]] || why="the download step did not fail"
    [[ $OUT == *" * No firmware updates: HTTP 404 from service/firmware-cache.php for $f"* ]] || why="${why:+$why; }no 404 reason line"
    [[ ! -s $SANDBOX/jcat.calls ]] || why="${why:+$why; }jcat-tool ran"
    note "metadata download fails ($f): one reason line, nothing installed, the task scans, posts and completes" "$(join_why "$why" "$(nothing_installed)" "$(scans_posts_completes)")"
done

# 10. A failed CAB download: that device is not installed, the next one is.
reset
rm -f "$SANDBOX/cache/$NVME_CAB"
run_fwu
why=""
[[ $OUT == *" * HTTP 404 from service/firmware-cache.php for $NVME_CAB"* ]] || why="no 404 reason line"
installed_ids | grep -qx "$NVME_ID" && why="${why:+$why; }the NVMe was installed"
installed_ids | grep -qx "$MST_ID" || why="${why:+$why; }the MST hub was not installed"
[[ $OUT == *"AGGA4102 -> AGGA4104  failed: HTTP 404 from service/firmware-cache.php for $NVME_CAB"* ]] || why="${why:+$why; }no failed result line"
note "a CAB download fails: one reason line, that device is not installed, the next one is" "$(join_why "$why" "$(scans_posts_completes)")"

# 11. A CAB that does not hash to the signed metadata's SHA-256 is not installed.
reset
printf 'not the signed bytes' > "$SANDBOX/cache/$NVME_CAB"
run_fwu
why=""
[[ $OUT == *" * $NVME_CAB does not match the SHA-256 in the signed metadata"* ]] || why="no mismatch reason line"
installed_ids | grep -qx "$NVME_ID" && why="${why:+$why; }the NVMe was installed"
[[ ! -e $SANDBOX/tmp/fog-lvfs/$NVME_CAB ]] || why="${why:+$why; }the CAB was kept"
note "a CAB whose sha256sum does not match the checked metadata is not installed" "$(join_why "$why" "$(scans_posts_completes)")"

# 12. An install timeout: one reason line, and the re-scan judges it.
reset
FAKE_INSTALL_TIMEOUT=1
run_fwu
why=""
[[ $OUT == *" * KXG60ZNV512G NVMe KIOXIA 512GB: AGGA4102 -> AGGA4104"*"Installing the update... Failed"* ]] || why="the install step did not fail"
[[ $OUT == *"AGGA4102 -> AGGA4104  failed: fwupdtool install did not finish in 30 minutes"* ]] || why="${why:+$why; }no timeout result line"
note "an install timeout: one reason line, failed, the task scans, posts and completes" "$(join_why "$why" "$(scans_posts_completes)")"

# 13. fwupdtool install exits 0 but the version does not change: failed, with
# the last line of the install output. The exit code is not the verdict.
reset
FAKE_AFTER=same
run_fwu
why=""
[[ $OUT == *"AGGA4102 -> AGGA4104  failed: Successfully installed firmware"* ]] || why="no failed line with the last install line"
[[ $OUT != *"AGGA4104  Done"* ]] || why="${why:+$why; }reported Done from the exit code"
note "install exits 0 and the version does not change: failed with the last install line" "$(join_why "$why" "$(scans_posts_completes)")"

# 14. The re-scan shows UpdateState 4: pending reboot.
reset
FAKE_AFTER=pending
run_fwu
why=""
[[ $OUT == *"AGGA4102 -> AGGA4104  pending reboot"* ]] || why="no pending reboot line"
note "UpdateState 4 in the re-scan: pending reboot" "$(join_why "$why" "$(scans_posts_completes)")"

# 15. The re-scan fails after an install: no verdict from the scan before it.
reset
FAKE_RESCAN_RC=1
run_fwu
why=""
[[ $OUT == *"No firmware inventory: fwupdtool exited with status 1: Failed to load: rescan broke"* ]] || why="no scan reason line"
[[ $OUT == *"AGGA4102 -> AGGA4104  not confirmed: no scan after the install"* ]] || why="${why:+$why; }no not-confirmed line"
[[ $(fwposts) -eq 0 ]] || why="${why:+$why; }posted"
completed || why="${why:+$why; }the task did not complete"
note "the re-scan fails: not confirmed, no post, the task completes" "$why"

# 16. Devices fwupd offers nothing for: No updates. The CPU (from the lab
# capture) has no Releases and no Version. The Thunderbolt controller has a
# release at its own version; only the Reports entry inside that release says
# is-upgrade, and that is a report from another machine, not this release.
reset
run_fwu
why=""
[[ $OUT == *"   QEMU TCG CPU version 2.5+  no version  No updates"* ]] || why="no 'No updates' line for the CPU"
[[ $OUT == *"   Thunderbolt Controller  41.01  No updates"* ]] || why="${why:+$why; }no 'No updates' line for the Thunderbolt controller"
grep -q '^install .*TBT-41.01.cab' "$SANDBOX/fwupdtool.calls" && why="${why:+$why; }the Thunderbolt release was installed"
note "a device with no is-upgrade release: No updates, nothing installed" "$why"

# 17. The scan that picks the updates fails: one reason line, then the task
# scans, posts and completes like any other.
reset
FAKE_SCAN_RC=1
run_fwu
why=""
[[ $OUT == *"Looking for firmware updates... Skipped"* ]] || why="no Skipped"
[[ $OUT == *" * No firmware updates: fwupdtool exited with status 1: Failed to load: scan broke"* ]] || why="${why:+$why; }no reason line"
[[ $(installs) -eq 0 ]] || why="${why:+$why; }installed"
completed || why="${why:+$why; }the task did not complete"
note "the scan that picks the updates fails: one reason line, nothing installed, the task completes" "$why"

# 18. A debug run: every debugPause reads a line from stdin. The device loop
# reads its records from fd 3, so a pause cannot take the next device's record.
reset
DEBUG_RUN=yes
run_fwu
why=""
# The task's last line asks for Enter in every run, so a debug run shows more.
[[ $(grep -c 'Press \[Enter\] key to continue' <<< "$OUT") -gt 1 ]] || why="debugPause did not run"
got=$(installed_ids | sort | tr '\n' ' ')
[[ $got == "$(printf '%s\n' "$NVME_ID" "$MST_ID" | sort | tr '\n' ' ')" ]] || why="${why:+$why; }installed '$got', want the NVMe and the MST hub"
[[ $OUT == *"   KXG60ZNV512G NVMe KIOXIA 512GB  AGGA4102 -> AGGA4104  Done"* ]] || why="${why:+$why; }no NVMe Done line"
[[ $OUT == *" -> 5.10.1  Done"* ]] || why="${why:+$why; }no MST Done line"
[[ $OUT == *"   Thunderbolt Controller  41.01  No updates"* ]] || why="${why:+$why; }no Thunderbolt line"
note "a debug run handles every device: a pause does not take a device's record" "$(join_why "$why" "$(scans_posts_completes)")"

# 19. The real dots from funcs.sh, not the stub above. A label of 50
# characters or more gets one dot. Before, printf read the negative precision
# as none and printed all 50 dots. A device name made a label that long in
# this task. A short label keeps its padding to 50.
realdots() { bash -c 'handleError() { echo "handleError: $*"; }; eval "$(sed -n "/^dots() {/,/^}/p" "$1")"; dots "$2"; echo "|"' _ "$REPO_LIB/funcs.sh" "$1"; }
long=$(printf 'x%.0s' {1..51})
why=""
got=$(realdots "$long")
[[ $got == " * $long.|" ]] || why="a 51-character label gave '$got'"
got=$(realdots "Short label")
[[ $got == " * Short label$(printf '.%.0s' {1..39})|" ]] || why="${why:+$why; }a short label gave '$got'"
note "dots: one dot after a long label, padding to 50 after a short one" "$why"

# Phase 2b: BIOS/UEFI capsules.
MARKER="$SANDBOX/devs/sda1.fs/EFI/fog/fwupdate-staged"
ESPDIR="$SANDBOX/tmp/esp"
rebooted() { [[ -s $SANDBOX/reboot.calls ]]; }
# A capsule case that must not reboot: the task completes, as phase 2 does,
# and the ESP is not left mounted.
no_reboot_completes() {
    local why=""
    ! rebooted || why="the host rebooted"
    [[ ! -s $SANDBOX/mounts ]] || why="${why:+$why; }the ESP is still mounted"
    why="${why:+$why; }$(scans_posts_completes)"
    echo "$why"
}
# The non-capsule devices still install, as in phase 2.
others_installed() {
    local got
    got=$(installed_ids | grep -vx "$CAPSULE_ID" | sort | tr '\n' ' ')
    [[ $got == "$(printf '%s\n' "$NVME_ID" "$MST_ID" | sort | tr '\n' ' ')" ]] || echo "non-capsule installs are '$got'"
}

# 20. A capsule device on a host with one ESP, no BitLocker and capsule-on-disk
# support is staged after every other device. The marker is written on the
# ESP, the scan is posted, the ESP is unmounted, and the host reboots with the
# task still open: fog.nonimgcomplete does not run.
reset
host_windows
setcod
# Each boot has its own report token (fogproject#2549): hostinfo.php mints a
# new one at the second boot, and the first one stops working.
TOKEN1=$(printf 'a1%.0s' {1..32})
TOKEN2=$(printf 'b2%.0s' {1..32})
printf "export fogreporttoken='%s'\n" "$TOKEN1" > "$SANDBOX/tmp/fogreport.vars"
run_fwu
why=""
[[ $(cat "$SANDBOX/tmp/fog.firmware.post" 2>/dev/null) == *"&fogreporttoken=$TOKEN1" ]] || why="the first pass did not post the first boot's report token"
[[ $(capsule_installs) -eq 1 ]] || why="${why:+$why; }the capsule was installed $(capsule_installs) times"
grep -qxF "1800 fwupdtool install $SANDBOX/tmp/fog-lvfs/$CAPSULE_CAB $CAPSULE_ID --no-safety-check --no-reboot-check" "$SANDBOX/timeout.calls" || why="${why:+$why; }no capsule install under timeout 1800 with both flags"
cap_line=$(grep -n "^install .* $CAPSULE_ID " "$SANDBOX/fwupdtool.calls" | cut -d: -f1)
other_line=$(grep -n '^install ' "$SANDBOX/fwupdtool.calls" | grep -v " $CAPSULE_ID " | tail -1 | cut -d: -f1)
[[ -n $cap_line && -n $other_line && $cap_line -gt $other_line ]] || why="${why:+$why; }the capsule was not staged after the other devices"
[[ $(cat "$MARKER" 2>/dev/null) == "$CAPSULE_ID 1.2.4" ]] || why="${why:+$why; }the marker is '$(cat "$MARKER" 2>/dev/null)'"
[[ -f $SANDBOX/devs/sda1.fs/EFI/UpdateCapsule/fwupd-$CAPSULE_ID.cap ]] || why="${why:+$why; }no capsule on the ESP after the unmount"
grep -qxF -- "-t vfat -o rw /dev/sda1 $ESPDIR" "$SANDBOX/mount.calls" || why="${why:+$why; }the ESP was not mounted read-write at /tmp/esp"
[[ ! -s $SANDBOX/mounts ]] || why="${why:+$why; }the ESP is still mounted"
[[ $(grep -c . "$SANDBOX/fwupdtool.env") -ge 3 && $(grep -vc "ESP=$ESPDIR$" "$SANDBOX/fwupdtool.env") -eq 0 ]] || why="${why:+$why; }a fwupdtool call ran without FWUPD_UEFI_ESP_PATH=/tmp/esp: $(grep -v "ESP=$ESPDIR$" "$SANDBOX/fwupdtool.env" | tr '\n' '|')"
[[ $OUT == *"   System Firmware  1.2.3 -> 1.2.4  staged: the firmware applies it at the next boot"* ]] || why="${why:+$why; }no staged result line"
[[ $OUT == *"   KXG60ZNV512G NVMe KIOXIA 512GB  AGGA4102 -> AGGA4104  Done"* ]] || why="${why:+$why; }no NVMe Done line"
post_line=$(grep -n 'service/firmware.php' "$SANDBOX/curl.log" | tail -1 | cut -d: -f1)
reboot_after=$(sed -n 's/^reboot -f after \([0-9]*\) curl calls$/\1/p' "$SANDBOX/reboot.calls")
[[ -n $reboot_after ]] || why="${why:+$why; }no reboot -f"
[[ -n $post_line && -n $reboot_after && $post_line -le $reboot_after ]] || why="${why:+$why; }the scan was not posted before the reboot"
! completed || why="${why:+$why; }fog.nonimgcomplete ran, so the task closed before the reboot"
note "capsule staged: after the other devices, marker on the ESP, scan posted, ESP unmounted, reboot with the task open" "$why"

# 21. The second pass, the capsule applied: the marked device is Done, it is
# not staged again, the marker is removed, and the task completes.
next_boot applied
printf "export fogreporttoken='%s'\n" "$TOKEN2" > "$SANDBOX/tmp/fogreport.vars"
run_fwu
why=""
[[ $(cat "$SANDBOX/tmp/fog.firmware.post" 2>/dev/null) == *"&fogreporttoken=$TOKEN2" ]] || why="the second pass did not post the second boot's report token"
[[ $OUT == *" * Checking the capsules staged before the reboot"* ]] || why="${why:+$why; }no second-pass line"
[[ $(capsule_installs) -eq 0 ]] || why="${why:+$why; }the marked capsule was staged again"
[[ $OUT == *"   System Firmware  1.2.4  Done"* ]] || why="${why:+$why; }no Done line"
[[ ! -e $MARKER ]] || why="${why:+$why; }the marker is still on the ESP"
note "second pass, version changed: Done, not staged again, marker removed, the task completes" "$(join_why "$why" "$(no_reboot_completes)")"

# 21b. A release with zeros in front of a section. LVFS names a ThinkPad P53 BIOS
# 0.2.01, and the computer reports 0.2.1 after the restart (fos#319). $1 is the
# VersionFormat, $2 what the computer reports, $3 the expected result line.
zeros_case() {
    local why=""
    reset
    host_windows
    setcod
    jq --arg f "$1" '.Devices |= map(if .Plugin == "uefi_capsule" then .Version = "0.2.0" | .VersionFormat = $f | .Releases |= map(if .Version == "1.2.4" then .Version = "0.2.01" else . end) else . end)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
    run_fwu
    [[ $(cat "$MARKER" 2>/dev/null) == "$CAPSULE_ID 0.2.01" ]] || why="the marker is '$(cat "$MARKER" 2>/dev/null)'"
    next_boot not
    echo "$CAPSULE_ID $2" >> "$SANDBOX/applied.list"
    run_fwu
    [[ $OUT == *"   System Firmware  $3"* ]] || why="${why:+$why; }the result is '$(grep "   System Firmware  " <<< "$OUT")'"
    note "second pass, release 0.2.01, $2 as $1: ${3##*  }" "$(join_why "$why" "$(no_reboot_completes)")"
}
zeros_case triplet 0.2.1 "0.2.1  Done"
zeros_case triplet 0.2.0 "0.2.0 -> 0.2.01  failed: the firmware did not apply the capsule"
zeros_case triplet 0.2.10 "0.2.10 -> 0.2.01  failed: the firmware did not apply the capsule"
zeros_case plain 0.2.1 "0.2.1 -> 0.2.01  failed: the firmware did not apply the capsule"

# 21c. The second pass with no metadata: fwupd shows the raw number, which proves
# nothing. The marker stays, and the next run with the metadata says Done.
reset
host_windows
setcod
run_fwu
rawfixture() {
    jq --arg v "$1" --arg f "$2" '.Devices |= map(if .Plugin == "uefi_capsule" then .Version = $v | .VersionFormat = $f else . end)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
}
next_boot not
rawfixture 16908292 number
mv "$SANDBOX/cache/firmware.xml.zst" "$SANDBOX/firmware.kept"
run_fwu
why=""
[[ $OUT == *"   System Firmware  16908292 -> 1.2.4  not confirmed: no metadata after the reboot, run the task again"* ]] || why="the result is '$(grep "   System Firmware  " <<< "$OUT")'"
[[ -e $MARKER ]] || why="${why:+$why; }the marker is gone"
next_boot not
rawfixture 1.2.4 triplet
mv "$SANDBOX/firmware.kept" "$SANDBOX/cache/firmware.xml.zst"
run_fwu
[[ $OUT == *"   System Firmware  1.2.4  Done"* && ! -e $MARKER ]] || why="${why:+$why; }the next run did not say Done and remove the marker"
note "second pass without metadata: not confirmed, the marker stays, and the next run says Done" "$(join_why "$why" "$(no_reboot_completes)")"

# 21d. The verdict of a device that needs no restart, with the same zeros.
why=""
for c in "0.2.1 0.2.01 triplet Done" "0.2.0 0.2.01 triplet failed" "0.2.1 0.2.01 plain failed" "0x10 0x010 hex failed" "0.2.1 0.2.01  failed"; do
    IFS=' ' read -r now target format want <<< "$c"
    [[ -n $want ]] || { want=$format; format=""; }
    jq -n --arg v "$now" --arg f "$format" '{Devices: [{DeviceId: "d", Version: $v, VersionFormat: $f}]}' > "$SANDBOX/one.json"
    got=$(bash -c '. "$1"; fwScanFile=$2; fwVerdict d "$3" ""' _ "$FWLIB" "$SANDBOX/one.json" "$target" 2>&1)
    [[ $got == "$want"* ]] || why="${why:+$why; }$now for $target ($format) gives '$got'"
done
note "verdict without a restart: the sections are compared as numbers, plain and hex as text" "$why"

# 22. The second pass, the capsule not applied: failed, not staged again,
# marker removed, the task completes.
reset
host_windows
setcod
run_fwu
next_boot not
run_fwu
why=""
[[ $(capsule_installs) -eq 0 ]] || why="the marked capsule was staged again"
[[ $OUT == *"   System Firmware  1.2.3 -> 1.2.4  failed: the firmware did not apply the capsule"* ]] || why="${why:+$why; }no failed line"
[[ ! -e $MARKER ]] || why="${why:+$why; }the marker is still on the ESP"
note "second pass, version unchanged: failed, not staged again, marker removed, the task completes" "$(join_why "$why" "$(no_reboot_completes)")"

# 23-27. Each doubt is a skip with its reason, never a reboot, and the other
# devices still install.
#    bitlocker: -FVE-FS- at byte 3 of the Windows partition
#    nocod:     the capsule's Summary lacks "(Updated via capsule-on-disk)"
#    twoesp:    a second disk with its own ESP
#    noesp:     a disk with no ESP
#    nomount:   the one ESP does not mount
for c in bitlocker nocod twoesp noesp nomount; do
    reset
    case $c in
        bitlocker) host_windows '-FVE-FS-'; setcod; want="skipped: this host has a BitLocker volume" ;;
        nocod) host_windows; want="skipped: the firmware does not take capsule updates from disk" ;;
        twoesp) host_windows; disk sdb; part sdb1 "$ESP_TYPE" 'MSDOS5.0'; setcod; want="skipped: more than one EFI system partition" ;;
        noesp) disk sda; part sda2 "$BASIC_TYPE" 'NTFS    '; setcod; want="skipped: no EFI system partition" ;;
        nomount) host_windows; setcod; FAKE_MOUNT_FAIL=sda1; want="skipped: the EFI system partition /dev/sda1 did not mount" ;;
    esac
    run_fwu
    why=""
    [[ $OUT == *"   System Firmware  1.2.3 -> 1.2.4  $want"* ]] || why="no '$want' line"
    [[ $(capsule_installs) -eq 0 ]] || why="${why:+$why; }the capsule was staged"
    [[ ! -e $MARKER ]] || why="${why:+$why; }a marker was written"
    [[ $c != bitlocker ]] || grep -qx /dev/sda2 "$SANDBOX/dd.calls" 2>/dev/null || why="${why:+$why; }dd did not read /dev/sda2"
    [[ $c != twoesp ]] || [[ ! -s $SANDBOX/mount.calls ]] || why="${why:+$why; }an ESP was mounted"
    note "capsule skipped ($c): the reason line, no reboot, the other devices still install" "$(join_why "$why" "$(others_installed)" "$(no_reboot_completes)")"
done

# 28. A capsule install that fails is not staged: no marker, no reboot.
reset
host_windows
setcod
FAKE_CAPSULE_RC=1
run_fwu
why=""
[[ $OUT == *"   System Firmware  1.2.3 -> 1.2.4  failed: failed to write capsule"* ]] || why="no failed line"
[[ ! -e $MARKER ]] || why="${why:+$why; }a marker was written"
note "a capsule install that fails: failed with its last line, no marker, no reboot" "$(join_why "$why" "$(no_reboot_completes)")"

# 29. The marker cannot be written (a file named EFI/fog is in the way): the
# task completes instead of rebooting, since a reboot without the marker would
# stage the capsule again.
reset
host_windows
setcod
mkdir -p "$SANDBOX/devs/sda1.fs/EFI"
echo "in the way" > "$SANDBOX/devs/sda1.fs/EFI/fog"
run_fwu
why=""
[[ $OUT == *"Writing the capsule marker... Failed"* ]] || why="the marker step did not fail"
[[ $OUT == *"   System Firmware  1.2.3 -> 1.2.4  staged, not checked: FOS could not write its marker"* ]] || why="${why:+$why; }no staged-not-checked line"
note "a marker that cannot be written: no reboot, the task completes" "$(join_why "$why" "$(no_reboot_completes)")"

# 30. A second pass stages nothing: a capsule device the marker does not name
# is skipped with its reason. The marker is removed and the task completes.
reset
host_windows
setcod
mkdir -p "$SANDBOX/devs/sda1.fs/EFI/fog"
printf '%s 9.9\n' 0123456789abcdef0123456789abcdef01234567 > "$MARKER"
run_fwu
why=""
[[ $(capsule_installs) -eq 0 ]] || why="a capsule was staged in a second pass"
[[ $OUT == *"   System Firmware  1.2.3 -> 1.2.4  skipped: this pass checks the capsules staged before the reboot; run the task again"* ]] || why="${why:+$why; }no second-pass skip line"
[[ ! -e $MARKER ]] || why="${why:+$why; }the marker is still on the ESP"
note "a second pass stages no capsule: the unmarked one is skipped, the task completes" "$(join_why "$why" "$(others_installed)" "$(no_reboot_completes)")"

# Phase 3 (fogproject#2457): flash only the releases that policy allows.
#
# The decision list is the fixture fwdecisions-sample.json (see its README):
# 2082b5e0 has 1.2.2 approved and 1.2.3 excluded, c0b2d2e4 has 1.2.2 approved.
# The cases give the System Firmware device (uefi_capsule) both GUIDs, version
# 1.2.1 and the releases 1.2.2 and 1.2.3, built from the captured 1.2.4 one. So
# 1.2.3 is excluded through one of the device's two GUIDs only.
DEC_SAMPLE="$HERE/fixtures/firmware-update/fwdecisions-sample.json"
GUID_A=2082b5e0-7a64-478a-b1b2-e3404fab6dad
GUID_B=c0b2d2e4-6f0a-4d3a-9b7e-0a4d8f1f3c11
approval_fixture() {
    local v
    jq --arg a "$GUID_A" --arg b "$GUID_B" '.Devices |= map(if .Plugin == "uefi_capsule" then
        .Version = "1.2.1" | .Guid = [$b, $a]
        | .Releases = [.Releases[0] as $r | ("1.2.2", "1.2.3") as $v | $r | .Version = $v | .Locations = ["https://r2.fwupd.org/lvfs-prod/SystemFirmware-\($v).cab"]]
        else . end)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
    for v in 1.2.2 1.2.3; do
        printf 'capsule cab %s' "$v" > "$SANDBOX/cache/SystemFirmware-$v.cab"
        setsha "$v" "$SANDBOX/cache/SystemFirmware-$v.cab"
    done
}
# What hostinfo.php sends and splitHostInfoReply keeps: $1 = fwapproval, $2 =
# fwdecisions (already base64). The file is the only place FOS reads them.
hinfo() {
    printf "export fwapproval='%s'\nexport fwdecisions='%s'\n" "$1" "$2" > "$SANDBOX/tmp/hinfo.continue"
}
DEC_B64=$(base64 -w0 < "$DEC_SAMPLE")
cabs_fetched() { grep -o 'file=[^&]*&sha256' "$SANDBOX/curl.log" 2>/dev/null | sed -e 's/^file=//' -e 's/&sha256$//' | sort | tr '\n' ' '; }
staged_version() { cut -d' ' -f2 "$SANDBOX/staged.list" 2>/dev/null | tr '\n' ' '; }
# A Windows host with a capsule-on-disk BIOS and the approval fixture.
approval_host() {
    reset
    host_windows
    setcod
    approval_fixture
}

# 32. required: the newest approved release of each device. The capsule stages
# 1.2.2 (1.2.3 is excluded through one GUID, and newest). The NVMe and the MST
# hub have no approved release: skipped, no CAB asked for, nothing installed.
# The one post of the task is the offered releases; no result goes with it.
approval_host
hinfo required "$DEC_B64"
run_fwu
why=""
[[ $(staged_version) == "1.2.2 " ]] || why="staged versions are '$(staged_version)', want 1.2.2"
[[ $OUT == *" * KXG60ZNV512G NVMe KIOXIA 512GB: skipped: no approved release"* ]] || why="${why:+$why; }no NVMe console line"
[[ $OUT == *" * VMM5331: skipped: no approved release"* ]] || why="${why:+$why; }no MST console line"
[[ $OUT == *"   KXG60ZNV512G NVMe KIOXIA 512GB  AGGA4102  skipped: no approved release"* ]] || why="${why:+$why; }no NVMe result line"
[[ $(installed_ids | sort | tr '\n' ' ') == "$CAPSULE_ID " ]] || why="${why:+$why; }installs are '$(installed_ids | tr '\n' ' ')'"
[[ $(cabs_fetched) == "SystemFirmware-1.2.2.cab " ]] || why="${why:+$why; }CABs fetched are '$(cabs_fetched)'"
[[ $(offerposts) -eq 1 && $(fwposts) -eq 1 ]] || why="${why:+$why; }$(offerposts) offer posts, $(fwposts) end posts"
note "required: the newest approved release is staged; a device with none is skipped with 'no approved release'" "$why"

# 33. off: nothing needs approval, but the excluded 1.2.3 is never picked.
approval_host
hinfo off "$DEC_B64"
run_fwu
why=""
[[ $(staged_version) == "1.2.2 " ]] || why="staged versions are '$(staged_version)', want 1.2.2"
[[ $(installed_ids | grep -vx "$CAPSULE_ID" | sort | tr '\n' ' ') == "$(printf '%s\n' "$NVME_ID" "$MST_ID" | sort | tr '\n' ' ')" ]] || why="${why:+$why; }NVMe and MST were not both installed"
[[ $OUT != *"no approved release"* ]] || why="${why:+$why; }an off run skipped for approval"
note "off: every offered release, except that an excluded one is skipped (1.2.2, not 1.2.3)" "$why"

# 34. An excluded release is never flashed, in either setting: every release of
# the device excluded gives no install and the stated reason.
EXC_ALL=$(jq -cn --arg a "$GUID_A" '[{guid: $a, version: "1.2.2", state: "excluded"}, {guid: $a, version: "1.2.3", state: "excluded"}]' | base64 -w0)
for mode in off required; do
    approval_host
    hinfo "$mode" "$EXC_ALL"
    run_fwu
    why=""
    [[ $(capsule_installs) -eq 0 && -z $(staged_version) ]] || why="a capsule was staged"
    [[ $OUT == *" * System Firmware: skipped: "* ]] || why="${why:+$why; }no skip line for the capsule device"
    ! rebooted || why="${why:+$why; }the host rebooted"
    note "an excluded release is never flashed ($mode, capsule included)" "$why"
done

# 35. required, and fwdecisions does not decode to a JSON array: nothing is
# flashed, no CAB is asked for, one console line says why, the task completes.
for bad in "" "not base64 !!" "$(printf '{"guid":"x"}' | base64 -w0)" "$(printf 'null' | base64 -w0)" "$(printf '[1' | base64 -w0)"; do
    approval_host
    hinfo required "$bad"
    run_fwu
    why=""
    [[ $(installs) -eq 0 ]] || why="$(installs) installs"
    [[ -z $(cabs_fetched) ]] || why="${why:+$why; }CABs were fetched: $(cabs_fetched)"
    [[ $(grep -c 'is not readable, so no firmware is flashed' <<< "$OUT") -eq 1 ]] || why="${why:+$why; }the console line did not print once"
    ! rebooted || why="${why:+$why; }the host rebooted"
    note "required and an unreadable decision list ('${bad:0:12}') flashes nothing" "$(join_why "$why" "$(no_reboot_completes)")"
done

# 36. No /tmp/hinfo.continue, or no fwapproval line (an older server): off, and
# an empty list. A fwapproval= kernel argument changes nothing.
approval_host
run_fwu
why=""
[[ $(staged_version) == "1.2.3 " ]] || why="staged versions are '$(staged_version)', want 1.2.3 (nothing is excluded)"
note "no hinfo.continue: off, the newest release is staged" "$why"
approval_host
KARG_FWAPPROVAL=required
run_fwu
why=""
[[ $(staged_version) == "1.2.3 " ]] || why="staged versions are '$(staged_version)', want 1.2.3"
[[ $OUT != *"no approved release"* ]] || why="${why:+$why; }the kernel argument turned approval on"
note "a fwapproval= kernel argument is ignored" "$why"
approval_host
printf "export hostname='x'\n" > "$SANDBOX/tmp/hinfo.continue"
KARG_FWAPPROVAL=required
run_fwu
why=""
[[ $(staged_version) == "1.2.3 " ]] || why="staged versions are '$(staged_version)', want 1.2.3"
note "a hinfo.continue with no fwapproval line (an older server) is off" "$why"

# 37. firmwareOfferPost: the post before the installs holds, per device, only the
# is-upgrade releases, each with Version, FogCab and FogSha256 and nothing
# else; a device with no Releases key gets none; both posts carry the token.
reset
TOKEN=$(printf 'c3%.0s' {1..32})
printf "export fogreporttoken='%s'\n" "$TOKEN" > "$SANDBOX/tmp/fogreport.vars"
run_fwu
off1=$(fwpostjson 1)
why=""
first_post=$(grep -n 'service/firmware.php' "$SANDBOX/curl.log" | head -1 | cut -d: -f1)
first_cab=$(grep -n 'file=[^&]*&sha256' "$SANDBOX/curl.log" | head -1 | cut -d: -f1)
[[ -n $first_post && -n $first_cab && $first_post -lt $first_cab ]] || why="the offered releases were not posted before the first CAB download"
[[ $(offerposts) -eq 1 && $(fwposts) -eq 1 ]] || why="${why:+$why; }$(offerposts) offer posts, $(fwposts) end posts"
relv() { jq -r --arg id "$1" '[.Devices[] | select(.DeviceId == $id) | .Releases[]?.Version] | sort | join(" ")' <<< "$off1"; }
[[ $(relv "$NVME_ID") == "AGGA4103 AGGA4104" ]] || why="${why:+$why; }NVMe releases are '$(relv "$NVME_ID")'"
[[ $(relv "$MST_ID") == "5.10.1 5.9.1" ]] || why="${why:+$why; }MST releases are '$(relv "$MST_ID")'"
[[ $(jq -c --arg id "$NVME_ID" '[.Devices[] | select(.DeviceId == $id) | .Releases[] | keys] | unique' <<< "$off1") == '[["FogCab","FogSha256","Version"]]' ]] || why="${why:+$why; }a release has keys other than FogCab, FogSha256 and Version"
[[ $(jq -r --arg id "$NVME_ID" '.Devices[] | select(.DeviceId == $id) | .Releases[] | select(.Version == "AGGA4104") | "\(.FogCab) \(.FogSha256)"' <<< "$off1") == "$NVME_CAB $(shaof AGGA4104)" ]] || why="${why:+$why; }FogCab and FogSha256 of AGGA4104 are wrong"
[[ $(jq -c --arg id "$DBX_ID" '[.Devices[] | select(.DeviceId == $id) | .Releases[].Version]' <<< "$off1") == '["20260901"]' ]] || why="${why:+$why; }the dbx device kept a release that is not an upgrade"
[[ $(jq -c '[.Devices[] | select(.Plugin == "thunderbolt") | .Releases]' <<< "$off1") == '[[]]' ]] || why="${why:+$why; }a device with no upgrade did not get an empty Releases"
[[ $(jq -c '[.Devices[] | select(.Plugin == "cpu") | .Releases]' <<< "$off1") == '[[]]' ]] || why="${why:+$why; }a device with no Releases key did not get an empty Releases"
[[ $(cat "$SANDBOX/fwpost.1") == *"&fogreporttoken=$TOKEN" && $(cat "$SANDBOX/fwpost.2") == *"&fogreporttoken=$TOKEN" ]] || why="${why:+$why; }the two posts do not both carry the report token"
[[ $(jq '[.Devices[] | select(has("Releases"))] | length' <<< "$(fwpostjson 2)") -eq 0 ]] || why="${why:+$why; }the end-of-task post carries Releases"
note "firmwareOfferPost sends only Version, FogCab and FogSha256 of is-upgrade releases, before the installs; firmwareScanPost still sends no Releases" "$why"

# 38. A server that answers 403 (no valid token): both posts print the line, the
# installs still run, and the task completes.
reset
FAKE_FW_CODE=403
run_fwu
why=""
[[ $(grep -c 'The server did not record the firmware inventory: HTTP 403' <<< "$OUT") -eq 2 ]] || why="the line printed $(grep -c 'The server did not record the firmware inventory' <<< "$OUT") times"
[[ $OUT == *"   KXG60ZNV512G NVMe KIOXIA 512GB  AGGA4102 -> AGGA4104  Done"* ]] || why="${why:+$why; }no NVMe Done line"
completed || why="${why:+$why; }the task did not complete"
note "a 403 on both posts prints the not-recorded line twice and the task completes" "$why"

# 39. Both passes post the offered releases, and a run with no metadata posts
# none (the server then leaves the offer rows alone).
reset
host_windows
setcod
mkdir -p "$SANDBOX/devs/sda1.fs/EFI/fog"
printf '%s 1.2.4\n' "$CAPSULE_ID" > "$MARKER"
run_fwu
why=""
[[ $(offerposts) -eq 1 && $(fwposts) -eq 1 ]] || why="the second pass sent $(offerposts) offer posts and $(fwposts) end posts"
note "the second pass posts the offered releases too" "$why"
reset
NOJCAT=1
run_fwu
why=""
[[ $(offerposts) -eq 0 ]] || why="releases were posted with no metadata"
note "no metadata, no offered-release post" "$why"

# 39a. The metadata loaded but no device has a Releases key (nothing left to
# offer), or the value is not an array: every device still carries Releases [],
# so the server replaces the host's offer rows with none instead of keeping
# stale ones.
reset
jq '.Devices |= map(del(.Releases)) | .Devices[3].Releases = "none"' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
run_fwu
none1=$(fwpostjson 1)
why=""
[[ $(offerposts) -eq 1 ]] || why="$(offerposts) offer posts"
[[ $(jq '.Devices | length' <<< "$none1") -gt 0 && $(jq '[.Devices[] | select(.Releases == [])] | length' <<< "$none1") == $(jq '.Devices | length' <<< "$none1") ]] || why="${why:+$why; }a device in the post does not carry Releases []"
note "metadata loaded, no device has Releases: every device is posted with Releases [] so the offer rows are replaced" "$why"

# 40. fog.fwdbx still picks with fwPickRelease and knows nothing of approval, and
# fwPickRelease is still in fwupd-funcs.sh.
why=""
grep -q 'fwPickRelease ' "$OVERLAY/bin/fog.fwdbx" || why="fog.fwdbx does not call fwPickRelease"
grep -qE 'fwPickApprovedRelease|fwLoadApproval|fwapproval' "$OVERLAY/bin/fog.fwdbx" && why="${why:+$why; }fog.fwdbx mentions approval"
grep -q '^fwPickRelease() {' "$REPO_LIB/fwupd-funcs.sh" || why="${why:+$why; }fwPickRelease is gone"
grep -q 'fwPickApprovedRelease "\$id"' "$FWLIB" || why="${why:+$why; }fwRunUpdates does not call fwPickApprovedRelease"
note "fog.fwdbx and fwPickRelease are unchanged; fwRunUpdates (fog.fwupdate) picks with fwPickApprovedRelease" "$why"

# 41. A ##@WAIT reply is a hold (fogproject#2457): the task waits without a
# limit, prints the message without the prefix and the wait, and starts when
# the server answers ##@GO. 12 holds is past the 10-try limit of any other
# reply. An error reply 11 times still fails the task.
reset
FAKE_CHECKIN_N=12 FAKE_CHECKIN_BODY="##@WAIT 2 firmware updates are running; the limit is 2"
run_fwu
why=""
[[ $(grep -c 'Pre_Stage1.php' "$SANDBOX/curl.log") -eq 13 ]] || why="$(grep -c 'Pre_Stage1.php' "$SANDBOX/curl.log") check-ins, want 13"
[[ $(grep -c ' \* 2 firmware updates are running; the limit is 2 (waiting' <<< "$OUT") -eq 12 ]] || why="${why:+$why; }the hold line printed $(grep -c 'the limit is 2 (waiting' <<< "$OUT") times, want 12"
[[ $OUT == *"(waiting 30 s)"* && $OUT != *"##@WAIT"* ]] || why="${why:+$why; }the wait time or the prefix is wrong"
[[ $(installs) -gt 0 ]] || why="${why:+$why; }the task never reached the update step"
completed || why="${why:+$why; }the task did not complete"
note "a ##@WAIT reply is waited out without a limit and the task then updates" "$why"
reset
FAKE_CHECKIN_N=11 FAKE_CHECKIN_BODY="No open slots"
run_fwu
why=""
[[ $(grep -c 'Pre_Stage1.php' "$SANDBOX/curl.log") -eq 11 ]] || why="$(grep -c 'Pre_Stage1.php' "$SANDBOX/curl.log") check-ins, want 11"
[[ $OUT == *"Could not checkin"* ]] || why="${why:+$why; }no Could not checkin error"
[[ $(installs) -eq 0 ]] || why="${why:+$why; }the task updated after a failed check-in"
note "any other reply still fails the check-in after 10 tries" "$why"

# 42. The storage node for the CABs (fogproject#2874, slice 5c). The server's
# hostinfo reply carries fwcacheurl and fwcachepin; FOS reads them only from
# /tmp/hinfo.continue (never the environment), takes only CABs from the node,
# checks each against the SHA-256 from the signed metadata, and falls back to
# the FOG server once per CAB. The URL and pin fixtures are the ones the
# fogproject suite uses (tests/firmware-cache-node-offer.test.php).
NODE_URL4='https://10.0.0.5/fog/service/firmware-cache.php'
NODE_URL6='https://[fd00::5]/fog/service/firmware-cache.php'
NODE_PIN="$(printf 'Ab+/%.0s' {1..10})AbC="
# hnode <url> <pin>: the two lines hostinfo.php sends, as FOS keeps them (one
# shell-quoted token each, as escapeshellarg writes it). "-" leaves a line out.
hnode() {
    local q="'" rep="'\\''"
    : > "$SANDBOX/tmp/hinfo.continue"
    [[ $1 == - ]] || printf "export fwcacheurl='%s'\n" "${1//$q/$rep}" >> "$SANDBOX/tmp/hinfo.continue"
    [[ $2 == - ]] || printf "export fwcachepin='%s'\n" "${2//$q/$rep}" >> "$SANDBOX/tmp/hinfo.continue"
}
# The node holds the right bytes for the NVMe and MST CABs.
node_cabs() {
    cp "$SANDBOX/cache/$NVME_CAB" "$SANDBOX/cache/$MST_CAB" "$SANDBOX/nodecache/"
}
node_reqs() { local n; n=$(grep -c '^https://' "$SANDBOX/curl.log" 2>/dev/null); echo "${n:-0}"; }
node_cab_reqs() { local n; n=$(grep -c '^https://.*file=[^&]*\.cab&sha256=' "$SANDBOX/curl.log" 2>/dev/null); echo "${n:-0}"; }
main_cab_reqs() { local n; n=$(grep -c '^http://fog\.example/.*file=[^&]*\.cab&sha256=' "$SANDBOX/curl.log" 2>/dev/null); echo "${n:-0}"; }
fallback_lines() { grep -c '^ \* Storage node: ' <<< "$OUT"; }
# The one line for an offer that fails validation: $1 = fwcacheurl or fwcachepin
# (the one named), "any" counts both. It never carries the pin's value.
ignored_lines() {
    if [[ $1 == any ]]; then
        grep -c '^ \* Storage node offer ignored: fwcache\(url\|pin\) is not valid; using the FOG server$' <<< "$OUT"
    else
        grep -c "^ \* Storage node offer ignored: $1 is not valid; using the FOG server\$" <<< "$OUT"
    fi
}
# Both CABs installed, whichever source gave them.
both_installed() {
    [[ $(installed_ids | sort | tr '\n' ' ') == "$(printf '%s\n' "$NVME_ID" "$MST_ID" | sort | tr '\n' ' ')" ]] || echo "installs are '$(installed_ids | tr '\n' ' ')'"
}

# 42a. A valid node (IPv4, then IPv6): both CABs come from the node with the
# main server's query, the success line names the node, the call is pinned,
# waits 10 seconds and has no -L, and no metadata file is asked of the node.
for u in "$NODE_URL4" "$NODE_URL6"; do
    reset
    hnode "$u" "$NODE_PIN"
    node_cabs
    run_fwu
    host=${u#https://}; host=${host%%/*}
    why=""
    grep -qxF "$u?mac=02%3A00%3A00%3A00%3A0E%3A11&file=$NVME_CAB&sha256=$(shaof AGGA4104) " "$SANDBOX/curl.log" || why="no NVMe CAB request to the node with the main server's query"
    [[ $(node_cab_reqs) -eq 2 && $(main_cab_reqs) -eq 0 ]] || why="${why:+$why; }$(node_cab_reqs) node CAB requests and $(main_cab_reqs) main ones, want 2 and 0"
    [[ $OUT == *" * Firmware files from storage node $host"* ]] || why="${why:+$why; }no success line for $host"
    [[ $(fallback_lines) -eq 0 ]] || why="${why:+$why; }a fallback line printed"
    grep -qF -- "-k --pinnedpubkey sha256//$NODE_PIN -s --connect-timeout 10 " "$SANDBOX/node.args" || why="${why:+$why; }the node call is not pinned with a 10 s connect timeout: $(head -1 "$SANDBOX/node.args" 2>/dev/null | cut -c1-120)"
    grep -qE -- ' -[A-Za-z]*L|--location' "$SANDBOX/node.args" && why="${why:+$why; }the node call follows redirects"
    # The metadata comes from the FOG server and never from the node.
    grep -q '^https://.*firmware\.xml\.zst' "$SANDBOX/curl.log" && why="${why:+$why; }metadata was asked of the node"
    grep -qxF "$cache&file=firmware.xml.zst " "$SANDBOX/curl.log" || why="${why:+$why; }the metadata did not come from the FOG server"
    [[ $(ignored_lines any) -eq 0 ]] || why="${why:+$why; }the ignored-offer line printed for a valid offer"
    note "a valid storage node ($host): CABs from the node, pinned, 10 s, no -L, metadata from the FOG server, success line" "$(join_why "$why" "$(both_installed)" "$(scans_posts_completes)")"
done

# 42b. The metadata is the FOG server's alone: with the main server's metadata
# missing, a node that holds both metadata files is not asked and the task
# stops with today's reason line.
reset
hnode "$NODE_URL4" "$NODE_PIN"
node_cabs
cp "$FIX/firmware.xml.zst" "$FIX/firmware.xml.zst.jcat" "$SANDBOX/nodecache/"
rm -f "$SANDBOX/cache/firmware.xml.zst"
run_fwu
why=""
[[ $(node_reqs) -eq 0 ]] || why="the node was asked $(node_reqs) times"
[[ $OUT == *" * No firmware updates: HTTP 404 from service/firmware-cache.php for firmware.xml.zst"* ]] || why="${why:+$why; }no 404 reason line"
note "metadata the FOG server lacks is never taken from the node" "$(join_why "$why" "$(nothing_installed)" "$(scans_posts_completes)")"

# 42c. Who asks: the kernel line and the environment cannot name a node.
reset
KARG_FWCACHEURL=$NODE_URL4 KARG_FWCACHEPIN=$NODE_PIN
node_cabs
run_fwu
why=""
[[ $(node_reqs) -eq 0 ]] || why="the node was asked $(node_reqs) times for a kernel argument"
[[ $(main_cab_reqs) -eq 2 ]] || why="${why:+$why; }$(main_cab_reqs) main CAB requests, want 2"
[[ $(ignored_lines any) -eq 0 ]] || why="${why:+$why; }the ignored-offer line printed for no offer"
note "fwcacheurl and fwcachepin from the environment only: no node request, no line" "$(join_why "$why" "$(both_installed)")"
# The file wins over an environment that names another node and pin.
reset
KARG_FWCACHEURL='https://10.0.0.99/fog/service/firmware-cache.php' KARG_FWCACHEPIN=$(printf 'Z%.0s' {1..43})=
hnode "$NODE_URL4" "$NODE_PIN"
node_cabs
run_fwu
why=""
grep -q '10\.0\.0\.99' "$SANDBOX/curl.log" "$SANDBOX/node.args" 2>/dev/null && why="the environment's node was used"
[[ $(node_cab_reqs) -eq 2 ]] || why="${why:+$why; }$(node_cab_reqs) node CAB requests, want 2"
grep -qF -- "sha256//$NODE_PIN " "$SANDBOX/node.args" || why="${why:+$why; }the node call did not use the file's pin"
note "environment against hinfo.continue: the file's node and pin win" "$(join_why "$why" "$(both_installed)")"
# A hinfo.continue with no node lines (an older server), or only one of them,
# does not let the environment fill the gap: both names are unset before the
# file is read.
for file in "export hostname='x'" "export fwcacheurl='$NODE_URL4'" "export fwcachepin='$NODE_PIN'"; do
    reset
    KARG_FWCACHEURL=$NODE_URL4 KARG_FWCACHEPIN=$NODE_PIN
    printf '%s\n' "$file" > "$SANDBOX/tmp/hinfo.continue"
    node_cabs
    run_fwu
    why=""
    [[ $(node_reqs) -eq 0 ]] || why="the node was asked $(node_reqs) times"
    [[ $(main_cab_reqs) -eq 2 ]] || why="${why:+$why; }$(main_cab_reqs) main CAB requests, want 2"
    # No node lines at all (an older server) stays silent; a lone line is an offer that fails.
    want=1; [[ $file == "export hostname="* ]] && want=0
    [[ $(ignored_lines any) -eq $want ]] || why="${why:+$why; }the ignored-offer line printed $(ignored_lines any) times, want $want"
    note "environment names fill no gap in hinfo.continue ('${file:0:24}')" "$(join_why "$why" "$(both_installed)")"
done

# 42d. Two at once: a URL without a pin, or a pin without a URL, is no node.
for pair in "$NODE_URL4|-" "-|$NODE_PIN" "$NODE_URL4|"; do
    reset
    hnode "${pair%%|*}" "${pair#*|}"
    node_cabs
    run_fwu
    why=""
    [[ $(node_reqs) -eq 0 ]] || why="the node was asked $(node_reqs) times"
    [[ $(main_cab_reqs) -eq 2 && $(fallback_lines) -eq 0 ]] || why="${why:+$why; }$(main_cab_reqs) main CAB requests and $(fallback_lines) fallback lines, want 2 and 0"
    [[ $(ignored_lines any) -eq 1 ]] || why="${why:+$why; }the ignored-offer line printed $(ignored_lines any) times, want once"
    note "one of fwcacheurl and fwcachepin alone ('${pair:0:20}') is no node" "$(join_why "$why" "$(both_installed)")"
done
# The node serves wrong bytes for one CAB, the main server the right ones: the
# NVMe CAB falls back once, the MST CAB still comes from the node.
reset
hnode "$NODE_URL4" "$NODE_PIN"
node_cabs
printf 'tampered bytes' > "$SANDBOX/nodecache/$NVME_CAB"
run_fwu
why=""
[[ $(fallback_lines) -eq 1 && $OUT == *" * Storage node: $NVME_CAB does not match the SHA-256 in the signed metadata; using the FOG server"* ]] || why="$(fallback_lines) fallback lines, want the one hash line"
[[ $(main_cab_reqs) -eq 1 && $(node_cab_reqs) -eq 2 ]] || why="${why:+$why; }$(main_cab_reqs) main and $(node_cab_reqs) node CAB requests, want 1 and 2"
[[ $OUT == *" * Firmware files from storage node 10.0.0.5"* ]] || why="${why:+$why; }no success line for the MST CAB"
[[ $OUT == *"AGGA4102 -> AGGA4104  Done"* ]] || why="${why:+$why; }the NVMe was not installed from the FOG server"
note "node bytes that do not hash to the signed SHA-256: one fallback line, the FOG server's CAB is installed" "$(join_why "$why" "$(both_installed)" "$(scans_posts_completes)")"
# Wrong in both places: nothing installs for that device, as without a node.
reset
hnode "$NODE_URL4" "$NODE_PIN"
node_cabs
printf 'tampered bytes' > "$SANDBOX/nodecache/$NVME_CAB"
printf 'tampered bytes' > "$SANDBOX/cache/$NVME_CAB"
run_fwu
why=""
[[ $(fallback_lines) -eq 1 && $(grep -c " \* $NVME_CAB does not match the SHA-256 in the signed metadata\$" <<< "$OUT") -eq 1 ]] || why="$(fallback_lines) fallback lines or no main mismatch line"
installed_ids | grep -qx "$NVME_ID" && why="${why:+$why; }the NVMe was installed"
[[ ! -e $SANDBOX/tmp/fog-lvfs/$NVME_CAB ]] || why="${why:+$why; }the CAB was kept"
note "wrong bytes on the node and on the FOG server: not installed, as without a node" "$(join_why "$why" "$(scans_posts_completes)")"

# 42e. Errors: every way the node fails falls back once, with the reason.
for c in rc7 rc28 rc90 http404 http500 empty; do
    reset
    hnode "$NODE_URL4" "$NODE_PIN"
    node_cabs
    case $c in
        rc7) FAKE_NODE_RC=7; want="could not download $NVME_CAB (curl exit 7)" ;;
        rc28) FAKE_NODE_RC=28; want="could not download $NVME_CAB (curl exit 28)" ;;
        rc90) FAKE_NODE_RC=90; want="could not download $NVME_CAB (curl exit 90)" ;;
        http404) rm -f "$SANDBOX/nodecache/$NVME_CAB"; want="HTTP 404 for $NVME_CAB" ;;
        http500) FAKE_NODE_CODE=500; want="HTTP 500 for $NVME_CAB" ;;
        empty) : > "$SANDBOX/nodecache/$NVME_CAB"; want="$NVME_CAB does not match the SHA-256 in the signed metadata" ;;
    esac
    run_fwu
    why=""
    [[ $OUT == *" * Storage node: $want; using the FOG server"* ]] || why="no fallback line '$want'"
    [[ $(main_cab_reqs) -ge 1 ]] || why="${why:+$why; }the FOG server was not asked"
    [[ $OUT == *"AGGA4102 -> AGGA4104  Done"* ]] || why="${why:+$why; }the NVMe was not installed from the FOG server"
    note "the node fails ($c): the CAB falls back to the FOG server with one line" "$(join_why "$why" "$(both_installed)" "$(scans_posts_completes)")"
done

# 42f. Edge: a value that is not well formed is ignored, with no request to
# it. The bad URLs: another scheme, a ".." or "." segment, a query, a
# fragment, a user, a quote, a space, a newline with a second URL, another
# file name, a bare host, an empty host.
BAD_URLS=(
    'http://10.0.0.5/fog/service/firmware-cache.php'
    'https://10.0.0.5/fog/../service/firmware-cache.php'
    'https://10.0.0.5/fog/./service/firmware-cache.php'
    'https://10.0.0.5/fog/service/firmware-cache.php?x=1'
    'https://10.0.0.5/fog/service/firmware-cache.php#x'
    'https://user@10.0.0.5/fog/service/firmware-cache.php'
    "https://10.0.0.5/fo'g/service/firmware-cache.php"
    'https://10.0.0.5/fo g/service/firmware-cache.php'
    $'https://10.0.0.5/fog/service/firmware-cache.php\nhttps://evil.example/service/firmware-cache.php'
    'https://10.0.0.5/fog/service/other.php'
    'https://10.0.0.5/'
    'https:///fog/service/firmware-cache.php'
    'https://[fd00::5/fog/service/firmware-cache.php'
)
i=0
for bad in "${BAD_URLS[@]}"; do
    i=$((i + 1))
    reset
    hnode "$bad" "$NODE_PIN"
    node_cabs
    run_fwu
    why=""
    [[ $(node_reqs) -eq 0 ]] || why="the node was asked $(node_reqs) times"
    [[ $(main_cab_reqs) -eq 2 && $(fallback_lines) -eq 0 ]] || why="${why:+$why; }$(main_cab_reqs) main CAB requests and $(fallback_lines) fallback lines, want 2 and 0"
    [[ $(ignored_lines fwcacheurl) -eq 1 && $(ignored_lines any) -eq 1 ]] || why="${why:+$why; }the ignored-offer line printed $(ignored_lines any) times, want once for fwcacheurl"
    note "a bad fwcacheurl is ignored (#$i: $(tr '\n' '~' <<< "${bad:0:40}"))" "$(join_why "$why" "$(both_installed)")"
done
# The bad pins: too short, too long, no "=", the URL-safe alphabet, a second
# "=", a space, a newline, and empty.
BAD_PINS=(
    "$(printf 'A%.0s' {1..42})="
    "$(printf 'A%.0s' {1..44})="
    "$(printf 'A%.0s' {1..43})"
    "$(printf 'A%.0s' {1..41})-_="
    "$(printf 'A%.0s' {1..42})=="
    "$(printf 'A%.0s' {1..21}) $(printf 'A%.0s' {1..21})="
    "$(printf 'A%.0s' {1..21})"$'\n'"$(printf 'A%.0s' {1..21})="
    ""
)
i=0
for bad in "${BAD_PINS[@]}"; do
    i=$((i + 1))
    reset
    hnode "$NODE_URL4" "$bad"
    node_cabs
    run_fwu
    why=""
    [[ $(node_reqs) -eq 0 ]] || why="the node was asked $(node_reqs) times"
    [[ $(main_cab_reqs) -eq 2 && $(fallback_lines) -eq 0 ]] || why="${why:+$why; }$(main_cab_reqs) main CAB requests and $(fallback_lines) fallback lines, want 2 and 0"
    [[ $(ignored_lines fwcachepin) -eq 1 && $(ignored_lines any) -eq 1 ]] || why="${why:+$why; }the ignored-offer line printed $(ignored_lines any) times, want once for fwcachepin"
    [[ $OUT == *"$bad"* && -n $bad ]] && why="${why:+$why; }the pin value was printed"
    note "a bad fwcachepin is ignored (#$i)" "$(join_why "$why" "$(both_installed)")"
done

# 31. No case ever passed --force to fwupdtool: it relaxes fwupd's own checks
# (src/fu-tool.c:4504-4510, "Force the action by relaxing some runtime checks").
why=""
[[ -s $SANDBOX/fwupdtool.all ]] || why="no fwupdtool call was recorded"
grep -q -- '--force' "$SANDBOX/fwupdtool.all" 2>/dev/null && why="--force was passed: $(grep -- '--force' "$SANDBOX/fwupdtool.all" | head -1)"
note "no fwupdtool call in any case passes --force" "$why"

# Drive the actual post-verification write path with a server and fwupd
# double. A denial, HTTP transport, or lost response may not call fwupd.
maintenanceWrite() (
    . "$FWLIB"
    local response="$1"
    export fwmaintenance=update
    fwRecoveryProtocol=1
    fwGrantAsked="${3-}"
    fogtoken=$(printf 'a%.0s' {1..64})
    web="$2"
    mac=02:00:00:00:00:01
    lvfs="$SANDBOX/tmp"
    cab="$lvfs/fixture.cab"
    : > "$cab"
    urlEncode() { printf '%s' "$1"; }
    firmwareMaintenanceProof() { printf '&fogtoken=%s' "$fogtoken"; }
    dots() { :; }
    debugPause() { :; }
    fog.curl() {
        printf '%s\n' "$*" > "$SANDBOX/maintenance-args"
        cat > "$SANDBOX/maintenance-form"
        printf '%s' "$response"
        [[ $response != lost ]]
    }
    timeout() {
        touch "$SANDBOX/maintenance-installed"
        echo 'installed'
    }
    rm -f "$SANDBOX"/maintenance-{installed,args,form}
    fwInstall "$cab" "$(printf 'c%.0s' {1..40})" "$(printf 'b%.0s' {1..64})" '2.1' >/dev/null
    printf '%s' "$fwGrantAsked" > "$SANDBOX/maintenance-asked"
)
maintenanceWrite 404 'https://fog.example/fog/'
why=""
[[ ! -e $SANDBOX/maintenance-installed ]] || why="fwupd ran after a denial"
grep -q 'action=grant&file=fixture.cab&sha256=[b]*&version=2.1&device=[c]*&fogtoken=' "$SANDBOX/maintenance-form" || why="wrong grant request"
grep -q '^--strict --proto =https -s --data-binary @- ' "$SANDBOX/maintenance-args" || why="the grant did not use strict TLS"
note 'temporary install refuses an explicit denial' "$why"
maintenanceWrite lost 'https://fog.example/fog/'
why=""
[[ ! -e $SANDBOX/maintenance-installed ]] || why="fwupd ran after a failed request"
note 'temporary install refuses a lost grant response' "$why"
maintenanceWrite 204 'http://fog.example/fog/'
why=""
[[ ! -e $SANDBOX/maintenance-installed && ! -e $SANDBOX/maintenance-args ]] || why="HTTP used for a grant"
note 'temporary install refuses an unauthenticated transport' "$why"
maintenanceWrite 204 'https://fog.example/fog/'
why=""
[[ -e $SANDBOX/maintenance-installed ]] || why="the valid grant did not reach fwupd"
note 'temporary install uses native fwupd after a grant' "$why"
# Each line: the reply, the flag of the earlier requests of the run, the flag after it.
why=""
while read -r reply before after; do
    maintenanceWrite "$reply" 'https://fog.example/fog/' "${before#-}"
    [[ $(cat "$SANDBOX/maintenance-asked") == "${after#-}" ]] || why="${why:+$why; }reply $reply after '$before' does not give '$after'"
done <<'EOF'
404 - -
404 1 1
204 - 1
lost - 1
500 - 1
EOF
note 'only a refused request, with no other one before it, leaves the task without a possible grant' "$why"

reset
run_fwu verify
why=""
[[ $(installs) -eq 0 ]] || why="verification called fwupd install"
[[ $(grep -c 'get-devices' "$SANDBOX/fwupdtool.calls") -eq 1 ]] || why="verification did not scan exactly once"
grep -q 'fogtoken=.*&maintenance_status=readback' "$SANDBOX/fwpost.1" || why="verification omitted its proof or status"
# The fixture has devices with no version. The server refuses a report with one.
[[ $(fwpostjson 1 | jq -c '[(.Devices | length > 0), any(.Devices[]; (.Version // "") == "" or has("Releases"))]') == '[true,false]' ]] || why="the readback holds a device with no version, or releases"
grep -qE 'Pre_Stage1|firmware-cache|Post_Wipe' "$SANDBOX/curl.log" && why="verification entered the update path"
note 'a temporary verification boot only scans and submits its scoped readback' "$why"

reset
FAKE_FW_CODE=422
if run_fwu verify; then why="a rejected report was treated as complete"; else why=""; fi
[[ $(installs) -eq 0 ]] || why="verification called fwupd install after a denial"
grep -q 'Post_Wipe' "$SANDBOX/curl.log" && why="the task checked out without readback"
note 'a rejected verification report leaves the server attempt open' "$why"

# The file that tells S99fog that the task is not complete (deploy-screen.sh).
reset
run_fwu verify; rc=$?
why=""
[[ $rc -eq 0 && ! -e $SANDBOX/tmp/fog.unfinished ]] || why="exit $rc, or S99fog is told that the task is open"
note 'a check boot that ends its task keeps the usual last line' "$why"
for fault in FAKE_FW_CODE=422 FAKE_FW_CODE=503 FAKE_SCAN_RC=1; do
    reset
    declare "$fault"
    run_fwu verify; rc=$?
    why=""
    [[ $rc -eq 1 && -e $SANDBOX/tmp/fog.unfinished ]] || why="exit $rc, or S99fog is not told that the task is open"
    note "a check boot without an accepted readback ($fault) does not end as complete" "$why"
done

# A whole temporary update, with one approved NVMe release.
maintenance_update() {
    reset
    FAKE_DECISIONS=$(printf '[{"guid":"5a21c608-0000-5000-8000-0728360b5361","version":"AGGA4104","state":"approved"}]' | base64 -w0)
}
# The proof is only in a request body, and each request with one is strict.
proof_is_safe() {
    grep -q 'dddddddd' "$SANDBOX/curl.args" && echo "the proof is in the arguments of curl"
    # The probe of fog.curl asks for the web address alone, with no proof.
    grep 'service/' "$SANDBOX/curl.args" | grep -v -- '--proto =https' | grep -q . && echo "a request can leave HTTPS"
    grep 'service/' "$SANDBOX/curl.args" | grep -qE -- '(^| )(-[a-zA-Z]*L[a-zA-Z]*|--location|-k)( |$)' && echo "a request follows redirects or skips the certificate"
}
maintenance_update
run_fwu update; rc=$?
why=""
[[ $(installed_ids) == "$NVME_ID" ]] || why="installs are '$(installed_ids | tr '\n' ' ')', want the approved NVMe"
[[ $(grep -c 'action=grant' "$SANDBOX/curl.log") -eq 1 ]] || why="${why:+$why; }not one grant request"
grep -q 'maintenance_status=readback' "$SANDBOX"/fwpost.* || why="${why:+$why; }no readback after the write"
completed && why="${why:+$why; }the task checked out after a write"
[[ $rc -eq 0 ]] || why="${why:+$why; }exit $rc"
note 'a temporary update asks for a grant, installs, sends the readback and does not check out' "$(join_why "$why" "$(proof_is_safe)")"

maintenance_update
FAKE_GRANT=404 FAKE_FW_CODE=409
run_fwu update
why=""
[[ $(installs) -eq 0 ]] || why="fwupd ran without a grant"
completed || why="${why:+$why; }the task did not check out after the server said that nothing was granted"
note 'a temporary update with no grant writes nothing and checks out' "$(join_why "$why" "$(proof_is_safe)")"

for code in 409 422; do
    maintenance_update
    FAKE_FW_CODE=$code
    run_fwu update; rc=$?
    why=""
    [[ $(installs) -eq 1 ]] || why="$(installs) installs, want 1"
    completed && why="${why:+$why; }the task checked out"
    [[ $rc -ne 0 ]] || why="${why:+$why; }exit 0"
    note "a temporary update whose readback gets $code after a write does not check out" "$why"
done

# The guard: no HTTPS. The error report must not carry the proof out either.
maintenance_update
run_fwu update http://fog.example/fog/
why=""
[[ $(installs) -eq 0 ]] || why="fwupd ran over HTTP"
[[ $OUT == *"need the server's secure connection"* ]] || why="${why:+$why; }no reason on the screen"
grep -qE 'Pre_Stage1|firmware-cache|firmware\.php' "$SANDBOX/curl.log" && why="${why:+$why; }the task went on"
note 'a temporary update over HTTP stops, and the proof does not leave' "$(join_why "$why" "$(proof_is_safe)")"

# NVRAM delivery (ADR-0027). Two test keys: fog signs what the server serves,
# other does not belong to this server.
NVGUID=8be4df61-93ca-11d2-aa0d-00e098032b8c
NVVENDOR=0abba7dc-e516-4167-bbf5-4d9d1c739416
EFIVARS="$SANDBOX/efi/efivars"
ESP="$SANDBOX/devs/sda1.fs"
CAPSULE_GUID=6f9d591d-0000-5000-8000-d3c5f2400476
mkdir -p "$SANDBOX/pki" "$SANDBOX/served" "$SANDBOX/dmi"
for key in fog other; do
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=$key/" -keyout "$SANDBOX/pki/$key.key" \
        -out "$SANDBOX/pki/$key.pem" 2>/dev/null
    openssl x509 -in "$SANDBOX/pki/$key.pem" -outform DER -out "$SANDBOX/pki/$key.der"
    [[ -s $SANDBOX/pki/$key.der ]] || { echo "ERROR: could not build the test keys" >&2; exit 2; }
done
le() { local n=$1 v=$2; while ((n--)); do printf "\\x$(printf %02x $((v & 255)))"; v=$((v >> 8)); done; }
zeros() { head -c "$1" /dev/zero; }
# A server whose key comes from a CA signs with the leaf and serves the CA as
# MOK.der. The two certificates have the extensions that the FOG installer sets.
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=ca/ -addext basicConstraints=critical,CA:TRUE,pathlen:0 \
    -keyout "$SANDBOX/pki/ca.key" -out "$SANDBOX/pki/ca.pem" 2>/dev/null
openssl x509 -in "$SANDBOX/pki/ca.pem" -outform DER -out "$SANDBOX/pki/ca.der"
openssl req -newkey rsa:2048 -nodes -subj /CN=leaf/ -keyout "$SANDBOX/pki/leaf.key" -out "$SANDBOX/pki/leaf.csr" 2>/dev/null
openssl x509 -req -in "$SANDBOX/pki/leaf.csr" -CA "$SANDBOX/pki/ca.pem" -CAkey "$SANDBOX/pki/ca.key" -set_serial 2 -days 30 \
    -extfile <(printf 'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=codeSigning\n') -out "$SANDBOX/pki/leaf.pem" 2>/dev/null
openssl x509 -in "$SANDBOX/pki/leaf.pem" -outform DER -out "$SANDBOX/pki/leaf.der"
# mkhelper <out> [key...]: a PE32+ image of 1024 bytes with one section. sbsign,
# the tool of the FOG installer, adds one signature for each key.
mkhelper() {
    local out="$1" key chain
    shift
    {
        printf 'MZ'; zeros 58; le 4 64
        printf 'PE\0\0'; le 2 0x8664; le 2 1; zeros 12; le 2 240; le 2 0x22
        # Code size, entry point, alignments, image and header size, subsystem.
        le 2 0x20b; zeros 2; le 4 512; zeros 8; le 4 4096; zeros 12; le 4 4096; le 4 512; zeros 16
        le 4 8192; le 4 512; zeros 4; le 2 10; zeros 38; le 4 16; zeros 128
        printf '.text\0\0\0'; le 4 512; le 4 4096; le 4 512; le 4 512; zeros 12; le 4 0x60000020
        zeros 144; zeros 512
    } > "$out"
    for key in "$@"; do
        chain=()
        [[ $key != leaf ]] || chain=(--addcert "$SANDBOX/pki/ca.pem")
        sbsign --key "$SANDBOX/pki/$key.key" --cert "$SANDBOX/pki/$key.pem" "${chain[@]}" --output "$out.new" "$out" > /dev/null 2>&1 &&
            mv "$out.new" "$out" || { echo "ERROR: sbsign could not sign the test helper with the key $key" >&2; exit 2; }
    done
}
mkhelper "$SANDBOX/pki/helper.efi" fog

# A host whose BIOS takes only NVRAM capsules, with enforcing Secure Boot, the
# FOG key in db, and one boot entry of the installed system.
nvram_host() {
    reset
    host_windows
    printf 'installed boot files' > "$ESP/EFI/Boot/bootx64.efi"
    jq '.Devices |= map(if .Plugin == "uefi_capsule" then .Summary = "UEFI System Resource Table device (updated via NVRAM)" else . end)' \
        "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
    FAKE_DECISIONS=$(printf '[{"guid":"%s","version":"1.2.4","state":"approved"}]' "$CAPSULE_GUID" | base64 -w0)
    FAKE_NVRAM_TASK=42
    rm -rf "$SANDBOX/efi" "$SANDBOX"/served/* "$SANDBOX"/dmi/*
    mkdir -p "$EFIVARS"
    echo 64 > "$SANDBOX/efi/fw_platform_size"
    printf '\6\0\0\0\0' > "$EFIVARS/SetupMode-$NVGUID"
    printf '\6\0\0\0\1' > "$EFIVARS/SecureBoot-$NVGUID"
    { printf '\47\0\0\0'; cat "$SANDBOX/pki/fog.der"; } > "$EFIVARS/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    printf '\7\0\0\0\1\0' > "$EFIVARS/BootOrder-$NVGUID"
    printf 'installed system' > "$EFIVARS/Boot0001-$NVGUID"
    cp "$SANDBOX/pki/helper.efi" "$SANDBOX/served/fwupdx64.efi"
    cp "$SANDBOX/pki/fog.der" "$SANDBOX/served/MOK.der"
    printf 'signed shim' > "$SANDBOX/served/snponly-shimx64.efi"
    printf 'LENOVO\n' > "$SANDBOX/dmi/sys_vendor"
    printf '11T3005SGE\n' > "$SANDBOX/dmi/product_name"
    printf 'ThinkCentre M70q Gen 3\n' > "$SANDBOX/dmi/product_version"
    printf 'M43KT33A\n' > "$SANDBOX/dmi/bios_version"
    nvram_before
}
# What must stay as it is: the names and the content of all EFI variables, and
# of all files on the ESP.
nvram_state() { (cd "$SANDBOX" && find efi/efivars devs/sda1.fs -type f -exec sha256sum {} + 2>/dev/null | sort -k2); }
nvram_before() { NVBEFORE=$(nvram_state); }
nvram_unchanged() { [[ $(nvram_state) == "$NVBEFORE" ]] || echo "the EFI variables or the ESP changed"; }
SCOPE=$(printf 'https://fog.example/fog/|02:00:00:00:0e:11|42' | sha256sum | cut -d' ' -f1)
grants() { grep -c 'action=grant' "$SANDBOX/curl.log"; }
# The task log on the server: the text= of each line that FOS sent there.
tasklog() { grep 'service/taskerror.php' "$SANDBOX/curl.args"; }
CAPSULE_LINE="   System Firmware  1.2.3 -> 1.2.4  "
# The checkout says that the update was refused, after the task log has the
# reason, and the screen does not say that the task is complete.
refused_checkout() {
    local n=${1:-1} why=""
    [[ $(grep -c 'service/Post_Wipe.php .*&fogtoken=d*&unwritten=refused$' "$SANDBOX/curl.log") -eq $n && $(grep -c 'Post_Wipe' "$SANDBOX/curl.log") -eq $n ]] || why="not $n checkouts with unwritten=refused"
    grep -E 'text=This computer was not updated|Post_Wipe' "$SANDBOX/curl.args" | head -n 1 | grep 'text=' > /dev/null || why="${why:+$why; }the checkout came before the reason"
    [[ $OUT == *" * This computer was not updated."* && $OUT != *"Task Complete"* ]] || why="${why:+$why; }the screen has the wrong end line"
    echo "$why"
}
# The capsule was left out for reason $1, before a write grant.
nvram_skipped() {
    local why=""
    [[ $OUT == *"${CAPSULE_LINE}skipped: "*"$1"* ]] || why="no 'skipped: $1'"
    [[ $(grants) -eq 0 ]] || why="${why:+$why; }$(grants) grants, want 0"
    [[ $(tasklog) == *"type=warning --data-urlencode text=This computer was not updated. No firmware was written:"*"System Firmware 1.2.3 -> 1.2.4: skipped: "*"$1"* ]] || why="${why:+$why; }the task log does not say that nothing was updated, and why"
    [[ ! -e $SANDBOX/nvram.log ]] || why="${why:+$why; }fwupd staged a capsule"
    [[ ! -e $SANDBOX/reboot.calls ]] || why="${why:+$why; }the host rebooted for a capsule"
    join_why "$why" "$(nvram_unchanged)" "$(refused_checkout)"
}

nvram_host
run_fwu update; rc=$?
why=""
[[ $OUT == *"${CAPSULE_LINE}staged: "* ]] || why="the capsule was not staged"
[[ $(cat "$SANDBOX/nvram.log" 2>/dev/null) == "stage direct=1 grants=1" ]] || why="${why:+$why; }staging was '$(cat "$SANDBOX/nvram.log" 2>/dev/null)'"
grep -q "action=grant&file=$CAPSULE_CAB&.*&device=$CAPSULE_ID&delivery=nvram&nvramScopeHash=$SCOPE&" "$SANDBOX/curl.log" || why="${why:+$why; }no grant request with the folder hash"
[[ -s $ESP/EFI/fog-fwupd/$SCOPE/fwupdx64.efi && ! -e $ESP/EFI/fog-fwupd/$SCOPE/shimx64.efi ]] || why="${why:+$why; }wrong files on the ESP"
[[ $(od -An -tx1 "$EFIVARS/BootOrder-$NVGUID" | tr -d ' \n') == 070000000100 ]] || why="${why:+$why; }BootOrder changed"
[[ $rc -eq 0 && -e $SANDBOX/reboot.calls ]] || why="${why:+$why; }exit $rc, or no reboot"
completed && why="${why:+$why; }the task checked out"
note 'NVRAM: a capsule is staged after one grant, with a one-time boot entry and the same BootOrder' "$(join_why "$why" "$(proof_is_safe)")"

# The command and the environment of the staging that passed on real computers.
# The check before the grant differs from it in three things only.
nvram_call() {
    paste -d' ' <(grep "fwupdtool install .*$CAPSULE_ID" "$SANDBOX/timeout.calls") "$SANDBOX/nvram.calls" | sed -n "$1p" | sed "s#$SANDBOX/tmp/#/tmp/#g; s#\(/nvram\.\|/state\.\)[A-Za-z0-9]\{8\}#\1X#g; s#  *# #g; s# \$##"
}
STAGE_CALL="fwupdtool install /tmp/fog-lvfs/$CAPSULE_CAB $CAPSULE_ID --no-safety-check --no-reboot-check FWUPD_EFIAPPDIR=/tmp/fog-lvfs/nvram.X FWUPD_FOS_BOOTNEXT_TESTED=1"
STAGE_ENV="FWUPD_FOS_DIRECT_DB=1 FWUPD_FOS_ONESHOT=https://fog.example/fog/|02:00:00:00:0e:11|42 FWUPD_UEFI_ESP_PATH=/tmp/esp"
why=""
[[ $(nvram_call 2) == "1800 $STAGE_CALL $STAGE_ENV" ]] || why="staging was '$(nvram_call 2)'"
[[ $(nvram_call 1) == "300 $STAGE_CALL FWUPD_FOS_CHECK_ONLY=1 $STAGE_ENV STATE_DIRECTORY=/tmp/fog-lvfs/state.X" ]] || why="${why:+$why; }the check was '$(nvram_call 1)'"
[[ $(wc -l < "$SANDBOX/nvram.calls") -eq 2 ]] || why="${why:+$why; }not two calls"
note 'NVRAM: the staging command and its environment are the ones that passed on real computers' "$why"

# The check boot, with the values that Core puts on the kernel line. It runs
# twice: the reply to the first readback can be lost.
rm -f "$EFIVARS/BootNext-$NVGUID"
next_boot applied
NVTASK=42 NVHASH=$SCOPE
run_fwu verify; rc=$?
why=""
[[ $rc -eq 0 && $(fwpostjson 1 | jq -r --arg id "$CAPSULE_ID" '.Devices[] | select(.DeviceId == $id) | .Version') == 1.2.4 ]] || why="exit $rc, or no readback with the new version"
[[ ! -e $SANDBOX/tmp/fog.unfinished ]] || why="${why:+$why; }S99fog is told that the task is open"
[[ $(installs) -eq 0 && $(grants) -eq 0 ]] || why="${why:+$why; }the check boot asked for a write"
note 'NVRAM: the check boot removes all that the task wrote, and sends the new version' "$(join_why "$why" "$(nvram_unchanged)")"
next_boot applied
run_fwu verify; rc=$?
why=""
[[ $rc -eq 0 && $(grep -c 'maintenance_status=readback' "$SANDBOX"/fwpost.1) -eq 1 && $(installs) -eq 0 ]] || why="exit $rc, $(installs) installs, or no readback"
note 'NVRAM: a replayed check boot sends the version again and writes nothing' "$(join_why "$why" "$(nvram_unchanged)")"

nvram_host
rm "$EFIVARS/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
FAKE_MOK=1
run_fwu update
why=""
[[ $(cat "$SANDBOX/nvram.log" 2>/dev/null) == "stage direct=0 grants=1" ]] || why="staging was '$(cat "$SANDBOX/nvram.log" 2>/dev/null)'"
[[ $(cat "$ESP/EFI/fog-fwupd/$SCOPE/shimx64.efi" 2>/dev/null) == 'signed shim' ]] || why="${why:+$why; }no shim on the ESP"
note 'NVRAM: a key that is only in the MOK list starts the helper through the shim' "$why"

# A second capsule device with an approved release, and a third with none. The
# task holds one NVRAM capsule, and each device gets its own line.
nvram_host
jq --arg id "$CAPSULE_ID" '(.Devices[] | select(.DeviceId == $id)) as $d | .Devices += [
        ($d | .DeviceId = "1111111111111111111111111111111111111111" | .Name = "Second Capsule"),
        ($d | .DeviceId = "2222222222222222222222222222222222222222" | .Name = "Third Capsule" | del(.Releases))]' \
    "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
run_fwu update
why=""
[[ $OUT == *"${CAPSULE_LINE}staged: "* ]] || why="the first capsule was not staged"
[[ $OUT == *"   Second Capsule  1.2.3 -> 1.2.4  skipped: one maintenance task stages one capsule. Run a new task for this device after this one"* ]] || why="${why:+$why; }no reason for the second device"
[[ $OUT == *"   Third Capsule  1.2.3  No updates"* ]] || why="${why:+$why; }no line for the third device"
[[ $(tasklog) == *"text=Not every firmware update of this computer was done:"*"Second Capsule 1.2.3 -> 1.2.4: skipped: "* ]] || why="${why:+$why; }the task log does not name the second device"
[[ $(grants) -eq 1 && $(wc -l < "$SANDBOX/nvram.log") -eq 1 ]] || why="${why:+$why; }more than one grant or capsule"
note 'NVRAM: the devices after the staged capsule each get a reason' "$why"

# The NVMe disk goes first and uses the grant, so the capsule has to wait.
nvram_host
FAKE_DECISIONS=$(printf '[{"guid":"%s","version":"1.2.4","state":"approved"},{"guid":"5a21c608-0000-5000-8000-0728360b5361","version":"AGGA4104","state":"approved"}]' "$CAPSULE_GUID" | base64 -w0)
run_fwu update
why=""
[[ $(installed_ids) == "$NVME_ID" && $(grants) -eq 1 ]] || why="not only the NVMe disk was written, or $(grants) grants"
[[ $OUT == *"${CAPSULE_LINE}skipped: this task already wrote other firmware. Run a new task for this device after this one"* ]] || why="${why:+$why; }no reason for the capsule"
note 'NVRAM: a capsule after another write of the task gets its reason' "$(join_why "$why" "$(nvram_unchanged)")"

# Helpers that a FOG server can serve. $1 is the name, $2 the certificate that
# it serves as MOK.der, and the rest are the keys that signed the helper.
nvram_signed() {
    local name="$1" anchor="$2" why=""
    shift 2
    nvram_host
    cp "$SANDBOX/pki/$anchor.der" "$SANDBOX/served/MOK.der"
    { printf '\47\0\0\0'; cat "$SANDBOX/pki/$anchor.der"; } > "$EFIVARS/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    mkhelper "$SANDBOX/served/fwupdx64.efi" "$@"
    run_fwu update
    [[ $OUT == *"${CAPSULE_LINE}staged: "* && $(grants) -eq 1 ]] || why="the capsule was not staged after one grant"
    note "NVRAM: a helper $name is accepted" "$why"
}
nvram_signed 'that the leaf of the CA in MOK.der signed' ca leaf
nvram_signed 'that a key signed whose certificate is in MOK.der without its CA' leaf leaf
nvram_signed 'with two signatures, the second by the server,' fog other fog
nvram_signed 'with two signatures, the first by the server,' fog fog other

# Refused before a grant. Each line: the name, the reason, the change.
nvram_refuse() {
    local name="$1" reason="$2"
    nvram_host
    # The server has no grant to verify.
    FAKE_FW_CODE=409
    eval "$3"
    nvram_before
    run_fwu update
    note "NVRAM: $name: skipped before a grant" "$(nvram_skipped "$reason")"
}
nvram_refuse 'a server that does not offer it' 'the server did not advertise NVRAM maintenance' 'FAKE_NVRAM_TASK=""'
nvram_refuse '32-bit firmware' 'requires x64 UEFI and enforcing Secure Boot' 'echo 32 > "$SANDBOX/efi/fw_platform_size"'
nvram_refuse 'Secure Boot off' 'requires x64 UEFI and enforcing Secure Boot' 'printf "\6\0\0\0\0" > "$EFIVARS/SecureBoot-$NVGUID"'
nvram_refuse 'a fwupd without the FOS patch' 'lacks scoped NVRAM staging' 'FAKE_NO_SCOPE=1'
nvram_refuse 'a fwupd that cannot check without a write' 'lacks scoped NVRAM staging' 'FAKE_NO_CHECK=1'
nvram_refuse 'a model whose BootNext has not been tested' 'BootNext has not been tested for this device' 'FAKE_MODIFY_BOOTORDER=1; echo M43KT99A > "$SANDBOX/dmi/bios_version"'
nvram_refuse 'no BootOrder' 'this computer has no boot order' 'rm "$EFIVARS/BootOrder-$NVGUID"'
nvram_refuse 'no helper on the server' 'could not be fetched' 'rm "$SANDBOX/served/fwupdx64.efi"'
nvram_refuse 'a helper with no signature' 'is not signed by' 'mkhelper "$SANDBOX/served/fwupdx64.efi"'
nvram_refuse 'a helper that another key signed' 'is not signed by' 'mkhelper "$SANDBOX/served/fwupdx64.efi" other'
nvram_refuse 'a helper that changed after it was signed' 'is not signed by' 'printf X | dd of="$SANDBOX/served/fwupdx64.efi" bs=1 seek=600 conv=notrunc 2>/dev/null'
nvram_refuse 'a helper from another CA' 'is not signed by' 'mkhelper "$SANDBOX/served/fwupdx64.efi" leaf'
nvram_refuse 'a helper that is no program' 'is not signed by' 'echo "<html>" > "$SANDBOX/served/fwupdx64.efi"'
nvram_refuse 'a key that this computer does not trust' 'absent from firmware db and MOK' 'rm "$EFIVARS"/db-*'
nvram_refuse 'a foreign BootNext' 'Restart this computer once and try again' 'printf "\7\0\0\0\1\0" > "$EFIVARS/BootNext-$NVGUID"'
nvram_refuse 'the folder of this task is already there' "the folder EFI/fog-fwupd/$SCOPE of this task is already on the EFI system partition. Delete the folder, or cancel the task and make a new one" 'mkdir -p "$ESP/EFI/fog-fwupd/$SCOPE"; echo x > "$ESP/EFI/fog-fwupd/$SCOPE/fwupdx64.efi"'
# A folder in place of the variable: it is there, and od cannot read it.
nvram_refuse 'an EFI variable that is not readable' "FOS could not read the EFI variable Boot0005-$NVGUID" 'mkdir "$EFIVARS/Boot0005-$NVGUID"'
[[ $(tasklog) == *"text=FOS could not read the EFI variable Boot0005-$NVGUID. Restart this computer and try again."* ]] && why="" || why="not in the task log"
note 'NVRAM: an EFI variable that is not readable: the task log says to restart' "$why"
nvram_refuse 'two ESPs' 'more than one EFI system partition' 'part sdb1 "$ESP_TYPE" "MSDOS5.0"'
nvram_refuse 'a BitLocker volume' 'this host has a BitLocker volume' 'part sda3 "$BASIC_TYPE" "-FVE-FS-"'

nvram_host
FAKE_MODIFY_BOOTORDER=1
run_fwu update
why=""
[[ $OUT == *"${CAPSULE_LINE}staged: "* && $(grants) -eq 1 ]] || why="the capsule was not staged after one grant"
[[ $(ls -A "$SANDBOX/tmp/fog-lvfs" 2>/dev/null) != *state.* ]] || why="${why:+$why; }the folder of the check is still there"
note 'NVRAM: a model whose BootNext was tested passes the check and gets its capsule' "$why"

nvram_host
FAKE_GRANT=404 FAKE_FW_CODE=409
run_fwu update
why=""
[[ $(grants) -eq 1 && ! -e $SANDBOX/nvram.log ]] || why="$(grants) grants, or fwupd staged a capsule"
note 'NVRAM: a refused grant writes nothing' "$(join_why "$why" "$(nvram_unchanged)" "$(refused_checkout)")"

# The end of the task on the server. Each retry of the checkout says it again.
maintenance_update
FAKE_GRANT=404 FAKE_FW_CODE=409 FAKE_WIPE_N=2
run_fwu update
note 'a refused temporary update says so in each retry of the checkout' "$(refused_checkout 3)"
# plain_checkout <n>: n checkouts, and none says that an update was refused.
plain_checkout() {
    [[ $(grep -c 'Post_Wipe' "$SANDBOX/curl.log") -eq $1 ]] || echo "not $1 checkouts"
    grep -q 'unwritten' "$SANDBOX/curl.log" && echo "the checkout says that an update was refused"
    [[ $OUT != *"This computer was not updated"* ]] || echo "the screen says that nothing was updated"
}
maintenance_update
jq 'del(.Devices[].Releases)' "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"
FAKE_FW_CODE=409
run_fwu update
why=$(plain_checkout 1)
[[ $OUT == *" * Task Complete"* && $(tasklog) == "" ]] || why="${why:+$why; }no complete line, or a warning in the task log"
note 'a temporary update with nothing to update ends as complete' "$why"
maintenance_update
printf 'other bytes' > "$SANDBOX/cache/$NVME_CAB"
run_fwu
why=$(plain_checkout 1)
[[ $OUT == *"failed: "* && $OUT == *" * Task Complete"* ]] || why="${why:+$why; }no failed device, or no complete line"
note 'an ordinary firmware task with a failed device keeps its checkout' "$why"
maintenance_update
FAKE_FW_CODE=409 FAKE_AFTER=not
run_fwu update; rc=$?
why=$(plain_checkout 0)
[[ $rc -eq 1 && $(grants) -eq 1 ]] || why="${why:+$why; }exit $rc, $(grants) grants"
note 'a temporary update that used its grant does not check out as refused' "$why"

STAYS_OPEN="The maintenance task stays open. Start this computer from the network again, so FOG can check the firmware."
# No scan works, so the readback has nothing to send. Without a grant request
# the task ends as refused, and so it does after a refused request. After any
# other request it stays open: the server can have given the grant.
maintenance_update
FAKE_SCAN_RC=1
run_fwu update
why=$(refused_checkout)
[[ $(grants) -eq 0 && $OUT == *"Firmware readback unavailable: "* ]] || why="${why:+$why; }$(grants) grants, or the readback had a scan"
[[ $(tasklog) == *"No firmware updates: fwupdtool exited with status 1"* ]] || why="${why:+$why; }no reason in the task log"
[[ $OUT != *"$STAYS_OPEN"* && ! -e $SANDBOX/tmp/fog.unfinished ]] || why="${why:+$why; }it says that the task stays open"
note 'a temporary update whose scans all fail checks out as refused' "$why"
# The reason in the task log says if the server refused, or if no reply came.
for grant in 404 lost; do
    maintenance_update
    FAKE_GRANT=$grant FAKE_FW_CODE=409
    run_fwu update
    refused="the server did not authorize this firmware write"
    lost="FOS got no answer to its request to write this firmware"
    [[ $grant == 404 ]] && want=$refused not=$lost || want=$lost not=$refused
    why=""
    [[ $OUT == *"skipped: $want"* && $(tasklog) == *"skipped: $want"* ]] || why="no '$want' on the screen and in the task log"
    [[ $OUT != *"$not"* ]] || why="${why:+$why; }it says '$not'"
    note "a write grant with the reply '$grant' gets its own reason" "$why"
done
maintenance_update
FAKE_GRANT=404 FAKE_RESCAN_RC=1
run_fwu update
why=$(refused_checkout)
[[ $(grants) -eq 1 && $OUT == *"Firmware readback unavailable: "* ]] || why="${why:+$why; }$(grants) grants, or the readback had a scan"
[[ $OUT != *"$STAYS_OPEN"* && ! -e $SANDBOX/tmp/fog.unfinished ]] || why="${why:+$why; }it says that the task stays open"
note 'the last scan fails after the server refused the write: the task checks out as refused' "$why"
for grant in lost ""; do
    maintenance_update
    FAKE_GRANT=$grant FAKE_RESCAN_RC=1
    run_fwu update; rc=$?
    why=$(plain_checkout 0 | grep -v 'the screen says')
    [[ $rc -eq 1 && $(grants) -eq 1 && $OUT == *"Firmware readback unavailable: "* ]] || why="${why:+$why; }exit $rc, $(grants) grants, or the readback had a scan"
    [[ $OUT == *" * $STAYS_OPEN"* && $(tasklog) == *"type=warning --data-urlencode text=$STAYS_OPEN"* ]] || why="${why:+$why; }nobody is told to start the computer again"
    [[ -e $SANDBOX/tmp/fog.unfinished ]] || why="${why:+$why; }S99fog is not told that the task is open"
    note "the last scan fails after a grant request (reply ${grant:-204}): the task stays open" "$why"
done

nvram_host
FAKE_STAGE_CUT=foreign
run_fwu update; rc=$?
why=""
[[ $rc -eq 1 && $OUT == *"EFI recovery is required. The maintenance task stays open."* ]] || why="exit $rc, or no recovery line"
[[ -e $SANDBOX/tmp/fog.unfinished ]] || why="${why:+$why; }S99fog is not told that the task is open"
note 'NVRAM: a staging that cannot be removed again leaves the task open' "$why"

nvram_host
FAKE_STAGE_CUT=1
run_fwu update
why=""
[[ $OUT == *"${CAPSULE_LINE}failed: the write was cut"* ]] || why="no failure line with the reason"
[[ -s $SANDBOX/nvram.log && ! -e $SANDBOX/reboot.calls ]] || why="${why:+$why; }nothing was written, or the host rebooted"
note 'NVRAM: a staging that fails half-way is removed again' "$(join_why "$why" "$(nvram_unchanged)")"

# What an earlier task (number 41) left: its boot entry, its variable and its
# folder. That task can still wait for its check, so all of it stays.
nvram_leftovers() {
    nvram_host
    FAKE_NVRAM_TASK=41
    run_fwu update
    OLDHASH=$(printf 'https://fog.example/fog/|02:00:00:00:0e:11|41' | sha256sum | cut -d' ' -f1)
    mv "$EFIVARS/Boot0009-$NVGUID" "$EFIVARS/Boot0005-$NVGUID"
    rm -f "$EFIVARS/BootNext-$NVGUID" "$SANDBOX/curl.log" "$SANDBOX/curl.args" "$SANDBOX/nvram.log" "$SANDBOX/reboot.calls"
    FAKE_NVRAM_TASK=42 FAKE_FW_CODE=409
    nvram_before
}
# $1: a line of the task log that must be there.
tasklog_has() { [[ $(tasklog) == *"$1"* ]] || echo "not in the task log: $1"; }
nvram_leftovers
run_fwu update
var="fwupd-$CAPSULE_GUID-0-$NVVENDOR"
why=$(join_why "$(nvram_skipped "the EFI variable $var of an earlier FOG firmware task")" \
    "$(tasklog_has "Boot0005 (FOG Firmware Maintenance) is still on this computer.")" \
    "$(tasklog_has "that task can still wait for its check. Finish or cancel that task first. Then remove it as root in Linux: efibootmgr -b 0005 -B")" \
    "$(tasklog_has "chattr -i $EFIVARS/$var; rm $EFIVARS/$var")" \
    "$(tasklog_has "The folder EFI/fog-fwupd/$OLDHASH is still on the EFI system partition.")")
note 'NVRAM: the update variable of an earlier task stops a new one before a grant, and the log says how to clear it' "$why"

nvram_leftovers
rm "$EFIVARS/$var"
nvram_before
run_fwu update
why=$(join_why "$(tasklog_has "efibootmgr -b 0005 -B")" "$(tasklog_has "EFI/fog-fwupd/$OLDHASH")")
[[ $OUT == *"${CAPSULE_LINE}staged: "* ]] || why="${why:+$why; }the capsule was not staged"
grep -q "$(sha256sum < "$EFIVARS/Boot0005-$NVGUID" | cut -d' ' -f1)  efi/efivars/Boot0005-" <<< "$NVBEFORE" || why="${why:+$why; }the old boot entry changed"
[[ -s $ESP/EFI/fog-fwupd/$OLDHASH/fwupdx64.efi ]] || why="${why:+$why; }the old folder is gone"
note 'NVRAM: only an old boot entry and folder are named in the task log, and do not stop the update' "$why"

nvram_leftovers
printf '\7\0\0\0\5\0' > "$EFIVARS/BootNext-$NVGUID"
nvram_before
run_fwu update
note 'NVRAM: an earlier task whose one-time start is still set: restart first, and nothing changes' "$(nvram_skipped 'Restart this computer once and try again')"

# A boot entry with the same description and another path, or with the same path
# and another description, is not from a FOG firmware task.
nvram_leftovers
rm "$EFIVARS/$var"; rm -r "$ESP/EFI/fog-fwupd"
LC_ALL=C sed 's/M\x00a\x00i\x00n/P\x00a\x00i\x00n/' "$EFIVARS/Boot0005-$NVGUID" > "$EFIVARS/Boot0006-$NVGUID"
LC_ALL=C sed 's/f\x00o\x00g\x00-/f\x00o\x00x\x00-/' "$EFIVARS/Boot0005-$NVGUID" > "$EFIVARS/Boot0007-$NVGUID"
rm "$EFIVARS/Boot0005-$NVGUID"
run_fwu update
why=""
[[ $(tasklog) != *efibootmgr* ]] || why="another boot entry was named as a leftover"
[[ $OUT == *"${CAPSULE_LINE}staged: "* ]] || why="${why:+$why; }the capsule was not staged"
note 'NVRAM: a boot entry that only looks like one of FOG is not named' "$why"

# A check boot that cannot clean up says why, and what to do, on the screen and
# in the task log: the computer starts again right after it.
nvram_host
run_fwu update
next_boot applied
NVTASK=42 NVHASH=$SCOPE
part sdb1 "$ESP_TYPE" "MSDOS5.0"
run_fwu verify; rc=$?
why=""
for text in 'more than one EFI system partition (/dev/sda1 /dev/sdb1)' 'Remove other disks and USB sticks, and start this computer from the network again.' 'cancel the task in FOG.'; do
    [[ $OUT == *"$text"* ]] || why="${why:+$why; }not on the screen: $text"
    [[ $(tasklog) == *"$text"* ]] || why="${why:+$why; }not in the task log: $text"
done
[[ $rc -eq 1 && ! -e $SANDBOX/fwpost.1 ]] || why="${why:+$why; }exit $rc, or a readback was sent"
note 'NVRAM: a check boot with a second ESP stops, and says why and what to do' "$why"
why=""
[[ -e $SANDBOX/tmp/fog.unfinished ]] || why="S99fog is not told that the task is open"
note 'NVRAM: a check boot that cannot clean up does not end as complete' "$why"

registered_cases

# The cases above ran the scripts of the init, not a shell without them.
why=$(grep -E 'No such file or directory|command not found' "$SANDBOX/stderr.all" | sort | uniq -c | head -n 3)
grep -q -- '--force' "$SANDBOX/fwupdtool.all" && why="${why:+$why; }--force was passed"
note 'no case misses a script or a command, and none passes --force' "$why"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
exit 0
