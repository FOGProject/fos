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
#
# Mechanism: see tests/lib/capture-source.sh. debugfs writes a real transaction
# into the journal, and the real e2fsck replays it.

. "$(dirname "${BASH_SOURCE[0]}")/../lib/capture-source.sh"
capture_source mke2fs debugfs dumpe2fs e2fsck mkswap python3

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

finish
