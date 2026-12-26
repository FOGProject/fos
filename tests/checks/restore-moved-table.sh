#!/bin/bash
#
# Assertion harness for restoreMovedTableOnError() in partition-funcs.sh, and
# its wiring in handleError() and bin/fog.upload.
#
#   tests/checks/restore-moved-table.sh   # run all cases, exit non-zero on any failure
#
# A resizable capture of a GPT disk moves the partitions together in the table
# of the source, saves that table for the image, and writes the first table
# back. An error between the two left the source with the moved table. The data
# does not move, so its partitions could not be read any more.
#
# What this harness locks:
#
#   1. No error: the table writes are the moves and one write back. Nothing else.
#   2. An error in the window (a move, a re-read of the table, the save of the
#      image files, the write back) ends with the table from before the move,
#      written one time, before a partition is expanded.
#   3. The share does not have to work for that: its copy can be gone.
#   4. A restore that fails does not call handleError again. It prints one line
#      and the table itself, and the first error is still shown.
#   5. An error before a partition moved, or after the write back, writes nothing.
#   6. The write back does not use the copy on the share, which a full share
#      leaves empty or cut. An incomplete local copy stops the capture before
#      the first move.
#   7. A read of the table decides if a write worked, not the exit code.
#
# Mechanism: the real beginUpload() of bin/fog.upload and the real libraries in
# a sandbox, with PATH doubles. The sfdisk double keeps the table in a file and
# logs each write. It treats a bad input as sfdisk 2.41.6 does on a GPT image
# file: empty input exits 0 and changes nothing, input cut at the end of a line
# exits 0 and deletes the missing partition, input cut inside an entry exits 1.
# Set OVERLAY to a rootfs_overlay folder to test other code.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
REPO_LIB="$OVERLAY/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
export SANDBOX
STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN" "$SANDBOX/lib"

cp "$REPO_LIB"/* "$SANDBOX/lib/" 2>/dev/null
rewrite() {
    sed -e "s#\([ \"=>]\)/tmp/#\1$SANDBOX/tmp/#g" \
        -e "s#/usr/share/fog/lib#$SANDBOX/lib#g" \
        -e "s#/bcdstore#$SANDBOX/bcdstore#g" \
        -e "s#\([ \"]\)/ntfs\([ /]\|\$\)#\1$SANDBOX/ntfs\2#g" "$1"
}
for f in funcs.sh partition-funcs.sh; do
    rewrite "$REPO_LIB/$f" > "$SANDBOX/lib/$f"
done
rewrite "$OVERLAY/bin/fog.upload" | awk '/^beginUpload\(\) \{/,/^\}/' > "$SANDBOX/beginUpload.sh"
grep -q movePartition "$SANDBOX/beginUpload.sh" || { echo "ERROR: cannot read beginUpload() from fog.upload" >&2; exit 2; }

cat > "$STUBBIN/flock" <<'STUB'
#!/bin/bash
shift
exec "$@"
STUB
cat > "$STUBBIN/lsblk" <<'STUB'
#!/bin/bash
for n in 1 2 3; do echo "/dev/sda$n part"; done
STUB
cat > "$STUBBIN/blkid" <<'STUB'
#!/bin/bash
echo "ID_FS_TYPE=ntfs"
echo "ID_PART_ENTRY_SCHEME=gpt"
echo "ID_PART_ENTRY_OFFSET=2048"
STUB
# sfdisk: a write logs "WRITE <starts of the partitions>". Write number
# FAKE_WRITE_FAIL, and every later one with FAKE_WRITE_FAIL_ALL, fails. The
# writes in FAKE_NOOP change nothing and exit 0. The writes in FAKE_RC work and
# exit 1. A name that is not valid UTF-16 (\xed) is dropped, as sfdisk does.
cat > "$STUBBIN/sfdisk" <<'STUB'
#!/bin/bash
case $1 in
    -d) cat "$SANDBOX/table"; exit 0 ;;
    -l) exit 0 ;;
esac
cat > "$SANDBOX/table.new"
echo "WRITE $(sed -n 's/^.*start= *\([0-9]*\),.*/\1/p' "$SANDBOX/table.new" | tr '\n' ' ')" >> "$SANDBOX/calls"
n=$(grep -c '^WRITE' "$SANDBOX/calls")
if [[ $n -eq ${FAKE_WRITE_FAIL:-0} || ( -n $FAKE_WRITE_FAIL_ALL && $n -gt ${FAKE_WRITE_FAIL:-0} ) ]]; then
    echo "sfdisk: write failed" >&2
    exit 1
