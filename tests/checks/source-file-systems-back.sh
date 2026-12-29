#!/bin/bash
#
# Assertion harness for growSourceBackOnError() in partition-funcs.sh with real
# file systems.
#
#   tests/checks/source-file-systems-back.sh   # run all cases, exit non-zero on any failure
#
# A resizable capture shrinks the file systems of the source, then their
# partitions. After an error, handleError put the partition table back, but the
# file systems stayed small: Windows started with a full C: in a partition that
# was mostly empty.
#
# What this harness locks:
#
#   1. partclone fails after the shrinks (GPT and MBR): the table is back, and
#      the NTFS and ext4 file systems fill their partitions again. The first
#      error is shown and reported one time, before the slow part.
#   2. The same when a shrink stops half way, when sfdisk refuses the smaller
#      table, and when the error comes at the end, while the partitions expand.
#   3. The kernel keeps the small size because the disk is in use: partprobe
#      changes it. When that fails too, or when the table is not back, nothing
#      expands, and one line for each file system says what to do.
#   4. A file system that cannot expand gives one line. The next one still
#      expands, and handleError does not run again.
#   5. A second capture on the disk that the first one left small.
#   6. A deploy, and an error before the first shrink, expand nothing.
#   7. No LVM volume or btrfs is left out: both are noted before they shrink.
#   8. The GPT backup in d1.mbr replaces the start of what saveGRUB wrote. The
#      sectors after the GPT stay, because a deploy writes the whole file.
#
# Mechanism: the real beginUpload() of bin/fog.upload and the real libraries,
# with the real ntfsresize, resize2fs, e2fsck, blkid, sfdisk, sgdisk and gdisk on
# image files, so it needs no root and no disk. A partition is a file of its own.
# The blockdev and partprobe doubles are the kernel: they give that file the size
# from the table, and write its start in a folder that stands for sysfs. Set OVERLAY to a rootfs_overlay folder to test other code.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
REPO_LIB="$OVERLAY/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }
PATH="$PATH:/usr/sbin:/sbin"
for t in ntfsresize mkfs.ntfs ntfsfix mke2fs resize2fs e2fsck dumpe2fs blkid sfdisk sgdisk gdisk bc gawk; do
    command -v $t >/dev/null || { echo "FAIL: $t is not installed (on Debian the check needs ntfs-3g, e2fsprogs, gdisk, fdisk, util-linux, bc and gawk)"; exit 1; }
done

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
export SANDBOX
STUBBIN="$SANDBOX/bin"
DISK="$SANDBOX/dev/sda"
export DISK REAL_NTFSRESIZE="$(command -v ntfsresize)" REAL_SFDISK="$(command -v sfdisk)"
mkdir -p "$STUBBIN" "$SANDBOX/lib" "$SANDBOX/dev" "$SANDBOX/fresh"

cp "$REPO_LIB"/* "$SANDBOX/lib/" 2>/dev/null
rewrite() {
    sed -e "s#\([ \"=>]\)/tmp/#\1$SANDBOX/tmp/#g" \
        -e "s#/usr/share/fog/lib#$SANDBOX/lib#g" \
        -e "s#/bcdstore#$SANDBOX/bcdstore#g" \
        -e "s#/sys/class/block#$SANDBOX/sys#g" \
        -e "s#\([ \"]\)/ntfs\([ /]\|\$\)#\1$SANDBOX/ntfs\2#g" "$1"
}
for f in funcs.sh partition-funcs.sh; do
    rewrite "$REPO_LIB/$f" > "$SANDBOX/lib/$f"
done
rewrite "$OVERLAY/bin/fog.upload" | awk '/^beginUpload\(\) \{/,/^\}/' > "$SANDBOX/beginUpload.sh"

# The kernel: each partition gets the start and the size that the table has.
cat > "$STUBBIN/kernel-reads-table" <<'STUB'
#!/bin/bash
"$REAL_SFDISK" -d "$DISK" 2>/dev/null | sed -n 's/^\([^ ]*\) : start= *\([0-9]*\), *size= *\([0-9]*\).*/\1 \2 \3/p' |
    while read -r part start size; do
        truncate -s $((size * 512)) "$part"
        mkdir -p "$SANDBOX/sys/${part##*/}"
        echo "$start" > "$SANDBOX/sys/${part##*/}/start"
    done
