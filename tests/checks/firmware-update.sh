#!/bin/bash
#
# Assertion harness for the Firmware Update task (fogproject#2457, phase 2).
#
#   tests/checks/firmware-update.sh      # run all cases, exit non-zero on any failure
#   tests/checks/firmware-update.sh -b   # also diff the overlay remotes against
#                                        # the ones fwupd built in fssource<arch>/
#
# Drives the whole of bin/fog.fwupdate with the real funcs.sh (so the real
# firmwareScanPost, callServer and fog.curl run). fwupdtool, jcat-tool,
# timeout, curl, usleep and dmidecode are doubles on PATH; jq, gzip, sort and
# sha256sum are the real ones. The script's /tmp and /etc/fwupd paths, and
# funcs.sh's, are rewritten into the sandbox.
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
#       from the -w string (tests/lib/curl-writeout.sh).
#
# Red-proof hook: FWUPDATE_SCRIPT points the cases at a modified copy of
# fog.fwupdate.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."
OVERLAY="$REPO/Buildroot/board/FOG/FOS/rootfs_overlay"
checkBuilt=""
[[ ${1:-} == -b ]] && checkBuilt=1
REPO_LIB="$OVERLAY/usr/share/fog/lib"
FWU="${FWUPDATE_SCRIPT:-$OVERLAY/bin/fog.fwupdate}"
. "$HERE/../lib/curl-writeout.sh"

[[ -f $REPO_LIB/funcs.sh && -f $FWU ]] || { echo "ERROR: cannot find funcs.sh or fog.fwupdate" >&2; exit 2; }

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT

FIX="$SANDBOX/fx"
mkdir -p "$FIX" "$SANDBOX/tmp" "$SANDBOX/etc/fwupd/remotes.d" "$SANDBOX/cache"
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
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs.sh#" \
    -e "s#^\. /bin/fog\.nonimgcomplete#. $SANDBOX/nonimgcomplete.sh#" \
    "$FWU" > "$SANDBOX/fog.fwupdate"
echo 'echo "COMPLETE" >> "$SANDBOX/complete.marker"' > "$SANDBOX/nonimgcomplete.sh"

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
    [[ $prev == -o ]] && out="$a"
    prev="$a"
    url="$a"
done
echo "$url $data" >> "$SANDBOX/curl.log"
body="##" code=200 file=""
case $url in
    *Pre_Stage1.php) body="##@GO" ;;
    *service/firmware.php) ;;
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

# fwupdtool: get-devices prints the fixture, with Releases only while fog.conf
# names a metadata file that exists, then the effect of each install so far.
# install records its arguments, where its stdin points, and the device and
# version in installed.list.
cat > "$FWBIN/fwupdtool" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/fwupdtool.calls"
case $1 in
    get-devices)
        [[ -n $FAKE_SCAN_RC ]] && { echo "Failed to load: scan broke" >&2; exit "$FAKE_SCAN_RC"; }
        [[ -n $FAKE_RESCAN_RC && -s $SANDBOX/installed.list ]] && { echo "Failed to load: rescan broke" >&2; exit "$FAKE_RESCAN_RC"; }
        meta=$(sed -n 's#^MetadataURI=file://##p' "$SANDBOX/etc/fwupd/remotes.d/fog.conf" 2>/dev/null)
        filter='.'
        [[ -n $meta && -f $meta ]] || filter='del(.Devices[].Releases)'
        installed=$(jq -Rn '[inputs | split(" ") | {key: .[0], value: .[1]}] | from_entries' < "$SANDBOX/installed.list" 2>/dev/null)
        # fwupd 2.0.4 printed this on stdout before the JSON in the lab boot.
        echo 'See https://github.com/fwupd/fwupd/wiki/PluginFlag:capsules-unsupported for more information.'
        jq --argjson inst "${installed:-{\}}" --arg after "${FAKE_AFTER:-done}" "$filter"' | .Devices |= map(
            if $inst[.DeviceId // ""] == null then .
            elif $after == "done" then .Version = $inst[.DeviceId]
            elif $after == "pending" then .UpdateState = 4
            else . end)' "$FIX/getdevices.json"
        ;;
    install)
        echo "stdin=$(readlink /proc/self/fd/0)" >> "$SANDBOX/fwupdtool.calls"
        version=$(jq -r --arg cab "${2##*/}" '[.Devices[].Releases[]? | select(any(.Locations[]?; endswith("/" + $cab))) | .Version][0]' "$FIX/getdevices.json")
        echo "$3 $version" >> "$SANDBOX/installed.list"
        echo "Writing…"
        echo "Successfully installed firmware"
        ;;
