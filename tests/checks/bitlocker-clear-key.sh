#!/bin/bash
#
# Assertion harness for the capture of a BitLocker partition that has a clear
# key (fogproject#3764): checkCaptureBitlocker() and the read-only mapping in
# funcs.sh, and the real beginUpload() of bin/fog.upload.
#
#   tests/checks/bitlocker-clear-key.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/bitlocker-clear-key.sh   # another tree
#
# Windows 11 prepares a disk for BitLocker and leaves the key on it. A suspended
# BitLocker is in the same state. A capture opens such a partition read-only,
# with no key typed, and stops for every other BitLocker partition.
#
# What this harness locks:
#
#   1. Resizable, mps and mpa captures of a clear key partition: partclone.ntfs
#      reads the mapping, no writing tool gets the partition or the mapping, and
#      no table change or re-read runs while a mapping is open.
#   2. Resizable: d1.original.fstypes says ntfs, d1.fixed_size_partitions does
#      not list the partition, and d1.minimum.partitions keeps its size.
#   3. A disk with no BitLocker runs no cryptsetup, and ntfscat only for the NTFS
#      journal of a resizable capture (capture-layer.sh has Fast Startup), and an
#      ordinary NTFS partition is still mounted and shrunk.
#   4. Each refusal (active, encrypting, no dm-zero, unknown error, not NTFS,
#      hibernated, dirty) stops all three types before a table change, before
#      partclone and with an empty image folder, and leaves no mapping open.
#   5. A failed partclone and a failed close end in handleError with no mapping
#      left behind where it can be closed. A stale mapping is closed first.
#   6. handleError with its expand option skips the partition. fixparts does not
#      run on a disk with such a partition, in any of the three types.
#   7. isBitlockedPartition(), which fog.chpass calls, still refuses it, without
#      a call to cryptsetup.
#   8. The table entry of the partition never moves, and the gap this leaves in
#      d1.minimum.partitions changes nothing in a deploy (GPT and MBR, the same
#      size, a larger disk and the smallest that fits). No partition comes out
#      smaller than its NTFS. sfdisk accepts the table, when the host has it.
#   9. A mapping left by an earlier capture is closed before the first re-read of
#      a partition table, which fails while the disk is busy.
#  10. mpa: a refusal on the second disk comes before the first is captured.
#  11. A first sector that cannot be read stops the capture. It is not taken as
#      "no BitLocker".
#
# Every case runs with text on stdin, so a cryptsetup call that reads it fails.
#
# Mechanism: a sandbox copy of the libraries with /tmp, /dev/mapper and the mount
# points moved into the sandbox, and PATH doubles that log every call in order.
# The cryptsetup and ntfscat texts are the real ones of cryptsetup 2.8 and
# ntfs-3g 2026.2.25. The doubles do not prove that a real BitLocker disk opens.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
REPO_LIB="$OVERLAY/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
export SANDBOX
STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN" "$SANDBOX/lib" "$SANDBOX/tmp"

