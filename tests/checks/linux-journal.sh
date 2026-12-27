#!/bin/bash
#
# Assertion harness for replaySourceJournal(), replayJournal() and
# hasOpenJournal() in funcs.sh and their place in the real beginUpload() of
# bin/fog.upload.
#
#   tests/checks/linux-journal.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/linux-journal.sh   # another tree
#
# After a power cut, the last changes of a file system are only in its journal.
# partclone reads the file system without the journal and says nothing, so the
# image had old or damaged files.
#
# What this harness locks:
#
#   1. ext4 with an open journal: mps and mpa write the changes to their place,
#      and partclone then reads the new content. In LVM too.
#   2. A file system without open changes is not written to, not one byte.
#   3. A replay that fails stops the capture before anything is stored. The error
#      names the device and says what to do.
#   4. A hibernated Linux is never replayed, also when it is on the last disk.
#   5. What the capture skips or copies raw is not replayed: a partition that is
#      not in the image, a volume group that is copied raw, a ChromeOS partition,
#      a raw capture. A resizable capture leaves ext to its full e2fsck.
#   6. XFS and btrfs with an open journal are mounted and unmounted in n, mps and
#      mpa, and a clean one is not mounted. A mount or an unmount that fails, or that
#      leaves the journal open, stops the capture. btrfs looks for the other devices
#      first, and no interrupted balance goes on.
#   7. A tool that cannot read the state of a file system gives a warning, and the
#      capture goes on, as before.
#
# Mechanism: see tests/lib/capture-source.sh. debugfs writes a real transaction
# into the journal, and the real e2fsck replays it. The real xfs_logprint and
# btrfs read the state. mount is a double, so a kernel replay is NOT tested here.

. "$(dirname "${BASH_SOURCE[0]}")/../lib/capture-source.sh"
capture_source mke2fs debugfs dumpe2fs e2fsck mkswap python3 mkfs.xfs xfs_logprint mkfs.btrfs btrfs

# clean.ext4 has a file with old content. open.ext4 is the same file system with
# the new content only in the journal.
mkdir "$SANDBOX/root"
printf '%01024d' 0 | tr 0 o > "$SANDBOX/root/file"
printf '%01024d' 0 | tr 0 n > "$SANDBOX/new"
truncate -s 16M "$SANDBOX/clean.ext4"
mke2fs -q -t ext4 -b 1024 -d "$SANDBOX/root" "$SANDBOX/clean.ext4"
cp "$SANDBOX/clean.ext4" "$SANDBOX/open.ext4"
block=$(debugfs -R 'blocks file' "$SANDBOX/open.ext4" 2>/dev/null | tr -d ' ')
printf 'jo\njw -b %s %s\njc\n' "$block" "$SANDBOX/new" > "$SANDBOX/journal.cmd"
debugfs -w -f "$SANDBOX/journal.cmd" "$SANDBOX/open.ext4" >/dev/null 2>&1
# After a power cut the superblock also has an old count of free blocks, and the
# real partclone.extfs refuses that: "bitmap free count err"
debugfs -w -R 'ssv free_blocks_count 5' "$SANDBOX/open.ext4" >/dev/null 2>&1
free() { dumpe2fs -h "$1" 2>/dev/null | awk '/^Free blocks:/{print $3}'; }
[[ $(free "$SANDBOX/open.ext4") == 5 ]] || { echo "ERROR: could not make an old free count" >&2; exit 2; }
content() { debugfs -R 'cat file' "$1" 2>/dev/null | head -c 1; }
dumpe2fs -h "$SANDBOX/open.ext4" 2>/dev/null | grep -qw needs_recovery && [[ $(content "$SANDBOX/open.ext4") == o ]] ||
    { echo "ERROR: could not make an open journal" >&2; exit 2; }
# The journal is on another device, which is gone: e2fsck cannot replay it
cp "$SANDBOX/open.ext4" "$SANDBOX/lost.ext4"
debugfs -w -f <(printf 'ssv journal_uuid 11111111-2222-3333-4444-555555555555\nssv journal_inum 0\nssv journal_dev 0x801\n') "$SANDBOX/lost.ext4" >/dev/null 2>&1

