#!/bin/bash
#
# Assertion harness for the Secure Boot dbx Update task (fogproject#2457
# phase 2b, fos#248).
#
#   tests/checks/firmware-dbx.sh      # run all cases, exit non-zero on any failure
#
# Drives the whole of bin/fog.fwdbx with the real funcs.sh and fwupd-funcs.sh
# (so the real firmwareScanPost, callServer and fog.curl run). The certificate
# checks use the host's real openssl against a test PKI made here: Root signs
# Inter, Inter signs Leaf, and Other and Unrelated are self-signed. The boot
# programs are minimal PE images built here (mkpe), whose security directory
# holds real PKCS#7 signatures made with that PKI.
#
# The doubles, and where each one comes from:
#
#   fwupdtool get-devices --json  prints fixtures/firmware-update/
#       getdevices.json (real fwupd 2.0.4 output, see that fixture's README),
#       with Releases only while fog.conf names a metadata file that exists.
#       After an install, the device shows the installed version.
#   fwupdtool install  records its arguments, its stdin and FWUPD_UEFI_ESP_PATH.
#   fwupdtool firmware-extract <cab> cab  is the command src/fu-tool.c:
#       4912-4918 registers:
#
#           "firmware-extract",
#           _("FILENAME [FIRMWARE-TYPE]"),
#           _("Extract a firmware blob to images"),
#           fu_util_firmware_extract);
#
#       It writes each file of the CAB into the current directory as
#       id-<name>.fw, as src/fu-tool.c:2957-2970 does for a CAB image
#       (fu-cab-firmware.c:470-476 sets the id to the file name and no
#       filename):
#
#           } else if (fu_firmware_get_id(img) != NULL) {
#               fn = g_strdup_printf("id-%s.fw", fu_firmware_get_id(img));
#
#       The CAB stand-in is a tar file; FOS never reads the CAB itself.
#   fwupdtool firmware-export <file> efi-signature-list  parses the real
#       bytes the way fwupd 2.0.4 does and prints the XML fwupd prints. The
#       uefi_dbx plugin registers the type (plugins/uefi-dbx/
#       fu-uefi-dbx-plugin.c:103), so its name is the GType's:
#
#           fu_plugin_add_firmware_gtype(plugin, NULL, FU_TYPE_EFI_SIGNATURE_LIST);
#
#       The type sets FU_FIRMWARE_FLAG_ALWAYS_SEARCH (fu-efi-signature-list.c:
#       279), so the parser searches byte by byte for the first SHA256 or X509
#       list GUID and records where it found it, which skips the
#       authentication header (libfwupdplugin/fu-firmware.c:1038-1044):
#
#           for (gsize offset_tmp = *offset; offset_tmp < streamsz; offset_tmp++) {
#               if (klass->validate(self, stream, offset_tmp, NULL)) {
#                   fu_firmware_set_offset(self, offset_tmp);
#
#       Every list from there to the end is parsed (fu-efi-signature-list.c:
#       200-208). A list of any other GUID is kind "unknown"
#       (fu-efi-signature-list.c:109-113):
#
#           if (g_strcmp0(sig_type, "c1c41626-504c-4092-aca9-41f936934328") == 0) {
#               sig_kind = FU_EFI_SIGNATURE_KIND_SHA256;
#           } else if (g_strcmp0(sig_type, "a5c059a1-94e4-4aa7-87b5-ab155c2bf072") == 0) {
#               sig_kind = FU_EFI_SIGNATURE_KIND_X509;
#
#       Each entry's data is the SignatureData after the owner GUID
#       (fu-efi-signature-list.c:73-86), printed in base64 with no size cap
#       (fu-firmware.c:2317-2327). The entry prints its kind, and a SHA256
#       entry also prints its data as hex (fu-efi-signature.c:34-42):
#
#           fu_xmlb_builder_insert_kv(bn, "kind", fu_efi_signature_kind_to_string(self->kind));
#           fu_xmlb_builder_insert_kv(bn, "owner", self->owner);
#           /* special case: this is *literally* a hash */
#           if (self->kind == FU_EFI_SIGNATURE_KIND_SHA256) {
#               ...
#                   fu_xmlb_builder_insert_kv(bn, "checksum", str);
#
#   fwupdtool firmware-export <file> pefile [--no-search]  prints
#       <authenticode_hash> as fu-pefile-firmware.c:46-51 does:
#
#           fu_xmlb_builder_insert_kv(bn, "authenticode_hash", priv->authenticode_hash);
#
#       The hash is a stand-in: the SHA-256 of the image from its "MZ" to the
#       end, not the Authenticode digest. FOS takes the value from fwupd and
#       compares it as text, so the test needs only that a listed hash
#       matches. Without --no-search it finds an "MZ" anywhere in the file, as
#       the search above does (fu-tool.c:5230-5231 sets
#       FWUPD_INSTALL_FLAG_NO_SEARCH only for --no-search). A file it cannot
#       parse gives an error and no hash; fwupd's own dbx check skips such a
#       file (plugins/uefi-dbx/fu-uefi-dbx-common.c:33-37):
#
#           checksum = fu_uefi_dbx_get_authenticode_hash(fn, &error_local);
#           if (checksum == NULL) {
#               g_debug("failed to get checksum for %s: %s", fn, error_local->message);
#               return TRUE;
#           }
#
#   Every fwupdtool call needs FWUPD_UEFI_ESP_PATH. Without it fwupd asks
#   udisks2 over D-Bus for the ESP (libfwupdplugin/fu-common-linux.c:32-35),
#   and FOS has no D-Bus:
#
#           connection = g_bus_get_sync(G_BUS_TYPE_SYSTEM, NULL, error);
#           if (connection == NULL) {
#               g_prefix_error(error, "failed to get system bus: ");
#
#   --force turns off fwupd's own check of the ESP before a dbx write
#   (src/fu-tool.c:5228-5229, plugins/uefi-dbx/fu-uefi-dbx-device.c:172):
#
#           if (force)
#               priv->flags |= FWUPD_INSTALL_FLAG_FORCE;
#           ...
#           if ((flags & FWUPD_INSTALL_FLAG_FORCE) == 0) {
#   jcat-tool verify  prints "PASSED pkcs7:" and exits 0 when the metadata is
#       the genuine file, else FAILED and exit 1. tests/checks/
#       firmware-update.sh covers the signature check in full.
#   curl  answers by URL: Pre_Stage1 sends the go, firmware.php sends ##,
#       firmware-cache.php serves $SANDBOX/cache/<file>, and
#       service/secureboot/<path> serves $SANDBOX/sb/<path>; anything else is a
#       404.
#   zstd -dcq  prints the file: the metadata stand-in is plain XML.
#   uname -m  prints $FAKE_ARCH (x86_64 by default).
#   lsblk, blkid, dd, mount, umount  model the host's disks in $SANDBOX/devs
#       (tests/lib/disk-doubles.sh). A mount copies the ESP's files in; a
#       read-only mount writes nothing back.
#
# Red-proof hooks: FWDBX_SCRIPT points the cases at a modified copy of
# fog.fwdbx, and FWUPD_FUNCS at a modified copy of fwupd-funcs.sh.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."
OVERLAY="$REPO/Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
DBX="${FWDBX_SCRIPT:-$OVERLAY/bin/fog.fwdbx}"
FWLIB="${FWUPD_FUNCS:-$REPO_LIB/fwupd-funcs.sh}"
. "$HERE/../lib/curl-writeout.sh"
. "$HERE/../lib/disk-doubles.sh"

[[ -f $REPO_LIB/funcs.sh && -f $DBX && -f $FWLIB ]] || { echo "ERROR: cannot find funcs.sh, fwupd-funcs.sh or fog.fwdbx" >&2; exit 2; }
for t in openssl base64 od tar; do
    command -v "$t" > /dev/null 2>&1 || { echo "ERROR: this test needs $t on the host" >&2; exit 2; }
done
REAL_DD=$(command -v dd)
REAL_UNAME=$(command -v uname)

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

FIX="$SANDBOX/fx"
PKI="$SANDBOX/pki"
mkdir -p "$FIX" "$PKI" "$SANDBOX/tmp" "$SANDBOX/etc/fwupd/remotes.d" "$SANDBOX/cache" "$SANDBOX/sb" "$SANDBOX/nodecache"
cp "$HERE"/fixtures/firmware-update/getdevices.json "$FIX/"

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
cp "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/ipv6-funcs.sh"
# The /tmp rule goes first: the sandbox itself lives under /tmp.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
# No screen. handleError ends the task; a refusal must never reach it, so here
# it leaves a marker and stops.
cat >> "$SANDBOX/funcs.sh" <<'EOF'
clearScreen() { :; }
displayBanner() { :; }
dots() { printf '%s... ' "$*"; }
handleError() { echo "HANDLEERROR: $1"; echo "$1" >> "$SANDBOX/handleerror.marker"; exit 1; }
EOF
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#/etc/fwupd/#$SANDBOX/etc/fwupd/#g" \
    "$FWLIB" > "$SANDBOX/fwupd-funcs.sh"
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#/etc/fwupd/#$SANDBOX/etc/fwupd/#g" \
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/fwupd-funcs\.sh#. $SANDBOX/fwupd-funcs.sh#" \
    -e "s#\. /bin/fog\.nonimgcomplete#. $SANDBOX/nonimgcomplete.sh#g" \
    "$DBX" > "$SANDBOX/fog.fwdbx"
