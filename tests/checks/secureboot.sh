#!/bin/bash
#
# Assertion harness for secureboot-funcs.sh.
#
#   tests/checks/secureboot.sh   # run all cases, exit non-zero on any failure
#
# What it proves: which firmware state FOS derives from efivarfs, and that the
# MOK staging path issues the right mokutil commands and refuses loudly when
# any of them does not do what it claimed. See
# docs/adr/0009-secure-boot-enrolment-paths.md
#
# Two properties here matter more than the rest:
#
#   - The one-time password must NEVER appear on a mokutil --import argv. It
#     travels via --hash-file, already hashed. A regression that reverted to
#     piping it would still pass a naive "did the import run" check.
#   - mokutil can exit 0 having staged nothing. sbStageMok re-reads --list-new
#     rather than trusting the status, because a request that silently did not
#     stage sends a technician to reboot a machine that boots straight past
#     MokManager with no explanation.
#
# Mechanism mirrors tests/checks/wipe.sh: source a sandbox copy of the library
# with its absolute paths rewritten into the sandbox, PATH-shadow the external
# tools with stubs that log their argv, and define handleError so a refusal is
# observable instead of exiting the test.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"

# The Microsoft certificates and signed db updates FOS ships. The tests use the
# real files, not stand-ins: the update is found by the CA's DER bytes inside
# it, and a fake payload would only prove the stub agrees with itself.
SBFILES="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/secureboot"

[[ -f $REPO_LIB/secureboot-funcs.sh ]] || { echo "ERROR: cannot find secureboot-funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
export SANDBOX

mkdir -p "$SANDBOX/proc" "$SANDBOX/bin"
: > "$SANDBOX/proc/mounts"

# /sys/firmware/efi and /proc/mounts are rewritten into the sandbox so state
# detection reads a fake firmware we control rather than this dev machine's.
# One rule covers every quoted /tmp path the library writes to (.mokpwhash,
# .sbauth.*, the downloaded *.auth files) so a run never touches the host's /tmp.
#
# It MUST run before the /sys and /proc rules. $SANDBOX is itself under /tmp, so
# a rule that has already rewritten a path to "$SANDBOX/sys/..." leaves a line
# that this rule would match again and prefix a second time.
sed -e "s#\"/tmp/#\"$SANDBOX/#g" \
    -e "s#\"/usr/share/fog/secureboot\"#\"$SBFILES\"#g" \
    -e "s#/sys/firmware/efi#$SANDBOX/sys/firmware/efi#g" \
    -e "s#/proc/mounts#$SANDBOX/proc/mounts#g" \
    "$REPO_LIB/secureboot-funcs.sh" > "$SANDBOX/secureboot-funcs.sh"

STUBBIN="$SANDBOX/bin"
# fog.curl is shipped code that sits between the call site and the curl double.
# Its TLS state is seeded "verified", so it adds no probe call of its own and
# runs plain curl. tests/checks/tls-trust.sh covers its modes.
sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" \
    "$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.curl" > "$STUBBIN/fog.curl"
chmod +x "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"

# mokutil double. Logs argv, and each subcommand fails only under its own knob
# so a test can isolate one link of the chain.
cat > "$STUBBIN/mokutil" <<'EOF'
#!/bin/bash
echo "mokutil $*" >> "$SANDBOX/calls"
case "$1" in
    --generate-hash=*)
        [[ -n $FAKE_GENHASH_FAIL ]] && exit 1
        # A real SHA-512 crypt string shape. $FAKE_GENHASH_GARBAGE models
        # mokutil emitting something unparseable rather than failing outright.
        if [[ -n $FAKE_GENHASH_GARBAGE ]]; then
            echo "not-a-crypt-string"
        else
            echo '$6$abcdefghijklmnop$0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwx'
        fi
        ;;
    --import)
        [[ -n $FAKE_IMPORT_FAIL ]] && exit 1
        [[ -z $FAKE_IMPORT_NOOP ]] && : > "$SANDBOX/staged"
        ;;
    --list-new)
        [[ -f $SANDBOX/staged ]] && echo "[key 1]"
        ;;
    --test-key)
        # VERBATIM mokutil 0.7.2 output. Taken from the format strings in the
        # binary, NOT invented: an earlier version of this stub printed a
        # SHA-256 and the phrase "is already enrolled", which is what
        # sbCertTrusted was grepping for -- so the stub and the bug agreed with
        # each other and the case passed while the real thing failed on
        # hardware. If this ever needs changing, read it out of mokutil again.
        if [[ -n $FAKE_KEY_ENROLLED ]]; then
            echo "CA of $2 is already enrolled"
        elif [[ -n $FAKE_KEY_IN_DB ]]; then
            echo "$2 is already in db"
        else
            echo "$2 is not enrolled"
        fi
        ;;
esac
exit 0
EOF

# curl double: writes whatever $FAKE_CURL_BODY says into the -o target. A .auth
# URL gets an authenticated-variable body instead of a certificate, so one stub
# serves both fetch paths; $FAKE_AUTH_FAIL names one variable whose download
# should fail, which is how the "fetch everything before writing anything"
# property gets tested.
cat > "$STUBBIN/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >> "$SANDBOX/calls"
dest=""; url=""
while [[ $# -gt 0 ]]; do
    [[ $1 == -o ]] && { dest="$2"; shift 2; continue; }
    url="$1"; shift
done
[[ -z $dest ]] && exit 0
if [[ $url == *.auth ]]; then
    name="${url##*/}"; name="${name%.auth}"
    if [[ -n $FAKE_AUTH_FAIL && $name == "$FAKE_AUTH_FAIL" ]]; then
        printf '<!DOCTYPE html><h1>404</h1>' > "$dest"
        exit 0
    fi
    if [[ -n $FAKE_AUTH_GARBAGE && $name == "$FAKE_AUTH_GARBAGE" ]]; then
        # Full length, plausible shape, wrong magic: a truncated or mangled
        # download rather than an error page.
        head -c 64 /dev/zero > "$dest"
        exit 0
    fi
    # The real layout, at fixture scale: a 16-byte EFI_TIME, then a
    # WIN_CERTIFICATE_UEFI_GUID whose dwLength (0x18 = 24) covers its 8-byte
    # header and a 16-byte block standing in for the CertType GUID and PKCS#7
    # blob, then the EFI_SIGNATURE_LIST the firmware stores. The validator reads
    # offset 20; sbPkReadback reads the list at 16 + dwLength.
    {
        printf '\xea\x07\x08\x03\x0c\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00'
        printf '\x18\x00\x00\x00\x00\x02\xf1\x0e'
        printf '%-16.16s' "AUTHBODY-$name"
        # db and KEK carry one real EFI_SIGNATURE_LIST: a 64-byte X509 list
        # with one 36-byte entry (a 16-byte owner, then 20 bytes of data).
        if [[ $name != PK ]]; then
            printf '\xa1\x59\xc0\xa5\xe4\x94\xa7\x4a\x87\xb5\xab\x15\x5c\x2b\xf0\x72'
            printf '\x40\x00\x00\x00\x00\x00\x00\x00\x24\x00\x00\x00MICROSOFT-OWNER.'
        fi
        printf '%-20.20s' "ESL-$name-SIGNATURELIST"
    } > "$dest"
    exit 0
fi
case "${FAKE_CURL_BODY:-der}" in
    der)   printf '\x30\x82\x01\x0a\x02\x01\x00' > "$dest" ;;
    html)  printf '<!DOCTYPE html><h1>404</h1>'  > "$dest" ;;
    empty) : > "$dest" ;;
esac
exit 0
EOF

# chattr double. The real one cannot run on the tmpfs sandbox, and the call is
# fire-and-forget in the library, so the stub exists to make "did it clear the
# immutable flag before writing" observable at all.
cat > "$STUBBIN/chattr" <<'EOF'
#!/bin/bash
echo "chattr $*" >> "$SANDBOX/calls"
exit 0
EOF

# dd double: logs argv, then models the firmware storing the write. $FAKE_DD_FAIL
# names one variable whose write should fail and store nothing, so an abort
# mid-sequence can be tested.
cat > "$STUBBIN/dd" <<'EOF'
#!/bin/bash
echo "dd $*" >> "$SANDBOX/calls"
out=""
for a in "$@"; do
    [[ $a == of=* ]] && out="${a#of=}"