echo KERNEL >> "$SANDBOX/calls"
STUB
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
case $1 in
    --rereadpt) [[ -e $SANDBOX/busy ]] && exit 1; kernel-reads-table ;;
    --getsz) echo $(($(stat -c %s "$2") / 512)) ;;
    --getsize64) stat -c %s "$2" ;;
    --getss|--getpbsz) echo 512 ;;
esac
STUB
cat > "$STUBBIN/partprobe" <<'STUB'
#!/bin/bash
echo PARTPROBE >> "$SANDBOX/calls"
[[ -e $SANDBOX/stuck ]] && exit 1
kernel-reads-table
STUB
cat > "$STUBBIN/lsblk" <<'STUB'
#!/bin/bash
for n in 1 2 3 4; do echo "$DISK$n part"; done
STUB
# Partition 4 is a recovery partition: hidden, so fixed size
cat > "$STUBBIN/parted" <<'STUB'
#!/bin/bash
echo " 4      1.8GB  1.8GB  20MB  ntfs  Recovery  hidden"
STUB
cat > "$STUBBIN/sfdisk" <<'STUB'
#!/bin/bash
[[ $1 == -d || $1 == -l ]] && exec "$REAL_SFDISK" "$@"
echo WRITE >> "$SANDBOX/calls"
if [[ -n $FAKE_WRITES_OK && $(grep -c '^WRITE' "$SANDBOX/calls") -gt $FAKE_WRITES_OK && ( $1 != --no-reread || -n $FAKE_NO_RESTORE ) ]]; then
    echo "sfdisk: $1: fsync device failed: Input/output error" >&2
    exit 1
fi
exec "$REAL_SFDISK" "$@"
STUB
# FAKE_HALF_SHRINK: the resize ends with an error after it changed the volume.
# FAKE_GROW_FAIL: the partition that cannot expand.
cat > "$STUBBIN/ntfsresize" <<'STUB'
#!/bin/bash
echo "NTFSRESIZE $*" >> "$SANDBOX/calls"
if [[ $2 == -fbP && $1 == "$FAKE_GROW_FAIL" ]]; then
    echo "ERROR: Extended record needed (1480 > 1024), not yet supported!"
    exit 1
fi
"$REAL_NTFSRESIZE" "$@"
rc=$?
[[ $1 == -fs && -n $FAKE_HALF_SHRINK ]] && exit 1
exit $rc
STUB
# A partclone that dies from a broken pipe
cat > "$STUBBIN/partclone.ntfs" <<'STUB'
#!/bin/bash
[[ -n $FAKE_CLONE_OK ]] && exit 0
exit 141
STUB
for t in udevadm umount usleep ntfs-3g partclone.extfs partclone.imager; do
    printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/$t"
