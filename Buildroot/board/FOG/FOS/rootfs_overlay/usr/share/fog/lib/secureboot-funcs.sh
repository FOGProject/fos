#!/bin/bash
# Secure Boot enrollment helpers.
#
# Deliberately a separate library rather than more of funcs.sh: this shares no
# state, no vocabulary and no failure modes with the imaging engine, and
# funcs.sh is already ~3600 lines. Sourced by bin/fog.enrollsb,
# bin/fog.enrollsbforce and the two registration scripts.
#
# The central constraint this file is built around (see docs/adr/0009):
# shim's MokList is a BOOT-SERVICES-ONLY variable, so the running OS cannot
# write it -- only MokManager, in boot services, can promote MokNew into
# MokList, and it demands the one-time password as proof of physical presence.
# So nothing here "enrolls a MOK". It STAGES a request that a human then
# confirms at the MokManager screen. Fully automatic enrollment is the db path
# (Setup Mode), which is Phase 2 and lands beside this.

# The EFI global variable namespace. SetupMode, SecureBoot, PK and KEK live
# under it; efivarfs names entries "<Name>-<guid>".
sbEfiGlobalGuid="8be4df61-93ca-11d2-aa0d-00e098032b8c"
# db and dbx live in their own namespace (EFI_IMAGE_SECURITY_DATABASE_GUID), NOT
# the global one. Writing "db" under the global GUID creates a junk variable
# that firmware ignores and reports success doing it, so the two are kept as
# separate constants rather than one default with an exception.
sbEfiSecurityGuid="d719b2cb-3d3a-4596-a3bc-dad00e67656f"
sbEfiVarDir="/sys/firmware/efi/efivars"