done
if [[ -n $FAKE_DD_FAIL && ${out##*/} == "$FAKE_DD_FAIL"-* ]]; then
    exit 1
fi
# APPEND_WRITE (attribute 0x67): firmware adds the signed entries to the
# variable and keeps what was there. Modeled by appending the payload, so the
# old CAs survive and the new CA's DER (carried verbatim inside Microsoft's
# update) becomes findable. Any other attribute byte falls through to the real
# dd, which overwrites. Real firmware refuses a 0x27 write of this payload
# (the signature covers the attribute), but either way the 2011 CAs or the new
# CA go missing, so a regression to a replacing write turns 41b-41d red. $FAKE_APPEND_IGNORED models firmware that accepts
# the write and applies nothing.
in=""
for a in "$@"; do
    [[ $a == if=* ]] && in="${a#if=}"
done
if [[ $(od -An -tx1 -N1 "$in" | tr -d '[:space:]') == 67 ]]; then
    [[ -n $FAKE_APPEND_IGNORED ]] && exit 0
    tail -c +5 "$in" >> "$out" || exit 1
    exit 0
fi
# Authenticated write (0x27). The real dd runs with the same arguments into
# $SANDBOX/handed-<var>, which keeps what the kernel was handed for cases 34-35.
# The variable then holds what firmware keeps: the attribute word plus the
# EFI_SIGNATURE_LIST after the 16 + dwLength descriptor, never the descriptor.
# A GetVariable readback (sbPkReadback) sees exactly that.
name="${out##*/}"; name="${name%%-*}"
handed="$SANDBOX/handed-$name"
args=()
for a in "$@"; do
    [[ $a == of=* ]] && a="of=$handed"
    args+=("$a")
done
# SetVariable replaces the whole variable, so a shorter second write must not
# keep the tail of the first one (the call uses conv=notrunc).
rm -f "$handed"
/usr/bin/dd "${args[@]}" || exit 1
# $FAKE_LIMIT is "<var> <bytes> <how>": what firmware does with a write to that
# variable over that size. refuse fails it. ignore reports success and stores
# nothing. mangle stores junk, then ignores every later write to it.
read -r lvar lmax lhow <<< "$FAKE_LIMIT"
if [[ $name == "$lvar" ]]; then
    [[ -e $SANDBOX/mangled ]] && exit 0
    if [[ $(stat -c %s "$handed") -gt $lmax ]]; then
        case $lhow in
            refuse) exit 1 ;;
            mangle) printf '\x27\x00\x00\x00junk' > "$out"; : > "$SANDBOX/mangled" ;;
        esac
        exit 0
    fi
fi
# $FAKE_SPACE is "<var> <bytes>": a write to that variable fails while db holds
# more than that many bytes, as when the variable store is full.
read -r svar smax <<< "$FAKE_SPACE"
if [[ $name == "$svar" && $(stat -c %s "${out%/*}"/db-*) -gt $smax ]]; then
    exit 1
fi
# $FAKE_PK_DECLINED: dd succeeds, firmware keeps nothing.
[[ $name == PK && -n $FAKE_PK_DECLINED ]] && exit 0
len=$(od -An -tu4 -j20 -N4 "$handed" | tr -d '[:space:]')
{
    head -c 4 "$handed"
    if [[ $name == PK && -n $FAKE_PK_FOREIGN ]]; then
        printf 'ESL-SOMEONE-ELSES-PK'
    else
        tail -c +$((4 + 16 + len + 1)) "$handed"
    fi
} > "$out"
# Writing a PK is what takes a platform out of Setup Mode. $FAKE_PK_KEEPS_SETUP
# models firmware that stores the PK but reports SetupMode=1 until the next
# reset (forums topic 18307).
if [[ $name == PK && -z $FAKE_PK_KEEPS_SETUP ]]; then
    guid="8be4df61-93ca-11d2-aa0d-00e098032b8c"
    printf '\x07\x00\x00\x00\x00' > "${out%/*}/SetupMode-$guid"
fi
# $FAKE_DD_ERR_AFTER_STORE names a variable the firmware stores while the
# write still reports an error.
[[ -n $FAKE_DD_ERR_AFTER_STORE && $name == "$FAKE_DD_ERR_AFTER_STORE" ]] && exit 1
exit 0
EOF

# od double: the real od, except on an efivarfs file over 4096 bytes. There od
# seeks to honor -j, efivarfs refuses, and od exits 1 with nothing skipped.
# Measured on the FOS kernel and init under OVMF (fos#141).
cat > "$STUBBIN/od" <<'EOF'
#!/bin/bash
file="${!#}"
if [[ $file == */efivars/* && $(stat -c %s "$file" 2>/dev/null) -gt 4096 ]]; then
    args=(); skip=""
    for a in "$@"; do
        [[ $a == -j* ]] && { skip=1; continue; }
        args+=("$a")
    done
    /usr/bin/od "${args[@]}" || exit 1
    [[ -z $skip ]]
    exit
fi
exec /usr/bin/od "$@"
EOF

# mount double: records the efivarfs mount into the fake /proc/mounts.
cat > "$STUBBIN/mount" <<'EOF'
#!/bin/bash
echo "mount $*" >> "$SANDBOX/calls"
[[ -n $FAKE_MOUNT_FAIL ]] && exit 1
for a in "$@"; do
    case "$a" in
        "$SANDBOX"/sys/firmware/efi/efivars) echo "efivarfs $a efivarfs rw 0 0" >> "$SANDBOX/proc/mounts" ;;
    esac
done
exit 0
EOF

chmod 755 "$STUBBIN"/*

PASS=0
FAIL=0

# Build a fake firmware. $1 = SetupMode byte, $2 = SecureBoot byte; either may
# be "-" to leave that variable absent. Pass "noefi" as $1 for a BIOS machine.
make_firmware() {
    rm -rf "$SANDBOX/sys" >/dev/null 2>&1
    : > "$SANDBOX/proc/mounts"
    [[ $1 == noefi ]] && return 0
    local dir="$SANDBOX/sys/firmware/efi/efivars"
    mkdir -p "$dir"
    # $3 is the firmware width the kernel reports. Defaults to 64 so every case
    # written before this existed keeps meaning exactly what it meant; "-"
    # models firmware whose size the kernel did not expose at all.
    local bits="${3:-64}"
    [[ $bits != - ]] && echo "$bits" > "$SANDBOX/sys/firmware/efi/fw_platform_size"
    local guid="8be4df61-93ca-11d2-aa0d-00e098032b8c"
    # efivarfs layout: 4-byte LE attribute mask, then the data. Writing the
    # prefix is the point -- a reader that forgets it gets the attributes back
    # instead of the value, and 0x07 would read as "SetupMode=7".
    [[ $1 != - ]] && printf '\x07\x00\x00\x00'"$(printf '\\x%02x' "$1")" > "$dir/SetupMode-$guid"
    [[ $2 != - ]] && printf '\x07\x00\x00\x00'"$(printf '\\x%02x' "$2")" > "$dir/SecureBoot-$guid"
    [[ -z $FAKE_UNMOUNTED ]] && echo "efivarfs $dir efivarfs rw 0 0" >> "$SANDBOX/proc/mounts"
    return 0
}

# Build a db variable holding $1 inside an EFI_SIGNATURE_LIST, the way firmware
# stores it: 4-byte efivarfs attribute prefix, then a 16-byte EFI_CERT_X509_GUID,
# SignatureListSize, SignatureHeaderSize(0), SignatureSize, then a 16-byte owner
# GUID followed by the DER. Built out of the real layout rather than a
# placeholder, because the code under test searches for the certificate's bytes
# and a fake shape would prove nothing.
make_db_with_cert() {
    local cert="$1"
    local dir="$SANDBOX/sys/firmware/efi/efivars"
    local guid="d719b2cb-3d3a-4596-a3bc-dad00e67656f"
    mkdir -p "$dir"
    local certsz sigsz listsz
    certsz=$(stat -c %s "$cert")
    sigsz=$((certsz + 16))
    listsz=$((sigsz + 28))
    {
        printf '\x27\x00\x00\x00'
        printf '\xa1\x59\xc0\xa5\xe4\x94\xa7\x4a\x87\xb5\xab\x15\x5c\x2b\xf0\x72'
        printf "$(printf '\\x%02x\\x%02x\\x%02x\\x%02x' \
            $((listsz & 255)) $(((listsz >> 8) & 255)) $(((listsz >> 16) & 255)) $(((listsz >> 24) & 255)))"
        printf '\x00\x00\x00\x00'
        printf "$(printf '\\x%02x\\x%02x\\x%02x\\x%02x' \
            $((sigsz & 255)) $(((sigsz >> 8) & 255)) $(((sigsz >> 16) & 255)) $(((sigsz >> 24) & 255)))"
        printf '\x44\xe4\x62\xf0\xc9\x51\xe8\x41\x8e\xa3\xd4\x40\x7a\xe3\x8e\x04'
        cat "$cert"
    } > "$dir/db-$guid"
}
# Run a snippet against the sandboxed library and echo its stdout.
lib() {
    (
        export PATH="$STUBBIN:$PATH"
        set +u
        handleError() { echo "HANDLEERROR: $1"; exit 90; }
        handleWarning() { echo "HANDLEWARNING: $1"; }
        # funcs.sh is not sourced here; sbEnroll() uses these two for screen
        # pacing only.
        dots() { :; }
        debugPause() { :; }
        # The staged-MOK banner waits on a read; EOF returns it at once.
        exec </dev/null
        web="http://fog.example/fog/"
        . "$SANDBOX/secureboot-funcs.sh"
        eval "$1"
    )
}

check() {
    local name="$1" got="$2" want="$3"
    if [[ $got == "$want" ]]; then
        echo "PASS: $name"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $name (got \"$got\", want \"$want\")"
        FAIL=$((FAIL + 1))
    fi
}

new_case() {
    FAKE_GENHASH_FAIL=""; FAKE_GENHASH_GARBAGE=""; FAKE_IMPORT_FAIL=""
    FAKE_IMPORT_NOOP=""; FAKE_KEY_ENROLLED=""; FAKE_KEY_IN_DB=""
    FAKE_CURL_BODY="der"; FAKE_MOUNT_FAIL=""; FAKE_UNMOUNTED=""
    FAKE_AUTH_FAIL=""; FAKE_DD_FAIL=""; FAKE_PK_KEEPS_SETUP=""
    FAKE_AUTH_GARBAGE=""; FAKE_APPEND_IGNORED=""
    FAKE_PK_DECLINED=""; FAKE_PK_FOREIGN=""; FAKE_DD_ERR_AFTER_STORE=""
    FAKE_LIMIT=""; FAKE_SPACE=""
    export FAKE_LIMIT FAKE_SPACE
    export FAKE_APPEND_IGNORED FAKE_PK_DECLINED FAKE_PK_FOREIGN FAKE_DD_ERR_AFTER_STORE
    export FAKE_GENHASH_FAIL FAKE_GENHASH_GARBAGE FAKE_IMPORT_FAIL \
           FAKE_IMPORT_NOOP FAKE_KEY_ENROLLED FAKE_KEY_IN_DB FAKE_CURL_BODY \
           FAKE_MOUNT_FAIL FAKE_UNMOUNTED FAKE_AUTH_FAIL FAKE_DD_FAIL \
           FAKE_PK_KEEPS_SETUP FAKE_AUTH_GARBAGE
    rm -f "$SANDBOX/calls" "$SANDBOX/staged" "$SANDBOX/mangled" "$SANDBOX/.mokpwhash" >/dev/null 2>&1
    rm -f "$SANDBOX"/*.auth "$SANDBOX"/.sbauth.* "$SANDBOX"/handed-* >/dev/null 2>&1
    : > "$SANDBOX/calls"
}

# The two namespaces db/KEK/PK live in. Kept here as literals rather than read
# from the library, so a test failure means the library changed, not that the
# test followed it.
GLOBAL_GUID="8be4df61-93ca-11d2-aa0d-00e098032b8c"
SECURITY_GUID="d719b2cb-3d3a-4596-a3bc-dad00e67656f"
EFIVARS="$SANDBOX/sys/firmware/efi/efivars"

# --- firmware state detection ---

# 1. A BIOS/CSM boot has no /sys/firmware/efi at all. Secure Boot is not a
# concept there, and the task must say so rather than guess.
new_case; make_firmware noefi
check "no /sys/firmware/efi -> nonefi" "$(lib 'sbState')" "nonefi"

# 2. Setup Mode is the state the automatic db path needs, so it has to be
# distinguishable from merely "Secure Boot is off".
new_case; make_firmware 1 0
check "SetupMode=1 -> setup" "$(lib 'sbState')" "setup"

# 3. Secure Boot actively enforcing.
new_case; make_firmware 0 1
check "SetupMode=0 SecureBoot=1 -> enforcing" "$(lib 'sbState')" "enforcing"

# 4. User Mode with enforcement off. NOT the same as setup: db stays unwritable
# because the write policy follows the presence of a PK, not the enforcement
# bit. Conflating these two would make Phase 2 attempt a db write that silently
# fails on every machine whose owner merely toggled Secure Boot off.
new_case; make_firmware 0 0
check "SetupMode=0 SecureBoot=0 -> disabled" "$(lib 'sbState')" "disabled"

# 5. Setup Mode wins even with SecureBoot=1 -- firmware can report both during
# a key-clearing cycle, and the writable state is the one that matters.
new_case; make_firmware 1 1
check "SetupMode=1 SecureBoot=1 -> setup" "$(lib 'sbState')" "setup"

# 6. UEFI present but efivarfs will not mount: distinct from nonefi, because it
# is our problem to fix rather than the machine's nature.
new_case; FAKE_UNMOUNTED=1; FAKE_MOUNT_FAIL=1; export FAKE_UNMOUNTED FAKE_MOUNT_FAIL
make_firmware 0 1
check "efivarfs will not mount -> noefivars" "$(lib 'sbState')" "noefivars"

# 7. Unmounted but mountable: sbEnsureEfiVars mounts it and detection proceeds.
new_case; FAKE_UNMOUNTED=1; export FAKE_UNMOUNTED
make_firmware 0 1
check "efivarfs unmounted but mountable -> mounts, then enforcing" "$(lib 'sbState')" "enforcing"

# 8. The 4-byte attribute prefix must be skipped. Reading from offset 0 would
# return the attribute mask (7) instead of the value.
new_case; make_firmware 1 0
check "sbEfiFlag skips the 4-byte attribute prefix" "$(lib 'sbEfiFlag SetupMode')" "1"

# 9. An absent variable is not an error -- firmware need not expose every one.
new_case; make_firmware - 1
check "absent SetupMode -> falls through to SecureBoot" "$(lib 'sbState')" "enforcing"

# --- firmware width ---
#
# What these prove is only that the value is read correctly. The refusal itself
# lives in bin/fog.enrollsb alongside the nonefi and noefivars refusals, which
# are equally out of this harness's reach -- it sources the library, not the
# entry point. And per the note at the foot of this file, no case here can prove
# anything about what a given firmware does.

# 9a. The ordinary case. Every other case in this file relies on this default,
# so a regression that made 64-bit read as anything else would refuse enrollment
# on the hardware the feature is actually for.
new_case; make_firmware 1 0 64
check "fw_platform_size 64 -> 64" "$(lib 'sbPlatformBits')" "64"

# 9b. ia32 UEFI. This is the answer bin/fog.enrollsb refuses on, because no
# signed 32-bit shim or iPXE exists for such a machine to boot -- so enrolling
# would leave it enforceable with nothing signed to load. Note this is firmware
# width, NOT CPU width: the hardware here is usually a 64-bit CPU, which is why
# `uname -m` cannot be used for this.
new_case; make_firmware 1 0 32
check "fw_platform_size 32 -> 32" "$(lib 'sbPlatformBits')" "32"

# 9c. Unreadable width reads as "unknown" and callers proceed. The kernel has
# exposed this since 4.14 so it should not happen on UEFI, and refusing on it
# would break every x86-64 client to guard a case that cannot occur.
new_case; make_firmware 1 0 -
check "absent fw_platform_size -> unknown" "$(lib 'sbPlatformBits')" "unknown"

# 9c-ii. ...and does so silently. Without the readability test the wildcard
# still yields "unknown", so stdout alone cannot tell the two apart -- but bash
# writes "No such file or directory" to stderr on the way, and on a BIOS-booted
# client that is an alarming line printed by a task doing the right thing. This
# is the case that makes the guard load-bearing rather than decorative.
new_case; make_firmware 1 0 -
check "absent fw_platform_size is silent on stderr" \
    "$( ( lib 'sbPlatformBits' ) 2>&1 1>/dev/null )" ""

# 9d. A value that is neither 32 nor 64 is not passed through to a caller that
# only compares against 32. Returning it raw would be a silent third answer.
new_case; make_firmware 1 0 64
echo "banana" > "$SANDBOX/sys/firmware/efi/fw_platform_size"
check "unparseable fw_platform_size -> unknown" "$(lib 'sbPlatformBits')" "unknown"

# --- certificate fetch ---

# 10. A 404 still writes a body, so "the file exists" proves nothing. DER starts
# with an ASN.1 SEQUENCE tag (0x30); an HTML error page does not.
new_case; make_firmware 0 1; FAKE_CURL_BODY=html; export FAKE_CURL_BODY
check "HTML error page is rejected, not treated as a certificate" \
    "$(lib 'sbFetchCert "$SANDBOX/c.der" && echo ok || echo refused')" "refused"

# 11. An empty body is likewise not a certificate.
new_case; make_firmware 0 1; FAKE_CURL_BODY=empty; export FAKE_CURL_BODY
check "empty download is rejected" \
    "$(lib 'sbFetchCert "$SANDBOX/c.der" && echo ok || echo refused')" "refused"

# 12. A real DER body is accepted.
new_case; make_firmware 0 1
check "DER body is accepted" \
    "$(lib 'sbFetchCert "$SANDBOX/c.der" && echo ok || echo refused')" "ok"

# 13. The fingerprint is the SHA-256 of the DER bytes, formatted the way the
# server's Secure Boot page prints it -- the two are compared by eye.
new_case; make_firmware 0 1
printf '\x30\x82\x01\x0a' > "$SANDBOX/fp.der"
WANT_FP="$(sha256sum "$SANDBOX/fp.der" | awk '{print toupper($1)}' | sed 's/../&:/g;s/:$//')"
check "fingerprint is colon-separated uppercase SHA-256 of the DER" \
    "$(lib 'sbCertFingerprint "$SANDBOX/fp.der"')" "$WANT_FP"

# --- already-trusted detection ---

# 14. A key already in the MOK list must short-circuit, or every run sends a
# technician to a blue screen to re-enroll something already trusted.
new_case; make_firmware 0 1; FAKE_KEY_ENROLLED=1; export FAKE_KEY_ENROLLED
check "already-enrolled MOK is detected" \
    "$(lib 'sbCertTrusted "$SANDBOX/fp.der" && echo trusted || echo untrusted')" "trusted"

# 15. THE REGRESSION THIS FILE EXISTS FOR. A machine enrolled through the Setup
# Mode path has the certificate in db and NO MOK entry at all. This case passed
# for a fortnight against a stub that printed the SHA-256 the (wrong) code was
# grepping for; mokutil actually prints a SHA1 there, so on real hardware the
# task went on to stage a MOK, which mokutil refused because the certificate was
# already in db, and the task aborted.
#
# So this now answers the question the way the firmware does: put the
# certificate's real bytes inside a real EFI_SIGNATURE_LIST in a real db
# variable, and require sbCertTrusted to find them. mokutil is told the key is
# NOT enrolled, so only the db path can satisfy it.
new_case; make_firmware 0 1
printf '\x30\x82\x01\x0a\xde\xad\xbe\xef' > "$SANDBOX/fp.der"
make_db_with_cert "$SANDBOX/fp.der"
check "15. certificate present in db (no MOK entry) is detected as trusted" \
    "$(lib 'sbCertTrusted "$SANDBOX/fp.der" && echo trusted || echo untrusted')" "trusted"

# 15b. mokutil's own db verdict is the fallback for firmware whose db this code
# cannot read directly. Matched on the string mokutil really prints.
new_case; make_firmware 0 1; FAKE_KEY_IN_DB=1; export FAKE_KEY_IN_DB
check "15b. mokutil \"is already in db\" is honoured" \
    "$(lib 'sbCertTrusted "$SANDBOX/fp.der" && echo trusted || echo untrusted')" "trusted"

# 15c. A DIFFERENT certificate in db must not read as trusted -- otherwise the
# byte search is matching something incidental rather than this certificate.
new_case; make_firmware 0 1
printf '\x30\x82\x01\x0a\xde\xad\xbe\xef' > "$SANDBOX/other.der"
make_db_with_cert "$SANDBOX/other.der"
printf '\x30\x82\x01\x0a\xca\xfe\xba\xbe' > "$SANDBOX/fp.der"
check "15c. a different certificate in db does not read as trusted" \
    "$(lib 'sbCertTrusted "$SANDBOX/fp.der" && echo trusted || echo untrusted')" "untrusted"

# 16. Neither list -> not trusted.
new_case; make_firmware 0 1
check "key in neither MOK nor db -> untrusted" \
    "$(lib 'sbCertTrusted "$SANDBOX/fp.der" && echo trusted || echo untrusted')" "untrusted"

# --- MOK staging ---

# 17. Happy path.
new_case; make_firmware 0 1
check "17. staging succeeds on the happy path" \
    "$(lib 'sbStageMok "$SANDBOX/fp.der" hunter2 >/dev/null && echo ok || echo refused')" "ok"

# 18. The password must reach mokutil ONLY as a pre-computed hash file. If it
# ever appears on an --import argv it is visible in ps output and in any
# command log, and the change that put it there has reverted the whole reason
# --generate-hash/--hash-file are used.
new_case; make_firmware 0 1
lib 'sbStageMok "$SANDBOX/fp.der" hunter2 >/dev/null' >/dev/null 2>&1
IMPORT_LINE="$(grep -- '--import' "$SANDBOX/calls" 2>/dev/null)"
if [[ -n $IMPORT_LINE && $IMPORT_LINE == *"--hash-file"* && $IMPORT_LINE != *hunter2* ]]; then
    echo "PASS: 18. password never appears on the --import argv"
    PASS=$((PASS + 1))
else
    echo "FAIL: 18. password leaked onto --import argv or --hash-file missing (\"$IMPORT_LINE\")"
    FAIL=$((FAIL + 1))
fi

# 19. --generate-hash must be the non-interactive =PASSWORD form. The bare form
# prompts on a terminal that does not exist in a task, and the task would hang
# until the 60s handleError timeout with no indication why.
new_case; make_firmware 0 1
lib 'sbStageMok "$SANDBOX/fp.der" hunter2 >/dev/null' >/dev/null 2>&1
if grep -q -- '--generate-hash=hunter2' "$SANDBOX/calls" 2>/dev/null; then
    echo "PASS: 19. generate-hash uses the non-interactive =PASSWORD form"
    PASS=$((PASS + 1))
else
    echo "FAIL: 19. generate-hash was not called in its non-interactive form"
    FAIL=$((FAIL + 1))
fi

# 20. Hash generation failing must refuse, and must NOT go on to import.
new_case; make_firmware 0 1; FAKE_GENHASH_FAIL=1; export FAKE_GENHASH_FAIL
GOT="$(lib 'sbStageMok "$SANDBOX/fp.der" hunter2 >/dev/null && echo ok || echo refused')"
if [[ $GOT == refused ]] && ! grep -q -- '--import' "$SANDBOX/calls" 2>/dev/null; then
    echo "PASS: 20. hash generation failure refuses without importing"
    PASS=$((PASS + 1))
else
    echo "FAIL: 20. hash generation failure did not refuse cleanly (got \"$GOT\")"
    FAIL=$((FAIL + 1))
fi

# 21. An unparseable hash must be caught here, not handed to mokutil to fail on
# later with "Failed to parse the string" after the request is half-built.
new_case; make_firmware 0 1; FAKE_GENHASH_GARBAGE=1; export FAKE_GENHASH_GARBAGE
GOT="$(lib 'sbStageMok "$SANDBOX/fp.der" hunter2 >/dev/null && echo ok || echo refused')"
if [[ $GOT == refused ]] && ! grep -q -- '--import' "$SANDBOX/calls" 2>/dev/null; then
    echo "PASS: 21. malformed hash refuses without importing"
    PASS=$((PASS + 1))
else
    echo "FAIL: 21. malformed hash did not refuse cleanly (got \"$GOT\")"
    FAIL=$((FAIL + 1))
fi

# 22. A failing import must refuse.
new_case; make_firmware 0 1; FAKE_IMPORT_FAIL=1; export FAKE_IMPORT_FAIL
check "22. failing import refuses" \
    "$(lib 'sbStageMok "$SANDBOX/fp.der" hunter2 >/dev/null && echo ok || echo refused')" "refused"

# 23. THE silent-failure guard. mokutil exits 0 but staged nothing. Trusting the
# exit status here reports a pending enrollment that does not exist, and the
# technician reboots into a normal boot with no explanation.
new_case; make_firmware 0 1; FAKE_IMPORT_NOOP=1; export FAKE_IMPORT_NOOP
check "23. import exits 0 but stages nothing -> refuse" \
    "$(lib 'sbStageMok "$SANDBOX/fp.der" hunter2 >/dev/null && echo ok || echo refused')" "refused"

# 24. The hash file must not be left behind. It is a crypt string for a password
# the technician is about to type, and /tmp is world-readable.
new_case; make_firmware 0 1
lib 'sbStageMok "$SANDBOX/fp.der" hunter2 >/dev/null' >/dev/null 2>&1
if [[ ! -f $SANDBOX/.mokpwhash ]]; then
    echo "PASS: 24. hash file is removed after staging"
    PASS=$((PASS + 1))
else
    echo "FAIL: 24. hash file left behind at $SANDBOX/.mokpwhash"
    FAIL=$((FAIL + 1))
fi

# --- password selection ---

# 25. A fleet-wide password lets a technician type the same thing down a row of
# machines instead of reading a different string off each screen.
new_case; make_firmware 0 1
check "25. \$sbmokpw is used when set" "$(lib 'sbmokpw=fleetpw; sbMokPassword')" "fleetpw"

# 26. Without one, a usable password is still produced -- the task must not
# depend on a setting the admin may never have seen.
new_case; make_firmware 0 1
GOT="$(lib 'sbMokPassword')"
if [[ ${#GOT} -eq 8 && $GOT =~ ^[A-HJ-NP-Z2-9]+$ ]]; then
    echo "PASS: 26. random fallback password is 8 unambiguous characters"
    PASS=$((PASS + 1))
else
    echo "FAIL: 26. random fallback password was \"$GOT\""
    FAIL=$((FAIL + 1))
fi

# --- the Setup Mode (db) path ---

# 27. A signed variable update is recognized by its
# EFI_VARIABLE_AUTHENTICATION_2 header, not by being non-empty.
new_case; make_firmware 1 0
check "27. a well-formed .auth is accepted" \
    "$(lib 'sbFetchAuthVar db "$SANDBOX/x.auth" && echo ok || echo refused')" "ok"

# 28. An HTML error page is longer than the header it would have to match, so a
# size check alone would pass it. A client that wrote one into db would enroll
# nothing and report success.
new_case; make_firmware 1 0; FAKE_AUTH_FAIL=db; export FAKE_AUTH_FAIL
check "28. an HTML error page is not mistaken for a .auth" \
    "$(lib 'sbFetchAuthVar db "$SANDBOX/x.auth" && echo ok || echo refused')" "refused"

# 29. Right length, wrong magic -- models a truncated or mangled download.
new_case; make_firmware 1 0; FAKE_AUTH_GARBAGE=db; export FAKE_AUTH_GARBAGE
check "29. a body with the wrong wRevision/wCertificateType is refused" \
    "$(lib 'sbFetchAuthVar db "$SANDBOX/x.auth" && echo ok || echo refused')" "refused"

# 30. THE namespace trap. db and dbx live under
# EFI_IMAGE_SECURITY_DATABASE_GUID, while PK/KEK live under the global GUID.
# Writing "db" under the global GUID creates a junk variable that firmware
# ignores -- and efivarfs accepts the write, so it looks like it worked.
new_case; make_firmware 1 0
lib 'sbEnrollDb' >/dev/null 2>&1
if [[ -s $EFIVARS/db-$SECURITY_GUID && ! -e $EFIVARS/db-$GLOBAL_GUID ]]; then
    echo "PASS: 30. db is written under the image-security GUID, not the global one"
    PASS=$((PASS + 1))
else
    echo "FAIL: 30. db went to the wrong namespace"
    FAIL=$((FAIL + 1))
fi

# 31. KEK and PK go under the global GUID.
new_case; make_firmware 1 0
lib 'sbEnrollDb' >/dev/null 2>&1
if [[ -s $EFIVARS/KEK-$GLOBAL_GUID && -s $EFIVARS/PK-$GLOBAL_GUID ]]; then
    echo "PASS: 31. KEK and PK are written under the global GUID"
    PASS=$((PASS + 1))
else
    echo "FAIL: 31. KEK/PK went to the wrong namespace"
    FAIL=$((FAIL + 1))
fi

# 32. Write ORDER, and it is not cosmetic. Writing PK is what leaves Setup Mode;
# after that every write must carry a signature the firmware checks. PK first
# would make the db and KEK writes bounce, leaving a machine that enforces
# Secure Boot and trusts nothing -- recoverable only at the firmware screen.
new_case; make_firmware 1 0
lib 'sbEnrollDb' >/dev/null 2>&1
ORDER="$(grep '^dd ' "$SANDBOX/calls" | sed -n 's#.*of=[^ ]*/\([A-Za-z]*\)-.*#\1#p' | tr '\n' ' ')"
check "32. write order is db, KEK, PK (PK last)" "$ORDER" "db KEK PK "

# 33. The 4-byte attribute prefix must be 0x27 little-endian:
# NV|BS|RT|TIME_BASED_AUTHENTICATED_WRITE_ACCESS. Drop the authenticated bit and
# the firmware stores the payload as raw data instead of applying it as a signed
# update -- which efivarfs accepts without complaint.
new_case; make_firmware 1 0
lib 'sbEnrollDb' >/dev/null 2>&1
check "33. attribute prefix is 0x27 little-endian" \
    "$(od -An -tx1 -N4 "$EFIVARS/db-$SECURITY_GUID" 2>/dev/null | tr -d '[:space:]')" "27000000"

# 34. The .auth body must follow the prefix verbatim. A reader that re-encoded
# or padded it would produce a signature the firmware rejects.
new_case; make_firmware 1 0
lib 'sbEnrollDb' >/dev/null 2>&1
if od -An -c "$SANDBOX/handed-db" 2>/dev/null | tr -d ' \n' | grep -q 'AUTHBODY-db'; then
    echo "PASS: 34. the .auth payload is written verbatim after the prefix"
    PASS=$((PASS + 1))
else
    echo "FAIL: 34. the .auth payload was not written through intact"
    FAIL=$((FAIL + 1))
fi

# 35. efivarfs requires the prefix and payload in ONE write(). bs=<total size>
# with count=1 and iflag=fullblock is what guarantees that; a short read
# otherwise splits it into two writes and the firmware rejects the lot.
new_case; make_firmware 1 0
lib 'sbEnrollDb' >/dev/null 2>&1
DDLINE="$(grep -m1 '^dd .*db-' "$SANDBOX/calls")"
if [[ $DDLINE == *"count=1"* && $DDLINE == *"iflag=fullblock"* && $DDLINE == *"bs="* ]]; then
    echo "PASS: 35. the variable is written as a single full-block dd"
    PASS=$((PASS + 1))
else
    echo "FAIL: 35. dd was not invoked as a single full block (\"$DDLINE\")"
    FAIL=$((FAIL + 1))
fi

# 36. The kernel marks existing efivarfs entries immutable so a stray rm cannot
# brick the firmware. Updating one means clearing that first.
new_case; make_firmware 1 0
mkdir -p "$EFIVARS"; printf '\x27\x00\x00\x00old' > "$EFIVARS/db-$SECURITY_GUID"
lib 'sbEnrollDb' >/dev/null 2>&1
if grep -q -- "chattr -i .*db-$SECURITY_GUID" "$SANDBOX/calls"; then
    echo "PASS: 36. the immutable flag is cleared before rewriting an existing variable"
    PASS=$((PASS + 1))
else
    echo "FAIL: 36. chattr -i was not issued for an existing variable"
    FAIL=$((FAIL + 1))
fi

# 37. Every blob is downloaded BEFORE any is written. A web server hiccup partway
# through should cost nothing; leaving a platform mid-enrollment over one is a
# far worse trade than re-running the fetch.
new_case; make_firmware 1 0; FAKE_AUTH_FAIL=PK; export FAKE_AUTH_FAIL
GOT="$(lib 'sbEnrollDb && echo ok || echo refused')"
if [[ $GOT == refused ]] && ! grep -q '^dd ' "$SANDBOX/calls"; then
    echo "PASS: 37. a failed download writes no variables at all"
    PASS=$((PASS + 1))
else
    echo "FAIL: 37. a failed download still reached the write stage (got \"$GOT\")"
    FAIL=$((FAIL + 1))
fi

# 38. A failure mid-sequence must stop before PK. Stopping there is what keeps
# the machine in Setup Mode -- still booting whatever it booted before, rather
# than enforcing against a half-written database.
new_case; make_firmware 1 0; FAKE_DD_FAIL=KEK; export FAKE_DD_FAIL
GOT="$(lib 'sbEnrollDb && echo ok || echo refused')"
if [[ $GOT == refused ]] && [[ ! -e $EFIVARS/PK-$GLOBAL_GUID ]]; then
    echo "PASS: 38. a mid-sequence failure aborts before the PK write"
    PASS=$((PASS + 1))
else
    echo "FAIL: 38. a failed KEK write did not stop the PK write (got \"$GOT\")"
    FAIL=$((FAIL + 1))
fi

# 39. THE silent-failure guard for this path, mirroring case 23. dd can write
# bytes into efivarfs that the firmware then declines to apply. The PK read
# back through GetVariable is the firmware's answer. SetupMode is not: some
# firmware stores the PK and reports SetupMode=1 until the next reset, and the
# task then said "failed" on an enrolled machine (forums topic 18307).
new_case; make_firmware 1 0; FAKE_PK_KEEPS_SETUP=1
check "39. PK stored, SetupMode still reads 1 -> success" \
    "$(lib 'sbEnrollDb; echo "rc=$?"')" "rc=0"
new_case; make_firmware 1 0; FAKE_PK_KEEPS_SETUP=1
check "39a. ... and the task says why SetupMode still reads 1" \
    "$(lib 'sbEnroll handleError' | grep -c 'still reports Setup Mode')" "1"

new_case; make_firmware 1 0; FAKE_PK_DECLINED=1
check "39b. dd succeeds, firmware keeps no PK -> rc 1 (still Setup Mode)" \
    "$(lib 'sbEnrollDb; echo "rc=$?"')" "rc=1"

new_case; make_firmware 1 0; FAKE_DD_FAIL=PK
check "39c. PK write fails and stores nothing -> rc 1" \
    "$(lib 'sbEnrollDb; echo "rc=$?"')" "rc=1"

new_case; make_firmware 1 0; FAKE_DD_ERR_AFTER_STORE=PK
check "39d. PK stored but dd reports an error -> success" \
    "$(lib 'sbEnrollDb; echo "rc=$?"')" "rc=0"

new_case; make_firmware 1 0; FAKE_PK_FOREIGN=1
check "39e. a PK that is not FOG's after the write -> rc 2" \
    "$(lib 'sbEnrollDb; echo "rc=$?"')" "rc=2"
new_case; make_firmware 1 0; FAKE_PK_FOREIGN=1
GOT="$(lib 'sbEnroll handleError')"
check "39f. ... and the task reports it as unconfirmed" \
    "$(grep -c '^HANDLEERROR: Automatic Secure Boot enrollment could not be confirmed' <<<"$GOT")" "1"
check "39f2. ... without claiming Setup Mode" \
    "$(grep -c 'still in Setup Mode' <<<"$GOT")" "0"

new_case; make_firmware 1 0; FAKE_PK_DECLINED=1
check "39g. no PK stored -> the task says it is still in Setup Mode" \
    "$(lib 'sbEnroll handleError' | grep -c 'still in Setup Mode')" "1"

# 40. Happy path: all three written, firmware left Setup Mode.
new_case; make_firmware 1 0
check "40. enrollment succeeds when the firmware leaves Setup Mode" \
    "$(lib 'sbEnrollDb && echo ok || echo refused')" "ok"

# 40b-40c. The fixtures above share the parser's own reading of dwLength, so
# they cannot catch a wrong one. fixtures/secureboot/ holds a REAL PK.auth from
# efitools' sign-efi-sig-list (throwaway key, not kept) and the PK.esl it
# signed, from cert-to-efi-sig-list. The payload must be exactly that list.
FIXDIR="$HERE/fixtures/secureboot"
new_case; make_firmware 1 0
check "40b. a real PK.auth: the payload is exactly the signed EFI_SIGNATURE_LIST" \
    "$(lib "sbAuthPayloadHex '$FIXDIR/PK.auth'")" "$(od -An -tx1 -v "$FIXDIR/PK.esl" | tr -d '[:space:]')"
{ printf '\x27\x00\x00\x00'; cat "$FIXDIR/PK.esl"; } > "$EFIVARS/PK-$GLOBAL_GUID"
check "40c. a real PK.auth matches the PK the firmware stored from it" \
    "$(lib "sbPkReadback '$FIXDIR/PK.auth'; echo rc=\$?")" "rc=0"

# --- the maker's own db and KEK entries survive Setup Mode (fos#141) ---

# Everything here is hex.
hex() { od -An -tx1 -v | tr -d '[:space:]'; }
X509="a159c0a5e494a74a87b5ab155c2bf072"
SHA256="2616c4c14c509240aca941f936934328"
OEM="00112233445566778899aabbccddeeff"
FOGOWNER="44e462f0c951e8418ea3d4407ae38e04"
le32() { printf '%02x%02x%02x%02x' $(($1 & 255)) $((($1 >> 8) & 255)) $((($1 >> 16) & 255)) $((($1 >> 24) & 255)); }
# One signature list. $1 type; the rest are entries (owner + data), equal size.
siglist() {
    local type="$1"; shift
    local all="" x
    for x in "$@"; do all+="$x"; done
    printf '%s%s00000000%s%s' "$type" "$(le32 $((28 + ${#all} / 2)))" "$(le32 $((${#1} / 2)))" "$all"
}
varfile() { [[ $1 == db ]] && echo "$EFIVARS/db-$SECURITY_GUID" || echo "$EFIVARS/$1-$GLOBAL_GUID"; }
set_var() { printf "$(sed 's/../\\x&/g' <<< "27000000$2")" > "$(varfile "$1")"; }
get_var() { tail -c +5 "$(varfile "$1")" | hex; }
# What the curl double serves for db and KEK.
DBDATA="$(printf 'ESL-db-SIGNATURELIST' | hex)"
FOGDB="$(siglist $X509 "$(printf 'MICROSOFT-OWNER.' | hex)$DBDATA")"
FOGKEK="$(siglist $X509 "$(printf 'MICROSOFT-OWNER.ESL-KEK-SIGNATURELIS' | hex)")"
CERTA="$OEM$(printf 'aa%.0s' {1..300})"
CERTB="$OEM$(printf 'bb%.0s' {1..200})"
HASH1="$OEM$(printf '11%.0s' {1..32})"
HASH2="$OEM$(printf '22%.0s' {1..32})"
OLDFOG="$FOGOWNER$(printf 'cc%.0s' {1..300})"
LA="$(siglist $X509 $CERTA)"
LB="$(siglist $X509 $CERTB)"
enroll() { lib 'sbEnrollDb; echo "rc=$? db=$sbDbKeptCount/$sbDbLost KEK=$sbKekKeptCount/$sbKekLost"'; }
REFUSED="the firmware did not accept them"
UNREAD="FOS could not read the existing entries"

# 65. A certificate, a second list and a two-entry hash list survive in db, and a
# certificate in KEK, each after FOG's own payload.
new_case; make_firmware 1 0
KEEP="$LA$LB$(siglist $SHA256 $HASH1 $HASH2)"
set_var db "$KEEP"; set_var KEK "$LB"
check "65. maker entries are kept" "$(enroll)" "rc=0 db=4/ KEK=1/"
check "65b. ... db: after FOG's payload, byte for byte" "$(get_var db)" "$FOGDB$KEEP"
check "65c. ... KEK too" "$(get_var KEK)" "$FOGKEK$LB"
check "65d. ... in one replacing write each" \
    "$(grep -cE '^dd .*of=[^ ]*/(db|KEK)-' "$SANDBOX/calls") $(head -c 4 "$SANDBOX/handed-db" | hex)" "2 27000000"
new_case; make_firmware 1 0; set_var db "$LA"; set_var KEK "$LB"
check "65e. ... and the task says so" "$(lib 'sbEnroll handleError' | grep -E 'Kept|WARN')" \
    " * Kept 1 db entries this computer already had.
 * Kept 1 KEK entries this computer already had."

# 65f. A real db and KEK are larger than 4096 bytes, where od cannot skip the
# attribute mask on efivarfs.
new_case; make_firmware 1 0
BIG="$(siglist $X509 "$OEM$(printf 'dd%.0s' {1..5000})")"
set_var db "$BIG"; set_var KEK "$BIG"
check "65f. a variable over 4096 bytes is kept" "$(enroll)" "rc=0 db=1/ KEK=1/"
check "65g. ... byte for byte" "$(get_var db)|$(get_var KEK)" "$FOGDB$BIG|$FOGKEK$BIG"

# 66. An entry FOG's payload already carries is not written twice, and neither
# is one the machine holds twice.
new_case; make_firmware 1 0
set_var db "$(siglist $X509 "$OEM$DBDATA")$LA$LA"
check "66. duplicates are dropped" "$(enroll)" "rc=0 db=1/ KEK=0/"
check "66b. ... from db too" "$(get_var db)" "$FOGDB$LA"

# 66c. Only a whole entry is a duplicate. This hash is part of a certificate that
# is kept, so a search in the raw bytes would drop it.
new_case; make_firmware 1 0
INNER="$OEM$(printf 'aa%.0s' {1..32})"
set_var db "$LA$(siglist $SHA256 $INNER)"
check "66c. an entry found inside another one is kept" "$(enroll)" "rc=0 db=2/ KEK=0/"

# 66d. The same data under another type is another entry.
new_case; make_firmware 1 0
set_var db "$(siglist $X509 $HASH1)$(siglist $SHA256 $HASH1)"
check "66d. the type is part of the comparison" "$(enroll)" "rc=0 db=2/ KEK=0/"

# 67. A certificate a FOG server enrolled before is not kept: a retired FOG key
# must not stay trusted. The other entry of its list is, with the size rewritten.
new_case; make_firmware 1 0
set_var db "$(siglist $X509 $OLDFOG $CERTA)"; set_var KEK "$(siglist $X509 $OLDFOG)"
check "67. old FOG certificates are dropped" "$(enroll)" "rc=0 db=1/ KEK=0/"
check "67b. ... and the db list is rebuilt" "$(get_var db)" "$FOGDB$LA"
check "67c. ... and KEK is FOG's own" "$(get_var KEK)" "$FOGKEK"

# 67d. A list with a type header keeps it.
new_case; make_firmware 1 0
HDRLIST="$SHA256$(le32 80)$(le32 4)$(le32 48)deadbeef$HASH1"
set_var db "$HDRLIST"
check "67d. a type header is kept" "$(enroll)|$(get_var db)" "rc=0 db=1/ KEK=0/|$FOGDB$HDRLIST"

# 68. Firmware that refuses the longer variable, or ignores it and reports
# success: that variable gets FOG's own set, the other keeps its entries.
for how in refuse ignore; do
    new_case; make_firmware 1 0; FAKE_LIMIT="KEK 200 $how"
    set_var db "$LA"; set_var KEK "$LB"
    check "68. KEK, $how -> only KEK loses its entries" "$(enroll)" "rc=0 db=1/ KEK=0/$REFUSED"
    check "68b. ... ($how)" "$(get_var db)|$(get_var KEK)" "$FOGDB$LA|$FOGKEK"
    new_case; make_firmware 1 0; FAKE_LIMIT="db 200 $how"
    set_var db "$LA"; set_var KEK "$LB"
    check "68c. db, $how -> only db loses its entries" "$(enroll)" "rc=0 db=0/$REFUSED KEK=1/"
    check "68c2. ... ($how)" "$(get_var db)|$(get_var KEK)" "$FOGDB|$FOGKEK$LB"
    new_case; make_firmware 1 0; FAKE_LIMIT="db 200 $how"; set_var db "$LA"
    check "68d. ... and the task warns ($how)" \
        "$(lib 'sbEnroll handleError' | grep -c '^HANDLEWARNING: Secure Boot keys that only')" "1"
done

# 68e. The longer db goes in, and KEK or PK then has no space. The enrollment
# must not fail for entries it only keeps as a favor.
for var in KEK PK; do
    new_case; make_firmware 1 0; FAKE_SPACE="$var 200"; set_var db "$LA"
    check "68e. no space for $var -> enrolls without the db entries" "$(enroll)" "rc=0 db=0/$REFUSED KEK=0/"
    check "68f. ... db is FOG's own ($var)" "$(get_var db)" "$FOGDB"
done

# 68g. db ends up without FOG's set, while every write reports success. PK must
# not go in: the machine would enforce a db that does not trust FOG.
new_case; make_firmware 1 0; FAKE_LIMIT="db 200 mangle"; set_var db "$LA"
check "68g. a mangled db fails" "$(enroll)" "rc=1 db=0/$REFUSED KEK=0/"
check "68h. ... before KEK and PK" "$(ls "$EFIVARS" | grep -cE '^(KEK|PK)-')" "0"
new_case; make_firmware 1 0; FAKE_LIMIT="db 200 mangle"; set_var db "$LA"
check "68i. ... and the failed task still names the lost entries" \
    "$(lib 'sbEnroll handleError' | grep -cE '^HANDLEWARNING: Secure Boot keys|^HANDLEERROR')" "2"


# 68j. The same with maker entries in KEK too: the retry must read db back.
new_case; make_firmware 1 0; FAKE_LIMIT="db 200 mangle"; set_var db "$LA"; set_var KEK "$LB"
check "68j. a mangled db fails with KEK entries present" "$(enroll | cut -d' ' -f1)" "rc=1"
check "68k. ... no PK, and KEK is untouched" \
    "$(ls "$EFIVARS" | grep -c '^PK-')|$(get_var KEK)" "0|$LB"

# 68l. A PK that is not FOG's (rc 2) is not retried: Setup Mode may be over.
new_case; make_firmware 1 0; FAKE_PK_FOREIGN=1; set_var db "$LA"; set_var KEK "$LB"
check "68l. rc 2 is returned after one attempt" \
    "$(enroll)|$(grep -cE '^dd .*of=[^ ]*/(db|KEK|PK)-' "$SANDBOX/calls")" "rc=2 db=1/ KEK=1/|3"

# 68m. Nothing was replaced, so nothing was lost, and no warning may say so.
for state in "1 0" "0 1"; do
    new_case; make_firmware $state; FAKE_DD_FAIL=db; set_var db "$LA"; set_var KEK "$LB"
    check "68m. every db write refused (SetupMode SecureBoot: $state)" \
        "$(lib 'sbEnrollDb; echo "rc=$?"; sbKeptReport' | grep -E 'rc=|WARN')" "rc=1"
    check "68n. ... both keep what they held" "$(get_var db)|$(get_var KEK)" "$LA|$LB"
done

# 69. A variable that does not parse ends the loop, keeps nothing and still
# enrolls: a zero list size, sizes past the end or near 2^32, a short header, a
# bad entry size.
for bad in "$X509$(le32 0)$(le32 0)$(le32 48)" "$X509$(le32 9999)$(le32 0)$(le32 48)" \
    "${X509}ffffffffffffffffffffffff" "$X509" "$X509$(le32 60)$(le32 0)$(le32 48)$HASH1"; do
    new_case; make_firmware 1 0; set_var db "$bad"; set_var KEK "$bad"
    check "69. malformed (${bad:32:24})" "$(enroll)" "rc=0 db=0/$UNREAD KEK=0/$UNREAD"
    check "69b. ... both are FOG's own" "$(get_var db)|$(get_var KEK)" "$FOGDB|$FOGKEK"
done

# 70. Nothing to keep: no old entries is the common case, and it says nothing.
new_case; make_firmware 1 0
check "70. no existing db or KEK" "$(enroll)" "rc=0 db=0/ KEK=0/"
new_case; make_firmware 1 0
check "70b. ... and the task prints no line about it" \
    "$(lib 'sbEnroll handleError' | grep -cE 'HANDLEWARNING|Kept')" "0"

# 71. Outside Setup Mode (fog.enrollsbforce) the firmware checks the signature,
# so the files go in as signed, and the loss is named.
new_case; make_firmware 0 1; set_var db "$LA"; set_var KEK "$LB"
NOTSETUP="the computer is not in Setup Mode"
check "71. User Mode -> nothing is added" "$(enroll)" "rc=0 db=0/$NOTSETUP KEK=0/$NOTSETUP"
check "71b. ... db is written as signed" "$(get_var db)" "$FOGDB"
check "71c. fog.enrollsbforce reports it on success and on failure" \
    "$(grep -c '^ *sbKeptReport$' "$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.enrollsbforce")" "2"

# --- the Microsoft 2023 CA update (User Mode, append) ---

# Build a db or KEK holding several certificates, one signature list each.
# $1 variable name (db or KEK); the rest are DER files.
make_sigdb() {
    local var="$1"; shift
    local guid="$SECURITY_GUID"
    [[ $var == KEK ]] && guid="$GLOBAL_GUID"
    local tmp="$SANDBOX/.sigdb" out="" f
    : > "$SANDBOX/.sigdb.all"
    for f in "$@"; do
        make_db_with_cert "$f"
        tail -c +5 "$EFIVARS/db-$SECURITY_GUID" >> "$SANDBOX/.sigdb.all"
    done
    { printf '\x27\x00\x00\x00'; cat "$SANDBOX/.sigdb.all"; } > "$tmp"
    mv "$tmp" "$EFIVARS/$var-$guid"
}
in_db() { lib "sbCertInDb '$SBFILES/$1' && echo yes || echo no"; }

# 41. A factory 2011 machine in User Mode gets all three 2023 CAs, by append:
# the 2011 CAs are still there afterward.
new_case; make_firmware 0 1
make_sigdb KEK "$SBFILES/MicCorKEKCA2011.der"
make_sigdb db "$SBFILES/MicWinProPCA2011.der" "$SBFILES/MicCorUEFCA2011.der"
GOT="$(lib 'sbMsDbUpdate; echo "rc=$?"' | tr '\n' ' ')"
check "41. factory 2011 db gets the three 2023 CAs" \
    "$GOT" "WindowsUEFICA2023 MicrosoftUEFICA2023 MicCorOptionROMCA2023 rc=0 "
check "41b. Windows UEFI CA 2023 is now in db" "$(in_db WindowsUEFICA2023.der)" "yes"
check "41c. the 2011 Windows CA survived (append, not replace)" "$(in_db MicWinProPCA2011.der)" "yes"
check "41d. the 2011 UEFI CA survived" "$(in_db MicCorUEFCA2011.der)" "yes"

# 42. One write() per update, as case 35 requires for the Setup Mode path.
# The 0x67 attribute byte is gated by 41c: the dd stub appends only on 0x67,
# so a replacing write drops the 2011 CAs.
DDLINE="$(grep -m1 '^dd .*db-' "$SANDBOX/calls")"
check "42. the update is written as a single full-block dd" \
    "$([[ $DDLINE == *count=1* && $DDLINE == *iflag=fullblock* ]] && echo yes || echo no)" "yes"

# 43. Secure Boot off is still User Mode, and the update applies the same way.
new_case; make_firmware 0 0
make_sigdb KEK "$SBFILES/MicCorKEKCA2011.der"
make_sigdb db "$SBFILES/MicWinProPCA2011.der"
check "43. Secure Boot off: the Windows CA is added" \
    "$(lib 'sbMsDbUpdate; echo "rc=$?"' | tr '\n' ' ')" "WindowsUEFICA2023 rc=0 "

# 44. Only where the 2011 counterpart is trusted. A db with no third-party CA
# does not gain the third-party 2023 CAs.
check "44. no 2011 UEFI CA -> no 2023 UEFI CA added" "$(in_db MicrosoftUEFICA2023.der)" "no"

# 45. Already current: nothing is written.
new_case; make_firmware 0 1
make_sigdb KEK "$SBFILES/MicCorKEKCA2011.der"
make_sigdb db "$SBFILES/MicWinProPCA2011.der" "$SBFILES/WindowsUEFICA2023.der"
GOT="$(lib 'sbMsDbUpdate; echo "rc=$?"' | tr '\n' ' ')"
check "45. db already holds the 2023 CA -> rc 0, nothing added" "$GOT" "rc=0 "
check "45b. ... and nothing was written" "$(grep -c '^dd ' "$SANDBOX/calls")" "0"

# 46. A machine that trusts no Microsoft CA is left alone, KEK or not.
new_case; make_firmware 0 1
make_sigdb db "$SBFILES/MicCorKEKCA2011.der"
check "46. no Microsoft 2011 CA in db -> nothing to do" \
    "$(lib 'sbMsDbUpdate; echo "rc=$?"' | tr '\n' ' ')" "rc=0 "

# 47. KEK without Microsoft's key: no signed update can apply. Refuse before
# writing, with its own code, so the task can say why.
new_case; make_firmware 0 1
make_sigdb KEK "$SBFILES/MicCorUEFCA2011.der"
make_sigdb db "$SBFILES/MicWinProPCA2011.der"
check "47. no Microsoft KEK -> rc 2" "$(lib 'sbMsDbUpdate; echo "rc=$?"' | tr '\n' ' ')" "rc=2 "
check "47b. ... and nothing was written" "$(grep -c '^dd ' "$SANDBOX/calls")" "0"

# 48. THE silent-failure guard, as in cases 23 and 39: the write succeeds and
# the firmware applies nothing. db is re-read, so this is a failure.
new_case; make_firmware 0 1; FAKE_APPEND_IGNORED=1
make_sigdb KEK "$SBFILES/MicCorKEKCA2011.der"
make_sigdb db "$SBFILES/MicWinProPCA2011.der"
check "48. write accepted but not applied -> rc 1" \
    "$(lib 'sbMsDbUpdate; echo "rc=$?"' | tr '\n' ' ')" "rc=1 "

# 49. A failed write stops the sequence.
new_case; make_firmware 0 1; FAKE_DD_FAIL=db; export FAKE_DD_FAIL
make_sigdb KEK "$SBFILES/MicCorKEKCA2011.der"
make_sigdb db "$SBFILES/MicWinProPCA2011.der" "$SBFILES/MicCorUEFCA2011.der"
check "49. failed write -> rc 1 after one attempt" \
    "$(lib 'sbMsDbUpdate; echo "rc=$?"' | tr '\n' ' ')|$(grep -c '^dd ' "$SANDBOX/calls")" "rc=1 |1"

# 50. The shipped update files are what they claim: each is an
# EFI_VARIABLE_AUTHENTICATION_2 and carries its CA's DER verbatim.
hexof() { od -An -tx1 -v "$1" | tr -d '[:space:]'; }
for pair in DBUpdate2024.bin:WindowsUEFICA2023.der DBUpdate3P2023.bin:MicrosoftUEFICA2023.der \
            DBUpdateOROM2023.bin:MicCorOptionROMCA2023.der; do
    u="${pair%%:*}"; c="${pair##*:}"
    hdr="$(od -An -tx1 -j20 -N4 "$SBFILES/$u" | tr -d '[:space:]')"
    case $(hexof "$SBFILES/$u") in
        *"$(hexof "$SBFILES/$c")"*) has=yes ;;
        *) has=no ;;
    esac
    check "50. $u is an AUTH_2 update carrying $c" "$hdr/$has" "0002f10e/yes"
done

# --- sbEnroll(): the whole task, and registration (fogproject#1860) ---
#
# sbEnroll() is what bin/fog.enrollsb runs and what registration runs. These
# drive it end to end through the stubs and read back $sbOutcome, which the task
# hands to sbReport. A "db" here for a machine that only had a request STAGED is
# the regression that matters most: the server would record the machine as
# enrolled, and an administrator would turn Secure Boot on and lose the boot.
outcome() { lib "sbEnroll $1 >/dev/null; echo \"rc=\$? outcome=\$sbOutcome\""; }

# 51. Setup Mode: written straight into db.
new_case; make_firmware 1 0
check "51. Setup Mode -> outcome db" "$(outcome handleError)" "rc=0 outcome=db"

# 52. Already trusted: nothing enrolled, nothing staged.
new_case; make_firmware 0 0; FAKE_KEY_IN_DB=1
check "52. already trusted -> outcome trusted" "$(outcome handleError)" "rc=0 outcome=trusted"
check "52b. ... and no request was staged" "$(grep -c -- '--import' "$SANDBOX/calls")" "0"

# 52c. Setup Mode with the certificate already in db or MokList: still enrolled.
# In Setup Mode nothing is enforced, so "already trusted" must not stop the task
# before it writes the PK. Before the fix it reported trusted and left the
# machine in Setup Mode (fogproject#1267).
for fake in FAKE_KEY_IN_DB FAKE_KEY_ENROLLED; do
    new_case; make_firmware 1 0; export "$fake=1"
    check "52c. Setup Mode, $fake -> outcome db" "$(outcome handleError)" "rc=0 outcome=db"
    check "52c. ... and the PK was written ($fake)" \
        "$([[ -s $SANDBOX/handed-PK ]] && echo yes)" "yes"
done

# 53. User Mode, Secure Boot off: a request is staged, and it says mok.
new_case; make_firmware 0 0
check "53. staged request -> outcome mok, never db" "$(outcome handleError)" "rc=0 outcome=mok"
check "53b. ... and the request really is staged" "$([[ -f $SANDBOX/staged ]] && echo yes)" "yes"

# 54. The banner warns that a missed MokManager prompt discards the request.
# shim's MokManager deletes MokNew before its 10-second countdown, so this is
# the difference between a technician waiting for the screen and one who
# finds, after an unattended imaging reboot, that nothing was ever enrolled.
new_case; make_firmware 0 0
check "54. the staged-request banner names the 10-second window" \
    "$(lib 'sbEnroll handleError' | grep -c 'within 10 seconds')" "1"

# 55. A failure under handleError aborts: this is the task's behavior.
new_case; make_firmware 0 0; FAKE_IMPORT_FAIL=1
check "55. handleError: a failed staging aborts" \
    "$(lib 'sbEnroll handleError >/dev/null; echo returned' | tail -1)" ""
check "55b. ... through handleError" \
    "$(lib 'sbEnroll handleError' | grep -c '^HANDLEERROR: The MOK enrollment request was NOT staged')" "1"

# 56. The same failure under handleWarning returns 1 and leaves no outcome, so
# registration carries on and nothing reads it as enrolled.
new_case; make_firmware 0 0; FAKE_IMPORT_FAIL=1
check "56. handleWarning: a failed staging returns 1 with no outcome" \
    "$(outcome handleWarning)" "rc=1 outcome="

# 57. The refusals before the certificate fetch also return under a non-fatal
# handler, instead of falling through into the enrollment.
new_case; make_firmware 0 0 32
check "57. handleWarning: 32-bit UEFI returns 1 and enrolls nothing" \
    "$(outcome handleWarning)|$(grep -c '^curl ' "$SANDBOX/calls")" "rc=1 outcome=|0"

# --- sbEnrollWrote: did this run write state that needs a reboot? ---
#
# continueIntoTask() (funcs.sh) deploys in the registration boot only when
# sbEnrollWrote is 0. A db write or a staged MOK request only takes effect after
# a reboot, so a deploy in this boot would run before it. "Already trusted"
# writes nothing. The cases that expect 0 start the variable at 1, to prove
# sbEnroll resets it. The cases that expect 1 start it at 0, to prove sbEnroll sets it.
wrote() { lib "sbEnrollWrote=${2:-1}; sbEnroll $1 >/dev/null; echo \"wrote=\$sbEnrollWrote\""; }

# 64. Setup Mode: db was written.
new_case; make_firmware 1 0
check "64. Setup Mode db write -> sbEnrollWrote=1" "$(wrote handleError 0)" "wrote=1"

# 64b. A staged MOK request.
new_case; make_firmware 0 0
check "64b. staged MOK request -> sbEnrollWrote=1" "$(wrote handleError 0)" "wrote=1"

# 64c. Already trusted: nothing written, and a stale 1 is cleared.
new_case; make_firmware 0 0; FAKE_KEY_IN_DB=1
check "64c. already trusted -> sbEnrollWrote=0" "$(wrote handleError)" "wrote=0"

# 64d. A staging that failed may still have touched firmware state, so the flag
# is set before the attempt. A wrong 1 costs one reboot; a wrong 0 deploys on
# firmware that changed this boot.
new_case; make_firmware 0 0; FAKE_IMPORT_FAIL=1
check "64d. failed staging -> sbEnrollWrote=1" "$(wrote handleWarning 0)" "wrote=1"

# 64e. The Microsoft 2023 CA append is a db write. The certificate is already
# trusted here, so the append is the only write in this run.
new_case; make_firmware 0 1; FAKE_KEY_IN_DB=1
make_sigdb KEK "$SBFILES/MicCorKEKCA2011.der"
make_sigdb db "$SBFILES/MicWinProPCA2011.der"
check "64e. Microsoft CA append -> sbEnrollWrote=1" "$(wrote handleError 0)" "wrote=1"

# 64f. A failed append may have written too.
new_case; make_firmware 0 1; FAKE_KEY_IN_DB=1; FAKE_DD_FAIL=db; export FAKE_DD_FAIL
make_sigdb KEK "$SBFILES/MicCorKEKCA2011.der"
make_sigdb db "$SBFILES/MicWinProPCA2011.der"
check "64f. failed Microsoft CA append -> sbEnrollWrote=1" "$(wrote handleWarning 0)" "wrote=1"

# 64g. A db that already holds the 2023 CAs is not written, so a machine with
# current CAs does not reboot for nothing.
new_case; make_firmware 0 1; FAKE_KEY_IN_DB=1
make_sigdb KEK "$SBFILES/MicCorKEKCA2011.der"
make_sigdb db "$SBFILES/MicWinProPCA2011.der" "$SBFILES/WindowsUEFICA2023.der"
check "64g. current Microsoft CAs, trusted cert -> sbEnrollWrote=0" "$(wrote handleError 0)" "wrote=0"

# --- sbEnrollAtRegistration(): the opt-in gate ---
# callServer and $mac are stubbed so case 60 can see a report if one is sent:
# funcs.sh is not sourced here, and without them sbReport would fail silently.
reg() {
    lib "callServer() { echo \"callServer \$*\" >> \"\$SANDBOX/calls\"; serverBody='##ok'; }
         mac=00:11:22:33:44:55; sbenroll='$1'; sbEnrollAtRegistration
         echo \"rc=\$? outcome=\$sbOutcome\""
}

# 58. Off unless asked: registration must behave exactly as it did before.
for v in "" 0 1 yes; do
    new_case; make_firmware 0 0
    got="$(reg "$v")"
    check "58. sbenroll='$v' does nothing" "$got|$(wc -l < "$SANDBOX/calls")" "rc=0 outcome=|0"
done

# 59. Asked for: enrolls through the same path as the task.
new_case; make_firmware 0 0
check "59. sbenroll=true stages a request" "$(reg true | tail -1)" "rc=0 outcome=mok"

# 60. ... and does NOT report. The endpoint only accepts a report while an
# Enroll Secure Boot task is in flight, and registration has none.
new_case; make_firmware 0 0
reg true >/dev/null
check "60. registration posts no enrollment report" \
    "$(grep -c 'secureboot.report.php' "$SANDBOX/calls")" "0"

# 61. BIOS and 32-bit UEFI are skipped in one line, not warned about: with
# sbenroll=true fleet-wide, each would otherwise sit through a one-minute warning.
new_case; make_firmware noefi
got="$(reg true)"
check "61. BIOS machine: skipped, no warning" \
    "$(grep -c 'Skipped' <<<"$got")|$(grep -c 'HANDLE' <<<"$got")|${got##*$'\n'}" "1|0|rc=0 outcome="
new_case; make_firmware 0 0 32
got="$(reg true)"
check "61b. 32-bit UEFI: skipped, no warning" \
    "$(grep -c 'Skipped' <<<"$got")|$(grep -c 'HANDLE' <<<"$got")|${got##*$'\n'}" "1|0|rc=0 outcome="

# 62. A failure during registration warns and returns; it never aborts.
new_case; make_firmware 0 0; FAKE_IMPORT_FAIL=1
got="$(reg true)"
check "62. registration: a failed staging warns and returns" \
    "$(grep -c '^HANDLEWARNING' <<<"$got")|${got##*$'\n'}" "1|rc=1 outcome="

# 63. A random password holds the screen until Enter. S99fog reboots the moment
# the script returns, so without the hold it was readable for about two seconds
# (measured in a VM through Quick Registration). A fleet password set with
# $sbmokpw is already known, so nothing waits.
new_case; make_firmware 0 0
check "63. random password: the banner waits for Enter" \
    "$(lib 'sbEnroll handleError' | grep -c 'Press Enter to reboot')" "1"
new_case; make_firmware 0 0
check "63b. \$sbmokpw set: no wait" \
    "$(lib 'sbmokpw=fleetpw; sbEnroll handleError' | grep -c 'Press Enter to reboot')" "0"

# Use the same served fixture bytes to construct a registration response.
new_case
make_firmware 1 0
hashes=$(lib '
    sbFetchCert "$SANDBOX/cert"
    sha256sum "$SANDBOX/cert" | cut -d" " -f1
    for v in db KEK PK; do
        sbFetchAuthVar "$v" "$SANDBOX/$v.fixture"
        sha256sum "$SANDBOX/$v.fixture" | cut -d" " -f1
    done' | paste -sd' ' -)
export hashes

nonce=$(printf "%064d" 42)
export nonce

registration() {
    lib "
        sbenroll='$1'; serverStatus='${2-200}'
        serverBody=\"${3-#!register-ok-v1 42 setup $hashes $nonce}\"
        sbRegistrationReply
        serverBody='inventory response'
        callServer() {
            echo \"registration report \$2\" >> \"\$SANDBOX/calls\"
            echo \"registration timeout \$3 \$4\" >> \"\$SANDBOX/calls\"
            serverBody='##ok'
            case '${4-0}' in
                1) serverBody=''; return 1 ;;
                once) [[ \$(grep -c '^registration report ' \"\$SANDBOX/calls\") -gt 1 ]] || { serverBody=''; return 1; } ;;
            esac
            return 0
        }
        sbEnrollAtRegistration mac=00:11:22:33:44:55
        echo \"outcome=\$sbOutcome wrote=\$sbEnrollWrote\"
    "
}

for trust in none FAKE_KEY_IN_DB FAKE_KEY_ENROLLED; do
    new_case; make_firmware 1 0; FAKE_PK_KEEPS_SETUP=1
    [[ $trust == none ]] || export "$trust=1"
    got=$(registration "")
    check "registration Setup Mode with trust=$trust writes db/KEK/PK and reports once" \
        "$(grep -c '^dd ' "$SANDBOX/calls")|$(grep -c '^mokutil ' "$SANDBOX/calls")|$(grep -c '^registration report .*result=db' "$SANDBOX/calls")|${got##*$'\n'}" \
        '3|0|1|outcome=db wrote=1'
done
for reply in 'Done, without imaging!' 'Conflicting hardware' '#!register-ok-v1 42' '#!register-ok-v1 42 unknown'; do
    new_case; make_firmware 1 0
    registration "" 200 "$reply" >/dev/null
    check "no enrollment without a recognized opt-in ($reply)" "$(wc -l < "$SANDBOX/calls")" "0"
done
for scenario in user-enabled user-disabled bios unreadable ia32; do
    new_case
    case $scenario in
        user-enabled) make_firmware 0 1 ;;
        user-disabled) make_firmware 0 0 ;;
        bios) make_firmware noefi ;;
        unreadable) make_firmware 1 0; rm -f "$EFIVARS/SetupMode-$GLOBAL_GUID" ;;
        ia32) make_firmware 1 0 32 ;;
    esac
    registration "" >/dev/null
    check "$scenario does not request a completion window" "$(lib 'sbRegistrationRequest')" '&regsb=0&regsbnonce=1'
    check "$scenario skips writes and MOK and closes a previously opened window" \
        "$(grep -Ec '^(dd |mokutil )' "$SANDBOX/calls")|$(grep -c "result=none&nonce=$nonce$" "$SANDBOX/calls")" '0|1'