echo 'echo "COMPLETE" >> "$SANDBOX/complete.marker"' > "$SANDBOX/nonimgcomplete.sh"

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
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
    [[ $prev == -o ]] && out="$a"
    prev="$a"
    url="$a"
done
echo "$url $data" >> "$SANDBOX/curl.log"
body="##" code=200 file=""
case $url in
    *Pre_Stage1.php) body="##@GO" ;;
    *service/firmware.php) ;;
    https://*service/firmware-cache.php*)
        # A storage node (the main server's URL is http://): its arguments are
        # kept in node.args, and it serves $SANDBOX/nodecache/<file> or 404.
        echo "$*" >> "$SANDBOX/node.args"
        name=${url##*file=}
        name=${name%%&*}
        name=$(printf '%b' "${name//%/\\x}")
        if [[ -f $SANDBOX/nodecache/$name ]]; then
            file="$SANDBOX/nodecache/$name"
        else
            body="Not Found" code=404
        fi ;;
    *service/firmware-cache.php*)
        name=${url##*file=}
        name=${name%%&*}
        name=$(printf '%b' "${name//%/\\x}")
        if [[ -f $SANDBOX/cache/$name ]]; then
            file="$SANDBOX/cache/$name"
        else
            body="Not Found" code=404
        fi ;;
    *service/secureboot/*)
        name=${url#*service/secureboot/}
        if [[ $name == MOK.der && -n $FAKE_MOK_CODE ]]; then
            body="Internal Server Error" code=$FAKE_MOK_CODE
        elif [[ -f $SANDBOX/sb/$name ]]; then
            file="$SANDBOX/sb/$name"
        else
            body="Not Found" code=404
        fi ;;
    *) body="Not Found" code=404 ;;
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

# fwupdtool (see the header).
cat > "$STUBBIN/fwupdtool" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/fwupdtool.calls"
# Every call of every case, never reset: the --force case reads it at the end.
echo "$*" >> "$SANDBOX/fwupdtool.all"
if [[ -n ${FWUPD_UEFI_ESP_PATH:-} && -d $FWUPD_UEFI_ESP_PATH ]]; then
    echo "$1 ESP=$FWUPD_UEFI_ESP_PATH" >> "$SANDBOX/fwupdtool.env"
else
    echo "$1 ESP=${FWUPD_UEFI_ESP_PATH-unset} (no such directory)" | tee -a "$SANDBOX/fwupdtool.envall" >> "$SANDBOX/fwupdtool.env"
fi
nosearch=""
for a in "$@"; do [[ $a == --no-search ]] && nosearch=1; done
hexof() { od -An -tx1 -v | tr -d ' \n'; }
case $1 in
    get-devices)
        meta=$(sed -n 's#^MetadataURI=file://##p' "$SANDBOX/etc/fwupd/remotes.d/fog.conf" 2>/dev/null)
        filter='.'
        [[ -n $meta && -f $meta ]] || filter='del(.Devices[].Releases)'
        installed=$(jq -Rn '[inputs | split(" ") | {key: .[0], value: .[1]}] | from_entries' < "$SANDBOX/installed.list" 2>/dev/null)
        jq --argjson inst "${installed:-{\}}" "$filter"' | .Devices |= map(if $inst[.DeviceId // ""] == null then . else .Version = $inst[.DeviceId] end)' "$FIX/getdevices.json"
        ;;
    install)
        echo "stdin=$(readlink /proc/self/fd/0)" >> "$SANDBOX/fwupdtool.calls"
        version=$(jq -r --arg cab "${2##*/}" '[.Devices[].Releases[]? | select(any(.Locations[]?; endswith("/" + $cab))) | .Version][0]' "$FIX/getdevices.json")
        echo "$3 $version" >> "$SANDBOX/installed.list"
        echo "Writing…"
        echo "Successfully installed firmware"
        ;;
    firmware-extract)
        # What the directory held before, for the case that checks it ran in
        # an empty one.
        { echo "cwd=$PWD"; ls -A; } > "$SANDBOX/extract.cwd"
        x=$(mktemp -d) || exit 1
        if ! tar -xf "$2" -C "$x" 2> /dev/null; then
            rm -rf "$x"
            echo "failed to parse file: invalid CAB" >&2
            exit 1
        fi
        for f in "$x"/*; do
            cp "$f" "./id-${f##*/}.fw"
            echo "Writing file: : id-${f##*/}.fw"
        done
        rm -rf "$x"
        ;;
    firmware-export)
        f=$2
        case $3 in
            efi-signature-list)
                parsed=$(od -An -tu1 -v "$f" | awk '
                    { for (i = 1; i <= NF; i++) b[n++] = $i }
                    function le32(o) { return b[o] + 256 * (b[o + 1] + 256 * (b[o + 2] + 256 * b[o + 3])) }
                    function raw(o,   s, i) { s = ""; for (i = 0; i < 16; i++) s = s sprintf("%02x", b[o + i]); return s }
                    function guid(o) {
                        return sprintf("%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
                            b[o + 3], b[o + 2], b[o + 1], b[o], b[o + 5], b[o + 4], b[o + 7], b[o + 6],
                            b[o + 8], b[o + 9], b[o + 10], b[o + 11], b[o + 12], b[o + 13], b[o + 14], b[o + 15])
                    }
                    END {
                        sha = "2616c4c14c509240aca941f936934328"
                        x509 = "a159c0a5e494a74a87b5ab155c2bf072"
                        start = -1
                        for (o = 0; o + 16 <= n; o++) { g = raw(o); if (g == sha || g == x509) { start = o; break } }
                        if (start < 0) { print "ERR did not find magic"; exit 1 }
                        print "L", start, n - start
                        off = start
                        while (off < n) {
                            if (off + 28 > n) { print "ERR EFI_SIGNATURE_LIST is truncated"; exit 1 }
                            g = raw(off)
                            kind = (g == sha) ? "sha256" : (g == x509) ? "x509" : "unknown"
                            lsz = le32(off + 16); hsz = le32(off + 20); sz = le32(off + 24)
                            if (lsz < 28 || lsz > 1048576) { print "ERR SignatureListSize invalid"; exit 1 }
                            if (hsz > 1048576) { print "ERR SignatureHeaderSize invalid"; exit 1 }
                            if (sz < 16 || sz > 1048576) { print "ERR SignatureSize invalid"; exit 1 }
                            e = off + 28 + hsz
                            cnt = int((lsz - 28) / sz)
                            for (i = 0; i < cnt; i++) {
                                if (e + sz > n) { print "ERR failed to read signature data"; exit 1 }
                                print "E", kind, guid(e), e + 16, sz - 16
                                e += sz
                            }
                            off += lsz
                        }
                    }')
                if [[ $? -ne 0 || -z $parsed ]]; then
                    echo "Failed to load $f: ${parsed#ERR }" >&2
                    exit 1
                fi
                read -r _ start len <<< "$(head -n 1 <<< "$parsed")"
                echo '<firmware gtype="FuEfiSignatureList">'
                [[ $start -ne 0 ]] && printf '  <offset>0x%x</offset>\n' "$start"
                if [[ $len -gt 256 ]]; then
                    printf '  <data size="0x%x">[GInputStream]</data>\n' "$len"
                else
                    printf '  <data size="0x%x">%s</data>\n' "$len" "$(tail -c +$((start + 1)) "$f" | base64 -w0)"
                fi
                while read -r tag kind owner doff dlen; do
                    [[ $tag == E ]] || continue
                    echo '  <firmware gtype="FuEfiSignature">'
                    printf '    <data size="0x%x">%s</data>\n' "$dlen" "$(tail -c +$((doff + 1)) "$f" | head -c "$dlen" | base64 -w0)"
                    echo "    <kind>$kind</kind>"
                    echo "    <owner>$owner</owner>"
                    [[ $kind == sha256 ]] && echo "    <checksum>$(tail -c +$((doff + 1)) "$f" | head -c "$dlen" | hexof)</checksum>"
                    echo '  </firmware>'
                done <<< "$parsed"
                echo '</firmware>'
                ;;
            pefile)
                start=""
                if [[ $(head -c 2 "$f" 2>/dev/null) == MZ ]]; then
                    start=0
                elif [[ -z $nosearch ]]; then
                    start=$(grep -obUa 'MZ' "$f" 2>/dev/null | head -n 1 | cut -d: -f1)
                fi
                if [[ -z $start ]]; then
                    echo "Failed to load $f: invalid magic for file" >&2
                    exit 1
                fi
                lfanew=$(od -An -tu4 -j $((start + 60)) -N 4 "$f" | tr -d ' ')
                if [[ -z $lfanew || $(tail -c +$((start + lfanew + 1)) "$f" | head -c 4 | hexof) != 50450000 ]]; then
                    echo "Failed to load $f: invalid PE header" >&2
                    exit 1
                fi
                # fwupd refuses an image with no section
                # (fu-pefile-firmware.c:293-297).
                nsect=$(od -An -tu2 -j $((start + lfanew + 6)) -N 2 "$f" | tr -d ' ')
                if [[ ${nsect:-0} -eq 0 ]]; then
                    echo "Failed to load $f: invalid number of sections" >&2
                    exit 1
                fi
                echo '<firmware gtype="FuPefileFirmware">'
                echo "  <authenticode_hash>$(tail -c +$((start + 1)) "$f" | sha256sum | cut -d' ' -f1)</authenticode_hash>"
                echo '  <subsystem>efi-application</subsystem>'
                echo '</firmware>'
                ;;
            *) exit 1 ;;
        esac
        ;;