cp "$REPO_LIB"/* "$SANDBOX/lib/" 2>/dev/null
rewrite() {
    sed -e "s#\([ \"=>]\)/tmp/#\1$SANDBOX/tmp/#g" \
        -e "s#/usr/share/fog/lib#$SANDBOX/lib#g" \
        -e "s#/dev/mapper/#$SANDBOX/mapper/#g" \
        -e "s#/bcdstore#$SANDBOX/bcdstore#g" \
        -e "s#\([ \"]\)/ntfs\([ /]\|\$\)#\1$SANDBOX/ntfs\2#g" "$1"
}
for f in funcs.sh partition-funcs.sh; do
    rewrite "$REPO_LIB/$f" > "$SANDBOX/lib/$f"
done
rewrite "$OVERLAY/bin/fog.upload" | awk '/^beginUpload\(\) \{/,/^\}/' > "$SANDBOX/beginUpload.sh"
# What fog.upload runs after the function, down to the call of it.
rewrite "$OVERLAY/bin/fog.upload" | awk 'after {print} /^beginUpload$/ {exit} /^beginUpload\(\) \{/ {f = 1} f && /^\}/ {after = 1}' > "$SANDBOX/start.sh"
REAL_SFDISK="$(PATH="$PATH:/usr/sbin:/sbin" command -v sfdisk)"
REAL_SGDISK="$(PATH="$PATH:/usr/sbin:/sbin" command -v sgdisk)"
grep -q partclone.imager "$SANDBOX/beginUpload.sh" && grep -q '^findHDDInfo$' "$SANDBOX/start.sh" || { echo "ERROR: cannot read beginUpload() from fog.upload" >&2; exit 2; }

# Every double logs "<tool> <args>". A tool that changes or re-reads a partition
# table logs "TABLE[<open mappings>] <tool> <args>".
cat > "$STUBBIN/log-call" <<'STUB'
#!/bin/bash
echo "$*" >> "$SANDBOX/calls"
STUB
cat > "$STUBBIN/log-table" <<'STUB'
#!/bin/bash
echo "TABLE[$(ls "$SANDBOX/mapper" | tr '\n' ' ')] $*" >> "$SANDBOX/calls"
STUB
cat > "$STUBBIN/flock" <<'STUB'
#!/bin/bash
shift
exec "$@"
STUB
cat > "$STUBBIN/lsblk" <<'STUB'
#!/bin/bash
disk=${*: -1}
awk -v d="$disk" 'index($1, d) == 1 {print $1, "part"}' "$SANDBOX/parts"
STUB
# parts: <device> <filesystem or -> <sector 0 text>
cat > "$STUBBIN/blkid" <<'STUB'
#!/bin/bash
dev=${*: -1}
if [[ $dev == "$SANDBOX/mapper/"* ]]; then
    [[ -e $dev ]] && echo "ID_FS_TYPE=$FAKE_INNER_FS"
    exit 0
fi
awk -v d="$dev" '$1 == d {if ($2 != "-") print "ID_FS_TYPE=" $2; print "ID_PART_ENTRY_SCHEME=gpt"; print "ID_PART_ENTRY_OFFSET=2048"}' "$SANDBOX/parts"
STUB
# dd: there is no disk to read, but a copy of a local file is a real one
REAL_DD="$(command -v dd)"
export REAL_DD
cat > "$STUBBIN/dd" <<'STUB'
#!/bin/bash
[[ $1 == if=$SANDBOX/* ]] && exec "$REAL_DD" "$@"
for a in "$@"; do
    case $a in
        if=${FAKE_DD_FAIL:-none}) echo "dd: error reading '${a#if=}': Input/output error" >&2; exit 1 ;;
        if=/dev/sd*) echo "dd-read ${a#if=}" >> "$SANDBOX/calls"; awk -v d="${a#if=}" '$1 == d {print $3}' "$SANDBOX/parts" ;;
        of=/dev/sd*) echo "dd-write ${a#of=}" >> "$SANDBOX/calls" ;;
    esac
done
exit 0
STUB
cat > "$STUBBIN/cryptsetup" <<'STUB'
#!/bin/bash
log-call "cryptsetup $*"
case $1 in
    open)
        [[ $* == "open --type bitlk --readonly "* ]] || exit 1
        [[ -n $(cat) ]] && exit 1
        [[ -e $SANDBOX/mapper/$6 ]] && { echo "Device $6 already exists." >&2; exit 5; }
        [[ $5 == /dev/sdb* && -n $FAKE_BITLK_SDB ]] && FAKE_BITLK=$FAKE_BITLK_SDB
        case $FAKE_BITLK in
            clear) : > "$SANDBOX/mapper/$6" ;;
            active) echo "Nothing to read on input." >&2; exit 1 ;;
            encrypting) echo "This BITLK device is in an unsupported state and cannot be activated." >&2; exit 1 ;;
            eow) echo "BITLK devices with type 'encrypt-on-write' cannot be activated." >&2; exit 1 ;;
            nozero) echo "Cannot activate device, kernel dm-zero module is missing." >&2; exit 1 ;;
            *) echo "Device $5 is not a valid BITLK device." >&2; exit 1 ;;
        esac
        ;;
    close)
        [[ -n $FAKE_CLOSE_FAIL ]] && { echo "Device $2 is still in use." >&2; exit 5; }
        rm "$SANDBOX/mapper/$2"
        ;;
esac
STUB
cat > "$STUBBIN/ntfscat" <<'STUB'
#!/bin/bash
log-call "ntfscat $*"
# The NTFS journal: empty, so Windows has nothing in its cache
[[ "$1 $2 $3" == "-f -i 2" ]] && { head -c 8192 /dev/zero; exit 0; }
[[ -e $1 ]] || exit 1
case $FAKE_HIBER in
    none) echo "ERROR: Couldn't open inode: No such file or directory" >&2; exit 1 ;;
    zero) head -c 8192 /dev/zero ;;
    exact) head -c 4096 /dev/zero ;;
    short) head -c 4095 /dev/zero ;;
    empty) ;;
    dirty) echo "Volume is scheduled for a check or it was shutdown uncleanly." >&2; echo "ERROR: couldn't mount volume" >&2; exit 1 ;;
    *) printf '%s' "$FAKE_HIBER"; head -c 8188 /dev/zero ;;
esac
STUB
cat > "$STUBBIN/ntfsresize" <<'STUB'
#!/bin/bash
log-call "ntfsresize $*"
case $1 in
    -fivP)
        echo "Current volume size: 21474836480 bytes (21475 MB)"
        echo "You might resize at 5368709120 bytes or 5369 MB (freeing 16106 MB)."
        ;;
    -fns) echo "The read-only test run ended successfully." ;;
esac
exit 0
STUB
cat > "$STUBBIN/ntfs-3g" <<'STUB'
#!/bin/bash
log-call "ntfs-3g $*"
[[ -z $FAKE_MOUNT_ERROR ]] && exit 0
printf '%b\n' "$FAKE_MOUNT_ERROR" >&2
exit 14
STUB
for t in ntfsfix reged; do
    printf '#!/bin/bash\nlog-call "%s $*"\nexit 0\n' "$t" > "$STUBBIN/$t"
done
for t in ntfs imager fat; do
    cat > "$STUBBIN/partclone.$t" <<'STUB'
#!/bin/bash
src="" prev=""
for a in "$@"; do [[ $prev == -cs ]] && src=$a; prev=$a; done
state=""
[[ $src == "$SANDBOX/mapper/"* && ! -e $src ]] && state=" (closed)"
log-call "${0##*/} $src$state"
[[ $src == *"${FAKE_PARTCLONE_FAIL:-none}"* ]] && exit 1
exit 0
STUB
done
# sfdisk keeps one table for each disk in $SANDBOX/table.<disk>.
cat > "$STUBBIN/sfdisk" <<'STUB'
#!/bin/bash
disk=${*: -1}
case $1 in
    -d) cat "$SANDBOX/table.${disk##*/}" ;;
    -l) ;;
    *) log-table "sfdisk $*"; cat > "$SANDBOX/table.new"; cat "$SANDBOX/table.new" >> "$SANDBOX/tables"; mv "$SANDBOX/table.new" "$SANDBOX/table.${disk##*/}" ;;