done
new_case; make_firmware 0 0
got=$(registration true)
check "legacy wins and stages MOK only once" \
    "$(grep -c 'mokutil --import' "$SANDBOX/calls")|$(grep -c "result=none&nonce=$nonce$" "$SANDBOX/calls")|${got##*$'\n'}" \
    '1|1|outcome=mok wrote=1'

for failure in FAKE_AUTH_FAIL=PK FAKE_DD_FAIL=KEK FAKE_PK_DECLINED=1 FAKE_PK_FOREIGN=1; do
    new_case; make_firmware 1 0; export "$failure"
    wrote=1
    [[ $failure != FAKE_AUTH_FAIL=* ]] || wrote=0
    got=$(registration "")
    check "$failure warns, closes the window and tracks a possible write" \
        "$(grep -c '^HANDLEWARNING:' <<< "$got")|$(grep -c "result=none&nonce=$nonce$" "$SANDBOX/calls")|${got##*$'\n'}" \
        "1|1|outcome= wrote=$wrote"
done

new_case; make_firmware 1 0
got=$(registration "" 200 "#!register-ok-v1 42 setup $hashes $nonce" 1)
check "a lost report response does not trigger a second firmware write" \
    "$(grep -c '^dd ' "$SANDBOX/calls")|$(grep -c 'did not confirm the report' <<< "$got")|${got##*$'\n'}" \
    '3|1|outcome=db wrote=1'

