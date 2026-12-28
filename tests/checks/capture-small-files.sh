#!/bin/bash
#
# Assertion harness for the small files that the real beginUpload() of
# bin/fog.upload writes itself (fos#348).
#
#   tests/checks/capture-small-files.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/capture-small-files.sh   # another tree
#
# What this harness locks:
#
#   1. n: d1.fixed_size_partitions, d1.original.fstypes or d1.original.swapuuids
#      cannot be written. mpa: d<N>.size cannot be written. The capture stops with
#      "Could not save ... to <file>", before a partition is shrunk or read, and the
#      screen shows no error line of bash.
#   2. The same for a full share, where the file opens but takes no content.
#   3. When every file can be written, their content is as before, and the capture
#      goes on.
#
# Mechanism: see tests/lib/capture-source.sh. The path of the file is a folder, so
# the write also fails for root. /dev/full stands for a full share.

. "$(dirname "${BASH_SOURCE[0]}")/../lib/capture-source.sh"
capture_source mke2fs

truncate -s 16M "$SANDBOX/ext4"
mke2fs -q -t ext4 "$SANDBOX/ext4"
# For n: goes on after the partition count, and ends at the first shrink
RESIZE='
countPartTypes() { printf -v "$3" 1; }
saveOriginalPartitions() { :; }
clearMountedDevices() { :; }
shrinkPartition() { echo SHRINK >> "$SANDBOX/calls"; exit 0; }
'
# source_disk <type>: one ext4 partition and one of a type that cannot be resized
source_disk() {
    fresh; IMGTYPE=$1
    cp "$SANDBOX/ext4" "$SANDBOX/dev/sda1"
    truncate -s 1M "$SANDBOX/dev/sda2"
}
# stops <file> <what it holds>
stops() {
    [[ $RC -eq 1 ]] || add "exit $RC"
    [[ $OUT == *"Could not save $2 of $SANDBOX/dev/sda to $SANDBOX/images/$1."* ]] || add "no error for $1"
    grep -qE '^(TABLE|CLONE|SHRINK)' <<< "$CALLS" && add "went on: $(grep -m1 -E '^(TABLE|CLONE|SHRINK)' <<< "$CALLS")"
    local raw
    raw=$(grep -m1 -E 'line [0-9]+: |Is a directory|No space left' <<< "$OUT") && add "a raw error line: $raw"
}
holds() { cmp -s "$SANDBOX/images/$1" <(printf "$2") || add "$1 holds '$(cat "$SANDBOX/images/$1" 2>&1)'"; }

# 1. The file does not open
while IFS='|' read -r type file what; do
    source_disk "$type"
    run_upload "$([[ $type == n ]] && echo "$RESIZE")
mkdir \"\$imagePath/$file\""
    stops "$file" "$what"
    note "$type: $file cannot be written" "$why"
done <<'CASES'
n|d1.fixed_size_partitions|the list of fixed size partitions
n|d1.original.fstypes|the file system types
n|d1.original.swapuuids|the swap UUIDs
mpa|d1.size|the size
CASES

# 2. The file takes no content
while IFS='|' read -r type file what; do
    source_disk "$type"
    run_upload "$([[ $type == n ]] && echo "$RESIZE")
ln -s /dev/full \"\$imagePath/$file\""
    stops "$file" "$what"
    note "$type: no space for $file" "$why"
done <<'CASES'
n|d1.fixed_size_partitions|the list of fixed size partitions
mpa|d1.size|the size
CASES

# 3. Every file can be written
source_disk n
run_upload "$RESIZE"
[[ $RC -eq 0 && $CALLS == *SHRINK* ]] || add "exit $RC, and no shrink: $(tail -5 <<< "$OUT" | tr '\n' '|')"
holds d1.fixed_size_partitions '2\n'
holds d1.original.fstypes ''
holds d1.original.swapuuids ''
note "n: the files are written, and the capture goes on to the shrink" "$why"

source_disk mpa
run_upload
[[ $RC -eq 0 && $CALLS == *"CLONE extfs sda1"* ]] || add "exit $RC, and no clone: $(tail -5 <<< "$OUT" | tr '\n' '|')"
holds d1.size '1:107374182400\n'
note "mpa: the size is written, and the capture goes on" "$why"

finish