fi
[[ -s $SANDBOX/table.new && " $FAKE_NOOP " != *" $n "* ]] || exit 0
[[ -z $(tail -c 1 "$SANDBOX/table.new") ]] || { echo "sfdisk: unsupported command" >&2; exit 1; }
sed 's/, name="\\xed[^"]*"//' "$SANDBOX/table.new" > "$SANDBOX/table"
[[ $n -eq ${FAKE_SHARE_GONE_AT:-0} ]] && rm -rf "$SANDBOX/images"
[[ " $FAKE_RC " == *" $n "* ]] && { echo "Re-reading the partition table failed.: Device or resource busy" >&2; exit 1; }
exit 0
STUB
cat > "$STUBBIN/sgdisk" <<'STUB'
#!/bin/bash
if [[ $1 == -b ]]; then
    [[ -n $FAKE_BACKUP_FAIL ]] && { echo "Error 28" >&2; exit 2; }
    echo mbr > "$2"
fi
exit 0
STUB
cat > "$STUBBIN/gdisk" <<'STUB'
#!/bin/bash
echo "  MBR: protective"
echo "  GPT: present"
STUB
cat > "$STUBBIN/parted" <<'STUB'
#!/bin/bash
echo " 3      43.0GB  43.5GB  524MB          Recovery  hidden"
STUB
cat > "$STUBBIN/ntfsresize" <<'STUB'
#!/bin/bash
case $1 in
    -fivP)
        echo "Current volume size: 21474836480 bytes (21475 MB)"
        echo "You might resize at 5368709120 bytes or 5369 MB (freeing 16106 MB)."
        ;;
    -fns) echo "The read-only test run ended successfully." ;;
    *) echo "RESIZE $* start=$(sed -n 's/^.*start= *\([0-9]*\),.*/\1/p' "$SANDBOX/table" | tr '\n' ' ')" >> "$SANDBOX/calls" ;;
esac
exit 0
STUB
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
case $1 in
    --getsz) echo 104857600 ;;
    --getsize64) echo 53687091200 ;;
    --getss|--getpbsz) echo 512 ;;
esac
exit 0
STUB
for t in udevadm umount usleep dd ntfs-3g ntfsfix reged partclone.ntfs partclone.imager fdisk; do
    printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/$t"