new_case; make_firmware 0 0
got=$(registration true 200 '#!register-ok-v1 42 setup-unavailable')
check "combined User Mode retains legacy MOK and opens no window" \
    "$(grep -c 'mokutil --import' "$SANDBOX/calls")|$(grep -c '^registration report ' "$SANDBOX/calls")" '1|0'

new_case; make_firmware 1 0
registration true 200 '#!register-refused-v1' >/dev/null
check "explicit refusal does not fall back to legacy enrollment" "$(wc -l < "$SANDBOX/calls")" "0"

new_case; make_firmware 1 0
check "Setup Mode requests a completion window" "$(lib 'sbRegistrationRequest')" '&regsb=1&regsbnonce=1'
got=$(registration true 200 "#!register-ok-v1 42 setup $hashes $nonce" once)
check "both options write once and retry only the same report after a lost response" \
    "$(grep -c '^dd ' "$SANDBOX/calls")|$(grep -c 'result=db' "$SANDBOX/calls")|$(grep '^registration report ' "$SANDBOX/calls" | sort -u | wc -l)|$(grep -c '^registration timeout 5 stdin$' "$SANDBOX/calls")|$(grep -c 'recorded by FOG' <<< "$got")" '3|2|1|2|1'

new_case; make_firmware 1 0
rm -f "$EFIVARS/SecureBoot-$GLOBAL_GUID"
got=$(registration true 200 '#!register-ok-v1 42 setup-unavailable')
check "server-side manifest failure cannot downgrade combined Route C to unverified writes" \
    "$(grep -Ec '^(dd |mokutil |registration report)' "$SANDBOX/calls")|$(grep -c '^HANDLEWARNING:' <<< "$got")" '0|1'