done
chmod +x "$STUBBIN"/*
export PATH="$STUBBIN:$PATH"

PASS=0
FAIL=0
# note <name> <problem, empty for none>
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"; PASS=$((PASS + 1))
    else
        echo "FAIL: $1"; echo "      $2"; FAIL=$((FAIL + 1))
    fi
}
add() { why="${why:+$why; }$1"; }

# --- the source disk: NTFS, NTFS, ext4, recovery. Sparse files. -------------
truncate -s 3G "$SANDBOX/fresh/sda"
for n in 1 2; do
    truncate -s 1200M "$SANDBOX/fresh/sda$n"
    mkfs.ntfs -F -f -q "$SANDBOX/fresh/sda$n" >/dev/null 2>&1
done
truncate -s 300M "$SANDBOX/fresh/sda3"
mke2fs -q -t ext4 "$SANDBOX/fresh/sda3"
truncate -s 20M "$SANDBOX/fresh/sda4"
mkfs.ntfs -F -f -q "$SANDBOX/fresh/sda4" >/dev/null 2>&1

# fresh_disk <gpt|dos>: a source that no capture touched
fresh_disk() {
    cp --sparse=always "$SANDBOX"/fresh/sda* "$SANDBOX/dev/"
    "$REAL_SFDISK" -q "$DISK" <<TAB
label: $1
start=2048, size=2457600, type=$([[ $1 == dos ]] && echo 7 || echo EBD0A0A2-B9E5-4433-87C0-68B6B72699C7)
start=2459648, size=2457600, type=$([[ $1 == dos ]] && echo 7 || echo EBD0A0A2-B9E5-4433-87C0-68B6B72699C7)
start=4917248, size=614400, type=$([[ $1 == dos ]] && echo 83 || echo 0FC63DAF-8483-4772-8E79-3D69D8477DE4)
start=5531648, size=40960, type=$([[ $1 == dos ]] && echo 27 || echo DE94BBA4-06D1-4D40-A16A-BFD50179D6AC)
TAB
    "$REAL_SFDISK" -d "$DISK" > "$SANDBOX/orig"
}

export FAKE_WRITES_OK FAKE_NO_RESTORE FAKE_HALF_SHRINK FAKE_GROW_FAIL FAKE_CLONE_OK
# run_upload [bash code run before beginUpload] -- leaves the output in $OUT, the
# status in $RC and the call log in $CALLS.
run_upload() {
    local pre="$1"
    rm -rf "$SANDBOX/images" "$SANDBOX/tmp"
    mkdir -p "$SANDBOX/images" "$SANDBOX/tmp" "$SANDBOX/ntfs" "$SANDBOX/bcdstore"
    : > "$SANDBOX/calls"
    OUT="$(
        set +u
        . "$SANDBOX/lib/funcs.sh"
        . "$SANDBOX/beginUpload.sh"
        reportToServer() { echo "REPORT" >> "$SANDBOX/calls"; echo "<reported>"; }
        clearScreen() { :; }
        clearMountedDevices() { :; }
        removePageFile() { :; }
        getDiskFromPartition() { disk="$DISK"; }
        uploadFormat() { : > "$2.000"; formatPID=""; }
        contentUpOn() { return 1; }
        captureSpaceLine() { :; }
        type=up
        hd="$DISK"
        disks="$DISK"
        osid=9
        determineOS "$osid" >/dev/null
        ignorepg=1
        percent=5
        imgPartitionType=all
        imgType=n
        imagePath="$SANDBOX/images"
        eval "$pre"
        beginUpload 2>&1
    )"
    RC=$?
    CALLS="$(cat "$SANDBOX/calls")"
}
defaults() { FAKE_WRITES_OK="" FAKE_NO_RESTORE="" FAKE_HALF_SHRINK="" FAKE_GROW_FAIL="" FAKE_CLONE_OK=""; rm -f "$SANDBOX/busy" "$SANDBOX/stuck"; }

# fs_bytes <partition number>: the size of its file system
fs_bytes() {
    if [[ $1 -eq 3 ]]; then
        dumpe2fs -h "$DISK$1" 2>/dev/null | awk '/^Block count:/{c = $3} /^Block size:/{s = $3} END{print c * s}'
    else
        "$REAL_NTFSRESIZE" -fiP "$DISK$1" 2>/dev/null | sed -n 's/^Current volume size: \([0-9]*\) bytes.*/\1/p'
    fi
}
# fills <partition number>: its file system is as large as the original
# partition. NTFS keeps the last sectors for the copy of its boot sector.
fills() {
    local want=$((1200 * 1024 * 1024))
    [[ $1 -eq 3 ]] && want=$((300 * 1024 * 1024))
    bytes=$(fs_bytes "$1")
    [[ -n $bytes && $bytes -gt $((want - 65536)) && $bytes -le $want ]]
}
# full <partition numbers>, small <partition numbers>
full() {
    local n
    for n in "$@"; do
        fills $n || add "the file system on partition $n has $bytes bytes"
    done
}
small() {
    local n
    for n in "$@"; do
        fills $n && add "the file system on partition $n is not small, so the case proves nothing"
        [[ -n $bytes ]] || add "partition $n has no file system"
    done
}
table_back() { cmp -s <("$REAL_SFDISK" -d "$DISK") "$SANDBOX/orig" || add "the table is not back"; }
# one_error <text>: this error is the one on the screen, and its report comes
# before the first expand
one_error() {
    [[ $RC -eq 1 ]] || add "exit $RC"
    [[ $OUT == *"$1"* ]] || add "the error is not shown: $(tail -4 <<< "$OUT" | tr '\n' '|')"
    [[ $(grep -c '^REPORT' <<< "$CALLS") -eq 1 ]] || add "handleError ran $(grep -c '^REPORT' <<< "$CALLS") times"
    [[ ${OUT%%<reported>*} != *"Growing the file systems"* ]] || add "the expand comes before the report"
}
helps() { grep -c 'is still smaller than its partition' <<< "$OUT"; }

fresh_disk gpt
why=""
full 1 2 3
note "the source starts with file systems that fill their partitions" "$why"

