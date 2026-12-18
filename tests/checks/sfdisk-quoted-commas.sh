#!/bin/bash
#
# Assertion harness for quoted commas in a GPT `sfdisk -d` line, and for the
# filesystem grow-back when a shrink's table write fails.
#
#   tests/checks/sfdisk-quoted-commas.sh   # run all cases, exit non-zero on any failure
#
# Bug 1: procsfdisk.awk split each partition line on ",". A GPT line can hold a
# comma inside a quoted value: a ChromeOS kernel partition prints
# attrs="GUID:49,56", and a name may hold a comma. The split cut the value, and
# the awk re-emitted attrs="GUID:49 with an unterminated quote. sfdisk then
# refused the table ("line 10: unsupported command") and a resizable capture of
# the disk failed.
#
# Bug 2: resizeSfdiskPartition shrinks the filesystem first and writes the table
# second. When the write failed, nothing grew the filesystem back, so it stayed
# shrunk inside its old, larger partition. applySfdiskPartitions takes an optional
# third argument, a partition to grow back before the error is raised.
#
# What this harness locks:
#
#   1. resize and filldisk keep attrs="GUID:49,56" and a name with a comma
#      byte for byte, on every line the dump had them.
#   2. Every emitted line has balanced quotes, and a real sfdisk (when present)
#      accepts the resize output on a sparse file of the same size.
#   3. The corrupted-name case (name="attrs=\x22RequiredPartition GUID:63")
#      still yields its attrs.
#   4. A failed table write calls expandPartition on the partition passed as the
#      third argument, before handleError, and resizeSfdiskPartition passes its
#      target. With no third argument, nothing is grown.
#   5. The caller's open dots() line is closed with Failed before the restore
#      message, so that message starts on its own line.
#   6. When sfdisk fails after it wrote the table (its output says "The partition
#      table has been altered"), the filesystem is left at its shrunk size: no
#      expandPartition call, and handleError is still raised.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"
FIX="$HERE/fixtures/sfdisk-quoted-commas"

[[ -f $REPO_LIB/partition-funcs.sh ]] || { echo "ERROR: cannot find partition-funcs.sh under $REPO_LIB" >&2; exit 2; }
[[ -f $REPO_LIB/procsfdisk.awk ]] || { echo "ERROR: cannot find procsfdisk.awk under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT

AWKFILE="$REPO_LIB/procsfdisk.awk"
# A test can point AWKFILE at another copy of the awk (a baseline run).
[[ -n $FOS_TEST_AWK ]] && AWKFILE="$FOS_TEST_AWK"
PARTFUNCS="$REPO_LIB/partition-funcs.sh"
[[ -n $FOS_TEST_PARTFUNCS ]] && PARTFUNCS="$FOS_TEST_PARTFUNCS"

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; [[ -n $2 ]] && echo "      $2"; FAIL=$((FAIL + 1)); }

# A small GPT disk: a comma in a name, a multi-bit attrs list, the corrupted
# name, and a plain name.
cat > "$SANDBOX/simple.sfdisk" <<'DUMP'
label: gpt
label-id: 1304E251-0860-4845-A910-BD41E553C7C0
device: /dev/vda
unit: sectors
first-lba: 34
last-lba: 20971486
sector-size: 512

/dev/vda1 : start=        2048, size=      204800, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, uuid=221D7D88-EAED-48B7-9F78-0FB5414C61FC, name="EFI,SYSTEM", attrs="GUID:49,56"
/dev/vda2 : start=      206848, size=     2048000, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, uuid=BD68BA0F-05D6-44AE-B210-66276805E3AD, name="attrs=\x22RequiredPartition GUID:63"
/dev/vda3 : start=     2254848, size=    18000000, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, uuid=2CE42831-1D9A-4B65-B9DB-87C87A7E3104, name="data,more"
DUMP

# awk_run <file> <action> <target> <sizePos> <diskSize> <minstart> -- emitted table on stdout
awk_run() {
    gawk -f "$AWKFILE" -v SECTOR_SIZE=512 -v CHUNK_SIZE=512 -v MIN_START="$6" \
        -v action="$2" -v target="$3" -v sizePos="$4" -v diskSize="$5" \
        -v LOGICAL_SECTOR_SIZE=512 "$1" ${7:+"$7"} 2>/dev/null
}
line() { printf '%s\n' "$OUT" | grep "^$1 :"; }
# quotes_balanced: every emitted partition line has an even number of quotes
quotes_balanced() {
    printf '%s\n' "$OUT" | grep ' : start=' | awk '{ n = gsub(/"/, "\""); if (n % 2) bad = 1 } END { exit bad }'
}