esac
exit 0
EOF

cat > "$STUBBIN/jcat-tool" <<'EOF'
#!/bin/bash
prefix=""
while [[ $# -gt 0 ]]; do
    case $1 in
        --prefix) prefix=$2; shift 2 ;;
        *) shift ;;
    esac
done
echo "firmware.xml.zst:"
if [[ $(sha256sum "$prefix/firmware.xml.zst" | cut -d' ' -f1) == "$GENUINE_SHA" ]]; then
    echo "    PASSED pkcs7: O=Linux Vendor Firmware Project,CN=LVFS CA"
    exit 0
fi
echo "    FAILED pkcs7: failed to verify data for O=Linux Vendor Firmware Project,CN=LVFS CA: Public key signature verification has failed. [-89]"
echo "    FAILED: Validation failed"
exit 1
EOF

cat > "$STUBBIN/timeout" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/timeout.calls"
shift
exec "$@"
EOF
cat > "$STUBBIN/zstd" <<'EOF'
#!/bin/bash
cat "${@: -1}"
EOF
cat > "$STUBBIN/uname" <<'EOF'
#!/bin/bash
[[ $1 == -m ]] && { echo "${FAKE_ARCH:-x86_64}"; exit 0; }
exec "$REAL_UNAME" "$@"
EOF
printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/usleep"
printf '#!/bin/bash\necho 4c4c4544-0044-0000-8000-000000000000\n' > "$STUBBIN/dmidecode"