# 1. partclone fails
for LABEL in gpt dos; do
    defaults
    fresh_disk $LABEL
    run_upload
    why=""
    grep -q "NTFSRESIZE -fs " <<< "$CALLS" || add "no shrink"
    one_error "Exit code: 141"
    table_back
    full 1 2 3
    [[ $(helps) -eq 0 ]] || add "a line about a file system that did not expand"
    e2fsck -fn "${DISK}3" >/dev/null 2>&1 || add "e2fsck finds errors"
    [[ $OUT != *"volume (${DISK}4)"* ]] || add "the fixed partition was expanded"
    note "$LABEL: partclone fails: table and file systems are back" "$why"
done
defaults
fresh_disk gpt
FAKE_CLONE_OK=1
run_upload
why=""
[[ $RC -eq 0 && $OUT != *"Growing the file systems"* ]] || add "exit $RC: $(tail -4 <<< "$OUT" | tr '\n' '|')"
table_back
full 1 2 3
note "no error: nothing extra runs" "$why"

# 2. Other places
defaults
fresh_disk gpt
FAKE_HALF_SHRINK=1
run_upload
why=""
one_error "Could not resize disk (shrinkPartition)"
table_back
full 1 2 3
note "ntfsresize fails after it changed the volume" "$why"

defaults
fresh_disk gpt
FAKE_WRITES_OK=0
run_upload
why=""
one_error "sfdisk failed to apply the partition table"
table_back
full 1 2 3
note "sfdisk refuses the smaller table" "$why"

defaults
fresh_disk gpt
FAKE_CLONE_OK=1 FAKE_GROW_FAIL="${DISK}1"
run_upload
why=""
one_error "Could not resize ${DISK}1 (expandPartition)"
table_back
small 1
full 2 3
[[ $(helps) -eq 1 ]] || add "$(helps) lines about it"
note "the first expand at the end fails: the others still expand" "$why"

# 3. The kernel and the table
defaults
fresh_disk gpt
run_upload 'savePartition() { touch "$SANDBOX/busy"; handleError "stop"; }'
why=""
one_error "stop"
grep -q PARTPROBE <<< "$CALLS" || add "partprobe did not run"
full 1 2 3
[[ $(helps) -eq 0 ]] || add "a line about a file system that did not expand"
note "the disk is in use: partprobe changes the partition sizes" "$why"

STUCK='savePartition() { touch "$SANDBOX/busy" "$SANDBOX/stuck"; handleError "stop"; }'
defaults
fresh_disk gpt
run_upload "$STUCK"
why=""
one_error "stop"
table_back
small 1 2 3
[[ $(helps) -eq 3 ]] || add "$(helps) lines, not three"
grep -q -- '-fbP' <<< "$CALLS" && add "a file system was expanded in a partition that is small"
[[ $OUT == *"${DISK}1 is still smaller"*"diskpart"*"extend filesystem"* ]] || add "no line for NTFS"
[[ $OUT == *"resize2fs ${DISK}3"* ]] || add "no line for ext4"
note "the kernel keeps the small sizes: no expand, one line for each" "$why"

defaults
fresh_disk gpt
FAKE_WRITES_OK=3 FAKE_NO_RESTORE=1
run_upload 'savePartition() { handleError "stop"; }; movePartition() { :; }; savePartitionTablesAndBootLoaders() { handleError stop; }'
why=""
one_error "stop"
[[ $(grep -c 'could not be put back' <<< "$OUT") -eq 1 ]] || add "no line about the table"
grep -q -- '-fbP' <<< "$CALLS" && add "a file system was expanded without the table"
small 1 2 3
note "the table is not back: no expand" "$why"

# 4. One of them cannot expand
defaults
fresh_disk gpt
FAKE_GROW_FAIL="${DISK}1"
run_upload
why=""
one_error "Exit code: 141"
[[ $(helps) -eq 1 && $OUT == *"${DISK}1 is still smaller than its partition: Could not resize ${DISK}1"* ]] || add "lines about it: $(grep 'still smaller' <<< "$OUT")"
small 1
full 2 3
note "one file system cannot expand: one line, and the next ones expand" "$why"