# Mount efivarfs if it is not already up.
#
# fstab covers the normal case, but this is cheap insurance and it is also what
# makes the difference between "this machine has no EFI variables" and "this
# init forgot to mount them" diagnosable. A BIOS-booted client has no
# /sys/firmware/efi at all and returns 1 here -- that is not an error, it is
# the answer.
#
# Returns 0 when EFI variables are readable, 1 when the machine is not UEFI,
# 2 when it is UEFI but efivarfs could not be mounted.
sbEnsureEfiVars() {
    [[ -d /sys/firmware/efi ]] || return 1
    grep -q " ${sbEfiVarDir} efivarfs " /proc/mounts 2>/dev/null && return 0
    mkdir -p "$sbEfiVarDir" >/dev/null 2>&1
    mount -t efivarfs efivarfs "$sbEfiVarDir" >/dev/null 2>&1
    grep -q " ${sbEfiVarDir} efivarfs " /proc/mounts 2>/dev/null && return 0
    return 2
}
# Read a one-byte EFI global variable and echo its value.
#
# efivarfs entries are a 4-byte little-endian attribute mask followed by the
# variable data, so the payload of a boolean flag like SetupMode is byte 5.
# Echoes nothing and returns 1 if the variable does not exist -- firmware is
# not required to expose every variable, and an absent SetupMode is a real
# state, not a failure.
#
# $1 the variable name, e.g. SetupMode
sbEfiFlag() {
    local name="$1"
    [[ -z $name ]] && handleError "No variable name passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local path="${sbEfiVarDir}/${name}-${sbEfiGlobalGuid}"
    [[ -r $path ]] || return 1
    od -An -tu1 -j4 -N1 "$path" 2>/dev/null | tr -d '[:space:]'
}
# Echo this machine's Secure Boot posture as a single word.
#
# The four answers drive everything downstream, so they are named rather than
# left as a pair of flags a caller has to re-derive:
#
#   nonefi    BIOS/CSM boot -- Secure Boot is not a concept here
#   noefivars UEFI, but the variables are unreadable (efivarfs would not mount)
#   setup     Setup Mode: PK absent, db/KEK/PK are writable without a signature.
#             This is the state the automatic db path (Phase 2) needs.
#   enforcing User Mode with Secure Boot ON
#   disabled  User Mode with Secure Boot OFF
#
# Note that "disabled" does NOT mean db is writable: db/KEK/PK are
# authenticated variables and their write policy is enforced from the presence
# of a PK, not from whether Secure Boot enforcement is switched on. Turning
# Secure Boot off in firmware buys nothing here. Only Setup Mode does.
sbState() {
    local setup="" sb=""
    sbEnsureEfiVars
    case $? in
        1) echo "nonefi"; return 0 ;;
        2) echo "noefivars"; return 0 ;;
    esac
    setup=$(sbEfiFlag SetupMode)
    sb=$(sbEfiFlag SecureBoot)
    if [[ ${1-} == strict && ( $setup != [01] || $sb != [01] ) ]]; then
        echo "noefivars"
        return 0
    fi
    [[ $setup == 1 ]] && { echo "setup"; return 0; }
    [[ $sb == 1 ]] && { echo "enforcing"; return 0; }
    echo "disabled"
}
# Echo the width of the UEFI firmware in bits: "32", "64" or "unknown".
#
# This is FIRMWARE width, not CPU width, and the distinction is the whole point:
# ia32 UEFI overwhelmingly runs on 64-bit CPUs (Bay Trail and Cherry Trail
# tablets are the common case), so `uname -m` answers a different question and
# answers this one wrongly. fw_platform_size is the firmware's own declaration.
#
# Why FOS cares at all: no Microsoft-signed 32-bit shim and no signed 32-bit
# iPXE exist, so there is no Secure Boot chain an ia32 machine can boot. See the
# refusal in bin/fog.enrollsb for what that means for enrollment.
#
# The kernel has exposed fw_platform_size on every EFI boot since 4.14 and FOS
# runs 6.x, so on UEFI it is always readable. "unknown" therefore means a BIOS
# boot -- which sbState() has already caught by the time anything asks -- or
# something unforeseen. Callers should proceed on "unknown" rather than refuse:
# guessing wrong in that direction breaks x86-64 clients, which is the far more
# expensive mistake.
sbPlatformBits() {
    local path="/sys/firmware/efi/fw_platform_size"
    local bits=""
    # The readability test is what keeps a BIOS boot quiet. Reading a missing
    # file leaves $bits empty and would reach "unknown" through the wildcard
    # below anyway, but bash writes "No such file or directory" to stderr on the
    # way -- and on a BIOS-booted client that is a scary-looking line under a
    # task that is behaving correctly.
    [[ -r $path ]] || { echo "unknown"; return 0; }
    read -r bits < "$path"
    case $bits in
        32|64) echo "$bits" ;;
        *) echo "unknown" ;;
    esac
    return 0
}
# Download the server's Secure Boot certificate to $1.
#
# The certificate is public by design -- it is the thing the server publishes
# for exactly this purpose -- so there is nothing sensitive in transit here.
# The check that matters is the fingerprint comparison the caller does next,
# not the transport.
#
# $1 destination path
sbFetchCert() {
    local dest="$1"
    [[ -z $dest ]] && handleError "No destination passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $web ]] && handleError "No web root known, cannot fetch the certificate (${FUNCNAME[0]})"
    rm -f "$dest" >/dev/null 2>&1
    fog.curl -Ls -o "$dest" "${web}service/secureboot/MOK.der" >/dev/null 2>&1
    # A 404 still writes a file, so existence proves nothing. DER certificates
    # start with an ASN.1 SEQUENCE tag (0x30); an HTML error page does not.
    [[ -s $dest ]] || return 1
    [[ $(od -An -tx1 -N1 "$dest" 2>/dev/null | tr -d '[:space:]') == 30 ]] || return 1
    return 0
}
# Echo the SHA-256 of a DER certificate, uppercase and colon-separated.
#
# The SHA-256 of the DER bytes IS the certificate fingerprint, so no openssl
# round trip is needed -- which matters because the x86 init builds libopenssl
# without the openssl CLI (BR2_PACKAGE_LIBOPENSSL_BIN is set only for x64 and
# arm64, for fog.fwdbx). This is the same value the server's Secure Boot page
# prints from hash_file('sha256').
#
# $1 path to the DER certificate
sbCertFingerprint() {
    local cert="$1"
    [[ -z $cert ]] && handleError "No certificate passed (${FUNCNAME[0]})\n   Args Passed: $*"
    sha256sum "$cert" 2>/dev/null | awk '{print toupper($1)}' | sed 's/../&:/g;s/:$//'
}
# Tell the server what this enrollment actually did.
#
# WHY THIS IS NOT INFERRED FROM THE TASK COMPLETING
#
# fog.enrollsb has three exits and every one of them ends with the same
# argument-free `. /bin/fog.nonimgcomplete`, so from the server all three look
# identical: the task completed. They are not remotely the same thing.
#
#   db       the machine was in Setup Mode, `db` was written, it IS enrolled
#   trusted  it already trusted this certificate; nothing was enrolled, but the
#            trust is real and is worth recording
#   mok      a request was STAGED. The machine is NOT enrolled and will not
#            boot with Secure Boot on until a human confirms it at MokManager
#
# Recording the third as an enrollment is a lie an administrator acts on: they
# turn Secure Boot on in firmware and the machine stops booting. So the outcome
# is reported by the only party that knows it, which is this one.
#
# Best-effort by design. A server too old to have the endpoint answers 404 and
# a server that never hears us changes nothing -- in both cases the enrollment
# itself already happened and the task must still complete. So this NEVER calls
# handleError and never fails the task; it says what it did and moves on. The
# record is a convenience for the administrator, not a step in the enrollment.
#
# The PXE menu item "Enroll Secure Boot Key (Unattended)" boots this same task
# with no task scheduled. The server then answers notasking (or unknownhost for
# a machine never registered). That answer sets $sbNoTask=1, so the caller
# skips fog.nonimgcomplete: with no task there is nothing to complete, and
# Post_Wipe.php would answer "No Active Task found" eleven times and then fail
# a task that enrolled correctly (forum topic 18307).
#
# $1 the result: db, trusted or mok
# $2 the certificate's SHA-256 fingerprint
sbReport() {
    local result="$1"
    local cert="$2"
    local mactosend="${mac}"
    sbNoTask=0
    [[ -z $result || -z $cert ]] && return 0
    [[ -z $web ]] && return 0
    [[ -z $mactosend ]] && return 0
    # sbState() again rather than a value cached from the top of the task: the
    # db path CHANGES the state it is reporting -- writing the PK is what
    # leaves Setup Mode -- so the state at the end is the one that describes
    # the machine the administrator will next look at.
    callServer "${web}service/secureboot.report.php" \
        "mac=${mactosend}&result=${result}&cert=${cert}&sbstate=$(sbState)$(reportTokenField)"
    [[ $serverBody == "##ok" ]] && return 0
    # Started from the PXE menu: no task exists, so the server keeps no record.
    if [[ $serverBody == "##notasking" || $serverBody == "##unknownhost" ]]; then
        sbNoTask=1
        echo " * Note: no Enroll Secure Boot task is scheduled for this machine,"
        echo "   so the FOG server keeps no record of this enrollment."
        return 0
    fi
    # Said out loud rather than swallowed. It is not a failure of the
    # enrollment, and the wording has to make that clear, or the next person
    # reads it as one and goes looking at firmware that is perfectly fine.
    echo " * Note: the enrollment succeeded but could not be recorded on the"
    echo "   FOG server (${serverReason:-${serverBody:-no answer}})."
    echo "   Set it by hand on the host's General tab if you need the record."
    return 0
}
# Return 0 if the certificate is present in the platform's db.
#
# Reads the variable and looks for the certificate's own bytes, rather than
# asking a tool and parsing what it prints. A db entry embeds the DER verbatim
# inside an EFI_SIGNATURE_LIST, so "are these bytes in that variable" is exactly
# the question, and the answer depends only on the UEFI data format -- which is
# a published spec that cannot quietly change under us. Every alternative here
# is a bet on some program's output formatting.
#
# $1 path to the DER certificate
sbCertInDb() {
    local cert="$1"
    [[ -z $cert ]] && handleError "No certificate passed (${FUNCNAME[0]})\n   Args Passed: $*"
    sbCertInVar "db-${sbEfiSecurityGuid}" "$cert"
}
# Return 0 if the certificate's bytes are in the named EFI variable.
#
# The same byte search sbCertInDb describes, for any signature database. KEK
# needs it too, and KEK lives under the global GUID, so the caller names the
# efivarfs entry in full.
#
# $1 efivarfs entry name, "<Name>-<guid>"
# $2 path to the DER certificate
sbCertInVar() {
    local var="$1"
    local cert="$2"
    [[ -z $var ]] && handleError "No variable passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $cert ]] && handleError "No certificate passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local path="${sbEfiVarDir}/${var}"
    [[ -r $path && -s $cert ]] || return 1
    local certhex dbhex
    # -v because od collapses repeated lines into "*" by default, which would
    # silently drop a run of identical bytes out of the middle of either string.
    certhex=$(od -An -tx1 -v "$cert" 2>/dev/null | tr -d '[:space:]')
    dbhex=$(od -An -tx1 -v "$path" 2>/dev/null | tr -d '[:space:]')
    [[ -n $certhex && -n $dbhex ]] || return 1
    case $dbhex in
        *"$certhex"*) return 0 ;;
    esac
    return 1
}
# Return 0 if the certificate is already trusted by this machine.
#
# Two stores, because a machine can be trusting this certificate by either
# route: the Setup Mode path puts it in db with no MOK entry at all, and the
# staged-MOK path puts it in MokList with nothing in db. Missing either one
# sends a technician to a blue screen to re-enroll something already trusted.
#
# THIS FUNCTION GOT IT WRONG ONCE, AND ONLY HARDWARE CAUGHT IT. It used to grep
# `mokutil --db` for the certificate's SHA-256. mokutil prints a **SHA1**
# fingerprint there, so the match could never fire -- and the harness stub had
# been written to emit the SHA-256 this code was looking for, so the test agreed
# with the bug. On a machine whose db already held the certificate, the task
# went on to stage a MOK anyway, which mokutil then refused (it will not stage a
# request for a certificate already in db) and the task aborted.
#
# Hence: the db half is answered from the bytes (sbCertInDb) rather than from
# any tool's output, and the MokList half matches mokutil's own strings, taken
# from the binary rather than assumed -- `mokutil --test-key` reports
# "<file> is already in db" or "CA of <file> is already enrolled", never the
# bare "already enrolled" this used to look for. Verified against mokutil 0.7.2,
# which is what Buildroot builds.
#
# $1 path to the DER certificate
sbCertTrusted() {
    local cert="$1"
    [[ -z $cert ]] && handleError "No certificate passed (${FUNCNAME[0]})\n   Args Passed: $*"
    sbCertInDb "$cert" && return 0
    case $(mokutil --test-key "$cert" 2>/dev/null) in
        *"is already in db"*|*"is already enrolled"*) return 0 ;;
    esac
    return 1
}
# Stage a MOK enrollment request, without prompting.
#
# mokutil normally reads the one-time password from the terminal, which is
# useless in a task. --generate-hash=<pw> prints the SHA-512 crypt string
# non-interactively, and --import --hash-file consumes it: update_request() in
# mokutil takes the hash-file branch and never reaches get_password(). Both are
# documented options, not a piping trick -- verified against mokutil 0.7.2,
# which is what Buildroot builds.
#
# The password is NOT a secret. It authenticates nothing at rest; it exists so
# that whoever answers MokManager after the reboot is demonstrably the same
# person who asked for the enrollment. It therefore has to be shown to the
# technician, which is the caller's job.
#
# $1 path to the DER certificate
# $2 the one-time password
sbStageMok() {
    local cert="$1"
    # +x: a kernel-line password= is exported, and a local keeps that.
    local +x password="$2"
    local hashfile="/tmp/.mokpwhash"
    [[ -z $cert ]] && handleError "No certificate passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $password ]] && handleError "No password passed (${FUNCNAME[0]})\n   Args Passed: $*"
    rm -f "$hashfile" >/dev/null 2>&1
    if ! mokutil --generate-hash="$password" > "$hashfile" 2>/dev/null; then
        rm -f "$hashfile" >/dev/null 2>&1
        return 1
    fi
    # An empty or truncated hash file makes mokutil fail later with "Failed to
    # parse the string", by which point it has already been handed to the
    # variable write. Catch it here where the message can still be useful.
    if [[ ! -s $hashfile ]] || ! grep -q '^\$6\$' "$hashfile"; then
        rm -f "$hashfile" >/dev/null 2>&1
        return 1
    fi
    if ! mokutil --import "$cert" --hash-file "$hashfile" >/dev/null 2>&1; then
        rm -f "$hashfile" >/dev/null 2>&1
        return 1
    fi
    rm -f "$hashfile" >/dev/null 2>&1
    # mokutil exits 0 having written nothing in some failure paths, so confirm
    # the request actually landed rather than trusting the status. A staged
    # request that silently did not stage sends a technician to reboot a
    # machine that will boot straight past MokManager with no explanation.
    mokutil --list-new 2>/dev/null | grep -q . || return 1
    return 0
}
# Echo a one-time password for the MOK request.
#
# $sbmokpw lets an admin set one password for a whole fleet, which is the
# difference between a technician typing the same six characters down a row of
# machines and reading a different random string off each screen. Falling back
# to a random one keeps the task working when it is not set, at the cost of
# that convenience.
sbMokPassword() {
    if [[ -n $sbmokpw ]]; then
        echo "$sbmokpw"
        return 0
    fi
    # Deliberately short and unambiguous: this gets typed by hand, once, at a
    # firmware prompt with no clipboard, and it protects nothing at rest.
    tr -dc 'A-HJ-NP-Z2-9' < /dev/urandom 2>/dev/null | head -c 8
}
# ---------------------------------------------------------------------------
# The Setup Mode path (fos ADR-0009 "path A"): write the server's certificate
# straight into the platform's own Secure Boot databases, with no MokManager
# screen and no human at the keyboard.
#
# This works ONLY in Setup Mode. db/KEK/PK are authenticated variables whose
# write policy the firmware derives from whether a PK is present -- not from
# whether Secure Boot enforcement is switched on. A machine with Secure Boot
# merely turned OFF still has a PK and still refuses these writes. See sbState().
# ---------------------------------------------------------------------------

