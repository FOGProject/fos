#!/bin/bash
#
# Assertion harness for the ChromeOS kernel/rootfs rule (fos#288): isChromeOSPart(),
# the fixed-size path in shrinkPartition(), and the raw capture in savePartition().
#
#   tests/checks/chromeos-fixed-raw.sh   # run all cases, exit non-zero on any failure
#
# ChromeOS keeps the dm-verity hash tree of ROOT-x after the end of its ext2
# filesystem. partclone.extfs copies only filesystem blocks, so the tree was lost,
# and the resizable image type also ran e2fsck and resize2fs on ROOT-x (ChromeOS
# Flex: "e2fsck: Get a newer version of e2fsck!", FEATURE_R24).
#
# What this harness locks:
#
#   1. isChromeOSPart() is true for the kernel GUID FE3A2A5D-... and the rootfs
#      GUID 3CB8E202-..., in upper and lower case. It is false for Linux data
#      (0FC63DAF-...), a Windows type, and an empty type.
#   2. shrinkPartition() on a ChromeOS partition prints the ChromeOS line and
#      calls neither e2fsck nor resize2fs, even when the fixed list is empty.
#   3. savePartition() on a ChromeOS rootfs captures with partclone.imager (the
#      raw tool the dd and unknown-filesystem paths already use) and never
#      partclone.extfs. The kernel GUID does the same.
#   4. A Linux data ext4 partition is unaffected: it is captured with
#      partclone.extfs and shrinkPartition still runs e2fsck on it.
#   5. fog.upload lists a ChromeOS partition as fixed in the loop that writes
#      d1.fixed_size_partitions, before the filesystem case can skip it.
#
# Mechanism mirrors tests/checks/e2fsck-exit-codes.sh: source a sandbox copy of
# the library, PATH-shadow the disk tools, and stub the helpers around them.
# blkid answers from the table in $SANDBOX/blkid.tab (device, type GUID, fs).

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
export SANDBOX

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
cp "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/ipv6-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/tmp/e2fsck\.txt#$SANDBOX/e2fsck.txt#g" \
    -e "s#/tmp/resize2fs\.txt#$SANDBOX/resize2fs.txt#g" \
    -e "s#/tmp/pigz1#$SANDBOX/pigz1#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"

# blkid double: `blkid -po udev <dev>` prints udev-style lines from the table.
cat > "$STUBBIN/blkid" <<'STUB'
#!/bin/bash
dev="${@: -1}"
while read -r d t f; do
    [[ $d == "$dev" ]] || continue
    echo "PART_ENTRY_SCHEME=gpt"
    [[ $t != - ]] && echo "PART_ENTRY_TYPE=$t"
    [[ $f != - ]] && echo "FS_TYPE=$f"
done < "$SANDBOX/blkid.tab"
STUB
cat > "$STUBBIN/e2fsck" <<'STUB'
#!/bin/bash
echo "e2fsck $*" >> "$SANDBOX/calls"
exit 0
STUB
cat > "$STUBBIN/resize2fs" <<'STUB'
#!/bin/bash
echo "resize2fs $*" >> "$SANDBOX/calls"
[[ $1 == -P ]] && echo "Estimated minimum size of the filesystem: 1000"
exit 0
STUB
cat > "$STUBBIN/dumpe2fs" <<'STUB'
#!/bin/bash
echo "Block size:               4096"
exit 0
STUB
# partclone doubles: log the tool name and the source device.
for pc in partclone.extfs partclone.imager partclone.dd; do
    cat > "$STUBBIN/$pc" <<'STUB'