sum() { sha256sum < "$1"; }
went() { [[ $RC -eq 0 ]] || add "exit $RC: $(tail -5 <<< "$OUT" | tr '\n' '|')"; }
untouched() { [[ $(sum "$SANDBOX/dev/$1") == "$(sum "$2")" ]] || add "$1 was written to"; }
stops() {
    [[ $RC -eq 1 ]] || add "exit $RC"
    [[ $OUT == *"Linux was not shut down cleanly, and FOS cannot finish the last writes on $SANDBOX/dev/$1."*"systemctl poweroff"* ]] || add "no error for $1"
    grep -qE '^(TABLE|CLONE|SHRINK)' <<< "$CALLS" && add "went on: $(grep -m1 -E '^(TABLE|CLONE|SHRINK)' <<< "$CALLS")"
}

# 1. Open journals
for t in mps mpa; do
    fresh; IMGTYPE=$t
    cp "$SANDBOX/open.ext4" "$SANDBOX/dev/sda1"
    run_upload
    went
    [[ $(content "$SANDBOX/read.sda1") == n ]] || add "partclone read the old content"
    [[ $(free "$SANDBOX/read.sda1") == "$(free "$SANDBOX/clean.ext4")" ]] || add "the free count is still old, partclone would refuse"
    note "$t: the changes in an ext4 journal are in the image" "$why"
done
fresh; IMGTYPE=mpa DISKS="sda sdb"
cp "$SANDBOX/clean.ext4" "$SANDBOX/dev/sda1"
cp "$SANDBOX/open.ext4" "$SANDBOX/dev/sdb1"
run_upload
went
[[ $(content "$SANDBOX/read.sdb1") == n ]] || add "partclone read the old content"
untouched sda1 "$SANDBOX/clean.ext4"
note "mpa: also on disk 2" "$why"
fresh; LVM_PART="$SANDBOX/dev/sda1" LVS="  root linear    "
pv "$SANDBOX/dev/sda1"
cp "$SANDBOX/open.ext4" "$SANDBOX/lv/root"
run_upload
went
[[ -f $SANDBOX/read.root && $(content "$SANDBOX/read.root") == n ]] || add "partclone read the old content"
note "mps: also in a logical volume" "$why"

# 2. Clean
for t in mps mpa; do
    fresh; IMGTYPE=$t
    cp "$SANDBOX/clean.ext4" "$SANDBOX/dev/sda1"
    run_upload
    went
    untouched sda1 "$SANDBOX/clean.ext4"
    [[ $OUT == *"Finishing the last writes"* ]] && add "said that it writes"
    note "$t: a clean ext4 is not written to" "$why"
done

# 3. A replay that fails
for t in mps mpa; do
    fresh; IMGTYPE=$t
    cp "$SANDBOX/clean.ext4" "$SANDBOX/dev/sda1"
    cp "$SANDBOX/lost.ext4" "$SANDBOX/dev/sda2"
    run_upload
    stops sda2
    note "$t: an ext4 whose journal device is gone stops the capture" "$why"
done
fresh; LVM_PART="$SANDBOX/dev/sda1" LVS="  root linear    "
pv "$SANDBOX/dev/sda1"
cp "$SANDBOX/lost.ext4" "$SANDBOX/lv/root"
run_upload
stops vg0/root
[[ $(tail -1 <<< "$CALLS") == "LV- vg0" ]] || add "the group is still active"
note "the same in a logical volume, and the group is not active any more" "$why"

# 4. Hibernated
fresh; IMGTYPE=mpa DISKS="sda sdb"
cp "$SANDBOX/open.ext4" "$SANDBOX/dev/sda1"
truncate -s 1M "$SANDBOX/dev/sdb1"
mkswap -q "$SANDBOX/dev/sdb1" 2>/dev/null
printf 'S1SUSPEND\0' | dd of="$SANDBOX/dev/sdb1" bs=1 seek=4086 conv=notrunc 2>/dev/null
run_upload
[[ $RC -eq 1 && $OUT == *"is hibernated"* ]] || add "exit $RC, no error"
untouched sda1 "$SANDBOX/open.ext4"
note "a resume image on the last disk: no journal is replayed" "$why"