# --- 1 + 2. ChromeOS layout, resize ---------------------------------------
OUT="$(awk_run "$FIX/chromeos-gpt.sfdisk" resize /dev/vda1 $((2290000 * 1024)) 500118192 64)"
for want in '/dev/vda2 :.*name="KERN-A", attrs="GUID:49,56"$' \
            '/dev/vda4 :.*name="KERN-B", attrs="GUID:48"$' \
            '/dev/vda12 :.*name="EFI-SYSTEM", attrs="LegacyBIOSBootable"$'; do
    if printf '%s\n' "$OUT" | grep -q -- "$want"; then
        pass "chromeos resize keeps ${want%%:*}attrs intact"
    else
        fail "chromeos resize keeps ${want%%:*}attrs intact" "$(printf '%s\n' "$OUT" | grep "^${want%%:*}")"
    fi
done
if quotes_balanced; then
    pass "chromeos resize: every line has balanced quotes"
else
    fail "chromeos resize: every line has balanced quotes" "$(printf '%s\n' "$OUT" | grep ' : start=')"
fi
if command -v sfdisk >/dev/null 2>&1; then
    # 500118192 sectors of 512 bytes, sparse: sfdisk --no-act writes nothing.
    truncate -s $((500118192 * 512)) "$SANDBOX/d.img" 2>/dev/null
    sfout="$(printf '%s\n' "$OUT" | sfdisk --no-act "$SANDBOX/d.img" 2>&1)"
    sfrc=$?
    if [[ $sfrc -eq 0 ]]; then
        pass "chromeos resize output is accepted by sfdisk --no-act"
    else
        fail "chromeos resize output is accepted by sfdisk --no-act" "$(printf '%s' "$sfout" | tail -3 | tr '\n' '|')"
    fi
else
    echo "SKIP: sfdisk not installed, chromeos resize --no-act check"
fi

# --- 1. comma in a name and in attrs, resize and filldisk -------------------
for act in "resize /dev/vda3 $((4000000 * 512))" "filldisk /dev/vda 20971520"; do
    set -- $act
    OUT="$(awk_run "$SANDBOX/simple.sfdisk" "$1" "$2" "$3" 20971520 2048 "$SANDBOX/simple.sfdisk")"
    l1="$(line /dev/vda1)"
    if [[ $l1 == *'name="EFI,SYSTEM", attrs="GUID:49,56"' ]]; then
        pass "$1 keeps a comma in name and attrs intact"
    else
        fail "$1 keeps a comma in name and attrs intact" "$l1"
    fi
    l3="$(line /dev/vda3)"
    if [[ $l3 == *'name="data,more"' ]]; then
        pass "$1 keeps a comma in a name with no attrs intact"
    else
        fail "$1 keeps a comma in a name with no attrs intact" "$l3"
    fi
    if quotes_balanced; then
        pass "$1: every line has balanced quotes"
    else
        fail "$1: every line has balanced quotes" "$(printf '%s\n' "$OUT" | grep ' : start=')"
    fi
    # --- 3. corrupted name still yields its attrs ---
    l2="$(line /dev/vda2)"
    if [[ $l2 == *', attrs="RequiredPartition GUID:63"' && $l2 != *'name='* ]]; then
        pass "$1 still turns the corrupted name into attrs"
    else
        fail "$1 still turns the corrupted name into attrs" "$l2"
    fi
done

# --- 4. grow-back when the table write fails --------------------------------
STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
cat > "$STUBBIN/flock" <<'STUB'
#!/bin/bash
shift
exec "$@"
STUB
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
case "$1" in
    --getsz) echo 20971520 ;;
    *) echo 512 ;;