# 5. The next capture starts with the small file systems of the last one, and
# finds that NTFS already has the size that it wants. The first shrink moves some
# data, so the second one still takes away a few KiB more.
defaults
fresh_disk gpt
run_upload "$STUCK"
rm -f "$SANDBOX/busy" "$SANDBOX/stuck"
# Without the recovery record, as on a disk that has no room for it
noRecord() { dd if=/dev/zero of="$DISK" bs=512 seek=2016 count=32 conv=notrunc 2>/dev/null; }
noRecord
run_upload "$STUCK"
noRecord
defaults
run_upload
why=""
[[ $OUT == *"${DISK}1 (already OK)"* && $OUT == *"${DISK}2 (already OK)"* ]] || add "NTFS was shrunk again, so the case proves nothing"
one_error "Exit code: 141"
full 1 2 3
note "a second try on the same disk fails too: the file systems are back" "$why"

# With the record, the second try first puts the file systems back (fos#360)
defaults
fresh_disk gpt
run_upload "$STUCK"
defaults
run_upload
why=""
[[ $OUT == *"An earlier capture of $DISK was cut off"* ]] || add "the earlier capture was not found"
# Both NTFS grow before the capture shrinks the first one
before="$(sed '/^NTFSRESIZE -fs /,$d' <<< "$CALLS")"
[[ $before != "$CALLS" ]] || add "nothing was shrunk, so the case proves nothing"
for n in 1 2; do
    grep -qxF "NTFSRESIZE $DISK$n -fbP" <<< "$before" || add "partition $n did not grow before the first shrink"
done
# Not one_error: here the first expand comes before the report on purpose
[[ $RC -eq 1 && $OUT == *"Exit code: 141"* ]] || add "exit $RC, the error is not shown"
[[ $(grep -c '^REPORT' <<< "$CALLS") -eq 1 ]] || add "handleError ran $(grep -c '^REPORT' <<< "$CALLS") times"
full 1 2 3
note "a second try with the record: the file systems grow first, and are back at the end" "$why"

# 6. Nothing to do
defaults
fresh_disk gpt
run_upload 'shrinkPartition() { handleError "stop"; }'
why=""
one_error "stop"
[[ $OUT != *"Growing the file systems"* ]] || add "it ran"
grep -q -- '-fbP' <<< "$CALLS" && add "a file system was expanded"
note "an error before the first shrink expands nothing" "$why"
run_upload 'beginUpload() { type=down; expandPartition "${DISK}1"; handleError "stop"; }'
why=""
one_error "stop"
[[ $OUT != *"Growing the file systems"* && $(grep -c -- '-fbP' <<< "$CALLS") -eq 1 ]] || add "it ran on a deploy"
note "a deploy: nothing extra runs" "$why"

# 7. btrfs and LVM have no real run here: both need a mount or a device mapper.
# So the note itself is tested, with the tools as doubles.
btrfs_case='resizePartition() { :; }; fsTypeSetting() { fstype=btrfs; }; mount() { :; }; umount() { :; }
    btrfs() { [[ $2 == usage ]] && echo "Device unallocated: 100000" || return 0; }
    beginUpload() { mkdir -p "$SANDBOX/tmp"; shrinkPartition "${DISK}1" "$SANDBOX/tmp/types" ""; echo "NOTED:$shrunkParts:"; expandPartition "${DISK}1"; echo "AFTER:$shrunkParts:"; }'
run_upload "$btrfs_case"
why=""
[[ $OUT == *"NOTED: ${DISK}1:btrfs:"* && $OUT == *"AFTER::"* ]] || add "$(grep -E 'NOTED|AFTER' <<< "$OUT" | tr '\n' '|')"
note "btrfs: noted by the shrink, removed by the expand" "$why"
mkdir -p "$SANDBOX/vg"
lvm_case='probeLVMPartition() { lvm_vggroup=vg lvm_unsupported="$BAD" lvm_pvsize=9999999; }
    fsTypeSetting() { [[ $1 == *vg* ]] && fstype=extfs || fstype=lvm; }
    vgchange() { :; }; vgs() { echo 8192; }; pvs() { echo 2048; }; checkExtfs() { :; }
    lvs() { echo "root 100000"; echo "home 100000"; }
    resize2fs() { echo "Estimated minimum size of the filesystem: 1000"; }; dumpe2fs() { echo "Block size: 4096"; }
    eval "$(declare -f shrinkLVMPartition expandLVMPartition | sed "s#/dev/\${vggroup}/#$SANDBOX/vg/#")"
    touch "$SANDBOX/vg/root" "$SANDBOX/vg/home"
    beginUpload() { shrinkPartition "${DISK}2" "$SANDBOX/tmp/types" ""; echo "NOTED:$shrunkParts:"; BAD="$AFTERBAD"; expandPartition "${DISK}2"; echo "AFTER:$shrunkParts:"; }'