# 5. Not for the capture to replay
fresh; PARTNR=1
cp "$SANDBOX/clean.ext4" "$SANDBOX/dev/sda1"
cp "$SANDBOX/open.ext4" "$SANDBOX/dev/sda2"
run_upload
went
untouched sda2 "$SANDBOX/open.ext4"
note "a partition that is not in the image is not written to" "$why"
fresh; LVM_PART="$SANDBOX/dev/sda1" LVS="  root linear    " PVCOUNT=2
pv "$SANDBOX/dev/sda1"
cp "$SANDBOX/open.ext4" "$SANDBOX/lv/root"
run_upload
went
[[ $(sum "$SANDBOX/lv/root") == "$(sum "$SANDBOX/open.ext4")" ]] || add "the volume was written to"
grep -q '^CLONE imager sda1$' <<< "$CALLS" || add "not copied raw"
note "a volume group that is copied raw is not written to" "$why"
fresh
cp "$SANDBOX/open.ext4" "$SANDBOX/dev/sda1"
run_upload 'isChromeOSPart() { return 0; }'
went
untouched sda1 "$SANDBOX/open.ext4"
note "a ChromeOS partition is not written to" "$why"
fresh; IMGTYPE=mpa DISKS="mmcblk0 mmcblk0boot0"
cp "$SANDBOX/clean.ext4" "$SANDBOX/dev/mmcblk0p1"
cp "$SANDBOX/open.ext4" "$SANDBOX/dev/mmcblk0boot0p1"
run_upload
went
untouched mmcblk0boot0p1 "$SANDBOX/open.ext4"
note "the boot area of an eMMC is not written to" "$why"
fresh; IMGTYPE=dd
cp "$SANDBOX/open.ext4" "$SANDBOX/dev/sda1"
: > "$SANDBOX/dev/sda"
run_upload 'mkfifo() { :; }; clearScreen() { :; }; uploadFormat() { :; }'
went
untouched sda1 "$SANDBOX/open.ext4"
note "a raw capture writes nothing" "$why"
fresh; IMGTYPE=n
cp "$SANDBOX/lost.ext4" "$SANDBOX/dev/sda1"
run_upload
went
grep -q '^SHRINK$' <<< "$CALLS" || add "did not go on"
note "n: ext is left to the full e2fsck, which can repair more" "$why"

# 6. XFS and btrfs. Only the kernel can replay them, so mount is a double. An open
# journal is a clean file system with the mark that a crash leaves:
#   XFS    the log does not end with the record of an unmount
#   btrfs  the superblock has a log tree
truncate -s 400M "$SANDBOX/clean.xfs"
mkfs.xfs -q "$SANDBOX/clean.xfs"
truncate -s 120M "$SANDBOX/clean.btrfs"
mkfs.btrfs -q "$SANDBOX/clean.btrfs"
for t in xfs btrfs; do
    cp --sparse=always "$SANDBOX/clean.$t" "$SANDBOX/open.$t"
done
# xfslog open|damaged <file>
xfslog() {
    python3 - "$@" <<'PY'
import struct, sys
with open(sys.argv[2], 'r+b') as f:
    sb = f.read(512)
    blocksize, = struct.unpack('>I', sb[4:8])
    logstart, = struct.unpack('>Q', sb[48:56])
    agblocks, logblocks = struct.unpack('>I8xI', sb[84:100])
    aglog = sb[124]
    log = ((logstart >> aglog) * agblocks + (logstart & (1 << aglog) - 1)) * blocksize
    if sys.argv[1] == 'open':
        f.seek(log + 512 + 9)   # the flags of the first operation, 0x20 is an unmount
        f.write(b'\0')
    else:
        f.seek(log)
        f.write(b'\xa5' * logblocks * blocksize)
PY
}
xfslog open "$SANDBOX/open.xfs"
python3 - "$SANDBOX/open.btrfs" <<'PY'
import struct, sys
with open(sys.argv[1], 'r+b') as f:
    f.seek(0x10000)
    sb = bytearray(f.read(4096))
    sb[96:104] = struct.pack('<Q', 30490624)    # log_root
    crc = 0xffffffff                            # crc32c, blkid checks it
    for byte in sb[32:]:
        crc ^= byte
        for _ in range(8):
            crc = crc >> 1 ^ (0x82f63b78 if crc & 1 else 0)
    sb[:4] = struct.pack('<I', crc ^ 0xffffffff)
    f.seek(0x10000)
    f.write(sb)