esac
STUB
cat > "$STUBBIN/sgdisk" <<'STUB'
#!/bin/bash
case $1 in
    -v) exit "${FAKE_SGDISK_V:-0}" ;;
    # The size of a real backup: 128 entries, a number at byte 80 of the header
    -b) { head -c 592 /dev/zero; printf '\x80'; head -c 17327 /dev/zero; } > "$2" ;;
    *) log-table "sgdisk $*" ;;
esac
exit 0
STUB
for t in fdisk fixparts; do
    printf '#!/bin/bash\nlog-table "%s $*"\nexit 0\n' "$t" > "$STUBBIN/$t"
done
cat > "$STUBBIN/gdisk" <<'STUB'
#!/bin/bash
echo "  MBR: protective"
echo "  GPT: present"
STUB
cat > "$STUBBIN/parted" <<'STUB'
#!/bin/bash
echo " 1      1049kB  106MB   105MB   fat32  EFI   boot, esp"
echo " 2      106MB   123MB   16.8MB         MSR   msftres"
[[ -n $FAKE_HIDDEN ]] && echo " 4      21.6GB  43.1GB  21.5GB         Data  hidden"
echo " 5      44.0GB  44.6GB  524MB          Recovery  hidden"
exit 0
STUB
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
case $1 in
    --getsz) echo "${FAKE_GETSZ:-104857600}" ;;
    --getsize64) echo 53687091200 ;;
    --getss|--getpbsz) echo 512 ;;
    --rereadpt) log-table "blockdev $*"; [[ -z $(ls "$SANDBOX/mapper") ]] || exit 1 ;;
esac
STUB
# No layer support: the partition keeps its size here. capture-layer.sh has the
# captures that shrink it.
printf '#!/bin/bash\necho "linear           v1.4.0"\n' > "$STUBBIN/dmsetup"
for t in udevadm umount usleep; do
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