# The host's disks, from tests/lib/disk-doubles.sh.
write_disk_doubles "$STUBBIN"
chmod +x "$STUBBIN"/*

# The test PKI. EC keys keep it fast.
pkikey() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "$PKI/$1.key" 2>/dev/null; }
pkiself() {
    pkikey "$1"
    openssl req -x509 -new -key "$PKI/$1.key" -subj "/CN=$2" -days 3650 -out "$PKI/$1.pem" \
        -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,digitalSignature 2>/dev/null
}
# pkisigned <name> <CN> <issuer> <ca|leaf>
pkisigned() {
    local ext="$PKI/$1.ext"
    pkikey "$1"
    if [[ $4 == ca ]]; then
        printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,digitalSignature\n' > "$ext"
    else
        printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=codeSigning\n' > "$ext"
    fi
    openssl req -new -key "$PKI/$1.key" -subj "/CN=$2" -out "$PKI/$1.csr" 2>/dev/null
    openssl x509 -req -in "$PKI/$1.csr" -CA "$PKI/$3.pem" -CAkey "$PKI/$3.key" -CAcreateserial \
        -days 3650 -extfile "$ext" -out "$PKI/$1.pem" 2>/dev/null
}
pkiself root "Test Root CA"
pkisigned inter "Test Intermediate CA" root ca
pkisigned leaf "Test Boot Signer" inter leaf
pkiself other "Other Root CA"
pkiself unrelated "Unrelated Revoked CA"
for c in root inter leaf other unrelated; do
    openssl x509 -in "$PKI/$c.pem" -outform DER -out "$PKI/$c.der" 2> /dev/null
done
printf 'stand-in for SpcIndirectDataContent\n' > "$PKI/content"
# sig_chain: signed by Leaf, with Inter embedded. sig_leafonly: Leaf alone.
# sig_other: signed by Other. sig_nocerts: signed by Leaf, with no certificate
# embedded, so there is nothing to check.
openssl cms -sign -binary -nodetach -in "$PKI/content" -signer "$PKI/leaf.pem" -inkey "$PKI/leaf.key" \
    -certfile "$PKI/inter.pem" -outform DER -out "$PKI/sig_chain.der" 2>/dev/null
openssl cms -sign -binary -nodetach -in "$PKI/content" -signer "$PKI/leaf.pem" -inkey "$PKI/leaf.key" \
    -outform DER -out "$PKI/sig_leafonly.der" 2>/dev/null
openssl cms -sign -binary -nodetach -in "$PKI/content" -signer "$PKI/other.pem" -inkey "$PKI/other.key" \
    -outform DER -out "$PKI/sig_other.der" 2>/dev/null
openssl cms -sign -binary -nodetach -nocerts -in "$PKI/content" -signer "$PKI/leaf.pem" -inkey "$PKI/leaf.key" \
    -outform DER -out "$PKI/sig_nocerts.der" 2>/dev/null
for f in root inter leaf other unrelated sig_chain sig_leafonly sig_other sig_nocerts; do
    [[ -s $PKI/$f.der ]] || { echo "ERROR: could not build the test PKI ($f) with $(openssl version)" >&2; exit 2; }
done
# An entry file openssl verify cannot load: it exits 1, not 2.
printf -- '-----BEGIN CERTIFICATE-----\nnot base64\n-----END CERTIFICATE-----\n' > "$PKI/garbage.pem"

le32() { printf "\\x$(printf %02x $(($1 & 255)))\\x$(printf %02x $((($1 >> 8) & 255)))\\x$(printf %02x $((($1 >> 16) & 255)))\\x$(printf %02x $((($1 >> 24) & 255)))"; }
le16() { printf "\\x$(printf %02x $(($1 & 255)))\\x$(printf %02x $((($1 >> 8) & 255)))"; }
zeros() { head -c "$1" /dev/zero; }
PKCS7_GUID='\x9d\xd2\xaf\x4a\xdf\x68\xee\x49\x8a\xa9\x34\x7d\x37\x56\x65\xa7'

# mkpe <out> <pe32|pe32+> <NumberOfRvaAndSizes> <entry>...: a minimal PE image
# with one empty section. Each entry is one WIN_CERTIFICATE in the security
# directory, padded to 8 bytes:
#   2:<der>      WIN_CERT_TYPE_PKCS_SIGNED_DATA holding <der>
#   ef1:<der>    WIN_CERT_TYPE_EFI_GUID with EFI_CERT_TYPE_PKCS7_GUID, holding <der>
#   other:<n>    type 0x0003, <n> bytes long, which a check must step over
# No entry: an unsigned image (security directory 0, 0).
mkpe() {
    local out="$1" fmt="$2" nrva="$3" table e kind arg len optsz tsize
    table="$out.table"
    shift 3
    : > "$table"
    for e; do
        kind=${e%%:*} arg=${e#*:}
        case $kind in
            2) len=$((8 + $(wc -c < "$arg"))); { le32 "$len"; le16 0x0200; le16 0x0002; cat "$arg"; } >> "$table" ;;
            ef1) len=$((24 + $(wc -c < "$arg"))); { le32 "$len"; le16 0x0200; le16 0x0EF1; printf "$PKCS7_GUID"; cat "$arg"; } >> "$table" ;;
            other) len=$arg; { le32 "$len"; le16 0x0200; le16 0x0003; zeros $((len - 8)); } >> "$table" ;;
        esac
        zeros $(((8 - len % 8) % 8)) >> "$table"
    done
    tsize=$(wc -c < "$table")
    [[ $fmt == pe32 ]] && optsz=224 || optsz=240
    # One empty .text section header follows the optional header (fwupd
    # refuses an image with no section), then the certificate table.
    {
        printf 'MZ'; zeros 58; le32 64
        printf 'PE\0\0'
        if [[ $fmt == pe32 ]]; then le16 0x014c; else le16 0x8664; fi
        le16 1; zeros 12; le16 "$optsz"; le16 0x22
        if [[ $fmt == pe32 ]]; then le16 0x10b; zeros 90; else le16 0x20b; zeros 106; fi
        le32 "$nrva"
        zeros 32
        if [[ $tsize -eq 0 ]]; then le32 0; le32 0; else le32 $((64 + 24 + optsz + 40)); le32 "$tsize"; fi
        zeros 88
        printf '.text'; zeros 35
        cat "$table"
    } > "$out"
    rm -f "$table"
}
# The hash the pefile double reports for a PE image that starts at byte 0.
ahash() { sha256sum "$1" | cut -d' ' -f1; }

PE="$SANDBOX/pe"
mkdir -p "$PE"
mkpe "$PE/unsigned.efi" pe32+ 16
mkpe "$PE/chain.efi" pe32+ 16 "2:$PKI/sig_chain.der"
mkpe "$PE/chain_ef1.efi" pe32+ 16 "ef1:$PKI/sig_chain.der"
mkpe "$PE/chain_pe32.efi" pe32 16 "2:$PKI/sig_chain.der"
mkpe "$PE/leafonly.efi" pe32+ 16 "2:$PKI/sig_leafonly.der"
mkpe "$PE/other.efi" pe32+ 16 "2:$PKI/sig_other.der"
mkpe "$PE/nocerts.efi" pe32+ 16 "2:$PKI/sig_nocerts.der"
# Two signatures after a 13-byte entry of another type: the walk has to step
# 16 bytes, not 13, to find the first one.
mkpe "$PE/two.efi" pe32+ 16 "other:13" "2:$PKI/sig_other.der" "2:$PKI/sig_chain.der"
# Four data directories: the security directory is past the end of the list.
mkpe "$PE/nrva4.efi" pe32+ 4 "2:$PKI/sig_chain.der"
# The certificate table runs past the end of the file.
head -c 400 "$PE/chain.efi" > "$PE/trunc.efi"
# Distinct bytes for each program, so each has its own hash.
mkpe "$PE/shim_ipxe.efi" pe32+ 16 "2:$PKI/sig_other.der"
mkpe "$PE/shim_snp.efi" pe32+ 16 "2:$PKI/sig_other.der"
printf 'ipxe' >> "$PE/shim_ipxe.efi"
printf 'snp' >> "$PE/shim_snp.efi"
cp "$PE/unsigned.efi" "$PE/bootx64.efi"
printf 'bootx64' >> "$PE/bootx64.efi"

# The dbx payload: EFI_SIGNATURE_LISTs, after an EFI_VARIABLE_AUTHENTICATION_2
# header as Microsoft ships them.
GUID_SHA256='\x26\x16\xc4\xc1\x4c\x50\x92\x40\xac\xa9\x41\xf9\x36\x93\x43\x28'
GUID_X509='\xa1\x59\xc0\xa5\xe4\x94\xa7\x4a\x87\xb5\xab\x15\x5c\x2b\xf0\x72'
GUID_X509_SHA256='\x92\xa4\xd2\x3b\xc0\x96\x79\x40\xb4\x20\xfc\xf9\x8e\xf1\x03\xed'
OWNER_MS='\xbd\x9a\xfa\x77\x59\x03\x32\x4d\xbd\x60\x28\xf4\xe7\x8f\x78\x4b'
# The 16-byte EFI_TIME, then a WIN_CERTIFICATE_UEFI_GUID of 24 + 40 bytes: the
# lists start at 80.
authhdr() {
    le16 2026; printf '\x0c\x07'; zeros 12
    le32 64; le16 0x0200; le16 0x0EF1; printf "$PKCS7_GUID"; head -c 40 /dev/zero | tr '\0' 'S'
}
# shalist <hex>...: one SHA256 list.
shalist() {
    local h
    printf "$GUID_SHA256"; le32 $((28 + $# * 48)); le32 0; le32 48
    for h; do printf "$OWNER_MS"; printf '%b' "$(sed 's/../\\x&/g' <<< "$h")"; done
}
# x509list <der>: one X509 list with one certificate.
x509list() {
    local n
    n=$(wc -c < "$1")
    printf "$GUID_X509"; le32 $((28 + 16 + n)); le32 0; le32 $((16 + n))
    printf "$OWNER_MS"; cat "$1"
}
# certhashlist: one EFI_CERT_X509_SHA256 list, a type FOS does not check.
certhashlist() {
    printf "$GUID_X509_SHA256"; le32 $((28 + 64)); le32 0; le32 64
    printf "$OWNER_MS"; zeros 48
}
H1=$(printf 'revoked one' | sha256sum | cut -d' ' -f1)
H2=$(printf 'revoked two' | sha256sum | cut -d' ' -f1)
# payload <file> [extra hashes...]: the normal payload. Two unrelated hashes,
# the extra ones, and Unrelated as the one certificate.
payload() {
    local out=$1
    shift
    { authhdr; shalist "$H1" "$H2" "$@"; x509list "$PKI/unrelated.der"; } > "$out"
}

# The device and release values, from the fixture.
DBX_ID=$(jq -r '.Devices[] | select(.Plugin == "uefi_dbx") | .DeviceId' "$FIX/getdevices.json")
DBX_CAB=$(jq -r '[.Devices[].Releases[]? | select(.Version == "20260901") | .Locations[] | select(startswith("https://"))][0] | split("/") | last' "$FIX/getdevices.json")
CONTENT=DBXUpdate-20260901.x64.bin
FIXTURE_ORIG="$SANDBOX/getdevices.orig.json"
cp "$FIX/getdevices.json" "$FIXTURE_ORIG"
fixture() { jq "$1" "$FIX/getdevices.json" > "$FIX/g.tmp" && mv "$FIX/g.tmp" "$FIX/getdevices.json"; }

# The .jcat holds one PKCS#7 blob; the jcat-tool double checks the metadata
# bytes, not the blob.
jq -cn '{JcatVersionMajor: 0, JcatVersionMinor: 1, Items: [{Id: "firmware.xml.zst", Blobs: [{Kind: 3, Flags: 1, Timestamp: 1796422640, Data: "LVFS-SIGNATURE"}]}]}' | gzip -c > "$FIX/firmware.xml.zst.jcat"

# mkmeta <cab sha256> <content name>...: the signed metadata, in LVFS's shape
# (fwupd's data/tests/fwupd-tests.xml): the CAB's checksums with
# target="container", or in an <artifacts> block when META_SHAPE=artifacts,
# and the payload's with target="content". An older release with another
# payload comes first.
mkmeta() {
    local sha=$1 name
    shift
    {
        echo '<?xml version="1.0" encoding="utf-8"?>'
        echo '<components origin="lvfs" version="0.9">'
        echo '  <component type="firmware">'
        echo '    <id>com.microsoft.dbx.x64-kek2023.firmware</id>'
        echo '    <releases>'
        echo '      <release urgency="high" version="20260707" timestamp="1783382400">'
        echo '        <location>https://r2.fwupd.org/lvfs-prod/865f64b6862e6e67e69291b30ae05b8fdb2b3a4891a69bd0d3e3bc4e002a6179-DBXUpdate-20260707-x64.cab</location>'
        echo '        <checksum filename="DBXUpdate-20260707-x64.cab" target="container" type="sha256">865f64b6862e6e67e69291b30ae05b8fdb2b3a4891a69bd0d3e3bc4e002a6179</checksum>'
        echo '        <checksum filename="DBXUpdate-20260707.x64.bin" target="content" type="sha256">1111111111111111111111111111111111111111111111111111111111111111</checksum>'
        echo '      </release>'
        echo '      <release urgency="high" version="20260901" timestamp="1788566400">'
        echo "        <location>https://r2.fwupd.org/lvfs-prod/$DBX_CAB</location>"
        if [[ ${META_SHAPE:-} == artifacts ]]; then
            echo '        <artifacts>'
            echo '          <artifact type="binary">'
            echo "            <location>https://r2.fwupd.org/lvfs-prod/$DBX_CAB</location>"
            echo "            <checksum type=\"sha256\">$sha</checksum>"
            echo '          </artifact>'
            echo '        </artifacts>'
        else
            echo "        <checksum filename=\"DBXUpdate-20260901-x64.cab\" target=\"container\" type=\"sha1\">875676e5c1a0e7423c843c217293d408071397a4</checksum>"
            echo "        <checksum filename=\"DBXUpdate-20260901-x64.cab\" target=\"container\" type=\"sha256\">$sha</checksum>"
        fi
        for name; do
            echo "        <checksum filename=\"$name\" target=\"content\" type=\"sha1\">2222222222222222222222222222222222222222</checksum>"
            echo "        <checksum filename=\"$name\" target=\"content\" type=\"sha256\">3333333333333333333333333333333333333333333333333333333333333333</checksum>"
        done
        echo '      </release>'
        echo '    </releases>'
        echo '  </component>'
        echo '</components>'
    } > "$SANDBOX/cache/firmware.xml.zst"
    GENUINE_SHA=$(sha256sum "$SANDBOX/cache/firmware.xml.zst" | cut -d' ' -f1)
}
# setcab <payload> [content names for the metadata...]: the CAB holds the
# payload as $CONTENT, and the release's checksum in the fixture and the
# metadata is the CAB's.
setcab() {
    local src="$SANDBOX/cabsrc" sum
    rm -rf "$src"
    mkdir -p "$src"
    cp "$1" "$src/$CONTENT"
    printf '<component type="firmware"/>\n' > "$src/firmware.metainfo.xml"
    shift
    tar -cf "$SANDBOX/cache/$DBX_CAB" -C "$src" "$CONTENT" firmware.metainfo.xml
    sum=$(sha256sum "$SANDBOX/cache/$DBX_CAB" | cut -d' ' -f1)
    fixture "(.Devices[].Releases[]? | select(.Version == \"20260901\") | .Checksum) |= map(if length == 64 then \"$sum\" else . end)"
    if [[ $# -eq 0 ]]; then
        mkmeta "$sum" "$CONTENT"
    else
        mkmeta "$sum" "$@"
    fi
}

# Disk layouts, with disk and part from tests/lib/disk-doubles.sh.
# esp_file <partition> <path on the ESP> <source>
esp_file() {
    mkdir -p "$SANDBOX/devs/$1.fs/$(dirname "$2")"
    cp "$3" "$SANDBOX/devs/$1.fs/$2"
}
# A Windows disk: an ESP with an unsigned EFI/Boot/bootx64.efi and a
# bootmgfw.efi signed through Root, then a data partition with OEM ID $1.
host_windows() {
    disk sda
    part sda1 "$ESP_TYPE" 'MSDOS5.0'
    part sda2 "$BASIC_TYPE" "${1:-NTFS    }"
    esp_file sda1 EFI/Boot/bootx64.efi "$PE/bootx64.efi"
    esp_file sda1 EFI/Microsoft/Boot/bootmgfw.efi "$PE/chain.efi"
}
# FOG's Secure Boot kit: MOK.der and the two shims for this architecture.
serve_shims() {
    printf 'MOK' > "$SANDBOX/sb/MOK.der"
    cp "$PE/shim_ipxe.efi" "$SANDBOX/sb/ipxe-shimx64.efi"
    cp "$PE/shim_snp.efi" "$SANDBOX/sb/snponly-shimx64.efi"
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
        echo "      out: $(tr '\n' '|' <<< "$OUT" | cut -c1-1200)"
    fi
}
join_why() { local w="" x; for x in "$@"; do [[ -n $x ]] && w="${w:+$w; }$x"; done; echo "$w"; }

reset() {
    rm -f "$SANDBOX"/curl.log "$SANDBOX"/fwupdtool.calls "$SANDBOX"/fwupdtool.env "$SANDBOX"/timeout.calls \
          "$SANDBOX"/complete.marker "$SANDBOX"/handleerror.marker "$SANDBOX"/dd.calls "$SANDBOX"/mount.calls \
          "$SANDBOX"/umount.calls "$SANDBOX"/lsblk.calls "$SANDBOX"/extract.cwd "$SANDBOX"/installed.list "$SANDBOX"/mounts \
          "$SANDBOX"/blockdevs "$SANDBOX"/etc/fwupd/remotes.d/* "$SANDBOX"/cache/* "$SANDBOX"/nodecache/* "$SANDBOX"/node.args
    rm -rf "$SANDBOX"/tmp/* "$SANDBOX/devs" "$SANDBOX/sb"
    mkdir -p "$SANDBOX/devs" "$SANDBOX/sb"
    cp "$FIXTURE_ORIG" "$FIX/getdevices.json"
    cp "$FIX/firmware.xml.zst.jcat" "$SANDBOX/cache/"
    FAKE_ARCH="" FAKE_MOK_CODE="" FAKE_MOUNT_FAIL="" META_SHAPE="" KARG_FWCACHEURL="" KARG_FWCACHEPIN=""
    host_windows
    payload "$SANDBOX/payload.bin"
    setcab "$SANDBOX/payload.bin"
}

run_dbx() {
    OUT="$(
        set +u
        export PATH="$STUBBIN:$PATH"
        export SANDBOX FIX GENUINE_SHA REAL_DD REAL_UNAME FAKE_ARCH FAKE_MOK_CODE FAKE_MOUNT_FAIL
        unset FWUPD_UEFI_ESP_PATH
        # A kernel argument that names the storage node: FOS must ignore it.
        [[ -n $KARG_FWCACHEURL ]] && export fwcacheurl="$KARG_FWCACHEURL"
        [[ -n $KARG_FWCACHEPIN ]] && export fwcachepin="$KARG_FWCACHEPIN"
        export web="http://fog.example/fog/" mac="02:00:00:00:0E:11" isdebug=""
        bash "$SANDBOX/fog.fwdbx" < /dev/null
    )" 2>&1
}

installs() { local n; n=$(grep -c '^install ' "$SANDBOX/fwupdtool.calls" 2>/dev/null); echo "${n:-0}"; }
fwposts() { local n; n=$(grep -cF 'service/firmware.php' "$SANDBOX/curl.log" 2>/dev/null); echo "${n:-0}"; }
# Every case ends the same way: the task scans, posts once and completes, and
# never reaches handleError. The ESPs are unmounted and the work files gone.
ends_clean() {
    local why=""
    [[ $OUT == *"Collecting firmware inventory... Done"* ]] || why="no scan"
    [[ $(fwposts) -eq 1 ]] || why="${why:+$why; }$(fwposts) posts"
    [[ -f $SANDBOX/complete.marker ]] || why="${why:+$why; }the task did not complete"
    [[ -f $SANDBOX/handleerror.marker ]] && why="${why:+$why; }handleError: $(head -n 1 "$SANDBOX/handleerror.marker")"
    [[ -s $SANDBOX/mounts ]] && why="${why:+$why; }still mounted: $(tr '\n' ' ' < "$SANDBOX/mounts")"
    [[ -e $SANDBOX/tmp/fog-dbx ]] && why="${why:+$why; }fog-dbx was left in /tmp"
    echo "$why"
}
# A refusal: the result line, no install, and the clean end.
refused() {
    local want="$1" why=""
    [[ $OUT == *"   UEFI dbx  20260707 -> 20260901  $want"* ]] || why="no result line '$want'"
    [[ $(installs) -eq 0 ]] || why="${why:+$why; }$(installs) installs"
    join_why "$why" "$(ends_clean)"
}
installed_done() {
    local why=""
    [[ $(installs) -eq 1 ]] || why="$(installs) installs"
    [[ $OUT == *"   UEFI dbx  20260707 -> 20260901  Done"* ]] || why="${why:+$why; }no Done line"
    join_why "$why" "$(ends_clean)"
}
DISK_REVOKED="refused: this dbx update revokes a boot program on this host's disk"
SHIM_REVOKED="refused: this dbx update revokes the Secure Boot shim FOG serves; update FOG's Secure Boot binaries first"
SHIM_UNCHECKED="refused: cannot check FOG's Secure Boot shim; update the FOG server"
SB="http://fog.example/fog/service/secureboot"

# fwCertBlocked on its own: <pe> <entry names...>; prints the return code.
blocked() {
    local pe=$1 dir args=() e
    shift
    dir=$(mktemp -d "$SANDBOX/cb.XXXXXX") || exit 1
    for e; do args+=("$PKI/$e.pem"); done
    ( . "$SANDBOX/fwupd-funcs.sh"; fwCertBlocked "$PE/$pe" "$dir" "${args[@]}" )
    echo $?
}

# 1. bin/fog dispatches mode=fwdbx to an executable fog.fwdbx.
why=""
grep -A1 -E '^\s+fwdbx\)' "$OVERLAY/bin/fog" | grep -q 'fog.fwdbx' || why="bin/fog has no fwdbx arm"
[[ -x $OVERLAY/bin/fog.fwdbx ]] || why="${why:+$why; }fog.fwdbx is not executable"
OUT=""
note "bin/fog dispatches mode=fwdbx to an executable fog.fwdbx" "$why"

# 2. The certificate check, as firmware makes it: the dbx certificate blocks a
# program when the signature verifies up to it as a trust anchor.
why=""
for c in "chain.efi root 0" "chain.efi inter 0" "chain.efi leaf 0" "chain.efi other 1" \
         "chain_ef1.efi root 0" "chain_pe32.efi root 0" "chain_pe32.efi other 1" \
         "leafonly.efi inter 0" "leafonly.efi root 1" "two.efi root 0" "two.efi unrelated 1" \
         "unsigned.efi root 1" "nrva4.efi root 1" "trunc.efi root 2" "chain.efi other,root 0" \
         "chain.efi garbage 2" "chain.efi other,garbage 2" "nocerts.efi root 2"; do
    read -r pe entries want <<< "$c"
    IFS=, read -r -a list <<< "$entries"
    got=$(blocked "$pe" "${list[@]}")
    [[ $got == "$want" ]] || why="${why:+$why; }$pe against $entries: $got, want $want"
done
OUT=""
note "fwCertBlocked: Root, Inter and Leaf block; a non-embedded issuer blocks; Other does not; PE32, 0x0EF1, a padded second entry; unsigned and 4 directories are not blocked; a truncated table, an entry openssl cannot load, or a signature with no embedded certificate cannot be checked" "$why"

# 3. The system CA store never takes part: with Root in SSL_CERT_DIR and
# SSL_CERT_FILE, an unrelated dbx certificate still does not block. OpenSSL
# finds a directory certificate only by its subject-hash link, which
# openssl rehash makes.
mkdir -p "$SANDBOX/certdir"
cp "$PKI/root.pem" "$SANDBOX/certdir/root.pem"
openssl rehash "$SANDBOX/certdir" > /dev/null 2>&1
why=""
[[ -e $SANDBOX/certdir/$(openssl x509 -hash -noout -in "$PKI/root.pem").0 ]] || why="openssl rehash made no link"
got=$(export SSL_CERT_DIR="$SANDBOX/certdir" SSL_CERT_FILE="$PKI/root.pem"; blocked chain.efi other)
[[ $got == 1 ]] || why="${why:+$why; }returned $got"
OUT=""
note "fwCertBlocked ignores the system CA store (SSL_CERT_DIR, SSL_CERT_FILE)" "$why"

# 3a. openssl verify exits 2 for a leaf it cannot load, the same code as "does
# not verify". This openssl adds a block it cannot load to what pkcs7
# -print_certs writes, so the signature carries a certificate that was never
# checked. It must not count as "not blocked".
mkdir -p "$SANDBOX/badssl"
cat > "$SANDBOX/badssl/openssl" <<EOF
#!/bin/bash
$(command -v openssl) "\$@"
rc=\$?
out="" prev="" pc=""
for a in "\$@"; do [[ \$prev == -out ]] && out=\$a; [[ \$a == -print_certs ]] && pc=1; prev=\$a; done
[[ -n \$pc && -n \$out ]] && printf -- '-----BEGIN CERTIFICATE-----\nnot base64\n-----END CERTIFICATE-----\n' >> "\$out"
exit \$rc
EOF
chmod +x "$SANDBOX/badssl/openssl"
got=$(PATH="$SANDBOX/badssl:$PATH" blocked chain.efi other)
OUT=""
note "fwCertBlocked: an embedded certificate openssl cannot load cannot be checked" "$([[ $got == 2 ]] || echo "returned $got, want 2")"

# 4. A normal run: no BitLocker, one ESP mounted read-only, no Secure Boot kit
# on the server, nothing the update revokes: the install runs.
reset
# The boot's report token (fogproject#2549) rides on the scan's post.
REPORT_TOKEN=$(printf 'd4%.0s' {1..32})
printf "export fogreporttoken='%s'\n" "$REPORT_TOKEN" > "$SANDBOX/tmp/fogreport.vars"
run_dbx
why=""
[[ $(cat "$SANDBOX/tmp/fog.firmware.post" 2>/dev/null) == *"&fogreporttoken=$REPORT_TOKEN" ]] || why="the scan's post does not carry the report token"
grep -qF "fwupdtool install $SANDBOX/tmp/fog-lvfs/$DBX_CAB $DBX_ID --no-safety-check --no-reboot-check" "$SANDBOX/timeout.calls" || why="${why:+$why; }no install under timeout with both flags"
grep -A1 "^install " "$SANDBOX/fwupdtool.calls" | grep -qx 'stdin=/dev/null' || why="${why:+$why; }install stdin is not /dev/null"
grep -qx -- "-t vfat -o ro /dev/sda1 $SANDBOX/tmp/fog-esp/1" "$SANDBOX/mount.calls" || why="${why:+$why; }the ESP was not mounted read-only: $(cat "$SANDBOX/mount.calls" 2>/dev/null)"
grep -qxF "$SB/MOK.der " "$SANDBOX/curl.log" || why="${why:+$why; }MOK.der was not asked for"
[[ $OUT == *"FOG serves no Secure Boot chain; no shim to check"* ]] || why="${why:+$why; }no line for the missing Secure Boot kit"
# firmware-extract ran in an empty directory and found the payload there.
[[ $(sed -n 2p "$SANDBOX/extract.cwd" 2>/dev/null) == "" && $(head -n 1 "$SANDBOX/extract.cwd" 2>/dev/null) == "cwd=$SANDBOX/tmp/fog-dbx/extract" ]] || why="${why:+$why; }firmware-extract ran in: $(tr '\n' ' ' < "$SANDBOX/extract.cwd" 2>/dev/null)"
grep -q "^firmware-export .*/id-$CONTENT.fw efi-signature-list" "$SANDBOX/fwupdtool.calls" || why="${why:+$why; }the signature list was not read from id-$CONTENT.fw"
for p in EFI/Boot/bootx64.efi EFI/Microsoft/Boot/bootmgfw.efi; do
    grep -q "^firmware-export $SANDBOX/tmp/fog-esp/1/$p pefile --no-search" "$SANDBOX/fwupdtool.calls" || why="${why:+$why; }$p was not hashed with --no-search"