esac
exit 0
EOF
chmod +x "$FWBIN/fwupdtool"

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

reset() {
    rm -f "$SANDBOX"/curl.log "$SANDBOX"/fwupdtool.calls "$SANDBOX"/timeout.calls "$SANDBOX"/jcat.calls \
          "$SANDBOX"/installed.list "$SANDBOX"/complete.marker "$SANDBOX"/jcat.last \
          "$SANDBOX"/etc/fwupd/remotes.d/* "$SANDBOX"/cache/*
    rm -rf "$SANDBOX"/tmp/*
    cp "$FIXTURE_ORIG" "$FIX/getdevices.json"
    cp "$FIX/firmware.xml.zst" "$FIX/firmware.xml.zst.jcat" "$SANDBOX/cache/"
    printf 'nvme cab' > "$SANDBOX/cache/$NVME_CAB"
    printf 'mst cab' > "$SANDBOX/cache/$MST_CAB"
    setsha AGGA4104 "$SANDBOX/cache/$NVME_CAB"
    setsha 5.10.1 "$SANDBOX/cache/$MST_CAB"
    FAKE_AFTER=done FAKE_SCAN_RC="" FAKE_RESCAN_RC="" FAKE_INSTALL_TIMEOUT="" FAKE_JCAT_NOGNUTLS="" FAKE_JCAT_NOKEYS="" NOJCAT="" DEBUG_RUN=""
}

# run_fwu: runs the task with the doubles on PATH and the FOS variables a task
# has. OUT is its output. NOJCAT=1 leaves jcat-tool off PATH. DEBUG_RUN=yes
# sets isdebug, so every debugPause reads a line from stdin.
run_fwu() {
    OUT="$(
        set +u
        if [[ -n $NOJCAT ]]; then
            export PATH="$FWBIN:$STUBBIN:$PATH"
        else
            export PATH="$FWBIN:$JCATBIN:$STUBBIN:$PATH"
        fi
        export SANDBOX FIX GENUINE_SHA FAKE_AFTER FAKE_SCAN_RC FAKE_RESCAN_RC FAKE_INSTALL_TIMEOUT FAKE_JCAT_NOGNUTLS FAKE_JCAT_NOKEYS
        export web="http://fog.example/fog/" mac="02:00:00:00:0E:11" isdebug="$DEBUG_RUN"
        bash "$SANDBOX/fog.fwupdate" < /dev/null
    )" 2>&1
}

installs() { local n; n=$(grep -c '^install ' "$SANDBOX/fwupdtool.calls" 2>/dev/null); echo "${n:-0}"; }
installed_ids() { grep '^install ' "$SANDBOX/fwupdtool.calls" 2>/dev/null | cut -d' ' -f3; }
fwposts() { local n; n=$(grep -cF 'service/firmware.php' "$SANDBOX/curl.log" 2>/dev/null); echo "${n:-0}"; }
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

# 6. Capsule and dbx devices are skipped with the stated line, and never installed.
why=""
[[ $OUT == *"skipped: uefi_capsule is not part of this task"* ]] || why="no capsule skip line"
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
post_line=$(grep -n 'service/firmware.php' "$SANDBOX/curl.log" | cut -d: -f1)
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

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
exit 0