SIG='xx-FVE-FS-xx'
# run_lib <function call...> -- the libraries and beginUpload() with the doubles.
# Leaves the output in $OUT, the status in $RC and the call log in $CALLS.
run_lib() {
    rm -rf "$SANDBOX/mapper" "$SANDBOX/images" "$SANDBOX/tmp"
    mkdir -p "$SANDBOX/mapper" "$SANDBOX/images" "$SANDBOX/tmp" "$SANDBOX/ntfs" "$SANDBOX/bcdstore"
    : > "$SANDBOX/calls"
    : > "$SANDBOX/tables"
    [[ -n $STALE ]] && : > "$SANDBOX/mapper/fogbitlk-sda4"
    local d
    for d in sda sdb; do
        cat > "$SANDBOX/table.$d" <<TAB
label: gpt
label-id: 11111111-2222-3333-4444-555555555555
device: /dev/$d
unit: sectors
first-lba: 34
last-lba: 104857566
sector-size: 512

/dev/${d}1 : start=        2048, size=      204800, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, uuid=00000000-0000-0000-0000-000000000001
/dev/${d}2 : start=      206848, size=       32768, type=E3C9E316-0B5C-4DB8-817D-F92DF00215AE, uuid=00000000-0000-0000-0000-000000000002
/dev/${d}3 : start=      239616, size=    41943040, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, uuid=00000000-0000-0000-0000-000000000003
/dev/${d}4 : start=    42182656, size=    41942792, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, uuid=00000000-0000-0000-0000-000000000004
/dev/${d}5 : start=    86016000, size=     1024000, type=DE94BBA4-06D1-4D40-A16A-BFD50179D6AC, uuid=00000000-0000-0000-0000-000000000005
TAB
    done
    cp "$SANDBOX/table.sda" "$SANDBOX/table.orig"
    OUT="$(
        set +u
        export PATH="$STUBBIN:$PATH"
        . "$SANDBOX/lib/funcs.sh"
        . "$SANDBOX/beginUpload.sh"
        reportToServer() { :; }
        clearScreen() { :; }
        getDiskFromPartition() { disk="${1%%[0-9]*}"; }
        uploadFormat() { : > "$2.000"; formatPID=""; }
        contentUpOn() { return 1; }
        captureSpaceLine() { :; }
        type=up
        hd=/dev/sda
        disks="${DISKS:-/dev/sda}"
        osid=9
        determineOS "$osid" >/dev/null
        ignorepg=1
        percent=5
        imgPartitionType=all
        imagePath="$SANDBOX/images"
        imgType="$IMGTYPE"
        "$@" <<< "text that no command may take as a key"
    )"
    RC=$?
    CALLS="$(cat "$SANDBOX/calls")"
}
# parts_with <fs of partition 4> <sector 0 of partition 4>
parts_with() {
    local d
    for d in sda sdb; do
        echo "/dev/${d}1 vfat -"
        echo "/dev/${d}2 - -"
        echo "/dev/${d}3 ntfs NTFS"
        echo "/dev/${d}4 $1 $2"
        echo "/dev/${d}5 ntfs NTFS"
    done > "$SANDBOX/parts"
}
export FAKE_MOUNT_ERROR FAKE_BITLK FAKE_HIBER FAKE_INNER_FS FAKE_PARTCLONE_FAIL FAKE_CLOSE_FAIL FAKE_SGDISK_V FAKE_HIDDEN FAKE_BITLK_SDB FAKE_GETSZ FAKE_DD_FAIL
defaults() {
    FAKE_BITLK_SDB="" FAKE_GETSZ="" FAKE_DD_FAIL="" FAKE_MOUNT_ERROR=""
    IMGTYPE=n DISKS="" STALE=""
    FAKE_BITLK=clear FAKE_HIBER=none FAKE_INNER_FS=ntfs
    FAKE_PARTCLONE_FAIL="" FAKE_CLOSE_FAIL="" FAKE_SGDISK_V=0 FAKE_HIDDEN=""
    parts_with BitLocker "$SIG"
}
# Problems with what touched partition 4 of a disk: a writing tool, a table
# that moves or resizes it, or a table change while a mapping is open.
writes() {
    grep -E '^/dev/sd[ab]4 ' "$SANDBOX/tables" | grep -v 'start= *42182656, size= *41942792,'
    grep -E '^(ntfs-3g|ntfsresize|ntfsfix|dd-write) ' <<< "$CALLS" | grep -E "/dev/sd[ab]4|$SANDBOX/mapper"
    grep -E '^TABLE\[[^]]' <<< "$CALLS"
}
open_maps() { ls "$SANDBOX/mapper"; }
add() { why="${why:+$why; }$1"; }

# 1 and 2. A clear key partition in the three partition image types.
for t in n mps mpa; do
    for h in none zero exact; do
        defaults; IMGTYPE=$t FAKE_HIBER=$h
        run_lib beginUpload
        why=""
        [[ $RC -eq 0 ]] || add "exit $RC: $(tail -5 <<< "$OUT")"
        [[ $(grep -c "^partclone.ntfs $SANDBOX/mapper/fogbitlk-sda4\$" <<< "$CALLS") -eq 1 ]] || add "partclone.ntfs did not read the mapping"
        grep -q '^partclone.* /dev/sda4' <<< "$CALLS" && add "partclone read the raw partition"
        [[ -z $(writes) ]] || add "writes: $(writes)"
        [[ -z $(open_maps) ]] || add "mapping left open"
        [[ -e $SANDBOX/images/d1p4.img ]] || add "no d1p4.img"
        [[ $OUT == *"BitLocker is not active on /dev/sda4"*"image is not encrypted"* ]] || add "no notice"
        [[ $t == n && $OUT != *"/dev/sda4 keeps its size in this capture: this FOS kernel has no layer support."* ]] && add "no size notice"
        [[ $t != n && $OUT == *"keeps its size"* ]] && add "size notice in $t"
        note "$t, hiberfil.sys $h: captured through the read-only mapping" "$why"
    done
done

defaults
run_lib beginUpload
why=""
grep -qx '/dev/sda4 ntfs' "$SANDBOX/images/d1.original.fstypes" 2>/dev/null || add "fstypes: $(tr '\n' '|' < "$SANDBOX/images/d1.original.fstypes")"
[[ $(cat "$SANDBOX/images/d1.fixed_size_partitions" 2>/dev/null) == 1:2:5 ]] || add "fixed: $(cat "$SANDBOX/images/d1.fixed_size_partitions")"
grep '^/dev/sda4 ' "$SANDBOX/images/d1.minimum.partitions" 2>/dev/null | grep -q 'size= *41942792,' || add "minimum table: $(grep sda4 "$SANDBOX/images/d1.minimum.partitions")"
grep '^/dev/sda3 ' "$SANDBOX/images/d1.minimum.partitions" 2>/dev/null | grep -q 'size= *41943040,' && add "partition 3 was not shrunk, so the case proves nothing"
[[ $OUT == *"NTFS Partition count of: 3"* ]] || add "wrong NTFS count"
cmp -s "$SANDBOX/table.sda" "$SANDBOX/table.orig" || add "the source table is not the original one"
note "n: counts as ntfs, not listed as fixed, keeps its size, source table is put back" "$why"