done
# One ESP: fwupd is pointed at it for every call.
bad=$(grep -v " ESP=$SANDBOX/tmp/fog-esp/1$" "$SANDBOX/fwupdtool.env" | head -n 2 | tr '\n' ' ')
[[ -z $bad ]] || why="${why:+$why; }fwupdtool ran with $bad"
grep -q "^install ESP=$SANDBOX/tmp/fog-esp/1$" "$SANDBOX/fwupdtool.env" || why="${why:+$why; }the install did not run with the ESP"
note "normal run: ESP read-only, payload read from id-<content>.fw in an empty directory, programs hashed, install Done" "$(join_why "$why" "$(installed_done)")"

# 5. The metadata in the <artifacts> shape names the same payload.
reset
META_SHAPE=artifacts
setcab "$SANDBOX/payload.bin"
run_dbx
note "metadata with the CAB checksum in <artifacts>: the payload is still found" "$(installed_done)"

# 6. A bare list, with no authentication header, is read from offset 0.
reset
shalist "$H1" > "$SANDBOX/bare.bin"
setcab "$SANDBOX/bare.bin"
run_dbx
note "a bare EFI_SIGNATURE_LIST (offset 0) is read" "$(installed_done)"

# 7. BitLocker: refused before anything is downloaded or mounted.
reset
rm -rf "$SANDBOX/devs" "$SANDBOX/blockdevs"
mkdir -p "$SANDBOX/devs"
host_windows "-FVE-FS-"
run_dbx
why=""
[[ $OUT == *"   Secure Boot dbx  refused: this host has a BitLocker volume"* ]] || why="no BitLocker result line"
grep -q 'firmware-cache.php' "$SANDBOX/curl.log" && why="${why:+$why; }something was downloaded from the cache"
[[ -s $SANDBOX/mount.calls ]] && why="${why:+$why; }an ESP was mounted"
[[ $(installs) -eq 0 ]] || why="${why:+$why; }$(installs) installs"
note "BitLocker: refused before any download or mount" "$(join_why "$why" "$(ends_clean)")"

