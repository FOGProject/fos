#!/bin/bash
#
# Assertion harness for restoreSourceTableOnError() and
# restoreOriginalPartitions() in partition-funcs.sh, and their wiring in
# handleError() and bin/fog.upload.
#
#   tests/checks/restore-moved-table.sh   # run all cases, exit non-zero on any failure
#
# A resizable capture shrinks the partitions in the table of the source. On a
# GPT disk it also moves them together for a moment. The original table goes
# back at the end. An error before that left the source with the changed table.
# The data does not move, so a moved partition could not be read any more.
#
# What this harness locks:
#
#   1. No error: the table writes are the shrinks, the moves, one write back and
#      the original table. Nothing else.
#   2. An error in any step after the first shrink (a move, a re-read of the
#      table, the save of the image files or of a partition) ends with the
#      original table, written one time, before a partition is expanded.
#   3. The share does not have to work for that: its files can be gone.
#   4. A restore that fails does not call handleError again. It prints one line
#      and the table itself, and the first error is still shown.
#   5. An error before the first shrink, or after the original table is back,
#      writes nothing.
#   6. No write uses a file on the share, which a full share leaves empty or
#      cut. An incomplete local copy stops the capture before the step that
#      needs it.
#   7. A read of the table decides if a write worked, not the exit code.
#   8. All of this holds for an MBR disk too, which has no moves.
#   9. After the error is reported, the file systems that the capture shrank
#      grow back, when the kernel has the original partition sizes again.
#  10. A small file of the image that cannot be written stops the capture:
#      sgdisk -b exits 0 then. A read error in the boot loader does not.
#  11. A disk on which no partition got smaller or moved is not written at all:
#      sfdisk changes the protective MBR even when it writes the same table.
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

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
export SANDBOX
STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN" "$SANDBOX/lib"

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
[[ -e $SANDBOX/unreadable ]] && exit 2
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
    -d)
        cat "$SANDBOX/table"
        exit 0
        ;;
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
    # What sgdisk 1.0.10 prints for a folder that it cannot write. It exits 0.
    [[ -n $FAKE_BACKUP_NONE ]] && { echo "Unable to open file '$2' for writing! Aborting!" >&2; exit 0; }
    # The size of a real backup: 128 entries, a number at byte 80 of the header.
    # On a full disk it is cut, and sgdisk exits 0 too.
    { head -c 592 /dev/zero; printf '\x80'; head -c 17327 /dev/zero; } | head -c ${FAKE_BACKUP_CUT:-17920} > "$2"
fi
exit 0
STUB
cat > "$STUBBIN/gdisk" <<'STUB'
#!/bin/bash
if grep -q '^label: dos' "$SANDBOX/table"; then
    echo "  MBR: MBR only"
    echo "  GPT: not present"
else
    echo "  MBR: protective"
    echo "  GPT: present"
fi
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
    "$FAKE_GROW_FAIL") echo "ERROR: Extended record needed (1480 > 1024), not yet supported!"; exit 1 ;;
    *) [[ -e $SANDBOX/mounted ]] && { echo "ERROR: $1 is mounted"; exit 1; }
        echo "RESIZE $* start=$(sed -n 's/^.*start= *\([0-9]*\),.*/\1/p' "$SANDBOX/table" | tr '\n' ' ')" >> "$SANDBOX/calls" ;;
esac
exit 0
STUB
# The kernel has the table that it read last, in units of 512 bytes: the start in
# sysfs, the size in $SANDBOX/kernel. FAKE_BUSY: a program holds the disk, so it
# does not read it again. FAKE_STUCK: partprobe cannot change a partition either.
cat > "$STUBBIN/kernel-reads" <<'STUB'
#!/bin/bash
k=$(($(sed -n 's/^sector-size: //p' "$1") / 512))
sed -n 's/^\([^ ]*\) : start= *\([0-9]*\), *size= *\([0-9]*\).*/\1 \2 \3/p' "$1" |
    while read -r part start size; do
        mkdir -p "$SANDBOX/sys/${part##*/}"
        echo $((start * k)) > "$SANDBOX/sys/${part##*/}/start"
        echo "$part $((size * k))"
    done > "$SANDBOX/kernel"