defaults; FAKE_HIDDEN=1
run_lib beginUpload
why=""
[[ $(cat "$SANDBOX/images/d1.fixed_size_partitions" 2>/dev/null) == 1:2:4:5 ]] || add "fixed: $(cat "$SANDBOX/images/d1.fixed_size_partitions")"
[[ $RC -eq 0 && -z $(writes) ]] || add "exit $RC, writes: $(writes)"
note "n: the hidden partition rule still lists it as fixed" "$why"

defaults; IMGTYPE=mpa DISKS="/dev/sda /dev/sdb"
run_lib beginUpload
why=""
for d in sda sdb; do
    grep -qx "partclone.ntfs $SANDBOX/mapper/fogbitlk-${d}4" <<< "$CALLS" || add "no capture of ${d}4"
done
[[ $RC -eq 0 && -z $(writes) && -z $(open_maps) ]] || add "exit $RC, writes: $(writes)"
note "mpa, two disks: one mapping name for each partition" "$why"

# 3. No BitLocker: no new command, and the usual work on the partition.
for t in n mps mpa; do
    defaults; IMGTYPE=$t; parts_with ntfs NTFS
    run_lib beginUpload
    why=""
    [[ $RC -eq 0 ]] || add "exit $RC: $(tail -5 <<< "$OUT")"
    new=$(grep -E '^(cryptsetup|ntfscat) ' <<< "$CALLS")
    # A resizable capture reads the NTFS journal, to find Fast Startup
    if [[ $t == n ]]; then
        new=$(grep -v '^ntfscat -f -i 2 /dev/sda[345]$' <<< "$new")
    fi
    [[ -z $new ]] || add "ran cryptsetup or ntfscat"
    [[ $(grep -cx 'dd-read /dev/sda4' <<< "$CALLS") -eq 1 ]] || add "sector 0 was not read once"
    grep -qx 'partclone.ntfs /dev/sda4' <<< "$CALLS" || add "partclone did not read the partition"
    [[ $OUT == *BitLocker* ]] && add "BitLocker text"
    if [[ $t == n ]]; then
        for want in 'ntfs-3g -o remove_hiberfile,rw /dev/sda4' 'ntfsresize -fs .*/dev/sda4' 'ntfsresize /dev/sda4 -fbP' 'ntfsfix -b -d /dev/sda4'; do
            grep -q "^$want" <<< "$CALLS" || add "missing: $want"
        done
    fi
    note "$t, no BitLocker: unchanged" "$why"
done

# 3b. ntfs-3g still says that Windows has changes in its cache, although the
# journal does not: the resizable capture stops at the first mount, before it
# changes a table, and says what to do. The first text is from a real disk.
defaults; parts_with ntfs NTFS
FAKE_MOUNT_ERROR='The disk contains an unclean file system (0, 0).\nMetadata kept in Windows cache, refused to mount.'
run_lib beginUpload
why=""
[[ $RC -eq 1 ]] || add "exit $RC"
[[ $OUT == *"refused to mount."*"shut down with Fast Startup"*'or run "shutdown /s /t 0", and capture again.'* ]] || add "message: $(tail -12 <<< "$OUT")"
grep -E '^(ntfsresize|TABLE)' <<< "$CALLS" | grep -v rereadpt >/dev/null && add "went on: $CALLS"
note "n, Fast Startup: says what to do in Windows" "$why"
FAKE_MOUNT_ERROR='Failed to read $MFT: Input/output error'
run_lib beginUpload
why=""
[[ $RC -eq 1 && $OUT == *"Input/output error"* && $OUT != *"Fast Startup"* ]] || add "exit $RC: $(tail -8 <<< "$OUT")"
note "n, another mount error: no Fast Startup text" "$why"