# 8. No Secure Boot kit on the server, but the update lists the hash of a
# program on this host's ESP.
reset
payload "$SANDBOX/payload.bin" "$(ahash "$PE/bootx64.efi")"
setcab "$SANDBOX/payload.bin"
run_dbx
note "no MOK.der: a host file whose hash is listed is still refused" "$(refused "$DISK_REVOKED: /EFI/Boot/bootx64.efi on /dev/sda1; update it first")"

# 9. The server serves the kit: both shims are fetched and checked, and
# nothing is revoked.
reset
serve_shims
run_dbx
why=""
for s in MOK.der ipxe-shimx64.efi snponly-shimx64.efi; do
    grep -qxF "$SB/$s " "$SANDBOX/curl.log" || why="${why:+$why; }$s was not fetched"
done
for s in ipxe-shimx64.efi snponly-shimx64.efi; do
    grep -q "^firmware-export $SANDBOX/tmp/fog-dbx/shims/$s pefile" "$SANDBOX/fwupdtool.calls" || why="${why:+$why; }$s was not hashed"
done
note "with MOK.der: both shims are fetched and checked, then the install runs" "$(join_why "$why" "$(installed_done)")"

# 10. The update lists a shim's hash.
reset
serve_shims
payload "$SANDBOX/payload.bin" "$(ahash "$PE/shim_snp.efi")"
setcab "$SANDBOX/payload.bin"
run_dbx
note "a listed shim hash is refused with the shim message" "$(refused "$SHIM_REVOKED")"

# 11. The update revokes a shim's signer by certificate.
reset
serve_shims
cp "$PE/chain.efi" "$SANDBOX/sb/ipxe-shimx64.efi"
{ authhdr; shalist "$H1"; x509list "$PKI/inter.der"; } > "$SANDBOX/payload.bin"
rm -f "$SANDBOX/devs/sda1.fs/EFI/Microsoft/Boot/bootmgfw.efi"
setcab "$SANDBOX/payload.bin"
run_dbx
note "a shim whose signature chains to a dbx certificate is refused" "$(refused "$SHIM_REVOKED")"

# 12-14. MOK.der is there, but a shim cannot be checked.
reset
serve_shims
rm -f "$SANDBOX/sb/snponly-shimx64.efi"
run_dbx
note "MOK.der but a shim is a 404: refused" "$(refused "$SHIM_UNCHECKED")"
reset
serve_shims
printf '<html><body>Not a shim</body></html>' > "$SANDBOX/sb/ipxe-shimx64.efi"
run_dbx
note "a shim that is not a PE file (an HTML page with 200): refused" "$(refused "$SHIM_UNCHECKED")"
reset
serve_shims
FAKE_MOK_CODE=500
run_dbx
note "MOK.der answers 500: refused" "$(refused "$SHIM_UNCHECKED")"