PY
mounts() { grep -c '^MOUNT' <<< "$CALLS"; }
for fs in xfs btrfs; do
    cp --sparse=always "$SANDBOX/clean.$fs" "$SANDBOX/replayed"
    want="MOUNT -t btrfs -o skip_balance"
    [[ $fs == xfs ]] && want="MOUNT -t xfs -o nouuid"
    for t in n mps mpa; do
        fresh; IMGTYPE=$t
        cp --sparse=always "$SANDBOX/open.$fs" "$SANDBOX/dev/sda1"
        run_upload
        went
        grep -qx "$want sda1" <<< "$CALLS" || add "not mounted"
        grep -A1 '^MOUNT' <<< "$CALLS" | grep -qx "UMOUNT $SANDBOX/tmp/replay" || add "not unmounted after the replay"
        [[ $fs == xfs ]] || grep -B1 '^MOUNT' <<< "$CALLS" | grep -qx SCAN || add "the other devices were not looked for"
        [[ $t == n || $(sum "$SANDBOX/read.sda1") == "$(sum "$SANDBOX/clean.$fs")" ]] || add "partclone read it before the replay"
        note "$t: an open $fs journal is replayed" "$why"

        fresh; IMGTYPE=$t
        cp --sparse=always "$SANDBOX/clean.$fs" "$SANDBOX/dev/sda1"
        run_upload
        went
        [[ $(mounts) -eq 0 ]] || add "mounted"
        untouched sda1 "$SANDBOX/clean.$fs"
        note "$t: a clean $fs is not mounted" "$why"

        fresh; IMGTYPE=$t MOUNT_FAIL="$SANDBOX/dev/sda1"
        cp --sparse=always "$SANDBOX/open.$fs" "$SANDBOX/dev/sda1"
        run_upload
        stops sda1
        [[ $OUT == *"Structure needs cleaning"* ]] || add "the error of mount is not shown"
        note "$t: an open $fs that does not mount stops the capture" "$why"
    done
    fresh; NO_REPLAY=1
    cp --sparse=always "$SANDBOX/open.$fs" "$SANDBOX/dev/sda1"
    run_upload
    stops sda1
    note "$fs: still open after the mount stops the capture" "$why"
    fresh; UMOUNT_FAIL=1
    cp --sparse=always "$SANDBOX/open.$fs" "$SANDBOX/dev/sda1"
    run_upload
    stops sda1
    note "$fs: an unmount that fails stops the capture" "$why"
    fresh; LVM_PART="$SANDBOX/dev/sda1" LVS="  root linear    "
    pv "$SANDBOX/dev/sda1"
    cp --sparse=always "$SANDBOX/open.$fs" "$SANDBOX/lv/root"
    run_upload
    went
    grep -qx "$want vg0/root" <<< "$CALLS" || add "not mounted"
    [[ $(sum "$SANDBOX/read.root") == "$(sum "$SANDBOX/clean.$fs")" ]] || add "partclone read it before the replay"
    note "$fs: also in a logical volume" "$why"
done

# A log that xfs_logprint cannot read: the kernel decides
cp --sparse=always "$SANDBOX/clean.xfs" "$SANDBOX/damaged.xfs"
xfslog damaged "$SANDBOX/damaged.xfs"
[[ $(xfs_logprint -t "$SANDBOX/damaged.xfs" 2>&1) != *"state: <"* ]] || { echo "ERROR: xfs_logprint reads the damaged log" >&2; exit 2; }
for fail in "" "$SANDBOX/dev/sda1"; do
    fresh; MOUNT_FAIL="$fail" NO_REPLAY=1
    cp --sparse=always "$SANDBOX/damaged.xfs" "$SANDBOX/dev/sda1"
    run_upload
    if [[ -z $fail ]]; then
        went
        note "xfs: a log that only the kernel can read goes on" "$why"
    else
        stops sda1
        note "xfs: a log that nothing can read stops the capture" "$why"
    fi
done

# partclone.xfs refuses a log on another device itself, with its own message
truncate -s 400M "$SANDBOX/extlog.xfs"
truncate -s 80M "$SANDBOX/xfslog"
mkfs.xfs -q -l "logdev=$SANDBOX/xfslog,size=70m" "$SANDBOX/extlog.xfs"
fresh
cp --sparse=always "$SANDBOX/extlog.xfs" "$SANDBOX/dev/sda1"
run_upload
went
[[ $(mounts) -eq 0 ]] || add "mounted"
note "xfs: a log on another device is left to partclone" "$why"

# 7. The state cannot be read
for fs in extfs btrfs; do
    fresh
    file="$SANDBOX/open.${fs/extfs/ext4}"
    cp --sparse=always "$file" "$SANDBOX/dev/sda1"
    run_upload 'dumpe2fs() { return 1; }; btrfs() { return 1; }'
    went
    text="FOS cannot read the state of the $fs file system on $SANDBOX/dev/sda1. If it was not shut down cleanly, the image can have old files."
    [[ $OUT == *" * Warning: $text"*"<warning reported: $text>"* ]] || add "no warning"
    untouched sda1 "$file"
    grep -qx "CLONE $fs sda1" <<< "$CALLS" || add "not captured"
    note "$fs: a state that cannot be read gives a warning, and the capture goes on" "$why"
done

finish