# 4. Refusals.
refuse() {
    local name="$1" want="$2" t
    for t in n mps mpa; do
        IMGTYPE=$t
        run_lib beginUpload
        why=""
        [[ $RC -eq 1 ]] || add "exit $RC"
        [[ $OUT == *"Found bitlocker signature in partition"* && $OUT == *"$want"* ]] || add "message: $(grep -i bitlocker <<< "$OUT")"
        grep -q '^cryptsetup open' <<< "$CALLS" || add "never tried the clear key"
        grep -E '^TABLE' <<< "$CALLS" | grep -qv 'blockdev --rereadpt' && add "table change: $(grep '^TABLE' <<< "$CALLS")"
        grep -q '^partclone' <<< "$CALLS" && add "partclone ran"
        [[ -z $(writes) ]] || add "writes: $(writes)"
        [[ -z $(ls "$SANDBOX/images") ]] || add "image folder: $(ls "$SANDBOX/images" | tr '\n' ' ')"
        [[ -z $(open_maps) ]] || add "mapping left open"
        [[ $OUT == *"is not encrypted"* ]] && add "said it captures"
        note "$t refused: $name" "$why"
    done
}
defaults; FAKE_BITLK=active; refuse "active BitLocker" "BitLocker is active"
defaults; FAKE_BITLK=encrypting; refuse "still encrypting" "still encrypting or decrypting"
defaults; FAKE_BITLK=eow; refuse "encrypt-on-write" "still encrypting or decrypting"
defaults; FAKE_BITLK=nozero; refuse "kernel without dm-zero" "Update the FOS kernel"
defaults; FAKE_BITLK=none; parts_with ntfs 'xx-fve-fs-xx'; refuse "text in another filesystem, lower case" "is not a valid BITLK device"
defaults; FAKE_INNER_FS=vfat; refuse "FAT inside" "holds no NTFS"
defaults; FAKE_INNER_FS=""; refuse "nothing known inside" "holds no NTFS"
defaults; FAKE_HIBER=hibr; refuse "hibernated (hibr)" "shutdown /s /t 0"
defaults; FAKE_HIBER=HIBR; refuse "hibernated (HIBR)" "shutdown /s /t 0"
defaults; FAKE_HIBER=dirty; refuse "dirty volume" "shutdown /s /t 0"
defaults; FAKE_HIBER=short; refuse "hiberfil.sys under 4096 bytes" "shutdown /s /t 0"
defaults; FAKE_HIBER=empty; refuse "empty hiberfil.sys" "shutdown /s /t 0"
# A first sector that cannot be read is not "no BitLocker".
for t in n mps mpa; do
    defaults; IMGTYPE=$t FAKE_DD_FAIL=/dev/sda4
    run_lib beginUpload
    why=""
    [[ $RC -eq 1 && $OUT == *"Could not read the first sector of /dev/sda4"*"Input/output error"* ]] || add "exit $RC"
    grep -q '^partclone' <<< "$CALLS" && add "partclone ran"
    [[ -z $(ls "$SANDBOX/images") ]] || add "image folder: $(ls "$SANDBOX/images" | tr '\n' ' ')"
    note "$t refused: the first sector cannot be read" "$why"
done

# 5. Errors with the mapping open, and a stale mapping.
for t in n mps mpa; do
    defaults; IMGTYPE=$t FAKE_PARTCLONE_FAIL=fogbitlk-sda4
    run_lib beginUpload
    why=""
    [[ $RC -eq 1 && $OUT == *"Failed to complete capture"* ]] || add "exit $RC"
    last=$(sed -n '/^partclone.*fogbitlk-sda4/,$p' <<< "$CALLS" | tail -n +2)
    want="cryptsetup close fogbitlk-sda4"
    # n: the mapping is closed first, then the original table goes back and the
    # kernel reads it. TABLE[] has the open mappings at that time: none.
    [[ $t == n ]] && want+=$'\n'"TABLE[] sfdisk --no-reread /dev/sda"$'\n'"TABLE[] blockdev --rereadpt /dev/sda"
    [[ $last == "$want" && -z $(open_maps) ]] || add "after partclone: $last"
    cmp -s "$SANDBOX/table.sda" "$SANDBOX/table.orig" || add "the source table is not the original one"
    [[ $t != n ]] || cmp -s "$SANDBOX/tmp/original.partitions" "$SANDBOX/table.orig" || add "no local copy of the original table"
    [[ -z $(writes) ]] || add "writes: $(writes)"
    note "$t: a failed partclone closes the mapping" "$why"
done
start_upload() {
    getHardDisk() { :; }
    diskHealthCheck() { :; }
    . "$SANDBOX/start.sh"
}
for t in n mps mpa dd; do
    defaults; STALE=1 IMGTYPE=$t
    [[ $t == dd ]] && parts_with ntfs NTFS
    run_lib start_upload
    why=""
    [[ $RC -eq 0 && $(grep -m1 -E '^(cryptsetup|TABLE)' <<< "$CALLS") == "cryptsetup close fogbitlk-sda4" ]] || add "exit $RC, first: $(grep -m1 -E '^(cryptsetup|TABLE)' <<< "$CALLS")"
    [[ -z $(open_maps) ]] || add "mapping left open"
    note "$t: a stale mapping is closed before the first re-read" "$why"
done
defaults; STALE=1 FAKE_CLOSE_FAIL=1
run_lib start_upload
why=""
[[ $RC -eq 1 && $OUT == *"which an earlier capture left open"* ]] || add "exit $RC"
note "a stale mapping that does not close stops the capture with its name" "$why"
defaults; parts_with ntfs NTFS
run_lib start_upload
why=""
[[ $RC -eq 0 ]] || add "exit $RC"
grep -q '^cryptsetup' <<< "$CALLS" && add "ran cryptsetup"
note "no stale mapping and no BitLocker: no cryptsetup call" "$why"
defaults; FAKE_CLOSE_FAIL=1
run_lib beginUpload
why=""
[[ $RC -eq 1 && $OUT == *"could not close it"* ]] || add "exit $RC"
grep -q '^TABLE\[[^]]' <<< "$CALLS" && add "table change with the mapping open"
note "a mapping that does not close stops the capture" "$why"

