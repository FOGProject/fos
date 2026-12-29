#!/bin/bash
#
# resize2fs grows a file system past its reserved descriptor blocks
# (e2fsprogs #98). Without our patch it stops the deploy with "Illegal doubly
# indirect block found".
#
#   tests/checks/ext4-resize-past-reservation.sh        # check the committed patch
#   tests/checks/ext4-resize-past-reservation.sh <dir>  # also run the tools in <dir>
#
# <dir> holds mke2fs, resize2fs and e2fsck that carry the patch, for example the
# ones of a FOS build. The tools of a distribution do not have it. FOS has no
# debugfs, so the one of this computer reads the test file back.
# The images are sparse files, and each one uses a few MB.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH=$HERE/../../Buildroot/package/e2fsprogs/0002-libext2fs-accept-a-block-that-the-callback-moved.patch
TOOLS=$1

fail=0
ok()  { echo "ok    $1"; }
bad() { echo "FAIL  $1"; fail=1; }

[[ -f $PATCH ]] || { echo "ERROR: $PATCH not found" >&2; exit 2; }

# One hunk for each level. A level that is left out fails on some file systems only.
for level in ind dind tind; do
    if grep -A1 -xF "+	if (!(ret & BLOCK_CHANGED) &&" "$PATCH" | grep -qF "+	    (*${level}_block >= ext2fs_blocks_count("; then
        ok "the patch accepts a moved ${level}_block"
    else
        bad "the patch does not accept a moved ${level}_block"
    fi
done

if [[ -n $TOOLS ]]; then
    command -v debugfs >/dev/null || { echo "ERROR: debugfs is not installed" >&2; exit 2; }
    WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/ext4-resize.XXXXXX") || exit 1
    trap 'rm -rf "$WORK"' EXIT
    mkdir "$WORK/data"
    head -c 3000000 /dev/urandom > "$WORK/data/file"

    # grow <name> <bytes> <mke2fs options>: shrink as a capture does, then grow.
    grow() {
        local name=$1 bytes=$2 image=$WORK/image text
        shift 2
        rm -f "$image" "$WORK/out"
        truncate -s 64M "$image"
        "$TOOLS/mke2fs" -q -F -b 4096 -d "$WORK/data" "$@" "$image" >/dev/null 2>&1 &&
            "$TOOLS/resize2fs" -M "$image" >/dev/null 2>&1 || { bad "$name: no image to test"; return; }
        truncate -s "$bytes" "$image"
        "$TOOLS/e2fsck" -fp "$image" >/dev/null 2>&1
        if ! text=$("$TOOLS/resize2fs" "$image" 2>&1); then
            bad "$name: resize2fs failed: ${text//$'\n'/ }"
        elif ! "$TOOLS/e2fsck" -fn "$image" >/dev/null 2>&1; then
            bad "$name: e2fsck finds errors after the resize"
        elif ! debugfs -R "dump /file $WORK/out" "$image" >/dev/null 2>&1 ||
            ! cmp -s "$WORK/data/file" "$WORK/out"; then
            bad "$name: the file is not the same after the resize"
        else
            ok "$name"
        fi
    }

    grow "ext4 to 32 GB, inside the reservation" 32000000000 -t ext4
    grow "ext4 to 64 GiB and one block group" 68853694464 -t ext4
    grow "ext4 to 256 GB" 256059375616 -t ext4
    grow "ext4 without 64bit to 256 GB" 256059375616 -t ext4 -O ^64bit
    grow "ext3 to 256 GB" 256059375616 -t ext3
    grow "ext2 to 256 GB" 256059375616 -t ext2
fi

exit $fail