done
chmod +x "$STUBBIN"/*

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

# run_upload [bash code run before beginUpload] -- leaves the output in $OUT, the
# status in $RC and the call log in $CALLS.
run_upload() {
    local pre="$1"
    rm -rf "$SANDBOX/images" "$SANDBOX/tmp"
    mkdir -p "$SANDBOX/images" "$SANDBOX/tmp" "$SANDBOX/ntfs" "$SANDBOX/bcdstore"
    : > "$SANDBOX/calls"
    cat > "$SANDBOX/table" <<'TAB'
label: gpt
label-id: 11111111-2222-3333-4444-555555555555
device: /dev/sda
unit: sectors
first-lba: 34
last-lba: 104857566
sector-size: 512

/dev/sda1 : start=        2048, size=    41943040, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, uuid=00000000-0000-0000-0000-000000000001
/dev/sda2 : start=    41945088, size=    41943040, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, uuid=00000000-0000-0000-0000-000000000002
/dev/sda3 : start=    83888128, size=     1024000, type=DE94BBA4-06D1-4D40-A16A-BFD50179D6AC, uuid=00000000-0000-0000-0000-000000000003
TAB
    OUT="$(
        set +u
        export PATH="$STUBBIN:$PATH"
        . "$SANDBOX/lib/funcs.sh"
        . "$SANDBOX/beginUpload.sh"
        reportToServer() { echo "REPORT" >> "$SANDBOX/calls"; }
        clearScreen() { :; }
        getDiskFromPartition() { disk="${1%%[0-9]*}"; }
        uploadFormat() { : > "$2.000"; formatPID=""; }
        contentUpOn() { return 1; }
        captureSpaceLine() { :; }
        type=up
        hd=/dev/sda
        disks=/dev/sda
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
starts() { sed -n 's/^.*start= *\([0-9]*\),.*/\1/p' "$SANDBOX/table" | tr '\n' ' '; }
WANT="2048 41945088 83888128 "
# restored <name> -- the usual result of an error in the window
restored() {
    why=""
    [[ $RC -eq 1 ]] || add "exit $RC"
    [[ $(starts) == "$WANT" ]] || add "the disk has: $(starts)"
    [[ $OUT == *"An error has been detected"* ]] || add "no error shown"
    [[ $(grep -c '^REPORT' <<< "$CALLS") -eq 1 ]] || add "handleError ran $(grep -c '^REPORT' <<< "$CALLS") times"
    note "$1" "$why"
}
export FAKE_WRITE_FAIL FAKE_WRITE_FAIL_ALL FAKE_BACKUP_FAIL FAKE_SHARE_GONE_AT FAKE_NOOP FAKE_RC
defaults() { FAKE_NOOP="" FAKE_RC="";FAKE_WRITE_FAIL="" FAKE_WRITE_FAIL_ALL="" FAKE_BACKUP_FAIL="" FAKE_SHARE_GONE_AT=""; }

# 1. No error. The write numbers below come from this order.
defaults
run_upload
why=""
[[ $RC -eq 0 ]] || add "exit $RC: $(tail -5 <<< "$OUT")"
ALL="$(grep '^WRITE' <<< "$CALLS")"
MOVES=$(grep -n "^WRITE" <<< "$ALL" | grep -v ": *WRITE $WANT\$" | grep -vc "WRITE $WANT")
BACK=$(awk -v w="WRITE $WANT" 'moved && $0 == w {print NR; exit} $0 != w {moved = 1}' <<< "$ALL")
MOVE1=$(awk -v w="WRITE $WANT" '$0 != w {print NR; exit}' <<< "$ALL")
[[ $MOVES -eq 2 && $BACK -eq $((MOVE1 + 2)) ]] || add "moves: $MOVES, first: $MOVE1, back: $BACK"
[[ $OUT == *"Put the partition table"* ]] && add "said that it restored the table"
[[ $(starts) == "$WANT" ]] || add "the disk has: $(starts)"
note "no error: two moves, one write back, no restore" "$why"
if [[ -z $MOVE1 || -z $BACK ]]; then echo "ERROR: the capture did not move a partition" >&2; exit 2; fi

# 2. An error in each step of the window.
defaults; FAKE_WRITE_FAIL=$((MOVE1 + 1))
run_upload
restored "the second move fails"

defaults; FAKE_BACKUP_FAIL=1
run_upload
restored "the image files cannot be saved"

defaults; FAKE_WRITE_FAIL=$BACK
run_upload
restored "the write back fails"

defaults
run_upload 'savePartitionTablesAndBootLoaders() { runPartprobe "$1"; }; blockdev() { [[ $1 == --rereadpt && $movedNow -eq 1 ]] && return 1; command blockdev "$@"; }; eval "$(declare -f movePartition | sed "1s/movePartition/realMove/")"; movePartition() { realMove "$@"; movedNow=1; }'
restored "the table cannot be read again"