run_upload "$lvm_case"
why=""
[[ $OUT == *"NOTED: ${DISK}2:lvm:"* && $OUT == *"AFTER::"* ]] || add "$(tail -8 <<< "$OUT" | tr '\n' '|')"
note "LVM: noted one time for two volumes, removed by the expand" "$why"
run_upload "AFTERBAD=broken; $lvm_case"
why=""
[[ $OUT == *"AFTER: ${DISK}2:lvm:"* ]] || add "$(grep -E 'NOTED|AFTER' <<< "$OUT" | tr '\n' '|')"
note "LVM: an expand that did nothing keeps the note" "$why"

# 8. d1.mbr of a GPT disk with data in the sectors after the GPT. The wanted
# file: the sectors before the first partition, at most 2048, then sgdisk -b over
# the start of the same file. With GRUB those sectors are in d1.grub.mbr.
# loader_disk <first sector of partition 1> <sector 0: grub, hybrid or nothing>
loader_disk() {
    rm -f "$DISK"
    truncate -s 100M "$DISK"
    "$REAL_SFDISK" -q "$DISK" <<< "label: gpt
first-lba: 40
start=$1, size=20480, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"
    [[ $2 != hybrid ]] || sgdisk --hybrid=1 "$DISK" >/dev/null 2>&1
    [[ $2 != grub ]] || printf 'GRUB' | dd of="$DISK" bs=1 seek=300 conv=notrunc 2>/dev/null
    seq -f 'LOADER%09.0f' 0 $((($1 - 40) * 32 - 1)) | head -c $((($1 - 40) * 512)) | dd of="$DISK" bs=512 seek=40 conv=notrunc 2>/dev/null
}
# FOS has the grep of busybox, which also prints a line of binary data
save_tables='grep() { command grep -a "$@"; }
    beginUpload() { savePartitionTablesAndBootLoaders "$DISK" 1 "$imagePath" 9 all "$imagePath/d1.minimum.partitions"; echo "SAVED"; }'
for c in "2048 none" "2048 grub" "64 none" "4096 none" "2048 hybrid"; do
    read -r first zero <<< "$c"
    defaults
    loader_disk $first $zero
    sectors=$((first > 2048 ? 2048 : first))
    rm -f "$SANDBOX"/want.*
    dd if="$DISK" of="$SANDBOX/want.mbr" bs=512 count=$sectors 2>/dev/null
    if [[ $zero == grub ]]; then mv "$SANDBOX/want.mbr" "$SANDBOX/want.grub"; fi
    sgdisk -b "$SANDBOX/want.mbr" "$DISK" >/dev/null 2>&1
    run_upload "$save_tables"
    why=""
    [[ $RC -eq 0 ]] || add "exit $RC: $(tail -4 <<< "$OUT" | tr '\n' '|')"
    if [[ $zero == hybrid ]]; then
        # The file gets a protective MBR, so the 64 bytes of its table differ
        [[ -f $SANDBOX/images/d1.hybrid ]] || add "no d1.hybrid, so the case proves nothing"
        dd if="$SANDBOX/images/d1.mbr" of="$SANDBOX/want.mbr" bs=1 skip=446 seek=446 count=64 conv=notrunc 2>/dev/null
    fi
    cmp -s "$SANDBOX/images/d1.mbr" "$SANDBOX/want.mbr" || add "d1.mbr has $(stat -c %s "$SANDBOX/images/d1.mbr") bytes: $(cmp "$SANDBOX/images/d1.mbr" "$SANDBOX/want.mbr" 2>&1)"
    if [[ $zero == grub ]]; then
        cmp -s "$SANDBOX/images/d1.grub.mbr" "$SANDBOX/want.grub" || add "d1.grub.mbr is not the start of the disk"
        want="$SANDBOX/images/d1.grub.mbr"
    else
        want="$SANDBOX/images/d1.mbr"
    fi
    [[ $(tail -c 512 "$want") == LOADER* ]] || add "no loader data at the end of the file"
    note "GPT, partition 1 at sector $first, sector 0 with $zero: d1.mbr keeps the sectors after the GPT" "$why"
done

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