esac
STUB
# sfdisk double: -d prints the dump, a write fails with $FAKE_SFDISK_RC
cat > "$STUBBIN/sfdisk" <<'STUB'
#!/bin/bash
if [[ $1 == -d ]]; then cat "$SANDBOX/simple.sfdisk"; exit 0; fi
cat > /dev/null
[[ -n $FAKE_SFDISK_OUT ]] && echo "$FAKE_SFDISK_OUT"
exit ${FAKE_SFDISK_RC:-0}
STUB
chmod +x "$STUBBIN"/*
sed -e "s#/usr/share/fog/lib/procsfdisk\.awk#gawk -f $AWKFILE#g" "$PARTFUNCS" > "$SANDBOX/partition-funcs.sh"
# The real dots() and the echo wrapper from funcs.sh, for the cases with an open line.
sed -n '/^dots() {/,/^}/p;/^echo() {/,/^}/p' "$REPO_LIB/funcs.sh" > "$SANDBOX/dots.sh"

# apply_case <name> <expected calls> <function and arguments...>
apply_case() {
    local name="$1" expect="$2"
    shift 2
    local out
    out="$(
        set +u
        export PATH="$STUBBIN:$PATH" SANDBOX FAKE_SFDISK_RC=1 FAKE_SFDISK_OUT
        . "$SANDBOX/partition-funcs.sh"
        . "$SANDBOX/dots.sh"
        expandPartition() { echo "CALL expandPartition $*"; }
        handleError() { echo "CALL handleError"; exit 1; }
        handleWarning() { :; }
        getDiskFromPartition() { printf -v disk '%s' "${1%[0-9]}"; }
        saveSfdiskPartitions() { cp "$SANDBOX/simple.sfdisk" "$2"; }
        getPartBlockSize() { :; }
        runPartprobe() { :; }
        majorDebugEcho() { :; }; majorDebugPause() { :; }
        ismajordebug=0
        "$@"
    )"
    APPLYOUT="$out"
    local calls
    calls="$(printf '%s\n' "$out" | grep '^CALL ' | tr '\n' ';')"
    if [[ $calls == "$expect" ]]; then
        pass "$name"
    else
        fail "$name" "calls: '$calls' expected: '$expect'"
    fi
}
apply_case "applySfdiskPartitions with a third argument grows it back, then raises the error" \
    'CALL expandPartition /dev/vda3;CALL handleError;' \
    applySfdiskPartitions /dev/vda "$SANDBOX/simple.sfdisk" /dev/vda3
apply_case "applySfdiskPartitions with no third argument grows nothing" \
    'CALL handleError;' \
    applySfdiskPartitions /dev/vda "$SANDBOX/simple.sfdisk"
apply_case "resizeSfdiskPartition grows the target back when the write fails" \
    'CALL expandPartition /dev/vda3;CALL handleError;' \
    resizeSfdiskPartition /dev/vda3 $((4000000 * 512)) /net/dev/img

# 5. The caller's dots line is closed with Failed before the restore message.
apply_case "an open dots line is closed with Failed before the grow-back" \
    'CALL expandPartition /dev/vda3;CALL handleError;' \
    eval 'dots "Shrinking /dev/vda3 partition"; applySfdiskPartitions /dev/vda "$SANDBOX/simple.sfdisk" /dev/vda3'
first="$(printf '%s\n' "$APPLYOUT" | sed -n 1p)"
second="$(printf '%s\n' "$APPLYOUT" | sed -n 2p)"
if [[ $first == " * Shrinking /dev/vda3 partition"*"Failed" && $second == " * Restoring the filesystem on /dev/vda3"* ]]; then
    pass "the Restoring message starts on its own line after Failed"
else
    fail "the Restoring message starts on its own line after Failed" "line 1: '$first' line 2: '$second'"
fi

# 6. sfdisk wrote the table and then failed: do not grow the filesystem back.
FAKE_SFDISK_OUT="The partition table has been altered."
apply_case "a table that sfdisk wrote before it failed is not grown over" \
    'CALL handleError;' \
    eval 'dots "Shrinking /dev/vda3 partition"; applySfdiskPartitions /dev/vda "$SANDBOX/simple.sfdisk" /dev/vda3'
if printf '%s\n' "$APPLYOUT" | grep -q 'stays at its shrunk size'; then
    pass "the shrunk-size line is printed when the table was written"
else
    fail "the shrunk-size line is printed when the table was written" "$(printf '%s' "$APPLYOUT" | tr '\n' '|')"
fi
FAKE_SFDISK_OUT=""

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