# The restore comes before handleError expands the partitions ($2).
defaults
run_upload 'savePartitionTablesAndBootLoaders() { handleError "stop" yes; }'
restored "an error that expands the partitions"
why=""
[[ $(tail -1 <<< "$CALLS") == "RESIZE "*" start=$WANT" ]] || add "last call: $(tail -1 <<< "$CALLS")"
note "the table is back before a partition is expanded" "$why"

# An error inside the expand runs handleError a second time. The restore fails
# here, because after a good one the disk needs no second write anyway.
defaults; FAKE_WRITE_FAIL=$BACK FAKE_WRITE_FAIL_ALL=1
run_upload 'savePartitionTablesAndBootLoaders() { handleError "stop" yes; }; expandPartition() { echo EXPAND >> "$SANDBOX/calls"; handleError "expand failed"; }'
why=""
[[ $RC -eq 1 ]] || add "exit $RC"
[[ $(grep -c '^REPORT' <<< "$CALLS") -eq 2 ]] || add "the second handleError did not run"
[[ $(grep -c '^WRITE' <<< "$CALLS") -eq $BACK ]] || add "tried $(( $(grep -c '^WRITE' <<< "$CALLS") - BACK + 1 )) times"
[[ $(grep -c 'could not be put back' <<< "$OUT") -eq 1 ]] || add "not one line about the restore"
note "a second error during the expand does not try the restore again" "$why"

# 3. The share is gone after the moves.
defaults; FAKE_SHARE_GONE_AT=$((MOVE1 + 1))
run_upload
restored "the share is gone"