# 6. handleError with the expand option, and fixparts. In a capture the option
# does nothing, so the type is a deploy here.
expand_on_error() { checkCaptureBitlocker /dev/sda4; resetFlag /dev/sda4; type=down; handleError "case 6" yes; }
defaults
run_lib expand_on_error
why=""
[[ $RC -eq 1 && $OUT == *"case 6"* ]] || add "exit $RC"
grep -q '^ntfsresize /dev/sda3 -fbP' <<< "$CALLS" || add "partition 3 was not expanded, so the case proves nothing"
[[ -z $(writes) ]] || add "writes: $(writes)"
note "resetFlag and the expand of handleError skip the partition" "$why"
for t in n mps mpa; do
    defaults; IMGTYPE=$t FAKE_SGDISK_V=1
    run_lib beginUpload
    why=""
    [[ $RC -eq 1 && $OUT == *"does not repair it, because the disk has a BitLocker partition (/dev/sda4)"* ]] || add "exit $RC, message: $(grep 'sgdisk -v' <<< "$OUT")"
    grep -q 'fixparts' <<< "$CALLS" && add "fixparts ran"
    note "$t: no fixparts on a disk with a clear key partition" "$why"
    defaults; IMGTYPE=$t FAKE_SGDISK_V=1; parts_with ntfs NTFS
    run_lib beginUpload
    why=""
    grep -q 'fixparts' <<< "$CALLS" || add "fixparts did not run"
    note "$t: fixparts still runs on a disk with no BitLocker" "$why"
done

# 7. The callers that write.
defaults
run_lib isBitlockedPartition /dev/sda4
why=""
[[ $RC -eq 1 && $OUT == *"Found bitlocker signature in partition /dev/sda4 header. Please disable BITLOCKER before capturing an image. (isBitlockedPartition)"* ]] || add "exit $RC: $OUT"
grep -q '^cryptsetup' <<< "$CALLS" && add "ran cryptsetup"
grep -q 'isBitlockedPartition "\$part"' "$OVERLAY/bin/fog.chpass" || add "fog.chpass does not call isBitlockedPartition"
note "isBitlockedPartition refuses a clear key partition (fog.chpass)" "$why"

# 8. The entry does not move, the one after it is packed, and a deploy works.
defaults
run_lib beginUpload
cp "$SANDBOX/images/d1.minimum.partitions" "$SANDBOX/min.gpt"
cp "$SANDBOX/table.orig" "$SANDBOX/orig.gpt"
# start_of / size_of <file> <partition>
start_of() { sed -n "s#^$2 : start= *\([0-9]*\),.*#\1#p" "$1"; }
size_of() { sed -n "s#^$2 : .*size= *\([0-9]*\),.*#\1#p" "$1"; }
why=""
[[ $(start_of "$SANDBOX/min.gpt" /dev/sda4) == 42182656 ]] || add "partition 4 starts at $(start_of "$SANDBOX/min.gpt" /dev/sda4) in the minimum table"
[[ $(( $(start_of "$SANDBOX/min.gpt" /dev/sda3) + $(size_of "$SANDBOX/min.gpt" /dev/sda3) )) -lt 42182656 ]] || add "no gap before partition 4, so the case proves nothing"
[[ $(start_of "$SANDBOX/min.gpt" /dev/sda5) -lt 84200000 ]] || add "partition 5 was not packed: $(start_of "$SANDBOX/min.gpt" /dev/sda5)"
[[ -z $(writes) ]] || add "moved: $(writes)"
note "n: the table entry never moves, the partition after it does" "$why"

# The same layout as MBR, with four primary partitions.
for f in min orig; do
    sed -e '/^label: /s/gpt/dos/' -e '/^\(first\|last\)-lba/d' -e '/^label-id/s/:.*/: 0x12345678/' -e '/^\/dev\/sda2 /d' \
        -e 's#^/dev/sda3#/dev/sda2#; s#^/dev/sda4#/dev/sda3#; s#^/dev/sda5#/dev/sda4#' \
        -e 's/type=.*/type=7/' "$SANDBOX/$f.gpt" > "$SANDBOX/$f.dos"