new_case; make_firmware 1 0
badHashes="${hashes% *} $(printf '%064d' 0)"
for legacy in "" true; do
    new_case; make_firmware 1 0
    got=$(registration "$legacy" 200 "#!register-ok-v1 42 setup $badHashes $nonce")
    check "changed AuthVar fails before writing with sbenroll='$legacy'" \
        "$(grep -Ec '^(dd |mokutil )' "$SANDBOX/calls")|$(grep -c 'PK.auth does not match' <<< "$got")|$(grep -c "result=none&nonce=$nonce$" "$SANDBOX/calls")" '0|1|1'
done

new_case; make_firmware 1 0
got=$(lib '
    eval "$(declare -f sbState | sed "1s/sbState/sbStateFromFixture/")"
    sbState() {
        local n
        n=$(cat "$SANDBOX/state-reads" 2>/dev/null || echo 0)
        echo "$((n + 1))" > "$SANDBOX/state-reads"
        if [[ $n -ge 2 ]]; then
            echo disabled
        else
            sbStateFromFixture "$@"
        fi
    }
    serverStatus=200
    serverBody="#!register-ok-v1 42 setup $hashes $nonce"
    sbRegistrationReply
    callServer() { serverBody="##ok"; }
    sbEnrollAtRegistration mac=00:11:22:33:44:55')
check "losing Setup Mode after the downloads cannot write or stage MOK" \
    "$(grep -Ec '^(dd |mokutil )' "$SANDBOX/calls")|$(grep -c 'no longer reports Setup Mode' <<< "$got")" '0|1'

new_case; make_firmware 1 0
got=$(registration "" 200 "#!register-ok-v1 42 setup $hashes $nonce")
check "registration returns the nonce in the report without printing it" \
    "$(grep -c "result=db&nonce=$nonce&cert=" "$SANDBOX/calls")|$(grep -c "$nonce" <<< "$got")" '1|0'

new_case; make_firmware 1 0
got=$(registration true 200 "#!register-ok-v1 42 setup $hashes")
check "an older nonce-less manifest cannot fall back to legacy writes" \
    "$(grep -Ec '^(dd |registration report)' "$SANDBOX/calls")|$(grep -c '^HANDLEWARNING:' <<< "$got")" '0|1'
check "malformed and duplicate replies keep nonce out of the console output" "$(lib '
    serverStatus=200
    serverBody=$(printf "OK\n#!register-ok-v1 42 setup %s %s\n#!register-ok-v1 42 setup %s %s" "$hashes" "$nonce" "$hashes" "$nonce")
    sbRegistrationReply
    printf "%s|%s" "$sbRegistrationMode" "$sbRegistrationMessage"')" 'setup-unavailable|OK'

check "HTTP error output also omits a nonce-bearing protocol line" "$(lib '
    serverStatus=500
    serverBody=$(printf "Error\n#!register-ok-v1 42 setup %s %s" "$hashes" "$nonce")
    sbRegistrationReply
    printf "%s|%s" "$sbRegistrationMode" "$sbRegistrationMessage"')" 'refused|Error'

new_case; make_firmware 1 0
check "native Enroll task retains the original success guidance" \
    "$(lib 'sbEnroll handleError' | grep -c 'The machine has left Setup Mode. Secure Boot enforcement takes effect on')" '1'

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