# 15. arm64 asks for the aa64 shims under arm64-efi/.
reset
serve_shims
mkdir -p "$SANDBOX/sb/arm64-efi"
cp "$PE/shim_ipxe.efi" "$SANDBOX/sb/arm64-efi/ipxe-shimaa64.efi"
cp "$PE/shim_snp.efi" "$SANDBOX/sb/arm64-efi/snponly-shimaa64.efi"
FAKE_ARCH=aarch64
run_dbx
why=""
for s in arm64-efi/ipxe-shimaa64.efi arm64-efi/snponly-shimaa64.efi; do
    grep -qxF "$SB/$s " "$SANDBOX/curl.log" || why="${why:+$why; }$s was not fetched"
done
grep -q 'shimx64' "$SANDBOX/curl.log" && why="${why:+$why; }an x64 shim was fetched"
note "arm64: the arm64-efi/ aa64 shims are fetched" "$(join_why "$why" "$(installed_done)")"

# 16. A host file that is not a PE file is named and skipped.
reset
printf 'not a program\n' > "$SANDBOX/notpe"
esp_file sda1 EFI/tools/readme.efi "$SANDBOX/notpe"
run_dbx
why=""
[[ $OUT == *" * not a PE file, not checked: /EFI/tools/readme.efi on /dev/sda1"* ]] || why="no skip line"
note "a host .efi that is not a PE file is named and skipped" "$(join_why "$why" "$(installed_done)")"

# 17. A file with a PE image further in is not a program firmware would load:
# its hash is taken from byte 0 only (--no-search).
reset
{ printf 'JUNKJUNK'; cat "$PE/unsigned.efi"; } > "$SANDBOX/embedded"
esp_file sda1 EFI/tools/blob.efi "$SANDBOX/embedded"
payload "$SANDBOX/payload.bin" "$(ahash "$PE/unsigned.efi")"
setcab "$SANDBOX/payload.bin"
run_dbx
note "a PE image embedded after byte 0 is not hashed as the file (--no-search)" "$(installed_done)"

# 18. Upper-case file names on the ESP are found too.
reset
esp_file sda1 EFI/VENDOR/GRUBX64.EFI "$PE/other.efi"
payload "$SANDBOX/payload.bin" "$(ahash "$PE/other.efi")"
setcab "$SANDBOX/payload.bin"
run_dbx
note "an upper-case .EFI file is checked" "$(refused "$DISK_REVOKED: /EFI/VENDOR/GRUBX64.EFI on /dev/sda1; update it first")"

# 19. Two ESPs: the second one's files are checked too, and fwupd gets the
# empty directory, not either ESP.
reset
disk sdb
part sdb1 "$ESP_TYPE" 'MSDOS5.0'
esp_file sdb1 EFI/ubuntu/shimx64.efi "$PE/other.efi"
payload "$SANDBOX/payload.bin" "$(ahash "$PE/other.efi")"
setcab "$SANDBOX/payload.bin"
run_dbx
why=""
grep -qx -- "-t vfat -o ro /dev/sdb1 $SANDBOX/tmp/fog-esp/2" "$SANDBOX/mount.calls" || why="the second ESP was not mounted read-only"
bad=$(grep -v " ESP=$SANDBOX/tmp/fog-noesp$" "$SANDBOX/fwupdtool.env" | head -n 2 | tr '\n' ' ')
[[ -z $bad ]] || why="${why:+$why; }fwupdtool ran with $bad"
note "two ESPs: a listed file on the second is refused; fwupd never gets either ESP" "$(join_why "$why" "$(refused "$DISK_REVOKED: /EFI/ubuntu/shimx64.efi on /dev/sdb1; update it first")")"

# 20. No ESP at all: fwupd gets the empty directory and the install runs.
reset
rm -rf "$SANDBOX/devs" "$SANDBOX/blockdevs"
mkdir -p "$SANDBOX/devs"
disk sda
part sda1 "$BASIC_TYPE" 'NTFS    '
run_dbx
why=""
bad=$(grep -v " ESP=$SANDBOX/tmp/fog-noesp$" "$SANDBOX/fwupdtool.env" | head -n 2 | tr '\n' ' ')
[[ -z $bad ]] || why="fwupdtool ran with $bad"
note "no ESP: every fwupdtool call has FWUPD_UEFI_ESP_PATH on an empty directory" "$(join_why "$why" "$(installed_done)")"

# 21. An ESP that does not mount: its programs cannot be checked.
reset
FAKE_MOUNT_FAIL=sda1
run_dbx
why=""
grep -q 'firmware-cache.php' "$SANDBOX/curl.log" && why="something was downloaded from the cache"
[[ $OUT == *"   Secure Boot dbx  refused: the EFI system partition /dev/sda1 did not mount, so its boot programs cannot be checked"* ]] || why="${why:+$why; }no mount result line"
[[ $(installs) -eq 0 ]] || why="${why:+$why; }$(installs) installs"
note "an ESP that does not mount: refused before any download" "$(join_why "$why" "$(ends_clean)")"

# 22. The host file is revoked by certificate: Inter is in the dbx and
# bootmgfw.efi's signature chains through it.
reset
{ authhdr; shalist "$H1"; x509list "$PKI/inter.der"; } > "$SANDBOX/payload.bin"
setcab "$SANDBOX/payload.bin"
run_dbx
note "a host file whose signature chains to a dbx certificate is refused" "$(refused "$DISK_REVOKED: /EFI/Microsoft/Boot/bootmgfw.efi on /dev/sda1; update it first")"

# 23. A host file whose certificate table cannot be read, with an X509 entry
# in the update.
reset
esp_file sda1 EFI/Microsoft/Boot/bootmgfw.efi "$PE/trunc.efi"
run_dbx
note "a host file with a truncated certificate table: refused" "$(refused "refused: cannot check /EFI/Microsoft/Boot/bootmgfw.efi on /dev/sda1 against the certificate revocation")"

# 24. An entry type FOS does not check, after the lists it does.
reset
{ authhdr; shalist "$H1"; x509list "$PKI/unrelated.der"; certhashlist; } > "$SANDBOX/payload.bin"
setcab "$SANDBOX/payload.bin"
run_dbx
note "an EFI_CERT_X509_SHA256 entry: refused" "$(refused "refused: this dbx update holds an entry type FOS does not check")"

# 25. A list of another type in front of the first SHA256 list: fwupd skips
# it in its search, so FOS would never see it.
reset
{ authhdr; certhashlist; shalist "$H1"; } > "$SANDBOX/payload.bin"
setcab "$SANDBOX/payload.bin"
run_dbx
why=""
grep -q '^firmware-export .*efi-signature-list' "$SANDBOX/fwupdtool.calls" || why="the list was never exported"
note "a list fwupd's search skips over: refused as unreadable" "$(join_why "$why" "$(refused "refused: cannot read the dbx update")")"

# 26-30. The payload cannot be found or read.
reset
setcab "$SANDBOX/payload.bin" DBXUpdate-other.x64.bin
run_dbx
note "the metadata names a payload the CAB does not hold: refused" "$(refused "refused: cannot read the dbx update")"
reset
setcab "$SANDBOX/payload.bin" "$CONTENT" DBXUpdate-second.x64.bin
run_dbx
note "the metadata names two payloads: refused" "$(refused "refused: cannot read the dbx update")"
reset
setcab "$SANDBOX/payload.bin" "../$CONTENT"
run_dbx
note "a payload name with a path in it: refused" "$(refused "refused: cannot read the dbx update")"
reset
sed -i '/target="content"/d' "$SANDBOX/cache/firmware.xml.zst"
GENUINE_SHA=$(sha256sum "$SANDBOX/cache/firmware.xml.zst" | cut -d' ' -f1)
run_dbx
note "no target=\"content\" checksum in the release: refused" "$(refused "refused: cannot read the dbx update")"
reset
head -c 100 "$SANDBOX/payload.bin" > "$SANDBOX/short.bin"
setcab "$SANDBOX/short.bin"
run_dbx
note "a payload cut short inside a list: refused" "$(refused "refused: cannot read the dbx update")"