# 4. The restore fails too.
defaults; FAKE_WRITE_FAIL=$BACK FAKE_WRITE_FAIL_ALL=1
run_upload
why=""
[[ $RC -eq 1 ]] || add "exit $RC"
[[ $(grep -c 'could not be put back' <<< "$OUT") -eq 1 ]] || add "lines about the restore: $(grep -c 'could not be put back' <<< "$OUT")"
for p in $WANT; do
    [[ ${OUT#*could not be put back} == *"start= "*" $p, size="* ]] || add "the entry at $p is not printed"
done
[[ $OUT == *"sfdisk failed to apply the partition table to /dev/sda"* ]] || add "the first error is lost"
[[ $(grep -c '^REPORT' <<< "$CALLS") -eq 1 ]] || add "handleError ran $(grep -c '^REPORT' <<< "$CALLS") times"
note "a failed restore prints one line and does not run handleError again" "$why"

# An empty local copy must never reach sfdisk.
defaults; FAKE_BACKUP_FAIL=1
run_upload 'eval "$(declare -f saveGRUB | sed "1s/saveGRUB/realGRUB/")"; saveGRUB() { : > "$SANDBOX/tmp/before-move.partitions"; realGRUB "$@"; }'
why=""
grep -q '^WRITE $' <<< "$CALLS" && add "an empty table was written"
[[ $(grep -c 'could not be put back' <<< "$OUT") -eq 1 ]] || add "no line about the restore"
note "an empty copy is not written" "$why"

# 5. Outside the window.
defaults
run_upload 'movePartition() { handleError "stop"; }'
why=""
[[ $RC -eq 1 && $(grep -c '^WRITE' <<< "$CALLS") -eq $((MOVE1 - 1)) ]] || add "exit $RC, writes: $(grep -c '^WRITE' <<< "$CALLS")"
[[ $OUT == *"Put the partition table"* ]] && add "said that it restored the table"
note "an error before the first move writes nothing" "$why"
defaults
run_upload 'savePartition() { handleError "stop"; }'
why=""
[[ $RC -eq 1 && $(grep -c '^WRITE' <<< "$CALLS") -eq $BACK ]] || add "exit $RC, writes: $(grep -c '^WRITE' <<< "$CALLS")"
note "an error after the write back writes nothing" "$why"
# At the end the disk has its original sizes again. The shrunken table from
# before the move must not replace them.
defaults
run_upload 'expandPartition() { handleError "stop"; }'
why=""
[[ $RC -eq 1 && $(grep -c 'size= *41943040,' "$SANDBOX/table") -eq 2 ]] || add "exit $RC, the disk has: $(grep start= "$SANDBOX/table" | cut -c1-55 | tr '\n' ' ')"
note "an error at the end keeps the original sizes" "$why"

# 6. A copy that a full share or a full /tmp left empty or cut.
# damage <part of the file path> <command that filters the file>
damage() {
    echo 'eval "$(declare -f saveSfdiskPartitions | sed "1s/saveSfdiskPartitions/realSave/")"
        saveSfdiskPartitions() { realSave "$@"; [[ $2 == *'"$1"'* ]] || return 0; '"$2"' "$2" > "$SANDBOX/cut"; cat "$SANDBOX/cut" > "$2"; }'
}
SHARE=images/d1.shrunken LOCAL=before-move
defaults
run_upload "$(damage $SHARE 'head -c 0'); savePartition() { handleError stop; }"
restored "empty share copy, then a later error"
for cut in "cut at a line end:head -n -1" "cut inside an entry:head -c -100"; do
    defaults
    run_upload "$(damage $SHARE "${cut#*:}")"
    why=""
    [[ $RC -eq 0 ]] || add "exit $RC"
    [[ $(grep -c '^WRITE' <<< "$CALLS") -eq $(grep -cE '^WRITE ([0-9]+ ){3}$' <<< "$CALLS") ]] || add "a write without every partition: $(grep '^WRITE' <<< "$CALLS" | tr '\n' ';')"
    [[ $(starts) == "$WANT" ]] || add "the disk has: $(starts)"
    note "share copy ${cut%%:*}: the capture works and no partition is lost" "$why"
done
for cut in "empty:head -c 0" "cut at a line end:head -n -1" "cut inside an entry:head -c -100" "without partitions:head -n 8"; do
    defaults
    run_upload "$(damage $LOCAL "${cut#*:}")"
    why=""
    [[ $RC -eq 1 && $OUT == *"No partition was moved"* ]] || add "exit $RC"
    [[ $(grep -c '^WRITE' <<< "$CALLS") -eq $((MOVE1 - 1)) ]] || add "writes: $(grep -c '^WRITE' <<< "$CALLS")"
    [[ $(starts) == "$WANT" ]] || add "the disk has: $(starts)"
    note "local copy ${cut%%:*}: stops before the first move" "$why"
done

# 7. The table on the disk decides, not the exit code.
defaults; FAKE_WRITE_FAIL=$BACK FAKE_RC=$((BACK + 1))
run_upload
restored "the restore works but sfdisk exits 1"
why=""
[[ $OUT == *"Put the partition table"* && $OUT != *"could not be put back"* ]] || add "the message is wrong"
note "... and the message says that it worked" "$why"
defaults; FAKE_NOOP=$BACK
run_upload
restored "the write back did nothing and exits 0"
defaults; FAKE_NOOP="$BACK $((BACK + 1))"
run_upload
why=""
[[ $RC -eq 1 && $(grep -c 'could not be put back' <<< "$OUT") -eq 1 ]] || add "exit $RC, no line about the restore"
[[ $(grep -c '^WRITE' <<< "$CALLS") -eq $((BACK + 1)) ]] || add "writes: $(grep -c '^WRITE' <<< "$CALLS")"
note "the restore did nothing and exits 0: said so" "$why"
# A name that sfdisk cannot write back must not stop a capture.
name_partition() {
    sed 's/000000000002$/&, name="\\xed\\xa0\\x80"/' "$SANDBOX/table" > "$SANDBOX/named"
    cat "$SANDBOX/named" > "$SANDBOX/table"
}
defaults
run_upload 'hasGPT() { hasgpt=1; name_partition; }'
why=""
grep -q 'name="\\xed\\xa0\\x80"' "$SANDBOX/tmp/before-move.partitions" || add "the case has no such name"
[[ $RC -eq 0 && $(starts) == "$WANT" ]] || add "exit $RC, the disk has: $(starts)"
note "a name that sfdisk drops does not stop the capture" "$why"

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