STUB
cat > "$STUBBIN/partprobe" <<'STUB'
#!/bin/bash
echo PARTPROBE >> "$SANDBOX/calls"
[[ -n $FAKE_STUCK ]] && exit 1
kernel-reads "$SANDBOX/table"
STUB
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
case $1 in
    --rereadpt) [[ -n $FAKE_BUSY && -e $SANDBOX/clone ]] && exit 1; kernel-reads "$SANDBOX/table" ;;
    --getsz)
        [[ $2 == *[0-9] ]] || { echo 104857600; exit 0; }
        awk -v p="$2" '$1 == p {print $2}' "$SANDBOX/kernel"
        ;;
    --getsize64) echo 53687091200 ;;
    --getss|--getpbsz) sed -n 's/^sector-size: //p' "$SANDBOX/table" ;;
esac
exit 0
STUB
# The failed step can leave a partition mounted at /ntfs
cat > "$STUBBIN/umount" <<'STUB'
#!/bin/bash
[[ " $* " == *" $SANDBOX/ntfs "* ]] && rm -f "$SANDBOX/mounted"
exit 0
STUB
# dd: there is no disk to read, but a copy of a local file is a real one
REAL_DD="$(command -v dd)"
export REAL_DD
cat > "$STUBBIN/dd" <<'STUB'
#!/bin/bash
[[ $1 == if=$SANDBOX/* ]] && exec "$REAL_DD" "$@"
exit 0
STUB
for t in udevadm usleep ntfs-3g ntfsfix reged partclone.ntfs partclone.imager; do
    printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/$t"
done
# An empty NTFS journal: Windows is shut down
printf '#!/bin/bash\n[[ $1 == -f ]] && head -c 8192 /dev/zero\n' > "$STUBBIN/ntfscat"
printf '#!/bin/bash\necho FDISK >> "$SANDBOX/calls"\n' > "$STUBBIN/fdisk"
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
    if [[ $LABEL == dos ]]; then
        cat > "$SANDBOX/table" <<'TAB'
label: dos
label-id: 0x12345678
device: /dev/sda
unit: sectors
sector-size: 512

/dev/sda1 : start=        2048, size=    41943040, type=7, bootable
/dev/sda2 : start=    41945088, size=    41943040, type=7
/dev/sda3 : start=    83888128, size=     1024000, type=27
TAB
    else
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
        # The same numbers on a disk with sectors of 4096 bytes
        [[ $LABEL == 4kn ]] && sed -i 's/^sector-size: .*/sector-size: 4096/' "$SANDBOX/table"
    fi
    cp "$SANDBOX/table" "$SANDBOX/orig"
    "$STUBBIN/kernel-reads" "$SANDBOX/table"
    rm -f "$SANDBOX/clone" "$SANDBOX/mounted" "$SANDBOX/unreadable"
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
        # writeSfdiskTable writes a table with printf. On a full share, or a full
        # /tmp, this file is cut
        printf() {
            local pid=$BASHPID
            if [[ -n $FAKE_SHARE_FULL && $(readlink /proc/$pid/fd/1) == */$FAKE_SHARE_FULL ]]; then
                builtin printf "$@" | head ${FAKE_SHARE_CUT:--n -1}
            else
                builtin printf "$@"
            fi
        }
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
writes() { grep -c '^WRITE' <<< "$CALLS"; }
# The disk has the original table, sizes included.
original() {
    cmp -s "$SANDBOX/table" "$SANDBOX/orig" || add "the disk has: $(sed -n 's/^.*start= *\([0-9]*\), size= *\([0-9]*\).*/\1+\2/p' "$SANDBOX/table" | tr '\n' ' ')"
}
# restored <name> -- the usual result of an error in the window
restored() {
    why=""
    [[ $RC -eq 1 ]] || add "exit $RC"
    original
    [[ $OUT == *"An error has been detected"* ]] || add "no error shown"
    [[ $(grep -c '^REPORT' <<< "$CALLS") -eq 1 ]] || add "handleError ran $(grep -c '^REPORT' <<< "$CALLS") times"
    note "$1" "$why"
}
export FAKE_WRITE_FAIL FAKE_WRITE_FAIL_ALL FAKE_BACKUP_FAIL FAKE_SHARE_GONE_AT FAKE_NOOP FAKE_RC
export FAKE_BACKUP_NONE FAKE_BACKUP_CUT FAKE_BUSY FAKE_STUCK FAKE_GROW_FAIL FAKE_SHARE_FULL FAKE_SHARE_CUT
defaults() { FAKE_SHARE_FULL="" FAKE_SHARE_CUT="" FAKE_BACKUP_CUT="";FAKE_BACKUP_NONE="" FAKE_BUSY="" FAKE_STUCK="" FAKE_GROW_FAIL="";FAKE_NOOP="" FAKE_RC="";FAKE_WRITE_FAIL="" FAKE_WRITE_FAIL_ALL="" FAKE_BACKUP_FAIL="" FAKE_SHARE_GONE_AT=""; }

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
[[ $OUT == *"Put the original"* ]] && add "said that it restored the table"
original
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

# The restore comes before a partition is expanded. In a capture the expand
# option of handleError ($2) adds nothing: only what was shrunk, one time.
defaults
run_upload 'savePartitionTablesAndBootLoaders() { handleError "stop" yes; }'
restored "an error that expands the partitions"
why=""
[[ $(tail -1 <<< "$CALLS") == "RESIZE "*" start=$WANT" ]] || add "last call: $(tail -1 <<< "$CALLS")"
[[ $(grep -c '^RESIZE .*-fbP' <<< "$CALLS") -eq 2 ]] || add "$(grep -c '^RESIZE .*-fbP' <<< "$CALLS") expands, not two"
note "the table is back before a partition is expanded" "$why"

# Nor does that option expand anything when the table is not back.
defaults; FAKE_WRITE_FAIL=$BACK FAKE_WRITE_FAIL_ALL=1
run_upload 'savePartitionTablesAndBootLoaders() { handleError "stop" yes; }; expandPartition() { echo EXPAND >> "$SANDBOX/calls"; handleError "expand failed"; }'
why=""
[[ $RC -eq 1 ]] || add "exit $RC"
grep -q '^EXPAND' <<< "$CALLS" && add "a partition was expanded"
[[ $(grep -c '^REPORT' <<< "$CALLS") -eq 1 ]] || add "handleError ran $(grep -c '^REPORT' <<< "$CALLS") times"
[[ $(grep -c '^WRITE' <<< "$CALLS") -eq $BACK ]] || add "tried $(( $(grep -c '^WRITE' <<< "$CALLS") - BACK + 1 )) times"
[[ $(grep -c 'could not be put back' <<< "$OUT") -eq 1 ]] || add "not one line about the restore"
note "the expand option does nothing when the table is not back" "$why"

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
run_upload 'eval "$(declare -f saveGRUB | sed "1s/saveGRUB/realGRUB/")"; saveGRUB() { : > "$SANDBOX/tmp/original.partitions"; realGRUB "$@"; }'
why=""
grep -q '^WRITE $' <<< "$CALLS" && add "an empty table was written"
[[ $(grep -c 'could not be put back' <<< "$OUT") -eq 1 ]] || add "no line about the restore"
note "an empty copy is not written" "$why"

# An error between the last shrink and the first move.
defaults
run_upload 'movePartition() { handleError "stop"; }'
restored "an error before the first move"

# 6. A copy that a full share or a full /tmp left empty or cut.
# damage <part of the file path> <command that filters the file>
damage() {
    echo 'eval "$(declare -f saveSfdiskPartitions | sed "1s/saveSfdiskPartitions/realSave/")"
        saveSfdiskPartitions() { realSave "$@"; [[ $2 == *'"$1"'* ]] || return 0; '"$2"' "$2" > "$SANDBOX/cut"; cat "$SANDBOX/cut" > "$2"; }'
}
SHARE=images/d1.shrunken LOCAL=tmp/before-move.partitions
defaults
run_upload "$(damage $SHARE 'head -c 0'); savePartition() { handleError stop; }"
restored "empty share copy, then a later error"
for cut in "cut at a line end:head -n -1" "cut inside an entry:head -c -100"; do
    defaults
    run_upload "$(damage $SHARE "${cut#*:}")"
    why=""
    [[ $RC -eq 0 ]] || add "exit $RC"
    [[ $(grep -c '^WRITE' <<< "$CALLS") -eq $(grep -cE '^WRITE ([0-9]+ ){3}$' <<< "$CALLS") ]] || add "a write without every partition: $(grep '^WRITE' <<< "$CALLS" | tr '\n' ';')"
    original
    note "share copy ${cut%%:*}: the capture works and no partition is lost" "$why"
done
for cut in "empty:head -c 0" "cut at a line end:head -n -1" "cut inside an entry:head -c -100" "without partitions:head -n 8"; do
    defaults; FAKE_SHARE_FULL=$LOCAL FAKE_SHARE_CUT="${cut#*:head }"
    run_upload
    why=""
    [[ $RC -eq 1 && $OUT == *"Could not save the partition table"* ]] || add "exit $RC"
    # The shrinks, then one write of the original table
    [[ $(writes) -eq $MOVE1 ]] || add "writes: $(writes)"
    original
    note "local copy ${cut%%:*}: stops before the first move" "$why"
done

# 7. The table on the disk decides, not the exit code.
defaults; FAKE_WRITE_FAIL=$BACK FAKE_RC=$((BACK + 1))
run_upload
restored "the restore works but sfdisk exits 1"
why=""
[[ $OUT == *"Put the original partition table"* && $OUT != *"could not be put back"* ]] || add "the message is wrong"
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
defaults
run_upload 'name_partition'
why=""
[[ $RC -eq 0 && $OUT != *"could not be put back"* && $(starts) == "$WANT" ]] || add "exit $RC, the disk has: $(starts)"
note "... also when it is in the original table" "$why"

# 8. The original table, GPT and MBR. The last write puts it back.
for LABEL in gpt dos; do
    defaults
    run_upload
    LAST=$(writes)
    why=""
    [[ $RC -eq 0 && $OUT != *"Put the original"* ]] || add "exit $RC"
    [[ $LABEL == dos && $LAST -ne 3 ]] && add "MBR: $LAST writes, not two shrinks and one write back"
    original
    note "$LABEL: no error, $LAST writes" "$why"

    # A later step fails while the partitions are small.
    defaults; FAKE_WRITE_FAIL=2
    run_upload
    restored "$LABEL: the second shrink fails"
    defaults
    run_upload 'savePartition() { handleError "stop"; }'
    restored "$LABEL: a partition cannot be saved"
    defaults
    run_upload 'savePartition() { rm -rf "$SANDBOX/images"; handleError "stop"; }'
    restored "$LABEL: the share is gone while a partition is saved"
    defaults
    run_upload 'shrinkPartition() { handleError "stop"; }'
    why=""
    [[ $RC -eq 1 && $(writes) -eq 0 ]] || add "exit $RC, writes: $(writes)"
    original
    note "$LABEL: an error before the first shrink writes nothing" "$why"
    # The table is back, so a later error writes nothing.
    defaults
    run_upload 'expandPartition() { handleError "stop"; }'
    why=""
    [[ $RC -eq 1 && $(writes) -eq $LAST ]] || add "exit $RC, writes: $(writes)"
    original
    note "$LABEL: an error at the end writes nothing" "$why"

    for cut in "empty:head -c 0" "cut at a line end:head -n -1"; do
        defaults; FAKE_SHARE_FULL=d1.partitions FAKE_SHARE_CUT="${cut#*:head }"
        run_upload
        why=""
        [[ $RC -eq 1 && $OUT == *"Could not save the partition table of /dev/sda to $SANDBOX/images/d1.partitions."* ]] || add "exit $RC"
        [[ $(writes) -eq 0 ]] || add "writes: $(writes)"
        grep -q '^RESIZE' <<< "$CALLS" && add "a file system was resized"
        original
        note "$LABEL: original table on the share ${cut%%:*}: stops before the first shrink" "$why"
        defaults; FAKE_SHARE_FULL=tmp/original.partitions FAKE_SHARE_CUT="${cut#*:head }"
        run_upload
        why=""
        [[ $RC -eq 1 && $OUT == *"Could not save the partition table"* ]] || add "exit $RC"
        [[ $(writes) -eq 0 ]] || add "writes: $(writes)"
        grep -q '^RESIZE' <<< "$CALLS" && add "a file system was resized"
        original
        note "$LABEL: local copy ${cut%%:*}: stops before the first shrink" "$why"
    done

    defaults; FAKE_WRITE_FAIL=$LAST
    run_upload
    restored "$LABEL: the last write fails"
    defaults; FAKE_NOOP=$LAST
    run_upload
    restored "$LABEL: the last write did nothing and exits 0"
    defaults; FAKE_NOOP="$LAST $((LAST + 1))"
    run_upload
    why=""
    [[ $RC -eq 1 && $(writes) -eq $((LAST + 1)) ]] || add "exit $RC, writes: $(writes)"
    [[ $(grep -c 'could not be put back' <<< "$OUT") -eq 1 ]] || add "no line about the restore"
    [[ $(grep -c '^/dev/sda[12] : start= .*size= *41943040,' <<< "${OUT#*could not be put back}") -eq 2 ]] || add "the original table is not printed"
    note "$LABEL: two last writes did nothing: the original table is printed" "$why"

    # 11. No partition can get smaller.
    NO_ROOM='ntfsresize() { command ntfsresize "$@" | sed "s/.*test run ended successfully.*/New size can'"'"'t be bigger than the device size./"; }'
    defaults
    run_upload "$NO_ROOM"
    why=""
    [[ $RC -eq 0 && $OUT == *"Not resizing filesystem /dev/sda1 (part too small)"* ]] || add "exit $RC"
    [[ -z $(grep -E '^(WRITE|FDISK)' <<< "$CALLS") ]] || add "writes: $(tr '\n' ';' <<< "$CALLS")"
    [[ -s $SANDBOX/images/d1.minimum.partitions ]] || add "no minimum table"
    original
    note "$LABEL: no partition got smaller or moved: the table is not written" "$why"
done
LABEL=gpt
# Only a move, because of a gap in the original table: every write back stays.
defaults
run_upload "$NO_ROOM"'
    sed "s/size=    41943040, \(.*0001\)/size=    20971520, \1/" "$SANDBOX/orig" > "$SANDBOX/table"; cp "$SANDBOX/table" "$SANDBOX/orig"'
why=""
[[ $RC -eq 0 ]] || add "exit $RC"
[[ $(writes) -eq 4 && $(grep -c "^WRITE $WANT\$" <<< "$CALLS") -eq 2 ]] || add "writes: $(grep '^WRITE' <<< "$CALLS" | tr '\n' ';')"
original
note "a move without a shrink is put back" "$why"
defaults
run_upload 'mkdir "$SANDBOX/images/d1.partitions"'
why=""
[[ $RC -eq 1 && $(writes) -eq 0 && $OUT == *"Could not save the partition table of /dev/sda to $SANDBOX/images/d1.partitions."* ]] || add "exit $RC, writes: $(writes)"
note "original table on the share not written: stops before the first shrink" "$why"
defaults; FAKE_SHARE_FULL=d1.partitions
run_upload 'getPartitionTableType() { table_type=GPT-HYBRID; }; saveHybridMBR() { :; }'
why=""
[[ $RC -eq 1 && $(writes) -eq 0 && $OUT == *"Could not save the partition table of /dev/sda to $SANDBOX/images/d1.partitions."* ]] || add "exit $RC, writes: $(writes)"
note "... also on a hybrid disk" "$why"

# 9. The file systems that the capture shrank grow back after the error
# (growSourceBackOnError). source-file-systems-back.sh has the cases with real
# file systems, and needs more tools.
CLONE='savePartition() { : > "$SANDBOX/clone"; handleError "stop"; }'
# The calls after the report: which partitions were expanded, in order
grown() { sed -n '/^REPORT/,$p' <<< "$CALLS" | sed -n 's/^RESIZE \([^ ]*\) -fbP .*/\1/p' | tr '\n' ' '; }
defaults
run_upload "$CLONE"
restored "a partition cannot be saved"
why=""
[[ $(grown) == "/dev/sda1 /dev/sda2 " ]] || add "expanded after the report: '$(grown)'"
[[ $(grep -c 'RESIZE .*-fbP' <<< "$CALLS") -eq 2 ]] || add "$(grep -c 'RESIZE .*-fbP' <<< "$CALLS") expands"
note "... and the two file systems expand after the report, the fixed one does not" "$why"
defaults; FAKE_BUSY=1
run_upload "$CLONE"
why=""
grep -q PARTPROBE <<< "$CALLS" || add "partprobe did not run"
[[ $(grown) == "/dev/sda1 /dev/sda2 " ]] || add "expanded: '$(grown)'"
[[ $OUT != *"is still smaller"* ]] || add "said that a file system is still small"
note "the disk is in use: partprobe changes the sizes first" "$why"
defaults; FAKE_BUSY=1 FAKE_STUCK=1
run_upload "$CLONE"
why=""
[[ -z $(grown) ]] || add "expanded: '$(grown)'"
[[ $(grep -c 'is still smaller than its partition: the disk is still in use. First restart this computer\. .*extend filesystem' <<< "$OUT") -eq 2 ]] || add "not one line for each"
note "the kernel keeps the small sizes: no expand, one line for each" "$why"
defaults; FAKE_BUSY=1 FAKE_STUCK=1
run_upload 'savePartition() { : > "$SANDBOX/clone"; sed "/sda2/s/start= *41945088/start= 41943040/" "$SANDBOX/orig" > "$SANDBOX/moved"; kernel-reads "$SANDBOX/moved"; handleError "stop"; }'
why=""
[[ $(grown) == "/dev/sda1 " ]] || add "expanded: '$(grown)'"
[[ $(grep -c 'sda2 is still smaller' <<< "$OUT") -eq 1 ]] || add "no line about it"
note "the kernel has a partition with the right size at another place: not expanded" "$why"
# The write back of the capture works, the one of handleError does not.
defaults; FAKE_BUSY=1 FAKE_STUCK=1 FAKE_WRITE_FAIL=$((BACK + 1)) FAKE_WRITE_FAIL_ALL=1
run_upload 'savePartition() { : > "$SANDBOX/clone"; kernel-reads "$SANDBOX/orig"; handleError "stop"; }'
why=""
cmp -s "$SANDBOX/table" "$SANDBOX/orig" && add "the table is back, so the case proves nothing"
[[ -z $(grown) ]] || add "expanded: '$(grown)'"
[[ $(grep -c 'the original partition table is not back. First write it back with the lines above' <<< "$OUT") -eq 2 ]] || add "not one line for each"
note "the kernel has the right sizes, but the table is not back: no expand" "$why"
# The table is back, then the disk stops answering before the expand.
defaults
run_upload 'savePartition() { : > "$SANDBOX/clone"; handleError "stop"; }; restoreSourceTableOnError() { sourceTableDisk=""; sfdisk() { return 1; }; }'
why=""
[[ -z $(grown) ]] || add "expanded: '$(grown)'"
[[ $OUT == *"lines above"* ]] && add "names lines that FOS did not print"
[[ $(grep -c 'the disk does not answer. First restart this computer' <<< "$OUT") -eq 2 ]] || add "not one line for each"
note "the disk stops answering after the table is back: no expand, no lines above" "$why"
LABEL=4kn
defaults
run_upload "$CLONE"
restored "sectors of 4096 bytes: a partition cannot be saved"
why=""
[[ $(grown) == "/dev/sda1 /dev/sda2 " ]] || add "expanded: '$(grown)'"
note "... and the two file systems expand" "$why"
# correctVistaMBR changes the disk ID after the original table is back. With
# Vista, partition 3 is not a fixed one.
LABEL=dos
defaults; FAKE_GROW_FAIL=/dev/sda1
run_upload 'determineOS 2 >/dev/null; correctVistaMBR() { sed "s/^label-id: .*/label-id: 0x87654321/" "$SANDBOX/table" > "$SANDBOX/vista"; cat "$SANDBOX/vista" > "$SANDBOX/table"; }'
why=""
grep -q 0x87654321 "$SANDBOX/table" || add "the disk ID is the old one, so the case proves nothing"
[[ $RC -eq 1 && $(grown) == "/dev/sda2 /dev/sda3 " ]] || add "exit $RC, expanded: '$(grown)'"
note "another disk ID in the table: the file systems still expand" "$why"
LABEL=gpt
defaults
run_upload 'savePartition() { : > "$SANDBOX/mounted"; handleError "stop"; }'
why=""
[[ $(grown) == "/dev/sda1 /dev/sda2 " ]] || add "expanded: '$(grown)'"
note "what the failed step left mounted is unmounted first" "$why"
defaults
run_upload 'savePartition() { : > "$SANDBOX/unreadable"; handleError "stop"; }'
why=""
[[ -z $(grown) && $(grep -c 'is still smaller than its partition: FOS could not read it' <<< "$OUT") -eq 2 ]] || add "expanded: '$(grown)', lines: $(grep 'still smaller' <<< "$OUT")"
note "a file system that FOS cannot read any more: one line for each" "$why"
defaults; FAKE_GROW_FAIL=/dev/sda1
run_upload "$CLONE"
restored "one file system cannot expand"
why=""
[[ $(grown) == "/dev/sda2 " ]] || add "expanded: '$(grown)'"
[[ $(grep -c 'sda1 is still smaller than its partition: Could not resize /dev/sda1' <<< "$OUT") -eq 1 ]] || add "no line about it"
note "... one line about it, and the next one expands" "$why"
defaults; FAKE_WRITE_FAIL=1
run_upload
restored "sfdisk refuses the first smaller table"
why=""
[[ $(grown) == "/dev/sda1 " ]] || add "expanded: '$(grown)'"
note "... and only that file system expands, after the report" "$why"
defaults; FAKE_WRITE_FAIL=$BACK FAKE_WRITE_FAIL_ALL=1
run_upload
why=""
[[ -z $(grown) ]] || add "expanded: '$(grown)'"
note "the table is not back: no expand" "$why"

# 10. A file of the image that cannot be written stops the capture. sgdisk -b
# exits 0 then, and so did the other writes, because nothing read their status.
defaults; FAKE_BACKUP_NONE=1
run_upload
restored "sgdisk makes no file and exits 0"
why=""
[[ $OUT == *"Error trying to save GPT partition tables"* ]] || add "the message is wrong"
note "... and the message is about the GPT" "$why"
defaults; FAKE_BACKUP_NONE=1
run_upload 'saveGRUB() { head -c 1048576 /dev/zero > "$SANDBOX/images/d1.mbr"; }'
restored "... also when saveGRUB made that file before"
defaults; FAKE_BACKUP_CUT=8192
run_upload
restored "sgdisk cuts its file and exits 0"
# The share: no write, a write that ends early with an error, and one without
for bad in 'mkdir "$SANDBOX/images/d1.mbr"' \
    'dd() { command dd "$@"; [[ $* != *conv=notrunc,fsync* ]]; }' \
    'dd() { [[ $* == *conv=notrunc,fsync* ]] && set -- "$@" count=16; command dd "$@"; }'; do
    defaults
    run_upload "$bad"
    restored "the GPT cannot be saved on the share: $bad"
    why=""
    [[ $OUT == *"Could not save the GPT of /dev/sda to $SANDBOX/images/d1.mbr."* ]] || add "the message is wrong"
    note "... and the message names the file" "$why"
done
for LABEL in gpt dos; do
    # A full share cuts the file
    defaults; FAKE_SHARE_FULL=d1.minimum.partitions
    run_upload
    restored "$LABEL: the shrunken table does not fit on the share"
    why=""
    [[ $OUT == *"Could not save the partition table of /dev/sda to $SANDBOX/images/d1.minimum.partitions."* ]] || add "the message is wrong"
    note "... and the message names the file" "$why"
    defaults
    run_upload 'dd() { [[ $* != *of=*d1.mbr* ]]; }'
    restored "$LABEL: the boot loader cannot be saved"
    # The message of dd (coreutils). The capture went on before too.
    defaults
    run_upload 'dd() { [[ $1 != if=/dev/sda || $* != *of=* ]] || { echo "dd: error reading '"'/dev/sda'"': Input/output error" >&2; return 1; }; command dd "$@"; }'
    why=""
    [[ $RC -eq 0 ]] || add "exit $RC"
    [[ $(grep -c '^ \* Could not read all of the boot loader of /dev/sda' <<< "$OUT") -eq 1 ]] || add "not one line that names the disk"
    original
    note "$LABEL: a read error in the boot loader: one line, and the capture goes on" "$why"
done
defaults
run_upload 'ln -s /nonexistent/marker "$SANDBOX/images/d1.has_grub"; dd() { [[ $* == *of=* ]] || echo GRUB; }'
restored "the GRUB marker cannot be written"
why=""
[[ $OUT == *"Could not save the GRUB marker of /dev/sda to $SANDBOX/images/d1.has_grub."* && $OUT != *"touch:"* ]] || add "the message is wrong"
note "... and the message names the file" "$why"
defaults
run_upload 'dd() { [[ $* != *"count= "* ]]; }; lsblk() { :; }; beginUpload() { sed "/start=/d" "$SANDBOX/orig" > "$SANDBOX/table"; saveGRUB /dev/sda 1 "$imagePath"; echo "WENT ON"; }'
why=""
[[ $RC -eq 0 && $OUT == *"WENT ON"* ]] || add "exit $RC"
note "a disk without partitions has no boot loader to save: no error" "$why"
LABEL=gpt
defaults
run_upload 'eval "$(declare -f savePartitionTablesAndBootLoaders | sed "1s/save/realSave/")"
    savePartitionTablesAndBootLoaders() { getPartitionTableType() { table_type=GPT-HYBRID; }; saveHybridMBR() { :; }; dd() { [[ $* != *d1.mbr*count=64* ]]; }; realSavePartitionTablesAndBootLoaders "$@"; }'
restored "the protective MBR of a hybrid disk cannot be saved"

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