# 31-32. The trust chain still holds: a CAB that does not match the signed
# metadata is never read or installed.
reset
printf 'tampered' >> "$SANDBOX/cache/$DBX_CAB"
run_dbx
why=""
grep -q '^firmware-extract' "$SANDBOX/fwupdtool.calls" && why="the CAB was read"
[[ $OUT == *"20260707 -> 20260901  failed: $DBX_CAB does not match the SHA-256 in the signed metadata"* ]] || why="${why:+$why; }no mismatch result line"
[[ $(installs) -eq 0 ]] || why="${why:+$why; }$(installs) installs"
note "a CAB that does not match the signed metadata is not read" "$(join_why "$why" "$(ends_clean)")"
reset
printf ' ' >> "$SANDBOX/cache/firmware.xml.zst"
run_dbx
why=""
[[ $OUT == *"   Secure Boot dbx  failed: no LVFS signature on the metadata verified"* ]] || why="no signature result line"
grep -q "file=$DBX_CAB" "$SANDBOX/curl.log" && why="${why:+$why; }the CAB was downloaded"
note "metadata whose signature does not verify: no CAB, no install" "$(join_why "$why" "$(ends_clean)")"

# 33-34. No dbx device, and no upgrade.
reset
fixture 'del(.Devices[] | select(.Plugin == "uefi_dbx"))'
run_dbx
why=""
[[ $OUT == *"   Secure Boot dbx  skipped: fwupd found no Secure Boot dbx on this host"* ]] || why="no skip line"
note "fwupd lists no dbx device: skipped" "$(join_why "$why" "$(ends_clean)")"
reset
fixture '(.Devices[] | select(.Plugin == "uefi_dbx") | .Releases[] | .Flags) |= map(select(. != "is-upgrade"))'
run_dbx
why=""
[[ $OUT == *"   UEFI dbx  20260707  No updates"* ]] || why="no No updates line"
grep -q "file=$DBX_CAB" "$SANDBOX/curl.log" && why="${why:+$why; }the CAB was downloaded"
note "no upgrade release: No updates" "$(join_why "$why" "$(ends_clean)")"

# 36. The storage node for the dbx CAB (fogproject#2874, slice 5c), as
# tests/checks/firmware-update.sh covers it for the other firmware: the node
# serves the CAB only, the metadata is the FOG server's alone, the hash is
# checked, a failure falls back to the FOG server once, and only
# hinfo.continue can name a node. The fixtures are the same as there and in the
# fogproject suite.
NODE_URL4='https://10.0.0.5/fog/service/firmware-cache.php'
NODE_URL6='https://[fd00::5]/fog/service/firmware-cache.php'
NODE_PIN="$(printf 'Ab+/%.0s' {1..10})AbC="
hnode() {
    local q="'" rep="'\\''"
    : > "$SANDBOX/tmp/hinfo.continue"
    [[ $1 == - ]] || printf "export fwcacheurl='%s'\n" "${1//$q/$rep}" >> "$SANDBOX/tmp/hinfo.continue"
    [[ $2 == - ]] || printf "export fwcachepin='%s'\n" "${2//$q/$rep}" >> "$SANDBOX/tmp/hinfo.continue"
}
node_reqs() { local n; n=$(grep -c '^https://' "$SANDBOX/curl.log" 2>/dev/null); echo "${n:-0}"; }
main_cab_reqs() { local n; n=$(grep -c "^http://fog\.example/.*file=$DBX_CAB&sha256=" "$SANDBOX/curl.log" 2>/dev/null); echo "${n:-0}"; }
fallback_lines() { grep -c '^ \* Storage node: ' <<< "$OUT"; }
for u in "$NODE_URL4" "$NODE_URL6"; do
    reset
    hnode "$u" "$NODE_PIN"
    cp "$SANDBOX/cache/$DBX_CAB" "$SANDBOX/nodecache/"
    cp "$SANDBOX/cache/firmware.xml.zst" "$SANDBOX/cache/firmware.xml.zst.jcat" "$SANDBOX/nodecache/"
    run_dbx
    host=${u#https://}; host=${host%%/*}
    why=""
    [[ $(node_reqs) -eq 1 && $(main_cab_reqs) -eq 0 ]] || why="$(node_reqs) node requests and $(main_cab_reqs) main CAB requests, want 1 and 0"
    grep -q '^https://.*file=firmware\.xml\.zst' "$SANDBOX/curl.log" && why="${why:+$why; }metadata was asked of the node"
    [[ $OUT == *" * Firmware files from storage node $host"* ]] || why="${why:+$why; }no success line for $host"
    grep -qF -- "-k --pinnedpubkey sha256//$NODE_PIN -s --connect-timeout 10 " "$SANDBOX/node.args" || why="${why:+$why; }the node call is not pinned with a 10 s connect timeout"
    grep -qE -- ' -[A-Za-z]*L|--location' "$SANDBOX/node.args" && why="${why:+$why; }the node call follows redirects"
    note "dbx: the CAB comes from the storage node ($host), the metadata from the FOG server" "$(join_why "$why" "$(installed_done)")"
done
# Wrong bytes on the node: one fallback line, the FOG server's CAB installs.
reset
hnode "$NODE_URL4" "$NODE_PIN"
printf 'tampered bytes' > "$SANDBOX/nodecache/$DBX_CAB"
run_dbx
why=""
[[ $(fallback_lines) -eq 1 && $OUT == *" * Storage node: $DBX_CAB does not match the SHA-256 in the signed metadata; using the FOG server"* ]] || why="$(fallback_lines) fallback lines, want the one hash line"
[[ $(main_cab_reqs) -eq 1 ]] || why="${why:+$why; }$(main_cab_reqs) main CAB requests, want 1"
note "dbx: node bytes that do not hash to the signed SHA-256 fall back to the FOG server" "$(join_why "$why" "$(installed_done)")"
# The node has no CAB (404): fallback.
reset
hnode "$NODE_URL4" "$NODE_PIN"
run_dbx
why=""
[[ $OUT == *" * Storage node: HTTP 404 for $DBX_CAB; using the FOG server"* ]] || why="no 404 fallback line"
note "dbx: a node 404 falls back to the FOG server" "$(join_why "$why" "$(installed_done)")"
# Who asks: the environment alone, or filling a gap in the file, names no node.
for mode in env gap-hostname gap-url; do
    reset
    KARG_FWCACHEURL=$NODE_URL4 KARG_FWCACHEPIN=$NODE_PIN
    cp "$SANDBOX/cache/$DBX_CAB" "$SANDBOX/nodecache/"
    case $mode in
        gap-hostname) printf "export hostname='x'\n" > "$SANDBOX/tmp/hinfo.continue" ;;
        gap-url) printf "export fwcacheurl='%s'\n" "$NODE_URL4" > "$SANDBOX/tmp/hinfo.continue" ;;
    esac
    run_dbx
    why=""
    [[ $(node_reqs) -eq 0 && $(main_cab_reqs) -eq 1 ]] || why="$(node_reqs) node requests and $(main_cab_reqs) main CAB requests, want 0 and 1"
    # Environment only, or no node lines in the file: silent. A lone line is a failed offer.
    want=0; [[ $mode == gap-url ]] && want=1
    [[ $(grep -c '^ \* Storage node offer ignored: ' <<< "$OUT") -eq $want ]] || why="${why:+$why; }the ignored-offer line printed $(grep -c '^ \* Storage node offer ignored: ' <<< "$OUT") times, want $want"
    note "dbx: fwcacheurl and fwcachepin from the environment ($mode) name no node" "$(join_why "$why" "$(installed_done)")"
done
# A bad URL or a bad pin in the file is ignored.
for pair in 'http://10.0.0.5/fog/service/firmware-cache.php|'"$NODE_PIN" 'https://10.0.0.5/fog/../service/firmware-cache.php|'"$NODE_PIN" 'https://10.0.0.5/fog/service/firmware-cache.php?x=1|'"$NODE_PIN" "$NODE_URL4|$(printf 'A%.0s' {1..42})=" "$NODE_URL4|$(printf 'A%.0s' {1..43})" "$NODE_URL4|-" "-|$NODE_PIN"; do
    reset
    hnode "${pair%%|*}" "${pair#*|}"
    cp "$SANDBOX/cache/$DBX_CAB" "$SANDBOX/nodecache/"
    run_dbx
    why=""
    [[ $(node_reqs) -eq 0 && $(main_cab_reqs) -eq 1 ]] || why="$(node_reqs) node requests and $(main_cab_reqs) main CAB requests, want 0 and 1"
    [[ $(grep -c '^ \* Storage node offer ignored: fwcache\(url\|pin\) is not valid; using the FOG server$' <<< "$OUT") -eq 1 ]] || why="${why:+$why; }the ignored-offer line did not print once"
    note "dbx: a bad fwcacheurl or fwcachepin is ignored (${pair:0:44})" "$(join_why "$why" "$(installed_done)")"
done

# 35. Across every case: --force never reached fwupdtool, and every call had
# FWUPD_UEFI_ESP_PATH on a directory.
why=""
grep -q -- '--force' "$SANDBOX/fwupdtool.all" && why="fwupdtool got --force: $(grep -m1 -- '--force' "$SANDBOX/fwupdtool.all")"
[[ -s $SANDBOX/fwupdtool.envall ]] && why="${why:+$why; }fwupdtool ran with $(head -n 1 "$SANDBOX/fwupdtool.envall")"
OUT=""
note "no fwupdtool call in any case passed --force or ran without FWUPD_UEFI_ESP_PATH on a directory" "$why"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
