#!/bin/bash
#
# Assertion harness for checkExtfs() in funcs.sh and for the shrinkPartition()
# ext pre-check that calls it.
#
#   tests/checks/e2fsck-exit-codes.sh   # run all cases, exit non-zero on any failure
#
# e2fsck's exit code is a bitmask: 0 clean, 1 errors corrected, 2 errors
# corrected and a reboot advised, 4 and up errors left uncorrected or an
# operational error. The pre-check used to treat every non-zero code as a
# failure, so a ChromeOS Flex capture stopped with "e2fsck failed to check
# /dev/nvme0n1p1" right after e2fsck had corrected the quota usage and
# finished with exit 1.
#
# What this harness locks:
#
#   1. checkExtfs passes on 0, 1 and 2 after one e2fsck call (-fp).
#   2. On 4 it runs one more pass (-fy) and passes if that ends under 4.
#   3. It fails only when both passes end at 4 or more.
#   4. shrinkPartition's pre-check (rc 1) no longer calls handleError, and
#      still does when both passes fail, with the same error text.
#
# Mechanism mirrors tests/checks/ntfs-shrink-retry.sh: source a sandbox copy of
# the library and PATH-shadow e2fsck with a double that returns a scripted
# sequence of exit codes and logs its arguments.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
cp "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/ipv6-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/tmp/e2fsck\.txt#$SANDBOX/e2fsck.txt#g" \
    -e "s#/tmp/resize2fs\.txt#$SANDBOX/resize2fs.txt#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"

# e2fsck double: the Nth call returns the Nth code of $SANDBOX/seq (the last
# code repeats) and appends "<flags>" to $SANDBOX/calls.
cat > "$STUBBIN/e2fsck" <<'STUB'
#!/bin/bash
echo "$1" >> "$SANDBOX/calls"
n=$(wc -l < "$SANDBOX/calls")
code=$(sed -n "${n}p" "$SANDBOX/seq")
[[ -z $code ]] && code=$(tail -1 "$SANDBOX/seq")
echo "Fixing quota inode (fake)"
exit "$code"
STUB
cat > "$STUBBIN/resize2fs" <<'STUB'
#!/bin/bash
[[ $1 == -P ]] && echo "Estimated minimum size of the filesystem: 1000"
exit 0
STUB
cat > "$STUBBIN/dumpe2fs" <<'STUB'
#!/bin/bash
echo "Block size:               4096"
exit 0
STUB
chmod +x "$STUBBIN/e2fsck" "$STUBBIN/resize2fs" "$STUBBIN/dumpe2fs"

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; [[ -n $2 ]] && echo "      $2"; FAIL=$((FAIL + 1)); }

# run_helper <codes...> -- call checkExtfs with e2fsck returning the codes in
# order. Sets $RC (helper return) and $CALLS (flags of each e2fsck call).
run_helper() {
    : > "$SANDBOX/calls"
    printf '%s\n' "$@" > "$SANDBOX/seq"
    RC="$(
        export PATH="$STUBBIN:$PATH" SANDBOX="$SANDBOX"
        . "$SANDBOX/funcs.sh"
        checkExtfs "/dev/fake1"
        echo $?
    )"
    CALLS="$(tr '\n' ' ' < "$SANDBOX/calls")"
}

# expect <label> <rc> <calls> <codes...>
expect() {
    local label="$1" want_rc="$2" want_calls="$3"
    shift 3
    run_helper "$@"
    if [[ $RC == "$want_rc" && $CALLS == "$want_calls" ]]; then
        pass "$label: rc=$RC calls=[$CALLS]"
    else
        fail "$label" "want rc=$want_rc calls=[$want_calls], got rc=$RC calls=[$CALLS]"
    fi
}

expect "0 is clean"                      0 "-fp " 0
expect "1 is corrected"                  0 "-fp " 1
expect "2 is corrected, reboot advised"  0 "-fp " 2
expect "4 then 0 passes"                 0 "-fp -fy " 4 0
expect "4 then 1 passes"                 0 "-fp -fy " 4 1
expect "4 then 4 fails"                  1 "-fp -fy " 4 4
expect "8 then 8 fails"                  1 "-fp -fy " 8 8

# run_shrink <codes...> -- drive shrinkPartition's ext branch over /dev/sda1.
run_shrink() {
    : > "$SANDBOX/calls"
    printf '%s\n' "$@" > "$SANDBOX/seq"
    mkdir -p "$SANDBOX/images"
    : > "$SANDBOX/images/d1.original.fstypes"
    OUT="$(
        set +u
        export PATH="$STUBBIN:$PATH" SANDBOX="$SANDBOX"
        . "$SANDBOX/funcs.sh"
        handleError() { echo "ABORT: $*"; exit 1; }
        debugPause() { :; }
        dots() { printf ' * %s...' "$1"; }
        fsTypeSetting() { fstype="extfs"; }
        getDiskFromPartition() { disk="/dev/sda"; }
        getPartitionNumber() { part_number=1; }
        resizePartition() { :; }
        resetFlag() { :; }
        percent=5
        imagePath="$SANDBOX/images"
        shrinkPartition /dev/sda1 "$SANDBOX/images/d1.original.fstypes" ""
        echo "RETURNED"
    )"
}

# The reported case: every e2fsck call corrects something and exits 1.
run_shrink 1
if [[ $OUT != *ABORT* && $OUT == *RETURNED* ]]; then
    pass "shrinkPartition pre-check: e2fsck exit 1 does not abort"
else
    fail "shrinkPartition rc 1" "$OUT"
fi

# Both passes end uncorrected: still aborts, with the pre-check's own text.
run_shrink 4
if [[ $OUT == *"ABORT: e2fsck failed to check /dev/sda1 (shrinkPartition)"* ]]; then
    pass "shrinkPartition pre-check: uncorrected errors still abort with the same text"
else
    fail "shrinkPartition rc 4" "$OUT"
fi

echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