#!/bin/bash
echo "$(basename "$0") $*" >> "$SANDBOX/calls"
exit 0
STUB
done
chmod +x "$STUBBIN"/*

KERN=FE3A2A5D-4F32-41A7-B725-ACCC3285A309
ROOT=3CB8E202-3B7E-47DD-8A3C-7FF2A13CFCEC
LINUX=0FC63DAF-8483-4772-8E79-3D69D8477DE4
cat > "$SANDBOX/blkid.tab" <<TAB
/dev/sda1 $LINUX ext4
/dev/sda2 $KERN -
/dev/sda3 $ROOT ext2
/dev/sda4 ${KERN,,} -
/dev/sda5 ${ROOT,,} ext2
/dev/sda6 EBD0A0A2-B9E5-4433-87C0-68B6B72699C7 ntfs
/dev/sda7 - ext4
TAB

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; [[ -n $2 ]] && echo "      $2"; FAIL=$((FAIL + 1)); }

# in_lib <function call...> -- run in a subshell with the library sourced and the
# surrounding helpers stubbed. Output goes to $OUT, tool calls to $SANDBOX/calls.
in_lib() {
    : > "$SANDBOX/calls"
    mkdir -p "$SANDBOX/images"
    : > "$SANDBOX/images/d1.original.fstypes"
    OUT="$(
        set +u
        export PATH="$STUBBIN:$PATH" SANDBOX="$SANDBOX"
        . "$SANDBOX/funcs.sh"
        handleError() { echo "ABORT: $*"; exit 1; }
        debugPause() { :; }
        dots() { printf ' * %s...' "$1"; }
        getDiskFromPartition() { disk="/dev/sda"; }
        resizePartition() { :; }
        resetFlag() { :; }
        uploadFormat() { :; }
        contentUpOn() { return 1; }
        contentUpReportError() { :; }
        captureSpaceLine() { :; }
        percent=5
        imagePath="$SANDBOX/images"
        imgPartitionType=all
        "$@"
    )"
    CALLS="$(tr '\n' '|' < "$SANDBOX/calls")"
}

# 1. isChromeOSPart over the table.
for row in "/dev/sda1 no" "/dev/sda2 yes" "/dev/sda3 yes" "/dev/sda4 yes" \
           "/dev/sda5 yes" "/dev/sda6 no" "/dev/sda7 no"; do
    set -- $row
    OUT="$(
        export PATH="$STUBBIN:$PATH" SANDBOX="$SANDBOX"
        . "$SANDBOX/funcs.sh"
        isChromeOSPart "$1" && echo yes || echo no
    )"
    if [[ $OUT == "$2" ]]; then
        pass "isChromeOSPart $1 = $2"
    else
        fail "isChromeOSPart $1" "want $2, got [$OUT]"
    fi
done

# 2. shrinkPartition on ChromeOS: fixed list empty, still no e2fsck/resize2fs.
for dev in /dev/sda3 /dev/sda5; do
    in_lib eval "getPartitionNumber() { part_number=\${1##*[a-z]}; }; shrinkPartition $dev $SANDBOX/images/d1.original.fstypes ''"
    if [[ $OUT == *"Not shrinking ($dev) as it is a ChromeOS kernel/root partition (captured raw)"* \
          && $CALLS != *e2fsck* && $CALLS != *resize2fs* ]]; then
        pass "shrinkPartition $dev: ChromeOS line, no e2fsck/resize2fs"
    else
        fail "shrinkPartition $dev" "out=[$OUT] calls=[$CALLS]"
    fi
done

# 4. (shrinkPartition) A Linux ext4 still goes through the e2fsck pre-check.
in_lib eval "getPartitionNumber() { part_number=1; }; shrinkPartition /dev/sda1 $SANDBOX/images/d1.original.fstypes ''"
if [[ $CALLS == *e2fsck* && $OUT != *ChromeOS* ]]; then
    pass "shrinkPartition /dev/sda1 (Linux ext4) still runs e2fsck"
else
    fail "shrinkPartition /dev/sda1" "out=[$OUT] calls=[$CALLS]"
fi

# 3 and 4. (savePartition) picks the partclone tool.
for row in "/dev/sda3 partclone.imager" "/dev/sda5 partclone.imager" \
           "/dev/sda2 partclone.imager" "/dev/sda4 partclone.imager" \
           "/dev/sda1 partclone.extfs"; do
    set -- $row
    in_lib eval "getPartitionNumber() { part_number=\${1##*[a-z]}; }; savePartition $1 1 $SANDBOX/images"
    want="$2 "
    if [[ $CALLS == *"$want"*"-cs $1 "* ]] \
       && { [[ $2 == partclone.imager ]] && [[ $CALLS != *partclone.extfs* ]] || [[ $2 == partclone.extfs ]]; }; then
        pass "savePartition $1 uses $2"
    else
        fail "savePartition $1" "want $2, calls=[$CALLS] out=[$OUT]"
    fi
done

# 5. fog.upload lists a ChromeOS partition as fixed in the loop that writes
# d1.fixed_size_partitions, before the filesystem case can skip it.
UPLOAD="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.upload"
if awk '/Checking for fixed partitions/{f=1} f&&/isChromeOSPart/{c=NR} f&&/case \$fstype in/{if(c){ok=1}; exit} END{exit !ok}' "$UPLOAD" \
   && grep -A3 'isChromeOSPart "\$part"' "$UPLOAD" | grep -q 'fixed_size_partitions="\$fixed_size_partitions:\$part_number"'; then
    pass "fog.upload adds ChromeOS partitions to fixed_size_partitions before the fstype case"
else
    fail "fog.upload fixed-partition loop" "no isChromeOSPart branch ahead of the fstype case"
fi

echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