done
deploy_table() {
    disk=/dev/sda
    processSfdisk "$SANDBOX/$1.$2" filldisk /dev/sda "$FAKE_GETSZ" "$3" "$SANDBOX/orig.$2"
}
for label in gpt dos; do
    [[ $label == gpt ]] && { c=4 last=5 before=3 fixed=1:2:5; } || { c=3 last=4 before=2 fixed=1:4; }
    # The minimum table with the gap closed, as a capture without BitLocker has it.
    p=$(( $(start_of "$SANDBOX/min.$label" /dev/sda$before) + $(size_of "$SANDBOX/min.$label" /dev/sda$before) ))
    sed "/^\/dev\/sda$c /s/start= *[0-9]*/start= $p/" "$SANDBOX/min.$label" > "$SANDBOX/packed.$label"
    # The smallest disk that has room for every minimum, plus 100 sectors. The
    # size of the partition is not a multiple of 512, so it cannot be rounded.
    least=$(awk -F'size=' '/start=/{split($2, a, ","); s += a[1]} END {print s + 2048 + 34}' "$SANDBOX/min.$label")
    for sectors in 104857600 419430400 $((least + 100)); do
        defaults; FAKE_GETSZ=$sectors
        run_lib deploy_table packed "$label" "$fixed"
        packed="$OUT"
        run_lib deploy_table min "$label" "$fixed"
        T="$SANDBOX/deploy"
        echo "$OUT" > "$T"
        why=""
        [[ $RC -eq 0 && $OUT != *ERROR* ]] || add "exit $RC: $(grep ERROR <<< "$OUT")"
        [[ $OUT == "$packed" ]] || add "the gap changes the deploy"
        [[ $(size_of "$T" /dev/sda$c) -ge 41942792 ]] || add "the partition is smaller than its NTFS: $(size_of "$T" /dev/sda$c)"
        [[ $(size_of "$T" /dev/sda$before) -ge $(size_of "$SANDBOX/min.$label" /dev/sda$before) ]] || add "the shrunk partition is smaller than its NTFS: $(size_of "$T" /dev/sda$before)"
        [[ $sectors -gt 104857600 && $(size_of "$T" /dev/sda$c) -le 41942792 ]] && add "it does not grow on a larger disk"
        [[ $(size_of "$T" /dev/sda$last) -eq 1024000 ]] || add "the recovery partition changed size: $(size_of "$T" /dev/sda$last)"
        [[ $(start_of "$T" /dev/sda$last) -ge $(( $(start_of "$T" /dev/sda$c) + $(size_of "$T" /dev/sda$c) )) ]] || add "the recovery partition is not after it"
        if [[ -n $REAL_SFDISK ]]; then
            rm -f "$SANDBOX/disk.img"
            truncate -s $((sectors * 512)) "$SANDBOX/disk.img"
            "$REAL_SFDISK" --no-reread --no-tell-kernel "$SANDBOX/disk.img" < "$T" > "$SANDBOX/sfdisk.out" 2>&1 || add "sfdisk: $(tail -2 "$SANDBOX/sfdisk.out")"
        fi
        note "deploy from the table with the gap: $label, $sectors sectors" "$why"
    done
done

# A smaller GPT disk. The deploy loads d1.mbr first, and it holds the gap: sgdisk
# refuses the disk, or the partition keeps its whole size.
if [[ -n $REAL_SFDISK && -n $REAL_SGDISK ]]; then
    small_img() { rm -f "$SANDBOX/$1"; truncate -s $(($2 * 512)) "$SANDBOX/$1"; }
    small_img source.img 104857600
    "$REAL_SFDISK" -q --no-reread --no-tell-kernel "$SANDBOX/source.img" < "$SANDBOX/min.gpt" > /dev/null 2>&1
    "$REAL_SGDISK" -b "$SANDBOX/real.mbr" "$SANDBOX/source.img" > /dev/null 2>&1
    refused=0 loaded=0 why=""
    for sectors in 90000000 85200000 85149100 85000000 60000000; do
        small_img small.img "$sectors"
        "$REAL_SGDISK" -z "$SANDBOX/small.img" > /dev/null 2>&1
        if "$REAL_SGDISK" -gl "$SANDBOX/real.mbr" "$SANDBOX/small.img" > /dev/null 2>&1; then
            loaded=$((loaded + 1))
            "$REAL_SFDISK" -d "$SANDBOX/small.img" 2>/dev/null | grep -q 'start= *42182656, size= *41942792,' || add "$sectors sectors: loaded, and the partition is not whole"
        else
            refused=$((refused + 1))
        fi
    done
    [[ $loaded -gt 0 && $refused -gt 0 ]] || add "loaded $loaded, refused $refused, so the case proves nothing"
    note "smaller GPT disk: d1.mbr with the gap is refused or whole" "$why"
else
    echo "SKIP: smaller GPT disk: no sfdisk or sgdisk on this host"
fi

# 10. A refusal on the second disk of mpa.
defaults; IMGTYPE=mpa DISKS="/dev/sda /dev/sdb" FAKE_BITLK_SDB=active
run_lib beginUpload
why=""
[[ $RC -eq 1 && $OUT == *"in partition /dev/sdb4 header. BitLocker is active"* ]] || add "exit $RC"
grep -qE '^(partclone|TABLE)' <<< "$CALLS" && add "ran: $(grep -m1 -E '^(partclone|TABLE)' <<< "$CALLS")"
[[ -z $(ls "$SANDBOX/images") ]] || add "image folder: $(ls "$SANDBOX/images" | tr '\n' ' ')"
note "mpa: a refusal on disk 2 comes before disk 1 is stored" "$why"

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