# Download a signed variable update (PK.auth / KEK.auth / db.auth) to $2.
#
# Nothing here is secret and nothing here is trusted on the strength of the
# transport: the blob is a signed authenticated-variable update, and once the
# platform has a PK it verifies the signature itself. The check below exists to
# catch a 404 page or a truncated download, not an attacker.
#
# $1 variable name (PK, KEK, db)
# $2 destination path
sbFetchAuthVar() {
    local name="$1"
    local dest="$2"
    [[ -z $name ]] && handleError "No variable name passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $dest ]] && handleError "No destination passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $web ]] && handleError "No web root known, cannot fetch ${name}.auth (${FUNCNAME[0]})"
    rm -f "$dest" >/dev/null 2>&1
    fog.curl -Ls -o "$dest" "${web}service/secureboot/${name}.auth" >/dev/null 2>&1
    [[ -s $dest ]] || return 1
    # An EFI_VARIABLE_AUTHENTICATION_2 descriptor is a 16-byte EFI_TIME followed
    # by a WIN_CERTIFICATE_UEFI_GUID header, so bytes 20..23 are wRevision
    # (0x0200) and wCertificateType (0x0EF1), both little-endian. Checking those
    # four bytes distinguishes a real .auth from an HTML error page or a
    # half-written file, which a size check alone does not.
    [[ $(od -An -tx1 -j20 -N4 "$dest" 2>/dev/null | tr -d '[:space:]') == 0002f10e ]] || return 1
    return 0
}
# Write a signed variable update into efivarfs.
#
# efivarfs demands the whole thing in ONE write(): a 4-byte little-endian
# attribute mask immediately followed by the payload. A short or split write is
# rejected outright, which is why the attribute prefix and the .auth body are
# concatenated into one file and pushed with a single dd block rather than
# `cat a b > var`. cat happens to do one write for a file this size, but that is
# a property of its buffer size, not a guarantee.
#
# Attributes 0x27 = NON_VOLATILE|BOOTSERVICE_ACCESS|RUNTIME_ACCESS|
# TIME_BASED_AUTHENTICATED_WRITE_ACCESS. The authenticated bit is not optional:
# without it the firmware treats the payload as raw data rather than a signed
# update, and either rejects it or stores garbage.
#
# $1 variable name (PK, KEK, db)
# $2 namespace GUID
# $3 path to the .auth file
# $4 optional attribute byte, as a printf escape. Defaults to \x27. Pass \x67
#    (the above plus APPEND_WRITE) to add entries to a variable instead of
#    replacing it.
sbWriteEfiAuthVar() {
    local name="$1"
    local guid="$2"
    local authfile="$3"
    local attr="${4:-\x27}"
    [[ -z $name ]] && handleError "No variable name passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $guid ]] && handleError "No GUID passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -s $authfile ]] || return 1
    local path="${sbEfiVarDir}/${name}-${guid}"
    local payload="/tmp/.sbauth.${name}"
    rm -f "$payload" >/dev/null 2>&1
    printf "${attr}"'\x00\x00\x00' > "$payload" 2>/dev/null || return 1
    cat "$authfile" >> "$payload" 2>/dev/null || return 1
    local size
    size=$(stat -c %s "$payload" 2>/dev/null)
    [[ -n $size && $size -gt 4 ]] || { rm -f "$payload"; return 1; }
    # The kernel sets the immutable flag on existing efivarfs entries so that a
    # stray `rm -rf /sys` cannot brick the firmware. Clearing it is the intended
    # way to update one. A variable that does not exist yet has no flag to
    # clear, so a failure here is only interesting if the file is there.
    if [[ -e $path ]]; then
        chattr -i "$path" >/dev/null 2>&1
    fi
    # iflag=fullblock so a short read cannot turn this into two writes;
    # conv=notrunc because efivarfs does not implement truncation and dd's
    # default O_TRUNC on a variable that already exists is not meaningful.
    if ! dd if="$payload" of="$path" bs="$size" count=1 conv=notrunc \
            iflag=fullblock >/dev/null 2>&1; then
        rm -f "$payload" >/dev/null 2>&1
        return 1
    fi
    rm -f "$payload" >/dev/null 2>&1
    [[ -s $path ]] || return 1
    return 0
}
# Echo, as hex, the signature list a signed variable update carries.
#
# A .auth file is a 16-byte EFI_TIME, then a WIN_CERTIFICATE_UEFI_GUID whose
# dwLength (the UINT32 at offset 16) counts the whole certificate, then the
# EFI_SIGNATURE_LIST the firmware stores. So the payload starts at
# 16 + dwLength. Echoes nothing when the file is too short to hold one.
#
# $1 path to the .auth file
sbAuthPayloadHex() {
    local authfile="$1"
    local len
    # UEFI fields are little-endian. Say so, rather than rely on the host.
    len=$(od --endian=little -An -tu4 -j16 -N4 "$authfile" 2>/dev/null | tr -d '[:space:]')
    [[ $len =~ ^[0-9]+$ ]] || return 1
    od -An -tx1 -v -j$((16 + len)) "$authfile" 2>/dev/null | tr -d '[:space:]'
}
# Echo, as hex, what the firmware holds in an EFI variable.
#
# efivarfs reads through GetVariable, so this is what the firmware stored, not
# what dd was handed. The 4-byte attribute mask efivarfs puts first is cut off
# here, not with "od -j4": od seeks in a file over 4096 bytes, and efivarfs does
# not support that. od then exits 1 and prints the mask too.
# Returns 1 when the variable cannot be read.
#
# $1 efivarfs entry name, "<Name>-<guid>"
sbVarHex() {
    local hex
    hex=$(od -An -tx1 -v "${sbEfiVarDir}/$1" 2>/dev/null) || return 1
    hex=$(tr -d '[:space:]' <<< "$hex")
    echo "${hex:8}"
}
# Read the platform's PK back and compare it to the one in the given PK.auth.
#
# A variable the firmware refused reads as empty or absent.
#
# Returns 0 when PK is exactly the one in PK.auth.
# Returns 1 when PK is absent or empty: the platform is in Setup Mode.
# Returns 2 when PK holds something else, or PK.auth carries no payload.
#
# $1 path to PK.auth
sbPkReadback() {
    local authfile="$1"
    local want got
    got=$(sbVarHex "PK-${sbEfiGlobalGuid}")
    [[ -n $got ]] || return 1
    want=$(sbAuthPayloadHex "$authfile")
    [[ -n $want && $got == "$want" ]] && return 0
    return 2
}
# Echo the UINT32 whose 8 little-endian hex digits are $1.
sbHexLe32() {
    echo $((16#${1:6:2}${1:4:2}${1:2:2}${1:0:2}))
}
# Echo $1 as the 8 little-endian hex digits of a UINT32.
sbLe32Hex() {
    printf '%02x%02x%02x%02x' $(($1 & 255)) $((($1 >> 8) & 255)) \
        $((($1 >> 16) & 255)) $((($1 >> 24) & 255))
}
# Echo one line for each entry of a signature database given as hex:
# "<list number> <type> <type header, or -> <owner GUID and data>".
#
# The database is a sequence of EFI_SIGNATURE_LISTs. Each has a 28-byte header:
# a 16-byte type, then the list size, the type header size and the entry size.
# The type header follows, then the entries. All entries of a list are one size.
#
# Returns 1 when the bytes do not parse.
sbSigEntries() {
    local hex="$1"
    local pos=0 list=0 e end listSize hdrSize sigSize hdr
    # Positions count hex digits: two for each byte.
    while [[ $pos -lt ${#hex} ]]; do
        [[ $((${#hex} - pos)) -ge 56 ]] || return 1
        listSize=$(sbHexLe32 "${hex:pos+32:8}")
        hdrSize=$(sbHexLe32 "${hex:pos+40:8}")
        sigSize=$(sbHexLe32 "${hex:pos+48:8}")
        end=$((pos + listSize * 2))
        e=$((pos + 56 + hdrSize * 2))
        [[ $sigSize -gt 16 && $e -le $end && $end -le ${#hex} ]] || return 1
        [[ $(((end - e) % (sigSize * 2))) -eq 0 ]] || return 1
        hdr="${hex:pos+56:hdrSize*2}"
        while [[ $e -lt $end ]]; do
            echo "$list ${hex:pos:32} ${hdr:--} ${hex:e:sigSize*2}"
            e=$((e + sigSize * 2))
        done
        list=$((list + 1))
        pos=$end
    done
}
# Collect the entries of a key database that FOG's update for it lacks.
#
# The Setup Mode writes replace db and KEK. Without this, an entry that only the
# computer's maker added is lost (FOGProject/fos#141). In db that stops tools
# such as Dell SupportAssist OS Recovery and HP Sure Recover. In KEK it stops
# the maker's own signed updates to db and dbx.
#
# Dropped, not kept:
#   - an entry FOG's payload already carries (Microsoft's CAs);
#   - an entry owned by FOG's owner GUID. A FOG server enrolled it before.
#     Keeping it would leave a retired or rotated FOG key trusted forever.
#
# Sets sbKept to the kept lists as hex, and sbKeptCount to the entry count.
# Returns 1, with nothing kept, when the variable is there but cannot be read or
# parsed.
#
# $1 efivarfs entry name, "<Name>-<guid>"
# $2 path to FOG's .auth file for it
sbCollect() {
    local name="$1"
    local authfile="$2"
    # f062e444-51c9-41e8-8ea3-d4407ae38e04 as stored: the first three fields of
    # a GUID are little-endian. fog-build-sb-authvars sets it on the server.
    local fogOwner="44e462f0c951e8418ea3d4407ae38e04"
    local hex ours theirs list type hdr entry i prev="" kept="" count=0
    local -A have=()
    local -a heads=() hdrs=() sizes=() bodies=()
    sbKept=""
    sbKeptCount=0
    [[ -e ${sbEfiVarDir}/${name} ]] || return 0
    hex=$(sbVarHex "$name") || return 1
    [[ -n $hex ]] || return 0
    theirs=$(sbSigEntries "$hex") || return 1
    ours=$(sbSigEntries "$(sbAuthPayloadHex "$authfile")") || return 1
    [[ -n $ours ]] || return 1
    while read -r list type hdr entry; do
        have["$type${entry:32}"]=1
    done <<< "$ours"
    while read -r list type hdr entry; do
        [[ -n $entry && ${entry:0:32} != "$fogOwner" ]] || continue
        [[ -z ${have["$type${entry:32}"]} ]] || continue
        have["$type${entry:32}"]=1
        if [[ $list != "$prev" ]]; then
            heads+=("$type")
            hdrs+=("${hdr#-}")
            sizes+=("$((${#entry} / 2))")
            bodies+=("")
            prev=$list
        fi
        bodies[-1]+="$entry"
        count=$((count + 1))
    done <<< "$theirs"
    for i in "${!heads[@]}"; do
        kept+="${heads[i]}$(sbLe32Hex $((28 + (${#hdrs[i]} + ${#bodies[i]}) / 2)))"
        kept+="$(sbLe32Hex $((${#hdrs[i]} / 2)))$(sbLe32Hex "${sizes[i]}")${hdrs[i]}${bodies[i]}"
    done
    sbKept="$kept"
    sbKeptCount=$count
    return 0
}
# Return 0 if a key database holds every entry of the one given as hex.
#
# Entries are compared, not the whole variable: a firmware may store the lists
# in another order.
#
# $1 efivarfs entry name, "<Name>-<guid>"
# $2 the entries to look for, as signature lists in hex
sbVarHolds() {
    local want got list type hdr entry
    local -A have=()
    want=$(sbSigEntries "$2") || return 1
    got=$(sbVarHex "$1") || return 1
    got=$(sbSigEntries "$got") || return 1
    [[ -n $want ]] || return 1
    while read -r list type hdr entry; do
        have["$type$entry"]=1
    done <<< "$got"
    while read -r list type hdr entry; do
        [[ -n ${have["$type$entry"]} ]] || return 1
    done <<< "$want"
    return 0
}
# Say what happened to the db and KEK entries this computer already had.
sbKeptReport() {
    local lost=""
    [[ $sbDbKeptCount -gt 0 ]] && echo " * Kept $sbDbKeptCount db entries this computer already had."
    [[ $sbKekKeptCount -gt 0 ]] && echo " * Kept $sbKekKeptCount KEK entries this computer already had."
    [[ -n $sbDbLost ]] && lost+="\n   db: ${sbDbLost}. A maker's recovery or diagnostic tool may not\n   boot with Secure Boot on."
    [[ -n $sbKekLost ]] && lost+="\n   KEK: ${sbKekLost}. Key updates that only the maker signed\n   will be refused."
    [[ -z $lost ]] && return 0
    handleWarning "Secure Boot keys that only this computer's maker added were not kept.${lost}\n   The firmware setup can restore the factory keys."
}
# Write one key database: FOG's signed update, plus extra signature lists.
#
# The signature does not cover the extra lists. In Setup Mode the firmware needs
# the descriptor but does not check the signature, so a caller passes extra
# lists only in Setup Mode.
#
# $1 variable name (db or KEK)
# $2 namespace GUID
# $3 the extra lists, as hex. Empty writes the .auth file as it is.
# $4 1 to read the variable back and fail when an entry is missing
sbWriteKeyDb() {
    local name="$1" guid="$2" extra="$3" verify="$4"
    local authfile="/tmp/${name}.auth"
    local file="$authfile" rc=0
    if [[ -n $extra ]]; then
        file="/tmp/.sbmerged.${name}"
        { cat "$authfile" && printf "$(sed 's/../\\x&/g' <<< "$extra")"; } > "$file" 2>/dev/null || rc=1
    fi
    if [[ $rc -ne 0 ]] || ! sbWriteEfiAuthVar "$name" "$guid" "$file"; then
        sbEnrollDbFailure="Firmware refused the $name write"
        rc=1
    elif [[ $verify -eq 1 ]] && ! sbVarHolds "${name}-${guid}" "$(sbAuthPayloadHex "$authfile")${extra}"; then
        sbEnrollDbFailure="Firmware did not store the $name that was written"
        rc=1
    fi
    [[ -n $extra ]] && rm -f "$file" >/dev/null 2>&1
    return $rc
}
# Write db, KEK and PK from the downloaded files, in that order.
#
# $1 signature lists to add to db, as hex
# $2 signature lists to add to KEK, as hex
# $3 1 to read db and KEK back before PK goes in
#
# Returns as sbEnrollDb does. On a failure sbEnrollDbFailedVar names the variable.
sbWriteKeys() {
    sbEnrollDbFailure=""
    sbEnrollDbFailedVar=db
    sbWriteKeyDb db "$sbEfiSecurityGuid" "$1" "$3" || return 1
    sbEnrollDbFailedVar=KEK
    sbWriteKeyDb KEK "$sbEfiGlobalGuid" "$2" "$3" || return 1
    sbEnrollDbFailedVar=PK
    # The dd status is deliberately not acted on; see the sbEnrollDb header.
    sbWriteEfiAuthVar PK "$sbEfiGlobalGuid" "/tmp/PK.auth"
    sbPkReadback "/tmp/PK.auth"
    case $? in
        0) return 0 ;;
        1) sbEnrollDbFailure="Platform Key is absent or unreadable after the write"; return 1 ;;
        *) sbEnrollDbFailure="Platform Key does not match the published PK"; return 2 ;;
    esac
}
# Enroll this server's certificate into the platform's Secure Boot databases.
#
# db and KEK keep the entries the machine already had and FOG's sets lack; see
# sbCollect. PK is always replaced: a platform holds exactly one, and Setup Mode
# means it was cleared.
#
# Keeping the entries is best effort (ADR-0009). When a step fails and no PK is
# stored, all three writes run again without some of the entries. A failed db
# write drops the db entries. A failed KEK or PK write drops the KEK entries,
# and then the db entries: a longer db can use up the space KEK or PK needs.
# sbDbLost and sbKekLost say why, and sbKeptReport warns.
#
# Order is db, then KEK, then PK, and it is not interchangeable. Writing PK is
# what takes the platform OUT of Setup Mode; from that moment every further
# write must carry a signature the firmware will check. Do PK first and the db
# and KEK writes that follow are rejected, leaving a machine that enforces
# Secure Boot and trusts nothing -- recoverable only at the firmware screen.
#
# A failure part-way through is NOT that trap: db and KEK written without a PK
# leaves the platform still in Setup Mode, still booting anything, exactly as it
# was found. So a db or KEK failure with FOG's own files aborts loudly
# (ADR-0003) rather than pressing on to the write that would close the door.
#
# sbEnrollDb confirms the PK write by reading PK back (sbPkReadback), not by
# SetupMode. Some firmware stores the PK and still reports SetupMode=1 until
# the next reset (forums topic 18307: the task said "failed", and the machine
# came back in Custom Mode with FOG's certificate in db). It runs the readback
# even when dd reports an error, because only the firmware's own answer says
# whether the platform left Setup Mode.
#
# Returns 0 on success.
# Returns 1 when no PK was stored: the platform is still in Setup Mode.
# Returns 2 when PK holds something other than FOG's PK after the write: the
#   platform may have left Setup Mode, so the caller must not say it did not.
# The caller reports; this does not print, so it stays testable.
sbEnrollDb() {
    local var authfile actual rc verify=0 dbExtra kekExtra dbOld kekOld
    local refused="the firmware did not accept them"
    local -a hashes=("$@")
    sbEnrollDbFailure=""
    sbDbLost=""
    sbKekLost=""
    sbDbKeptCount=0
    sbKekKeptCount=0
    sbEnrollDbWriteStarted=0
    # Fetch all three BEFORE writing any. A download that fails halfway would
    # otherwise leave the platform mid-enrollment for no better reason than a
    # web server hiccup, and the fetch is free to retry while a partial write
    # is not.
    for var in db KEK PK; do
        authfile="/tmp/${var}.auth"
        if ! sbFetchAuthVar "$var" "$authfile"; then
            sbEnrollDbFailure="Missing or invalid $var.auth"
            return 1
        fi
        if [[ $# -ne 0 ]]; then
            actual=$(sha256sum "$authfile") || actual=""
            if [[ ${actual%% *} != "${hashes[0]}" ]]; then
                sbEnrollDbFailure="$var.auth does not match the registration response"
                return 1
            fi
            hashes=("${hashes[@]:1}")
        fi
    done
    if [[ $# -ne 0 && $(sbState strict) != setup ]]; then
        sbEnrollDbFailure="Firmware no longer reports Setup Mode"
        return 1
    fi
    # Read both before the first write, because the writes replace them.
    dbOld=$(sbVarHex "db-${sbEfiSecurityGuid}")
    kekOld=$(sbVarHex "KEK-${sbEfiGlobalGuid}")
    sbCollect "db-${sbEfiSecurityGuid}" "/tmp/db.auth" || sbDbLost="FOS could not read the existing entries"
    dbExtra="$sbKept"
    sbDbKeptCount=$sbKeptCount
    sbCollect "KEK-${sbEfiGlobalGuid}" "/tmp/KEK.auth" || sbKekLost="FOS could not read the existing entries"
    kekExtra="$sbKept"
    sbKekKeptCount=$sbKeptCount
    # bin/fog.enrollsbforce also runs outside Setup Mode. There the firmware
    # checks the signature, so only the files as signed can go in.
    if [[ -n $dbExtra$kekExtra && $(sbState) != setup ]]; then
        [[ -n $dbExtra ]] && sbDbLost="the computer is not in Setup Mode"
        [[ -n $kekExtra ]] && sbKekLost="the computer is not in Setup Mode"
        dbExtra=""; sbDbKeptCount=0
        kekExtra=""; sbKekKeptCount=0
    fi
    sbEnrollDbWriteStarted=1
    [[ -n $dbExtra$kekExtra ]] && verify=1
    while :; do
        sbWriteKeys "$dbExtra" "$kekExtra" "$verify"
        rc=$?
        [[ $rc -eq 1 ]] || break
        # Each pass drops one variable's entries, so this ends.
        if [[ -n $kekExtra && $sbEnrollDbFailedVar != db ]]; then
            sbKekLost="$refused"
            kekExtra=""; sbKekKeptCount=0
        elif [[ -n $dbExtra ]]; then
            sbDbLost="$refused"
            dbExtra=""; sbDbKeptCount=0
        else
            break
        fi
    done
    # A failed run may have replaced nothing. Then nothing was lost.
    if [[ $rc -ne 0 ]]; then
        [[ $(sbVarHex "db-${sbEfiSecurityGuid}") == "$dbOld" ]] && sbDbLost=""
        [[ $(sbVarHex "KEK-${sbEfiGlobalGuid}") == "$kekOld" ]] && sbKekLost=""
    fi
    return $rc
}
# Add Microsoft's 2023 CAs to db on a machine that is NOT in Setup Mode.
#
# WHY: Windows servicing is replacing the boot manager with one signed by
# "Windows UEFI CA 2023". An image captured after that change carries the new
# boot manager, and a target whose db has only the 2011 CAs refuses it with
# "Security Policy Violation" (forums topic 18246). The disk is correct; the
# firmware does not trust it yet. See docs/adr/0019.
#
# HOW: Microsoft publishes each CA as a signed db update, signed by
# "Microsoft Corporation KEK CA 2011". Almost every PC carries that key in KEK,
# so the firmware accepts the update in User Mode, Secure Boot on or off. This
# is the same file Windows servicing and fwupd apply. The files live in
# /usr/share/fog/secureboot/ and are byte-identical to microsoft/secureboot_objects.
#
# APPEND, never replace: attribute 0x67 adds the entries and leaves the rest of
# db alone. Microsoft signed the update with the append bit set, and the
# signature covers the attributes, so a 0x27 write fails verification and adds
# nothing (OVMF, 2026-09-16). A firmware that skipped that check would replace
# db with this one CA.
#
# Each CA is added only where its 2011 counterpart is already in db. That is
# Microsoft's own rule, and it keeps the owner's policy: a machine that does
# not trust Windows or third-party code today does not start to.
#
# Echoes one line per CA it added. Returns 0 when nothing needed adding or
# every addition was confirmed; 1 when a write failed or the firmware did not
# apply it; 2 when a CA is missing but KEK lacks Microsoft's key, so no signed
# update can apply. The caller reports; this does not decide policy.
sbMsDbUpdate() {
    local dir="/usr/share/fog/secureboot"
    local entry update old new needed=""
    # update file : 2011 CA that must be present : 2023 CA it adds
    for entry in \
        "DBUpdate2024.bin:MicWinProPCA2011.der:WindowsUEFICA2023.der" \
        "DBUpdate3P2023.bin:MicCorUEFCA2011.der:MicrosoftUEFICA2023.der" \
        "DBUpdateOROM2023.bin:MicCorUEFCA2011.der:MicCorOptionROMCA2023.der"; do
        IFS=: read -r update old new <<< "$entry"
        sbCertInDb "${dir}/${old}" || continue
        sbCertInDb "${dir}/${new}" && continue
        needed="${needed} ${update}:${new}"
    done
    [[ -z $needed ]] && return 0
    # Checked once, before any write. Without Microsoft's KEK the firmware
    # rejects every one of these, so trying is noise, not a diagnosis.
    sbCertInVar "KEK-${sbEfiGlobalGuid}" "${dir}/MicCorKEKCA2011.der" || return 2
    for entry in $needed; do
        IFS=: read -r update new <<< "$entry"
        sbWriteEfiAuthVar db "$sbEfiSecurityGuid" "${dir}/${update}" '\x67' || return 1
        # Re-read db from the firmware. efivarfs accepts bytes the firmware can
        # still decline, so a clean dd is not proof the CA is trusted.
        sbCertInDb "${dir}/${new}" || return 1
        echo "${new%.der}"
    done
    return 0
}
# Asks the server before a task changes a firmware key (fogproject#4699). The
# task then shows as "in progress", and a canceled task changes nothing. A boot
# with no task, as from the boot menu, has nothing to confirm. sbNoTask is not
# known yet: sbReport sets it from the server's answer. So this reads what
# taskStarted reads: a task boot has taskinfo=1 or a report token.
sbStartOrStop() {
    [[ ${taskinfo-} == 1 || -n $(reportTokenField) ]] || return 0
    startOrStop "no Secure Boot key was changed"
}
# Enroll this FOG server's certificate on this machine, by whichever path the
# firmware allows.
#
# The whole of the Enroll Secure Boot task, lifted out of bin/fog.enrollsb so
# that registration can run the same steps (fogproject#1860). Two callers want
# two different things from a failure, so the caller names the handler:
#
#   handleError    the task. Enrolling is the only thing it was asked to do,
#                  so a failure aborts it (ADR-0003).
#   handleWarning  registration. The host is already registered by the time
#                  this runs; a failed enrollment must not undo that or stop
#                  the inventory, so it says what happened and carries on.
#
# On success sets $sbOutcome to the outcome sbReport records -- db, trusted or
# mok -- and $sbFingerprint to the certificate's SHA-256, and returns 0. It
# does NOT report or complete anything itself: only the task has a task for
# the server to match the report against.
#
# Returns 1 when the handler returned, which only a non-fatal one does.
#
# $1 the failure handler: handleError or handleWarning
sbEnroll() {
    local fail="$1"
    local cert="/tmp/MOK.der"
    local state added ca msrc msWrote hash
    local +x password
    local registrationMode="${2-}" checkRegistrationFiles=0
    [[ -z $fail ]] && handleError "No failure handler passed (${FUNCNAME[0]})\n   Args Passed: $*"
    sbOutcome=""
    sbFingerprint=""
    sbMokRebootMessage=""
    export -n sbMokRebootMessage
    # 1 once this run wrote firmware state that only takes effect after a reboot
    # (a db enrollment or a staged MOK request). continueIntoTask() in funcs.sh
    # then lets registration reboot instead of deploying in this boot.
    sbEnrollWrote=0

    dots "Checking firmware state"
    if [[ $registrationMode == setup ]]; then
        state=$(sbState strict)
    else
        state=$(sbState)
    fi
    echo "$state"
    debugPause

    if [[ $registrationMode == setup && $state != setup ]]; then
        echo " * Skipped: firmware does not report Setup Mode."
        return 0
    fi

    if [[ $state == setup && -n $registrationMode ]]; then
        if [[ $registrationMode == setup-unavailable || ( $registrationMode == registration && $(sbState strict) != setup ) ]]; then
            "$fail" "Registration could not verify the enrollment files or Setup Mode."
            return 1
        fi
        checkRegistrationFiles=1
    fi

    case $state in
        nonefi)
            # Not a failure of this task so much as a task pointed at the wrong
            # machine, but it is still a task that cannot do what it was asked
            # to. Per ADR-0003 that aborts rather than reporting a success that
            # enrolled nothing.
            "$fail" "This machine booted in BIOS/CSM mode, where Secure Boot does not exist. ($0)\n   Nothing was enrolled. Switch the firmware to UEFI and run this again."
            return 1
            ;;
        noefivars)
            "$fail" "UEFI firmware was detected but efivarfs could not be mounted. ($0)\n   FOS cannot read or write EFI variables, so nothing was enrolled."
            return 1
            ;;
    esac

    # 32-bit UEFI is refused outright rather than degraded to the db path. See
    # docs/adr/0009-secure-boot-enrolment-paths.md and FOGProject/fos#140.
    #
    # The db write would succeed -- nothing in it is architecture-specific --
    # and that is precisely the trap. No Microsoft-signed 32-bit shim and no
    # signed 32-bit iPXE exist, so this machine cannot boot FOG under Secure
    # Boot enforcement whether or not the certificate is enrolled. Meanwhile the
    # only state where this can run on ia32 at all is Setup Mode (nothing is
    # enforcing, so the unsigned chain boots), and the last thing the db path
    # does is write the PK -- which is what LEAVES Setup Mode. Degrading would
    # therefore take a machine FOG can image today, make it enforceable, and
    # leave it with nothing signed to boot, irreversibly from the client's side.
    #
    # Checked before the certificate fetch and before the already-trusted
    # short-circuit: no db contents make enrollment useful here, so there is no
    # state in which continuing tells the admin something more useful than this.
    if [[ $(sbPlatformBits) == 32 ]]; then
        "$fail" "This machine has 32-bit UEFI firmware, which FOG cannot enroll. ($0)\n   No Microsoft-signed 32-bit shim and no signed 32-bit iPXE exist, so it\n   cannot boot FOG under Secure Boot enforcement even with this key trusted.\n   Nothing was enrolled and nothing was changed. Leave Secure Boot off here."
        return 1
    fi

    # Microsoft's 2023 CAs, before the FOG certificate and before the
    # already-trusted exit: the machine in forums topic 18246 already trusted
    # FOG and still could not boot a Windows image. Setup Mode skips this,
    # because sbEnrollDb writes a db that already holds these CAs. See
    # docs/adr/0019.
    if [[ $state == enforcing || $state == disabled ]]; then
        dots "Checking Microsoft 2023 CAs"
        # Set before the append, for the reason given at the db write below.
        # sbMsDbUpdate runs in a subshell, so it cannot set it. When it writes
        # nothing (rc 0 with nothing added, or rc 2) the value is put back, or
        # every machine with current CAs would reboot before it deploys.
        msWrote=$sbEnrollWrote
        sbEnrollWrote=1
        added=$(sbMsDbUpdate)
        msrc=$?
        if [[ $msrc -eq 2 || ( $msrc -eq 0 && -z $added ) ]]; then
            sbEnrollWrote=$msWrote
        fi
        case $msrc in
            0)
                [[ -z $added ]] && echo "Present" || echo "Added"
                for ca in $added; do
                    echo "   * Added $ca to db"
                done
                ;;
            1)
                echo "Failed"
                debugPause
                "$fail" "The firmware did not accept Microsoft's signed db update. ($0)\n   No existing db entry was removed. A Windows image whose boot manager is\n   signed by Windows UEFI CA 2023 will not boot here with Secure Boot on.\n   Check for a firmware update from the vendor."
                return 1
                ;;
            2)
                echo "Skipped"
                handleWarning "This machine's db lacks Microsoft's 2023 CAs, and its KEK does not hold\n   Microsoft Corporation KEK CA 2011, so no signed update can add them.\n   A Windows image whose boot manager is signed by Windows UEFI CA 2023\n   will not boot here with Secure Boot on. Nothing was changed."
                ;;
        esac
        debugPause
    fi

    dots "Fetching certificate"
    if ! sbFetchCert "$cert"; then
        echo "Failed"
        debugPause
        "$fail" "Could not download a usable certificate from ${web}service/secureboot/MOK.der ($0)\n   Secure Boot signing may not be configured on this FOG server;\n   check the Secure Boot page under FOG Configuration."
        return 1
    fi
    echo "Done"
    debugPause

    # Only the Route C path using a registration manifest checks this digest.
    # User Mode under the legacy argument keeps its existing behavior.
    if [[ $checkRegistrationFiles -eq 1 ]]; then
        hash=$(sha256sum "$cert") || hash=""
        if [[ ${hash%% *} != "$3" ]]; then
            "$fail" "MOK.der does not match the registration response."
            return 1
        fi
    fi
    sbFingerprint=$(sbCertFingerprint "$cert")
    echo " * Certificate SHA-256:"
    echo "     $sbFingerprint"
    echo

    # Skipped in Setup Mode. There the firmware enforces nothing, so a certificate
    # already in db or MokList proves nothing, and stopping here would leave the
    # machine without a PK and still in Setup Mode while the server records it
    # as trusted. An example is a firmware "Reset to Setup Mode" that clears
    # only the PK on a machine enrolled before (fogproject#1267). Setup Mode
    # always takes the automatic path below, which writes the PK.
    if [[ $state != setup ]] && sbCertTrusted "$cert"; then
        echo " * This certificate is already trusted by this machine. Nothing to do."
        echo
        # Reported even though nothing was enrolled here. "This machine already
        # trusts the certificate the server is serving today" is the answer the
        # administrator was after; recording nothing would leave the host
        # looking never-enrolled and invite the same task again on the next
        # sweep.
        sbOutcome="trusted"
        return 0
    fi

    if [[ $state == setup ]]; then
        # The automatic path. Preferred over staging a MOK whenever it is
        # available, because it finishes here: no reboot into MokManager, no
        # password, nobody at the keyboard. Only reachable in Setup Mode -- see
        # sbState().
        echo " * This machine is in Setup Mode, so its Secure Boot databases can be"
        echo "   written directly. Enrolling automatically; no MOK Manager step is"
        echo "   needed."
        echo
        dots "Enrolling Secure Boot keys"
        local dbResult
        if [[ $checkRegistrationFiles -eq 1 ]]; then
            sbEnrollDb "$4" "$5" "$6"
            dbResult=$?
        else
            sbEnrollDb
            dbResult=$?
        fi
        # A failed write may have changed firmware. Fetch or validation
        # failures before the first write can keep the normal boot flow.
        sbEnrollWrote=$sbEnrollDbWriteStarted
        if [[ $checkRegistrationFiles -eq 0 ]]; then
            sbEnrollWrote=1
        fi
        if [[ $checkRegistrationFiles -eq 0 ]]; then
            case $dbResult in
                0) ;;
                1)
                    echo "Failed"
                    debugPause
                    sbKeptReport
                    # Deliberately spells out the state the machine is left in.
                    # rc 1 means PK reads back absent, so the platform is still in
                    # Setup Mode and still boots exactly what it booted before --
                    # that is worth saying, because "Secure Boot enrollment failed"
                    # otherwise reads like the machine may now be unbootable, and
                    # someone will make an unnecessary trip to the firmware screen.
                    "$fail" "Automatic Secure Boot enrollment failed. ($0)\n   This machine is still in Setup Mode and still boots as it did before;\n   nothing has been made unbootable.\n   Check that ${web}service/secureboot/ serves PK.auth, KEK.auth and db.auth --\n   the FOG server needs efitools installed to produce them."
                    return 1
                    ;;
                *)
                    echo "Failed"
                    debugPause
                    sbKeptReport
                    # rc 2: a PK is present, and it is not this server's. The
                    # platform may have left Setup Mode, so the message must not
                    # say otherwise.
                    "$fail" "Automatic Secure Boot enrollment could not be confirmed. ($0)\n   After the write, the platform key is not the one this FOG server publishes.\n   This machine may no longer be in Setup Mode.\n   Check the Secure Boot key pages in the firmware setup before you turn\n   Secure Boot enforcement on."
                    return 1
                    ;;
            esac
        elif [[ $dbResult -ne 0 ]]; then
            echo "Failed"
            debugPause
            sbKeptReport
            "$fail" "Automatic Secure Boot enrollment failed: $sbEnrollDbFailure. Check the firmware state and the server's Secure Boot files."
            return 1
        fi
        echo "Done"
        debugPause
        # Some firmware stores the PK but reports SetupMode=1 until the next
        # reset (forums topic 18307). This note makes the next report of it
        # explain itself.
        if [[ $(sbEfiFlag SetupMode) == 1 ]]; then
            echo " * The firmware still reports Setup Mode. It stored FOG's platform key,"
            echo "   so this is expected on firmware that updates that flag at the next reboot."
        fi
        sbKeptReport

        echo
        echo "=============================================================================="
        echo " Secure Boot is now enrolled on this machine."
        echo
        echo "   This FOG server's certificate is in the platform's db, and Microsoft's"
        echo "   certificates were enrolled alongside it, so Windows and FOG's own"
        echo "   signed PXE chain both still boot."
        echo
        if [[ $checkRegistrationFiles -eq 0 ]]; then
            echo " The machine has left Setup Mode. Secure Boot enforcement takes effect on"
            echo " the next boot; turn it on in the firmware if it is not already."
        else
            echo " Reboot and verify User Mode, Secure Boot enforcement and a trusted boot."
            echo " Enable Secure Boot in the firmware if the platform requires it."
        fi
        echo "=============================================================================="
        echo
        sbOutcome="db"
        return 0
    fi

    password=$(sbMokPassword)
    if [[ -z $password ]]; then
        "$fail" "Could not determine a one-time password for the MOK request. ($0)"
        return 1
    fi

    dots "Staging MOK enrollment request"
    # Set before the attempt, for the reason given at the db write above.
    sbEnrollWrote=1
    if ! sbStageMok "$cert" "$password"; then
        echo "Failed"
        debugPause
        "$fail" "The MOK enrollment request was NOT staged. ($0)\n   Do not reboot expecting a MokManager prompt; nothing is pending.\n   See the messages above for what ran."
        return 1
    fi
    echo "Done"
    debugPause

    # The 10-second line is shim's, not ours: MokManager counts down from 10
    # (MokTimeout) and deletes MokNew before it shows anything, so a missed
    # prompt discards the request rather than deferring it. Worth saying now
    # that registration can stage one ahead of an imaging reboot nobody is
    # watching.
    if [[ ${confirmreboot:-} == 1 ]] && sbEnrollmentWillReboot; then
        sbMokRebootMessage=$(sbMokInstructions "$password")
    else
        echo
        sbMokInstructions "$password"
        # With sbmokpw set, the technician already knows the password.
        if [[ -z $sbmokpw ]]; then
            echo " * Write the password down. Press Enter to reboot (rebooting in 5 minutes)."
            read -r -t 300 _ || :
        fi
    fi
    # MokManager still has to confirm the request.
    sbOutcome="mok"
    return 0
}

# Keep the password on the console, including when the confirmation
# redraws. The message is neither exported nor sent to the server: the hold file
# stops fog.screenreporter until the reboot.
sbMokInstructions() {
    : > /tmp/fog.noscreen
    echo "=============================================================================="
    echo " A Secure Boot enrollment request is now pending on this machine."
    echo
    echo "   ONE-TIME PASSWORD:   $1"
    echo
    echo " On the next boot, a blue MOK Manager screen appears instead of the normal"
    echo " boot. Press a key within 10 seconds, or the request is discarded and has"
    echo " to be staged again. Then work through it in this order:"
    echo
    echo "   1. Enroll MOK"
    echo "   2. View key 0        <- check it names your FOG server"
    echo "   3. Continue"
    echo "   4. Yes"
    echo "   5. Enter the password above"
    echo "   6. Reboot"
    echo
    echo " If MOK Manager does NOT appear, this machine did not boot through a shim"
    echo " and nothing has been enrolled."
    echo "=============================================================================="
    echo
}
# Only clients ready to use Route C open a server-side completion window.
sbRegistrationRequest() {
    if [[ $(sbState strict) == setup && $(sbPlatformBits) != 32 ]]; then
        echo '&regsb=1&regsbnonce=1'
    else
        echo '&regsb=0&regsbnonce=1'
    fi
}

# Save the versioned success line before fog.inventory replaces serverBody.
sbRegistrationReply() {
    sbRegistrationID=""
    sbRegistrationMode=""
    sbRegistrationNonce=""
    sbRegistrationMessage=""
    sbRegistrationHashes=()
    local line ack="" count=0 refused=0
    local pattern='^#!register-ok-v1 ([1-9][0-9]*)( (setup-unavailable|setup ([0-9a-f]{64}) ([0-9a-f]{64}) ([0-9a-f]{64}) ([0-9a-f]{64}) ([0-9a-f]{64})))?$'
    # Never print a protocol line, even if malformed or supplied with an error.
    while IFS= read -r line; do
        case $line in
            '#!register-refused-v1') refused=1 ;;
            '#!register-ok-v1'*) (( ++count )); ack="$line" ;;
            *) sbRegistrationMessage+="${sbRegistrationMessage:+$'\n'}$line" ;;
        esac
    done <<< "$serverBody"

    if [[ $serverStatus != 200 ]]; then
        [[ $count -eq 0 && $refused -eq 0 ]] || sbRegistrationMode=refused
        return 0
    fi
    if [[ $refused -eq 1 ]]; then
        sbRegistrationMode=refused
    elif [[ $count -eq 1 && $ack =~ $pattern ]]; then
        sbRegistrationID="${BASH_REMATCH[1]}"
        if [[ -n ${BASH_REMATCH[8]} ]]; then
            sbRegistrationMode=setup
            sbRegistrationHashes=("${BASH_REMATCH[@]:4:4}")
            sbRegistrationNonce="${BASH_REMATCH[8]}"
        elif [[ ${BASH_REMATCH[3]} == setup-unavailable ]]; then
            sbRegistrationMode=setup-unavailable
        fi
    elif [[ $count -gt 0 ]]; then
        sbRegistrationMode=setup-unavailable
    fi
}

# Run enrollment at most once. The explicit kernel argument still permits
# User Mode enrollment. In Setup Mode a web opt-in always uses its manifest.
sbRunRegistrationEnrollment() {
    [[ $sbRegistrationMode != refused ]] || return 0
    if [[ $sbenroll == true ]]; then
        echo " * Secure Boot enrollment requested (sbenroll=true)"
        if [[ $(sbState) == nonefi ]]; then
            echo "   Skipped: this machine booted in BIOS/CSM mode."
            return 0
        fi
    else
        [[ $sbRegistrationMode == setup && $(sbState strict) == setup ]] || return 0
    fi
    if [[ $(sbPlatformBits) == 32 ]]; then
        echo " * Skipped: 32-bit UEFI firmware cannot boot FOG under Secure Boot."
        return 0
    fi
    local enrollmentMode="$sbRegistrationMode"
    if [[ $sbenroll == true && $enrollmentMode == setup ]]; then
        enrollmentMode=registration
    fi
    sbEnroll handleWarning "$enrollmentMode" "${sbRegistrationHashes[@]}"
}

sbEnrollAtRegistration() {
    local registrationIdentity="${1-}"
    local outcome=none report rc
    sbOutcome=""
    sbRunRegistrationEnrollment
    rc=$?
    if [[ $sbOutcome == db ]]; then
        echo " * Secure Boot keys enrolled"
        outcome=db
    fi
    if [[ -z $registrationIdentity || $sbRegistrationMode != setup ]]; then
        return "$rc"
    fi

    report="${registrationIdentity}&regcomplete=sb-v1&registeredid=$sbRegistrationID&result=$outcome&nonce=$sbRegistrationNonce"
    [[ $outcome == db ]] && report+="&cert=$sbFingerprint"
    # Retry only the POST after a failed request. The server may already have
    # committed; completing twice is harmless and never repeats firmware I/O.
    if { callServer "${web}service/auto.register.php" "$report" 5 ||
        callServer "${web}service/auto.register.php" "$report" 5; } && [[ $serverBody == '##ok' ]]; then
        [[ $outcome != db ]] || echo " * Secure Boot enrollment recorded by FOG."
    elif [[ $outcome == db ]]; then
        echo " * Secure Boot keys were installed locally, but FOG did not confirm the report: ${serverReason:-unrecognized reply}."
    fi
    sbRegistrationNonce=""
    return "$rc"
}

# The client has finished enrollment and reporting before asking to reboot.
# Never fall through to task continuation or S99fog's automatic reboot here.
sbConfirmRegistrationReboot() {
    if [[ ${sbregconfirmreboot:-} == 1 && ${sbOutcome:-} == db ]]; then
        sbConfirmEnrollmentReboot
    fi
    sbMaybeConfirmEnrollmentReboot
}

# Match the normal reboot branch of S99fog. Standalone enrollment still
# honors shutdown, and an enrollment run from a debug shell has no automatic
# end action. The existing registration-only flag keeps its original path.
sbEnrollmentWillReboot() {
    local shutdown="${shutdown:-0}"
    resolveShutdown
    [[ $shutdown != 1 && ! ${isdebug:-} =~ ^[Yy]([Ee][Ss])?$ ]]
}

sbMaybeConfirmEnrollmentReboot() {
    [[ ${confirmreboot:-} == 1 && ${sbEnrollWrote:-0} == 1 ]] || return 0
    sbEnrollmentWillReboot || return 0
    sbConfirmEnrollmentReboot
}

sbConfirmEnrollmentReboot() {
    case "${sbOutcome:-}" in
        db)
            confirmIntermediateReboot "Secure Boot enrollment completed. A reboot is required.

If needed, enable Secure Boot in UEFI Setup. Boot from PXE again to continue."
            ;;
        mok)
            confirmIntermediateReboot "$sbMokRebootMessage"
            ;;
        trusted)
            confirmIntermediateReboot "Secure Boot already trusts FOG. A reboot is required for the updated firmware trust database.

Boot from PXE again to continue."
            ;;
    esac
}
