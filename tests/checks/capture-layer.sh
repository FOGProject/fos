#!/bin/bash
#
# Assertion harness for the temporary layer of a resizable capture (ADR-0029):
# storeOnLayer(), saveLayeredTables() and closeLayer() in funcs.sh, and their
# place in beginUpload() of bin/fog.upload.
#
#   tests/checks/capture-layer.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/capture-layer.sh   # another tree
#
# A clear key BitLocker partition can only be read. So FOS shrinks it on a
# dm-snapshot whose changes stay in memory, and stores it from there. The table
# with the new size is made on a copy of the disk in the same way.
#
# What this harness locks:
#
#   1. partclone reads a device that ends at the new size. The same size is in
#      d1.minimum.partitions and d1.mbr, the recovery partition is right behind
#      it, and the names are those of the disk. Recorded as ntfs, not as fixed.
#   2. The disk is the same before and after, and no tool that writes gets the
#      disk, the partition or the BitLocker mapping. No layer stays open.
#   3. Every reason to keep the full size has its text. The capture then stores
#      the whole partition from the read-only mapping, with its size in the
#      tables.
#   4. After partclone started, a failed layer stops the capture. So does every
#      error in the table step. Nothing stays open then either.
#   5. A disk that also has an ordinary NTFS: that one is shrunk on the disk as
#      always, its table entry is put back, and the saved tables have both sizes.
#   6. A fixed partition, and one that the task did not choose, get no layer.
#   7. A layer that an earlier capture left, whole or in part, is closed before
#      anything else. Its sizes are gone.
#   8. MBR, 4096 byte sectors, a hybrid MBR, partition names and attributes.
#   9. A capture without a clear key partition or Fast Startup runs no command of
#      the layer.
#  10. With the real NTFS tools and partclone, where this host has them: the
#      image restores into the smaller partition and the volume check passes.
#  11. Fast Startup: Windows is cleaned and shrunk on the layer, with a data
#      partition in its cache too, and nothing writes to any part of the disk. A
#      shrink that fails stores the clean volume with its whole size. A user who is
#      signed in, each case that FOS cannot tell, and a volume that cannot be
#      cleaned stop the capture. A disk without Fast Startup is captured as before.
#
# Mechanism: the disk is a sparse file with a real table, and sfdisk, sgdisk and
# gdisk are the real tools behind a wrapper that maps /dev/sda to the file. The
# dmsetup, losetup and mount doubles keep files in the sandbox, print the text of
# the real tools (lvm2 2.03.31, BusyBox 1.37) and refuse a wrong order, as the
# kernel does. The doubles do not prove that the kernel does its part: that needs
# the VM run that ADR-0029 lists.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
REPO_LIB="$OVERLAY/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }
for t in sfdisk sgdisk gdisk; do
    r="$(PATH="$PATH:/usr/sbin:/sbin" command -v $t)"
    [[ -n $r ]] || { echo "SKIP: no $t on this host"; exit 0; }
    export "REAL_${t^^}=$r"
done

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
export SANDBOX
export M="$SANDBOX/mapper"
STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN" "$SANDBOX/lib"

cp "$REPO_LIB"/* "$SANDBOX/lib/" 2>/dev/null
rewrite() {
    sed -e "s#\([ \"=>]\)/tmp/#\1$SANDBOX/tmp/#g" \
        -e "s#/usr/share/fog/lib#$SANDBOX/lib#g" \
        -e "s#/dev/mapper/#$SANDBOX/mapper/#g" \
        -e "s#\"/foglayer\"#\"$SANDBOX/foglayer\"#g" \
        -e "s#/dev/loop-control#$SANDBOX/loop-control#g" \
        -e "s#/proc/meminfo#$SANDBOX/meminfo#g" \
        -e "s#/bcdstore#$SANDBOX/bcdstore#g" \
        -e "s#\([ \"]\)/ntfs\([ /]\|\$\)#\1$SANDBOX/ntfs\2#g" "$1"
}
for f in funcs.sh partition-funcs.sh; do
    rewrite "$REPO_LIB/$f" > "$SANDBOX/lib/$f"
done
rewrite "$OVERLAY/bin/fog.upload" | awk '/^beginUpload\(\) \{/,/^\}/' > "$SANDBOX/beginUpload.sh"
rewrite "$OVERLAY/bin/fog.upload" | awk 'after {print} /^beginUpload$/ {exit} /^beginUpload\(\) \{/ {f = 1} f && /^\}/ {after = 1}' > "$SANDBOX/start.sh"
grep -q movePartition "$SANDBOX/beginUpload.sh" && grep -q '^findHDDInfo$' "$SANDBOX/start.sh" || { echo "ERROR: cannot read beginUpload() from fog.upload" >&2; exit 2; }

# --- doubles -----------------------------------------------------------------
cat > "$STUBBIN/log-call" <<'STUB'
#!/bin/bash
echo "${*//$SANDBOX\//}" >> "$SANDBOX/calls"
STUB
cat > "$STUBBIN/flock" <<'STUB'
#!/bin/bash
shift
exec "$@"
STUB
# The three table tools: the real ones, on the file of the disk. sgdisk and gdisk
# read a file with 512 byte sectors only, so a 4096 byte disk gets short doubles.
cat > "$STUBBIN/sfdisk" <<'STUB'
#!/bin/bash
snap="" write=1
for a in "$@"; do
    [[ $a == *foglayer-snap ]] && snap=1
    [[ $a == -d || $a == -l ]] && write=""
done
if [[ -n $write ]]; then
    log-call "sfdisk-write ${*: -1}"
    if [[ -n $snap ]]; then
        [[ -n $FAKE_COPY_FAIL ]] && { cat > /dev/null; echo "failed to write the copy" >&2; exit 1; }
        [[ -n $FAKE_COPY_NOOP ]] && { cat > /dev/null; exit 0; }
    fi
fi
[[ -e $SANDBOX/nodump && $1 == -d ]] && { echo "sfdisk: cannot open ${*: -1}: Input/output error" >&2; exit 1; }
"$REAL_SFDISK" --sector-size "$SS" "${@/#\/dev\/sda/$SANDBOX/disk.img}" > "$SANDBOX/sfdisk.out" 2> "$SANDBOX/sfdisk.err"
rc=$?
sed "s#$SANDBOX/disk.img#/dev/sda#g; s#foglayer-snap\([0-9]\)#foglayer-snap$FAKE_SUFFIX\1#" "$SANDBOX/sfdisk.out"
cat "$SANDBOX/sfdisk.err" >&2
exit $rc
STUB
cat > "$STUBBIN/sgdisk" <<'STUB'
#!/bin/bash
if [[ $1 == -b ]]; then
    log-call "sgdisk $1 ${*: -1}"
    [[ $3 == *foglayer-snap && -n $FAKE_BACKUP_FAIL ]] && { echo "Error 28" >&2; exit 2; }
    # A backup has units of 512 bytes for every disk: 3 of them, then 128 entries
    # of 128 bytes. The number of entries is at byte 592.
    [[ $SS == 512 ]] || { truncate -s 0 "$2"; truncate -s 17920 "$2"; printf '\200' | dd of="$2" bs=1 seek=592 conv=notrunc 2>/dev/null; exit 0; }
fi
[[ $1 == -v && -n $FAKE_BAD_TABLE ]] && exit 2
[[ $SS == 512 ]] || exit 0
exec "$REAL_SGDISK" "${@/#\/dev\/sda/$SANDBOX/disk.img}"
STUB
cat > "$STUBBIN/gdisk" <<'STUB'
#!/bin/bash
[[ $SS == 512 ]] || { printf '  MBR: protective\n  GPT: present\n'; exit 0; }
exec "$REAL_GDISK" "${@/#\/dev\/sda/$SANDBOX/disk.img}" < /dev/null
STUB
cat > "$STUBBIN/lsblk" <<'STUB'
#!/bin/bash
awk '{print $1, "part"}' "$SANDBOX/parts"
STUB
# parts: <device> <filesystem or -> <sector 0 text>
cat > "$STUBBIN/blkid" <<'STUB'
#!/bin/bash
dev=${*: -1}
[[ $dev == "$M/"* ]] && { [[ -e $dev ]] && echo "ID_FS_TYPE=ntfs"; exit 0; }
awk -v d="$dev" '$1 == d {if ($2 != "-") print "ID_FS_TYPE=" $2; print "ID_PART_ENTRY_SCHEME=gpt"; print "ID_PART_ENTRY_OFFSET=2048"}' "$SANDBOX/parts"
STUB
cat > "$STUBBIN/dd" <<'STUB'
#!/bin/bash
args=()
for a in "$@"; do
    case $a in
        if=/dev/sda?) awk -v d="${a#if=}" '$1 == d {print $3}' "$SANDBOX/parts"; exit 0 ;;
        of=/dev/sda*) log-call "dd-write ${a#of=}" ;;
    esac
    args+=("${a/=\/dev\/sda/=$SANDBOX/disk.img}")
done
PATH=/usr/bin:/bin exec dd "${args[@]}"
STUB
cat > "$STUBBIN/cryptsetup" <<'STUB'
#!/bin/bash
log-call "cryptsetup $*"
case $1 in
    open)
        [[ $* == "open --type bitlk --readonly "* && ! -e $M/$6 ]] || exit 1
        cp --sparse=always "$SANDBOX/volume.img" "$M/$6"
        chmod 444 "$M/$6"
        ;;
    close)
        ls "$M" | grep -q foglayer && { echo "Device $2 is still in use." >&2; exit 5; }
        rm -f "$M/$2"
        ;;
esac
STUB
# Which partition a device shows: sda3 for /dev/sda3, for its mapping and for a
# layer over it
cat > "$STUBBIN/part-of" <<'STUB'
#!/bin/bash
case $1 in
    */foglayer-*) cat "$SANDBOX/snap.part" ;;
    *) p=${1##*/}; echo "${p#fogbitlk-}" ;;
esac
STUB
# FAKE_CACHED: the partitions whose $LogFile has version 2.0
# FAKE_HIBR:   the partitions with a hiberfil.sys that is in use
cat > "$STUBBIN/ntfscat" <<'STUB'
#!/bin/bash
log-call "ntfscat $*"
page() { printf RSTR; head -c 22 /dev/zero; printf "\\x0$2\\x00\\x0$1\\x00"; head -c 4066 /dev/zero; }
force="" inode=""
[[ $1 == -f ]] && { force=1; shift; }
[[ $1 == -i ]] && { inode=$2; shift 2; }
p=$(part-of "$1")
if [[ $inode == 2 && -n $force ]]; then
    [[ $p == "$FAKE_LOG_FAIL" ]] && { echo "ERROR: couldn't mount volume" >&2; exit 1; }
    if [[ " $FAKE_CACHED " == *" $p "* ]]; then
        # One page is enough. The other one can be cut, or empty.
        case $FAKE_PAGES in
            second) tr '\0' '\377' < /dev/zero | head -c 4096; page 2 0 ;;
            first) page 2 0; page 1 1 ;;
            *) page 2 0; page 2 0 ;;
        esac
    elif [[ $p == "$FAKE_EMPTY_LOG" ]]; then
        tr '\0' '\377' < /dev/zero | head -c 8192
    else
        page 1 1; page 1 1
    fi
    exit 0
fi
[[ $2 == hiberfil.sys && " $FAKE_HIBR " == *" $p "* ]] && { printf "${FAKE_MAGIC:-HIBR}"; head -c 8188 /dev/zero; exit 0; }
[[ $2 == hiberfil.sys && " $FAKE_CACHED " == *" $p "* ]] && [[ -n $FAKE_WAKE ]] && { head -c 8192 /dev/zero; exit 0; }
echo "ERROR: Couldn't open inode: No such file or directory" >&2
exit 1
STUB
# dmsetup: a device is a file in $M. The snapshot is a copy that can be written.
cat > "$STUBBIN/dmsetup" <<'STUB'
#!/bin/bash
log-call "dmsetup $*"
case $1 in
    targets)
        printf 'verity           v1.10.0\n%s\nlinear           v1.4.0\n' "${FAKE_NO_SNAPSHOT:-snapshot         v1.16.0}"
        [[ -n $FAKE_NO_SNAPSHOT ]] && echo "snapshot-origin  v1.9.0"
        ;;
    create)
        read -r start sectors target dev rest
        log-call "table $2 $start $sectors $target $dev $rest"
        [[ $2 == *"${FAKE_DM_FAIL:-none}" ]] && { echo "device-mapper: reload ioctl on $2 failed: Invalid argument" >&2; exit 1; }
        [[ $target == snapshot && $FAKE_TABLE_LAYER_FAIL && $dev == */foglayer-origin ]] && exit 1
        [[ -e $M/$2 ]] && exit 1
        src=${dev/#\/dev\/sda/$SANDBOX/disk.img}
        [[ -e $src ]] || exit 1
        if [[ $target == snapshot ]]; then
            [[ $rest == "/dev/loop0 N 8" && -s $SANDBOX/loop ]] || exit 1
            cp --sparse=always "$src" "$M/$2"
            chmod 644 "$M/$2"
            [[ $dev == */foglayer-origin ]] || part-of "$dev" > "$SANDBOX/snap.part"
            [[ $(cat "$SANDBOX/snap.part") == sda ]] && echo table > "$SANDBOX/snap.kind" || echo volume > "$SANDBOX/snap.kind"
            rm -f "$SANDBOX/snap.clean"
        else
            [[ $2 == foglayer-origin ]] && echo "${dev##*/}" > "$SANDBOX/snap.part"
            [[ $4 == --readonly ]] || exit 1
            cp --sparse=always "$src" "$M/$2"
            truncate -s $((sectors * 512)) "$M/$2"
            chmod 444 "$M/$2"
        fi
        [[ -n $FAKE_NO_NODE ]] && mv "$M/$2" "$SANDBOX/nodeless.$2"
        exit 0
        ;;
    mknodes) mv "$SANDBOX/nodeless.$2" "$M/$2" 2>/dev/null; exit 0 ;;
    status)
        [[ -e $M/$2 ]] || { echo "Device does not exist." >&2; echo "Command failed." >&2; exit 1; }
        sectors=$(( $(stat -c %s "$M/$2") / 512 ))
        n=$(( $(cat "$SANDBOX/status.$(cat "$SANDBOX/snap.kind")" 2>/dev/null) + 1 ))
        echo $n > "$SANDBOX/status.$(cat "$SANDBOX/snap.kind")"
        if [[ "$(cat "$SANDBOX/snap.kind")$n" == "$FAKE_INVALID" ]]; then
            echo "0 $sectors snapshot Invalid"
        else
            echo "0 $sectors snapshot 21504/$(( $(stat -c %s "$(cat "$SANDBOX/loop")") / 512 )) 96"
        fi
        ;;
    ls)
        [[ -z $(ls "$M") ]] && { echo "No devices found"; exit 0; }
        for f in $(ls "$M"); do printf '%s\t(253:0)\n' "$f"; done
        ;;
    remove)
        name=${*: -1}
        [[ $name == foglayer-snap && -e $M/foglayer-cut || $name == foglayer-origin && -e $M/foglayer-snap || $FAKE_BUSY == @(1|"$name") ]] && { echo "device-mapper: remove ioctl on $name failed: Device or resource busy" >&2; exit 1; }
        rm -f "$M/$name"
        ;;
esac
STUB
cat > "$STUBBIN/losetup" <<'STUB'
#!/bin/bash
log-call "losetup $*"
case $1 in
    -f) echo /dev/loop0 ;;
    -a) echo "/dev/loop7: 0 /other/file"; [[ -s $SANDBOX/loop ]] && echo "/dev/loop0: 0 $(cat "$SANDBOX/loop")"; exit 0 ;;
    -d) [[ $2 == /dev/loop0 && ! -e $M/foglayer-snap ]] || exit 1; rm -f "$SANDBOX/loop" ;;
    *) [[ $1 == /dev/loop0 && -f $2 ]] || exit 1; echo "$2" > "$SANDBOX/loop" ;;
esac
STUB
cat > "$STUBBIN/mount" <<'STUB'
#!/bin/bash
log-call "mount $*"
[[ -n $FAKE_TMPFS_FAIL ]] && { echo "mount: mounting tmpfs failed: Invalid argument" >&2; exit 1; }
: > "${*: -1}/.mounted"
STUB
cat > "$STUBBIN/mountpoint" <<'STUB'
#!/bin/bash
[[ -e ${*: -1}/.mounted ]]
STUB
cat > "$STUBBIN/umount" <<'STUB'
#!/bin/bash
for d in "$@"; do
    case $d in
        */foglayer) [[ -s $SANDBOX/loop ]] && exit 1; rm -rf "$d"/.mounted "$d"/* ;;
        */ntfs) [[ -e $SANDBOX/mounted ]] && { log-call "umount ntfs"; PATH=/usr/bin:/bin rm -rf "$SANDBOX/mounted" "$d"/*; } ;;
    esac
done
exit 0
STUB
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
f=${2/#\/dev\/sda/$SANDBOX/disk.img}
case $1 in
    --getsz) echo $(( $(stat -c %s "$f") / 512 )) ;;
    --getsize64) stat -c %s "$f" ;;
    --getss) echo "$SS" ;;
    --getpbsz) echo 4096 ;;
    --flushbufs) log-call "$*"; [[ -e $f ]] ;;
    --rereadpt) log-call "$*"; [[ -z $(ls "$M") ]] ;;
esac
STUB
# The NTFS tools. ntfsresize counts "ki" as 1024, as the real one does.
cat > "$STUBBIN/ntfsresize" <<'STUB'
#!/bin/bash
log-call "ntfsresize $*"
case $1 in
    -fivP)
        [[ $2 == "$M/"* && $FAKE_CHECK_FAIL == full ]] && { echo "Current volume size: 21474836480 bytes (21475 MB)"; echo "ERROR: Volume is full. To shrink it, delete unused files."; exit 1; }
        [[ $2 == "$M/"* && -n $FAKE_CHECK_FAIL ]] && { echo "ERROR: Volume is corrupt. You should run chkdsk." ; exit 1; }
        echo "Current volume size: 21474836480 bytes (21475 MB)"
        echo "You might resize at 5368710001 bytes or 5369 MB (freeing 16106 MB)."
        exit 0
        ;;
    -fns)
        echo "New volume size    : 5893001216 bytes (5894 MB)"
        [[ $3 == "$M/"* ]] && case $FAKE_DRY in
            big) echo "ERROR: New size can't be bigger than the device size."; exit 1 ;;
            badclust) echo "ERROR: Could not adjust the bad sector list"; exit 1 ;;
            fail) echo "ERROR: Cluster accounting failed"; exit 1 ;;
            same) echo "Nothing to do: NTFS volume size is already OK."; exit 0 ;;
        esac
        echo "Needed relocations : 8129 (${FAKE_RELOC:-34} MB)"
        echo "The read-only test run ended successfully."
        exit 0
        ;;
    -fs)
        [[ $3 == "$M/"* ]] || exit 0
        [[ -w $3 && $2 == *ki ]] || exit 1
        [[ -n $FAKE_SHRINK_FAIL ]] && { echo "ERROR(5): write failed: Input/output error"; exit 1; }
        printf 'SHRUNK %s' "$2" | dd of="$3" conv=notrunc status=none
        ;;
esac
exit 0
STUB
cat > "$STUBBIN/ntfs-3g.probe" <<'STUB'
#!/bin/bash
log-call "ntfs-3g.probe $*"
[[ $1 == --readwrite && -w $2 ]] || exit 11
[[ " $FAKE_CACHED " == *" $(part-of "$2") "* && ! -e $SANDBOX/snap.clean ]] && { echo "Windows is hibernated, refused to mount."; exit 14; }
exit "${FAKE_PROBE:-0}"
STUB
# FAKE_SESSION: what the read-only mount of the hibernated Windows shows
cat > "$STUBBIN/ntfs-3g" <<'STUB'
#!/bin/bash
log-call "ntfs-3g $*"
p=$(part-of "$3")
if [[ $2 == ro ]]; then
    [[ $FAKE_SESSION == nomount ]] && { echo "Failed to mount" >&2; exit 12; }
    : > "$SANDBOX/mounted"
    hive() { mkdir -p "$1"; { printf 'regf'; printf "\\x$2\\x00\\x00\\x00\\x$3\\x00\\x00\\x00"; head -c 500 /dev/zero; } > "$1/${4:-NTUSER.DAT}"; }
    # Header length 0x4F0. 0x815 at 0x47C after Fast Startup, 0x814 after a
    # hibernation (as measured)
    flag='\x15'; [[ $FAKE_SESSION == signedin ]] && flag='\x14'
    { printf "${FAKE_MAGIC:-HIBR}"; head -c 8 /dev/zero; printf '\xf0\x04\0\0'; head -c 1132 /dev/zero; printf "$flag\\x08"; head -c 2946 /dev/zero; } > "$4/hiberfil.sys"
    [[ $FAKE_SESSION == nohives ]] && { mkdir -p "$4/Users/Public"; exit 0; }
    hive "$4/Users/Default" 05 05
    hive "$4/Users/lab" 91 91 ntuser.dat
    # Not under Users: always open
    hive "$4/Windows/ServiceProfiles/LocalService" 09 08
    ln -s "$4/Windows/ServiceProfiles/LocalService" "$4/Users/All Users"
    case $FAKE_SESSION in
        openhive) hive "$4/Users/other user" 90 8f ;;
        badhive) echo short > "$4/Users/lab/ntuser.dat" ;;
        noread) chmod 000 "$4/Users/lab/ntuser.dat" ;;
    esac
    exit 0
fi
[[ $3 == "$M/"* && -n $FAKE_MOUNT_FAIL ]] && { echo "Failed to mount" >&2; exit 14; }
if [[ " $FAKE_CACHED " == *" $p "* && ! ( $3 == "$M/"* && -e $SANDBOX/snap.clean ) ]]; then
    echo "Metadata kept in Windows cache, refused to mount." >&2
    exit 14
fi
[[ $4 == */ntfs ]] && : > "$SANDBOX/mounted"
[[ $3 == "$M/"* ]] && echo x > "$4/pagefile.sys"
# remove_hiberfile deletes it
[[ $3 == "$M/"* && -n $FAKE_HIBER_STAYS ]] && echo x > "$4/hiberfil.sys"
exit 0
STUB
cat > "$STUBBIN/rm" <<'STUB'
#!/bin/bash
[[ ${*: -1} == */ntfs/pagefile.sys ]] && log-call "rm pagefile.sys"
[[ ${*: -1} == */ntfs/hiberfil.sys && -n $FAKE_HIBER_STAYS ]] && exit 1
PATH=/usr/bin:/bin exec rm "$@"
STUB
# The first run on a hibernated Windows empties the journal and exits 1
cat > "$STUBBIN/ntfsfix" <<'STUB'
#!/bin/bash
log-call "ntfsfix $*"
dev=${*: -1}
if [[ $dev == "$M/"* && " $FAKE_CACHED " == *" $(part-of "$dev") "* && ! -e $SANDBOX/snap.clean ]]; then
    echo "Going to empty the journal (\$LogFile)... OK"
    [[ -n $FAKE_EMPTY_FAIL ]] || : > "$SANDBOX/snap.clean"
    [[ " $FAKE_HIBR " == *" $(part-of "$dev") "* ]] && { echo "Remount failed: Operation not permitted"; exit 1; }
    exit 0
fi
[[ $3 == "$M/"* && -n $FAKE_FIX_FAIL ]] && exit 1
exit 0
STUB
# FAKE_JOURNAL: the ext4 partition was not shut down cleanly
cat > "$STUBBIN/dumpe2fs" <<'STUB'
#!/bin/bash
echo "Filesystem features:      has_journal ext_attr ${FAKE_JOURNAL:+needs_recovery }extent"
STUB
for t in e2fsck resize2fs; do
    printf '#!/bin/bash\nlog-call "%s-write $*"\nexit 0\n' "$t" > "$STUBBIN/$t"
done
for t in ntfs imager fat extfs; do
    cat > "$STUBBIN/partclone.$t" <<'STUB'
#!/bin/bash
src="" prev=""
for a in "$@"; do [[ $prev == -cs ]] && src=$a; prev=$a; done
size=""
[[ -e $src ]] && size=" $(stat -c %s "$src") $(head -c 6 "$src" | tr -d '\0')"
log-call "${0##*/} $src$size"
# From here on sfdisk cannot read the disk
[[ -n $FAKE_DUMP_FAIL && ( $src == /dev/sda4 || -n $FAKE_PARTCLONE_FAIL ) ]] && : > "$SANDBOX/nodump"
[[ $src == "$M/"* && -n $FAKE_PARTCLONE_FAIL ]] && exit 1
exit 0
STUB
done
cat > "$STUBBIN/parted" <<'STUB'
#!/bin/bash
echo " 1      1049kB  106MB   105MB   fat32  EFI   boot, esp"
echo " 2      106MB   123MB   16.8MB         MSR   msftres"
[[ -n $FAKE_HIDDEN ]] && echo " 3      123MB  32GB   32GB  ntfs  Data  hidden"
echo " ${RECOVERY:-4}      44.0GB  44.6GB  524MB  ntfs  Recovery  hidden"
exit 0
STUB
for t in fdisk fixparts reged; do
    printf '#!/bin/bash\nlog-call "%s-write $*"\nexit 0\n' "$t" > "$STUBBIN/$t"
done
for t in udevadm usleep; do
    printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/$t"
done
chmod +x "$STUBBIN"/*

# --- cases -------------------------------------------------------------------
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

BASIC=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7
RECO=DE94BBA4-06D1-4D40-A16A-BFD50179D6AC
# (5368710001 + 500 MiB) / 1024, rounded up to 4096 bytes
NEWBYTES=5893001216
FAKES="NO_SNAPSHOT DM_FAIL TABLE_LAYER_FAIL NO_NODE INVALID BUSY TMPFS_FAIL CHECK_FAIL DRY RELOC SHRINK_FAIL PROBE MOUNT_FAIL FIX_FAIL PARTCLONE_FAIL HIDDEN COPY_FAIL COPY_NOOP BACKUP_FAIL SUFFIX CACHED HIBR MAGIC WAKE PAGES EMPTY_LOG LOG_FAIL SESSION HIBER_STAYS EMPTY_FAIL JOURNAL BAD_TABLE DUMP_FAIL"
export SS RECOVERY
defaults() {
    local f
    for f in $FAKES; do export "FAKE_$f="; done
    SS=512 LABEL=gpt DATA="" RECOVERY=4 SIG3="xx-FVE-FS-xx" MEM=8000000 LOOPCTL=1 PRE=":" STALE="" HYBRID="" SECOND="" KEYBOARD=""
}
# The disk: EFI, MSR, C: (partition 3), with DATA=1 an ordinary NTFS, recovery.
make_disk() {
    local u=$((SS / 512)) p4=63154176 p5=$((63154176 + 20971520))
    rm -f "$SANDBOX/disk.img" "$SANDBOX/volume.img"
    truncate -s $((104857600 * 512)) "$SANDBOX/disk.img"
    truncate -s $((62914560 * 512)) "$SANDBOX/volume.img"
    printf ORIGIN | dd of="$SANDBOX/volume.img" conv=notrunc status=none
    # The partitions themselves, for a layer that is not over a mapping
    rm -f "$SANDBOX"/disk.img?
    cp --sparse=always "$SANDBOX/volume.img" "$SANDBOX/disk.img3"
    head -c 512 "$SANDBOX/volume.img" | tee "$SANDBOX/disk.img4" > "$SANDBOX/disk.img5"
    truncate -s $((1024000 * 512)) "$SANDBOX/disk.img4" "$SANDBOX/disk.img5"
    [[ -n $DATA ]] && truncate -s $((20971520 * 512)) "$SANDBOX/disk.img4"
    chmod 444 "$SANDBOX"/disk.img?
    {
        if [[ $LABEL == dos ]]; then
            printf 'label: dos\nlabel-id: 0x12345678\nunit: sectors\n\n'
            echo "start=2048, size=204800, type=c, bootable"
            echo "start=206848, size=32768, type=7"
            echo "start=239616, size=62914560, type=7"
            echo "start=$p4, size=1024000, type=27"
        else
            printf 'label: gpt\nlabel-id: 11111111-2222-3333-4444-555555555555\nunit: sectors\n\n'
            echo "start=$((2048 / u)), size=$((204800 / u)), type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, uuid=00000000-0000-0000-0000-000000000001, name=\"EFI system partition\", attrs=\"GUID:63\""
            echo "start=$((206848 / u)), size=$((32768 / u)), type=E3C9E316-0B5C-4DB8-817D-F92DF00215AE, uuid=00000000-0000-0000-0000-000000000002"
            echo "start=$((239616 / u)), size=$((62914560 / u)), type=$BASIC, uuid=00000000-0000-0000-0000-000000000003, name=\"Basic, data : 1\""
            if [[ -n $DATA ]]; then
                echo "start=$((p4 / u)), size=$((20971520 / u)), type=$BASIC, uuid=00000000-0000-0000-0000-000000000004"
                p4=$p5
            fi
            echo "start=$((p4 / u)), size=$((1024000 / u)), type=$RECO, uuid=00000000-0000-0000-0000-000000000005, attrs=\"RequiredPartition GUID:63\""
        fi
    } | "$REAL_SFDISK" -q --sector-size "$SS" "$SANDBOX/disk.img" > /dev/null
    [[ -n $HYBRID ]] && "$REAL_SGDISK" --hybrid=1:3 "$SANDBOX/disk.img" > /dev/null
    {
        echo "/dev/sda1 vfat -"
        echo "/dev/sda2 - -"
        echo "/dev/sda3 $([[ $SIG3 == NTFS ]] && echo ntfs || echo BitLocker) $SIG3"
        [[ $DATA == ext4 ]] && echo "/dev/sda4 ext4 -" || echo "/dev/sda4 ntfs NTFS"
        [[ -n $DATA ]] && echo "/dev/sda5 ntfs NTFS"
    } > "$SANDBOX/parts"
}
# Both ends of the disk, where the tables are
ends() { { head -c 1048576 "$SANDBOX/disk.img"; tail -c 1048576 "$SANDBOX/disk.img"; } | sha256sum; }
# run_case [function] -- beginUpload() on a new disk. Leaves the output in $OUT,
# the status in $RC and the call log in $CALLS.
# With SECOND=1 it is the next capture on the same disk, without a restart.
run_case() {
    [[ -n $SECOND ]] || rm -rf "$M" "$SANDBOX"/{images,tmp,ntfs,bcdstore,foglayer,loop,mounted} "$SANDBOX"/{status,nodeless}.*
    mkdir -p "$M" "$SANDBOX"/{images,tmp,ntfs,bcdstore}
    : > "$SANDBOX/calls"
    rm -f "$SANDBOX/loop-control" "$SANDBOX/nodump"
    [[ -n $LOOPCTL ]] && : > "$SANDBOX/loop-control"
    printf 'MemTotal:       %s kB\nMemFree:        1000 kB\nMemAvailable:   %s kB\n' $((MEM + 500000)) "$MEM" > "$SANDBOX/meminfo"
    if [[ -z $SECOND ]]; then
        make_disk
        "$REAL_SFDISK" --sector-size "$SS" -d "$SANDBOX/disk.img" 2>/dev/null | sed "s#$SANDBOX/disk.img#/dev/sda#g" > "$SANDBOX/table.orig"
        BEFORE="$(ends)"
    fi
    eval "$STALE"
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
        contentUpReportError() { :; }
        captureSpaceLine() { :; }
        getHardDisk() { :; }
        diskHealthCheck() { :; }
        type=up hd=/dev/sda disks=/dev/sda osid=9 ignorepg=1 percent=5
        determineOS "$osid" >/dev/null
        imgPartitionType=all imgType=n layermax=""
        imagePath="$SANDBOX/images"
        eval "$PRE"
        "${1:-beginUpload}" < "${KEYBOARD:-/dev/null}"
    )"
    RC=$?
    CALLS="$(cat "$SANDBOX/calls")"
    IMG="$SANDBOX/images"
}
# start_of / size_of <file> <number>, in sectors of 512 bytes
start_of() { echo $(( $(sed -nE "s#^[^ ]*[^0-9]$2 : start= *([0-9]+),.*#\1#p" "$1") * SS / 512 )); }
size_of() { echo $(( $(sed -nE "s#^[^ ]*[^0-9]$2 : .*size= *([0-9]+),.*#\1#p" "$1") * SS / 512 )); }
MIN="$SANDBOX/images/d1.minimum.partitions"
# Checks for every end of a capture: the disk is as before and nothing is open.
clean_end() {
    [[ $(ends) == "$BEFORE" ]] || add "the disk changed"
    [[ -z $(ls "$M") ]] || add "open: $(ls "$M" | tr '\n' ' ')"
    [[ ! -e $SANDBOX/foglayer && ! -e $SANDBOX/loop ]] || add "the layer file is still there"
}
# A writing tool with the disk, the partition or the mapping as its argument
no_writes() {
    local w
    w=$(grep -E '^(sfdisk-write|fdisk-write|fixparts-write|dd-write) /dev/sda|^(ntfs-3g|ntfsresize|ntfsfix|ntfs-3g.probe) .*(/dev/sda3|fogbitlk)' <<< "$CALLS")
    [[ -z $w ]] || add "writes: $(tr '\n' ';' <<< "$w")"
}
# The tables of an image with C: at $NEWBYTES
small_tables() {
    [[ $(size_of "$MIN" 3) -eq $((NEWBYTES / 512)) ]] || add "size of partition 3: $(size_of "$MIN" 3)"
    [[ $(start_of "$MIN" 3) -eq 239616 ]] || add "start of partition 3: $(start_of "$MIN" 3)"
    grep -q '^device: /dev/sda$' "$MIN" || add "$(grep '^device' "$MIN")"
    [[ $(awk '/start=/ {printf "%s ", $1}' "$MIN") == "$(awk '/start=/ {printf "%s ", $1}' "$SANDBOX/table.orig")" ]] || add "names: $(awk '/start=/ {printf "%s ", $1}' "$MIN")"
    # Only starts and sizes differ from the table of the disk
    cmp -s <(sed -E 's/(start|size)= *[0-9]+//g' "$MIN") <(sed -E 's/(start|size)= *[0-9]+//g' "$SANDBOX/table.orig") || add "other parts of the table differ"
}
# full_size -- C: is stored whole, from the read-only mapping
full_size() {
    grep -qx "partclone.ntfs mapper/fogbitlk-sda3 $((62914560 * 512)) ORIGIN" <<< "$CALLS" || add "partclone read: $(grep '^partclone.ntfs' <<< "$CALLS" | head -1)"
    [[ $(grep -c '^partclone.ntfs mapper' <<< "$CALLS") -eq 1 ]] || add "stored more than once"
    [[ $(size_of "$MIN" 3) -eq 62914560 ]] || add "size of partition 3: $(size_of "$MIN" 3)"
}

# capture-facts.sh sources this file for the rig above
[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0

# 1 and 2. The whole path.
for suffix in "" -part; do
    defaults; FAKE_SUFFIX=$suffix
    run_case
    why=""
    [[ $RC -eq 0 ]] || add "exit $RC: $(grep -v '^$' <<< "$OUT" | tail -5)"
    [[ $OUT == *" * /dev/sda3 is shrunk on a temporary layer in memory. The disk is not changed."* ]] || add "no text"
    [[ $OUT == *"keeps its size"* ]] && add "said that it keeps its size"
    [[ $(grep '^partclone.ntfs mapper' <<< "$CALLS") == "partclone.ntfs mapper/foglayer-cut $NEWBYTES SHRUNK" ]] || add "partclone read: $(grep '^partclone' <<< "$CALLS" | tr '\n' ';')"
    [[ -e $IMG/d1p3.img && -e $IMG/d1p4.img ]] || add "an image file is missing"
    small_tables
    [[ $(start_of "$MIN" 4) -le $((239616 + NEWBYTES / 512 + 2048)) && $(start_of "$MIN" 4) -ge $((239616 + NEWBYTES / 512)) ]] || add "partition 4 starts at $(start_of "$MIN" 4)"
    no_writes
    clean_end
    note "GPT${suffix:+, names with $suffix}: shrunk on the layer, stored at its new size, disk unchanged" "$why"
done
why=""
grep -qx '/dev/sda3 ntfs' "$IMG/d1.original.fstypes" || add "fstypes: $(tr '\n' '|' < "$IMG/d1.original.fstypes")"
[[ $(cat "$IMG/d1.fixed_size_partitions") == 1:2:4 ]] || add "fixed: $(cat "$IMG/d1.fixed_size_partitions")"
cmp -s "$IMG/d1.partitions" "$SANDBOX/table.orig" || add "d1.partitions is not the original table"
note "... recorded as ntfs and not as fixed, with the original table" "$why"
why=""
order="$(grep -nE 'ntfs-3g.probe|rm pagefile|umount ntfs|ntfsresize -fs|ntfsfix.*snap|flushbufs|foglayer-cut .*--readonly|partclone.ntfs mapper' <<< "$CALLS" | sed 's/^[0-9]*://; s/ .*//' | tr '\n' ' ')"
[[ $order == "ntfs-3g.probe rm umount --flushbufs ntfsresize ntfsfix --flushbufs dmsetup partclone.ntfs --flushbufs "* ]] || add "order: $order"
grep -q "ntfsresize -fs $((NEWBYTES / 1024))ki mapper/foglayer-snap" <<< "$CALLS" || add "resize: $(grep 'resize -fs' <<< "$CALLS")"
grep -q "^table foglayer-snap 0 62914560 snapshot mapper/fogbitlk-sda3 /dev/loop0 N 8" <<< "$CALLS" || add "table: $(grep '^table' <<< "$CALLS")"
grep -q "^table foglayer-origin 0 104857600 linear /dev/sda 0" <<< "$CALLS" || add "the copy of the disk is not over a read-only device"
# 8000000 kB are 7812 MiB, 1 GiB stays free
grep -q "^mount -t tmpfs -o size=6804m,mode=700 tmpfs foglayer" <<< "$CALLS" || add "$(grep '^mount' <<< "$CALLS")"
note "... with the steps in the right order" "$why"

# d1.mbr is what the deploy loads first.
why=""
small="$SANDBOX/small.img"
rm -f "$small"; truncate -s $((16777216 * 512)) "$small"
"$REAL_SGDISK" -gl "$IMG/d1.mbr" "$small" > "$SANDBOX/out" 2>&1 || add "sgdisk -gl: $(tail -3 "$SANDBOX/out")"
"$REAL_SFDISK" -d "$small" 2>/dev/null > "$SANDBOX/small.table"
for p in 1 2 3 4; do
    [[ "$(start_of "$SANDBOX/small.table" $p) $(size_of "$SANDBOX/small.table" $p)" == "$(start_of "$MIN" $p) $(size_of "$MIN" $p)" ]] || add "partition $p differs between d1.mbr and d1.minimum.partitions"
done
note "d1.mbr loads on an 8 GiB disk (the source has 50 GiB) and has the same table" "$why"
fill() {
    truncate -s $((16777216 * 512)) "$SANDBOX/disk.img"
    disk=/dev/sda
    processSfdisk "$SANDBOX/keep/d1.minimum.partitions" filldisk /dev/sda 16777216 1:2:4 "$SANDBOX/keep/d1.partitions"
}
rm -rf "$SANDBOX/keep"; cp -r "$IMG" "$SANDBOX/keep"
defaults
run_case fill
echo "$OUT" > "$SANDBOX/filled"
why=""
[[ $OUT != *ERROR* ]] || add "$(grep ERROR <<< "$OUT")"
[[ $(size_of "$SANDBOX/filled" 3) -ge $((NEWBYTES / 512)) ]] || add "partition 3 is smaller than its volume: $(size_of "$SANDBOX/filled" 3)"
[[ $(size_of "$SANDBOX/filled" 4) -eq 1024000 && $(start_of "$SANDBOX/filled" 4) -ge $((239616 + $(size_of "$SANDBOX/filled" 3))) ]] || add "partition 4: $(start_of "$SANDBOX/filled" 4)+$(size_of "$SANDBOX/filled" 4)"
"$REAL_SFDISK" -q "$small" < "$SANDBOX/filled" > "$SANDBOX/out" 2>&1 || add "sfdisk: $(tail -2 "$SANDBOX/out")"
note "a deploy fills the 8 GiB disk from these files" "$why"

defaults; FAKE_DRY=same
run_case
why=""
grep -q "ntfsresize -fs .*foglayer" <<< "$CALLS" && add "resized a volume that has the size already"
grep -q "^partclone.ntfs mapper/foglayer-cut $NEWBYTES " <<< "$CALLS" || add "not stored at that size"
[[ $RC -eq 0 ]] || add "exit $RC"
small_tables; clean_end
note "a volume that has the size already is only cut" "$why"
defaults; FAKE_NO_NODE=1
run_case
why=""
[[ $RC -eq 0 && $OUT == *"is shrunk on a temporary layer"* ]] || add "exit $RC"
clean_end
note "a device node that dmsetup did not make is made with mknodes" "$why"
defaults; PRE='ignorepg=0'
run_case
why=""
grep -q '^ntfs-3g .*foglayer' <<< "$CALLS" && add "mounted"
[[ $RC -eq 0 && $OUT == *"is shrunk on a temporary layer"* ]] || add "exit $RC"
clean_end
note "ignorepg=0: the page file stays, so the volume is not mounted" "$why"

# 3. The reasons to keep the full size.
keeps() {
    run_case
    why=""
    [[ $RC -eq 0 ]] || add "exit $RC: $(grep -v '^$' <<< "$OUT" | tail -5)"
    [[ $OUT == *" * /dev/sda3 keeps its size in this capture: $1."* ]] || add "text: $(grep 'keeps its size' <<< "$OUT")"
    [[ $OUT == *"is shrunk on"* ]] && add "said that it is shrunk"
    full_size
    no_writes
    clean_end
    note "full size: ${2:-$1}" "$why"
}
defaults; FAKE_NO_SNAPSHOT="crypt            v1.28.0"; keeps "this FOS kernel has no layer support" "no snapshot target, only snapshot-origin"
defaults; LOOPCTL=""; keeps "this FOS kernel has no layer support" "no loop devices"
defaults; MEM=1300000; keeps "not enough memory for a temporary layer (256 MiB needed, 245 MiB free)" "245 MiB for the layer"
defaults; MEM=700000; keeps "not enough memory for a temporary layer (256 MiB needed, 0 MiB free)" "less than 1 GiB of memory"
defaults; PRE='layermax=100'; keeps "not enough memory for a temporary layer (256 MiB needed, 100 MiB free)" "layermax=100"
# 10.5 MiB used, (34 MB + 64 MiB) * 1.1 = 107 MiB
defaults; FAKE_RELOC=300 PRE='layermax=300'; keeps "not enough memory for a temporary layer (396 MiB needed, 300 MiB free)" "the relocations do not fit"
defaults; FAKE_TMPFS_FAIL=1; keeps "the temporary layer could not be made" "no tmpfs"
defaults; FAKE_DM_FAIL=foglayer-cut; keeps "the temporary layer could not be made" "the cut device cannot be made"
defaults; FAKE_PROBE=15; keeps "Windows did not shut it down cleanly, or it has errors" "the volume has a journal to replay"
why=""
grep -qE '^(ntfs-3g|ntfsresize|ntfsfix) .*foglayer' <<< "$CALLS" && add "went on after the probe"
note "... and nothing else touched the volume" "$why"
defaults; FAKE_MOUNT_FAIL=1; keeps "it could not be mounted"
defaults; FAKE_CHECK_FAIL=1; keeps "the volume check failed"
defaults; FAKE_DRY=big; keeps "it cannot get smaller"
defaults; FAKE_DRY=badclust; keeps "it cannot get smaller" "a volume whose bad sector list cannot shrink"
defaults; FAKE_DRY=fail; keeps "the shrink failed" "the dry run fails"
defaults; FAKE_SHRINK_FAIL=1; keeps "the shrink failed" "the shrink fails"
defaults; FAKE_FIX_FAIL=1; keeps "the shrink failed" "ntfsfix fails"
defaults; FAKE_INVALID=volume1; keeps "the shrink failed" "the layer is full after the page file is gone"
defaults; FAKE_INVALID=volume2; keeps "the shrink failed" "the layer is full after the shrink"
defaults; PRE='layermax=junk'
run_case
why=""
[[ $RC -eq 0 && $OUT == *"is shrunk on"* ]] || add "exit $RC"
note "a layermax that is no number is ignored" "$why"

# 6. No layer for these.
no_layer() { grep -qE '^(mount|losetup|table)' <<< "$CALLS" && add "made a layer: $(grep -m1 -E '^(mount|losetup|table)' <<< "$CALLS")"; }
defaults; FAKE_HIDDEN=1; keeps "it is a fixed size partition"
why=""; no_layer; note "... without a layer" "$why"
defaults; PRE='imgPartitionType=1'
run_case
why=""
[[ $RC -eq 0 && $OUT == *"/dev/sda3 keeps its size in this capture: it is not part of this capture."* ]] || add "exit $RC: $(grep 'keeps its size' <<< "$OUT")"
[[ $(grep -c '^partclone' <<< "$CALLS") -eq 1 && $(size_of "$MIN" 3) -eq 62914560 ]] || add "stored: $(grep '^partclone' <<< "$CALLS")"
no_layer; no_writes; clean_end
note "another partition is chosen: no layer, C: keeps its size" "$why"
defaults; PRE='imgPartitionType=3'
run_case
why=""
[[ $RC -eq 0 && $(grep '^partclone' <<< "$CALLS") == "partclone.ntfs mapper/foglayer-cut $NEWBYTES SHRUNK" ]] || add "exit $RC, stored: $(grep '^partclone' <<< "$CALLS")"
small_tables; no_writes; clean_end
note "only C: is chosen: it is stored from the layer, with its tables" "$why"

# 4. Errors that stop the capture.
stops() {
    run_case "$3"
    why=""
    [[ $RC -eq 1 && $OUT == *"An error has been detected"* && $OUT == *"$1"* ]] || add "exit $RC: $(grep -A1 'Init Version' <<< "$OUT" | tail -1)"
    [[ $(grep -c 'An error has been detected' <<< "$OUT") -eq 1 ]] || add "more than one error"
    no_writes
    clean_end
    note "stops: $2" "$why"
}
defaults; FAKE_PARTCLONE_FAIL=1; stops "Failed to complete capture" "partclone fails"
defaults; FAKE_INVALID=volume3; stops "The temporary layer of /dev/sda3 failed while the partition was stored" "the layer is full while partclone runs"
defaults; PRE='uploadFormat() { : > "$2.000"; [[ $2 == *d1p3* ]] && { ( exit 7 ) & formatPID=$!; } || formatPID=""; }'; stops "Exit code: 7" "the upload of the partition fails"
defaults; PRE='uploadFormat() { : > "$2.000"; formatPID=""; [[ $2 == *d1p4* ]] && handleError "later error"; }'; stops "later error" "an error after the partition is stored"
defaults; FAKE_TABLE_LAYER_FAIL=1; stops "Could not make a temporary copy of the partition table" "no layer for the table"
defaults; FAKE_COPY_FAIL=1; stops "sfdisk could not write the smaller partition table" "sfdisk fails on the copy"
defaults; FAKE_COPY_NOOP=1; stops "does not have the smaller partition table" "sfdisk writes nothing and exits 0"
defaults; FAKE_INVALID=table1; stops "The temporary copy of the partition table failed" "the layer of the table is full"
defaults; FAKE_BACKUP_FAIL=1; stops "Error trying to save GPT partition tables" "sgdisk cannot save the table"
defaults; PRE='eval "$(declare -f processSfdisk | sed "1s/processSfdisk/realProcess/")"; processSfdisk() { [[ $2 == resize ]] && echo "ERROR: new extent overlaps"; realProcess "$@"; }'; stops "Could not give /dev/sda3 its new size" "the new size is refused"
defaults; FAKE_BUSY=1
run_case
why=""
[[ $RC -eq 1 && $OUT == *"Could not close the temporary layer of /dev/sda3"*"Device or resource busy"* ]] || add "exit $RC"
[[ $(grep -c 'An error has been detected' <<< "$OUT") -eq 1 ]] || add "more than one error"
grep -q '^--rereadpt' <<< "$(sed -n '/foglayer/,$p' <<< "$CALLS")" && add "went on"
note "stops: a layer that does not close" "$why"
# Only one device stays: it is not forgotten, and the next capture closes it.
start_upload() { . "$SANDBOX/start.sh"; }
for busy in foglayer-origin foglayer-cut 1; do
    defaults; FAKE_BUSY=$busy
    run_case start_upload
    why=""
    want="Could not close the temporary layer of /dev/sda3"
    [[ $busy == foglayer-origin ]] && want="Could not close the temporary copy of the partition table"
    [[ $RC -eq 1 && $OUT == *"$want"*"Device or resource busy"* ]] || add "exit $RC: $(grep -A1 'Init Version' <<< "$OUT" | tail -1)"
    [[ -d $SANDBOX/foglayer && -n $(ls "$M") ]] || add "the folder is gone, or no device is open: $(ls "$M" | tr '\n' ' ')"
    [[ $busy == foglayer-origin && $(ls "$M") != foglayer-origin ]] && add "open: $(ls "$M" | tr '\n' ' ')"
    FAKE_BUSY="" SECOND=1
    run_case start_upload
    [[ $RC -eq 0 && $OUT == *"/dev/sda3 is shrunk on a temporary layer"* ]] || add "second capture: exit $RC: $(grep -A1 'Init Version' <<< "$OUT" | tail -1)"
    clean_end
    note "a device that does not close stops the capture, and the next one closes it: $busy" "$why"
done
# The error text of a debug task waits for a key. The size file is not the keyboard.
printf 'enter\n%.0s' {1..1000} > "$SANDBOX/keys"
defaults; KEYBOARD="$SANDBOX/keys" PRE='isdebug=yes; debugPause() { read -r key; log-call "key $key"; }
    eval "$(declare -f processSfdisk | sed "1s/processSfdisk/realProcess/")"; processSfdisk() { [[ $2 == resize ]] && echo "ERROR: new extent overlaps"; realProcess "$@"; }'
stops "Could not give /dev/sda3 its new size" "the new size is refused in a debug task"
why=""
[[ $(tail -1 <<< "$CALLS") == "key enter" ]] || add "the last key: $(tail -1 <<< "$CALLS")"
note "... and the pause after the error reads the keyboard" "$why"
expand_error() { mkdir -p "$SANDBOX/foglayer"; handleError "case 4"; }
defaults; stops "case 4" "handleError with a layer that is only a folder" expand_error

# 5. An ordinary NTFS on the same disk.
defaults; DATA=1 RECOVERY=5
run_case
why=""
[[ $RC -eq 0 ]] || add "exit $RC: $(grep -v '^$' <<< "$OUT" | tail -5)"
grep -q "^ntfsresize -fs .*/dev/sda4" <<< "$CALLS" || add "partition 4 was not shrunk"
[[ $(size_of "$MIN" 4) -lt 20971520 && $(size_of "$MIN" 4) -ge 11509760 ]] || add "size of partition 4: $(size_of "$MIN" 4)"
for p in 4 5; do
    gap=$(( $(start_of "$MIN" $p) - $(start_of "$MIN" $((p - 1))) - $(size_of "$MIN" $((p - 1))) ))
    [[ $gap -ge 0 && $gap -le 2048 ]] || add "gap before partition $p: $gap"
done
small_tables
rm -f "$small"; truncate -s $((33554432 * 512)) "$small"
"$REAL_SGDISK" -gl "$IMG/d1.mbr" "$small" > "$SANDBOX/out" 2>&1 || add "sgdisk -gl: $(tail -3 "$SANDBOX/out")"
"$REAL_SFDISK" -d "$small" 2>/dev/null > "$SANDBOX/small.table"
[[ "$(start_of "$SANDBOX/small.table" 5) $(size_of "$SANDBOX/small.table" 4)" == "$(start_of "$MIN" 5) $(size_of "$MIN" 4)" ]] || add "d1.mbr differs"
"$REAL_SFDISK" -d "$SANDBOX/disk.img" 2>/dev/null | sed "s#$SANDBOX/disk.img#/dev/sda#g" | cmp -s - "$SANDBOX/table.orig" || add "the table of the disk is not back"
grep -q '^ntfsresize /dev/sda4 -fbP' <<< "$CALLS" || add "partition 4 was not grown back"
grep -E '^(ntfs-3g|ntfsresize|ntfsfix) .*(/dev/sda3|fogbitlk)' <<< "$CALLS" >/dev/null && add "a writing tool got partition 3"
[[ -z $(ls "$M") ]] || add "a mapping is open"
[[ $(grep -c '^partclone.ntfs /dev/sda4' <<< "$CALLS") -eq 1 ]] || add "partition 4 was not stored once"
note "an ordinary NTFS on the same disk is shrunk on the disk and put back" "$why"
sizes4=$(size_of "$MIN" 4)
# The table of the disk never has the new size of C:, and C: never moves there.
why=""
keep_tables='eval "$(declare -f applySfdiskPartitions | sed "1s/applySfdiskPartitions/realApply/")"; applySfdiskPartitions() { cat "$2" >> "$SANDBOX/written"; realApply "$@"; }'
rm -f "$SANDBOX/written"
defaults; DATA=1 RECOVERY=5 PRE="$keep_tables"
run_case
[[ -s $SANDBOX/written ]] || add "nothing was written, so the case proves nothing"
[[ -z $(grep '^/dev/sda3 ' "$SANDBOX/written" | grep -v 'start= *239616, size= *62914560,') ]] || add "$(grep -m1 '^/dev/sda3 ' "$SANDBOX/written")"
[[ -z $(grep '^/dev/sda[45] ' "$SANDBOX/written" | grep -vE 'start= *(63154176|84125696),') ]] || add "an entry was moved on the disk"
note "... and no write of the disk's table changes the entry of C: or moves one" "$why"
defaults; DATA=1 RECOVERY=5 SIG3=NTFS
run_case
why=""
[[ $RC -eq 0 && $(size_of "$MIN" 4) -eq $sizes4 ]] || add "exit $RC, partition 4: $(size_of "$MIN" 4), with the layer: $sizes4"
grep -qE '^(dmsetup|losetup|mount |cryptsetup|table|ntfs-3g.probe)' <<< "$CALLS" && add "ran: $(grep -m1 -E '^(dmsetup|losetup|mount |cryptsetup)' <<< "$CALLS")"
[[ $OUT == *layer* ]] && add "says something about a layer"
[[ $(grep -c '^sfdisk-write /dev/sda' <<< "$CALLS") -ge 5 ]] || add "table writes: $(grep -c '^sfdisk-write' <<< "$CALLS")"
note "no clear key partition: no command and no text of the layer, same size for partition 4" "$why"

# 7. What an earlier capture left.
whole='mkdir "$SANDBOX/foglayer"; : > "$SANDBOX/foglayer/.mounted"; : > "$SANDBOX/foglayer/cow"; echo "$SANDBOX/foglayer/cow" > "$SANDBOX/loop"; : > "$M/foglayer-cut"; : > "$M/foglayer-snap"; : > "$M/fogbitlk-sda3"; echo "/dev/sda3 4096" > "$SANDBOX/tmp/foglayer.sizes"'
table='mkdir "$SANDBOX/foglayer"; : > "$SANDBOX/foglayer/.mounted"; echo "$SANDBOX/foglayer/cow" > "$SANDBOX/loop"; : > "$SANDBOX/foglayer/cow"; : > "$M/foglayer-snap"; : > "$M/foglayer-origin"'
folder='mkdir "$SANDBOX/foglayer"'
devices=': > "$M/foglayer-snap"; : > "$M/foglayer-origin"'
for kind in whole table folder devices; do
    defaults; STALE="${!kind}"
    run_case start_upload
    why=""
    [[ $RC -eq 0 ]] || add "exit $RC: $(grep -A1 'Init Version' <<< "$OUT" | tail -1)"
    [[ $OUT == *"/dev/sda3 is shrunk on a temporary layer"* ]] || add "the second capture has no layer"
    first=$(grep -nm1 -E '^(--rereadpt|sfdisk|cryptsetup)' <<< "$CALLS" | cut -d: -f1)
    last=$(grep -nE '^dmsetup remove' <<< "$CALLS" | head -$([[ $kind == folder ]] && echo 0 || echo 2) | tail -1 | cut -d: -f1)
    [[ ${last:-0} -lt $first && ( $kind == folder || -n $last ) ]] || add "closed too late: $(head -$first <<< "$CALLS" | tr '\n' ';')"
    clean_end
    note "a stale layer ($kind) is closed before anything else" "$why"
done
defaults; STALE="$whole" FAKE_BUSY=1
run_case start_upload
why=""
[[ $RC -eq 1 && $OUT == *"Could not close the temporary layer that an earlier capture left open. Restart the computer"* ]] || add "exit $RC"
grep -qE '^(partclone|sfdisk-write)' <<< "$CALLS" && add "went on"
note "a stale layer that does not close stops the capture" "$why"
defaults; STALE=': > "$SANDBOX/mounted"; : > "$M/fogbitlk-sda3"'
run_case start_upload
why=""
[[ $RC -eq 0 && $(grep -m1 -E '^(umount ntfs|--rereadpt|sfdisk|cryptsetup)' <<< "$CALLS") == "umount ntfs" ]] || add "exit $RC, first: $(head -3 <<< "$CALLS" | tr '\n' ';')"
clean_end
note "a mount that an earlier capture left, without a layer, is closed before anything else" "$why"
# The sizes of an earlier capture must not hide a partition of this one.
defaults; STALE='echo "/dev/sda3 4096" > "$SANDBOX/tmp/foglayer.sizes"' FAKE_PROBE=15
run_case start_upload
why=""
[[ $RC -eq 0 ]] || add "exit $RC"
full_size
clean_end
note "the sizes of an earlier capture are not used" "$why"

# 8. Other disks.
defaults; LABEL=dos
run_case
why=""
[[ $RC -eq 0 && $OUT == *"is shrunk on a temporary layer"* ]] || add "exit $RC: $(grep -v '^$' <<< "$OUT" | tail -5)"
[[ $(size_of "$MIN" 3) -eq $((NEWBYTES / 512)) ]] || add "size of partition 3: $(size_of "$MIN" 3)"
cmp -s <(sed -E '/sda3 /s/size= *[0-9]+//' "$MIN") <(sed -E '/sda3 /s/size= *[0-9]+//' "$SANDBOX/table.orig") || add "more than one size changed"
cmp -s "$IMG/d1.mbr" <(head -c 1048576 "$SANDBOX/disk.img") || add "d1.mbr is not the MBR of the disk"
grep -q '^table foglayer-origin' <<< "$CALLS" && add "made a copy of the disk"
no_writes; clean_end
note "MBR: only the size in d1.minimum.partitions changes" "$why"

defaults; SS=4096
run_case
why=""
[[ $RC -eq 0 && $OUT == *"is shrunk on a temporary layer"* ]] || add "exit $RC: $(grep -v '^$' <<< "$OUT" | tail -5)"
grep -q '^sector-size: 4096' "$MIN" || add "not a 4096 byte table"
grep -q "^/dev/sda3 : start= *$((239616 / 8)), size= *$((NEWBYTES / 4096))," "$MIN" || add "$(grep sda3 "$MIN")"
small_tables
[[ $(start_of "$MIN" 4) -le $((239616 + NEWBYTES / 512 + 2048)) ]] || add "partition 4 starts at $(start_of "$MIN" 4)"
no_writes; clean_end
note "4096 byte sectors: the table has the size in its own unit" "$why"
defaults; SS=4096 DATA=1 RECOVERY=5
run_case
why=""
[[ $RC -eq 0 && $(size_of "$MIN" 4) -eq $(( (sizes4 + 7) / 8 * 8 )) ]] || add "exit $RC, partition 4: $(size_of "$MIN" 4), with 512 byte sectors: $sizes4"
small_tables
note "4096 byte sectors with an ordinary NTFS: the same sizes, rounded up to a sector" "$why"

# OS id 2: correctVistaMBR rewrites sector 0 of the disk, after the shrink of an
# ordinary NTFS (here the recovery partition, which is not fixed for this OS) and
# after the original table is back.
VISTA='osid=2; determineOS 2 >/dev/null; correctVistaMBR() { log-call "correctVistaMBR $1"; }'
for kind in layer full none; do
    defaults; PRE="$VISTA"
    case $kind in
        full) FAKE_PROBE=15 ;;
        none) SIG3=NTFS ;;
    esac
    run_case
    why=""
    [[ $RC -eq 0 ]] || add "exit $RC: $(grep -A1 'Init Version' <<< "$OUT" | tail -1)"
    if [[ $kind == none ]]; then
        [[ $(grep -c '^correctVistaMBR /dev/sda' <<< "$CALLS") -eq 3 ]] || add "corrected $(grep -c '^correctVistaMBR' <<< "$CALLS") times, not after two shrinks and at the end"
    else
        grep -q '^correctVistaMBR' <<< "$CALLS" && add "sector 0 was rewritten"
        grep -q '^partclone.ntfs mapper/' <<< "$CALLS" || add "C: was not stored"
        grep -q '^ntfsresize -fs .*/dev/sda4' <<< "$CALLS" || add "no ordinary NTFS was shrunk, so the case proves less"
        clean_end
    fi
    note "Vista, clear key partition: $kind" "$why"
done

defaults; HYBRID=1
run_case
why=""
[[ $RC -eq 0 && $OUT == *"is shrunk on a temporary layer"* ]] || add "exit $RC: $(grep -v '^$' <<< "$OUT" | tail -5)"
[[ $(xxd -s 510 -l 2 -p "$SANDBOX/disk.img") == 55aa && $("$REAL_GDISK" -l "$SANDBOX/disk.img" < /dev/null | awk '/^ *MBR:/ {print $2}') == hybrid ]] || add "the disk is not hybrid, so the case proves nothing"
[[ -s $IMG/d1.hybrid ]] || add "no d1.hybrid"
[[ $(xxd -s 450 -l 1 -p "$IMG/d1.mbr") == ee && $(xxd -s 462 -l 48 -p -c 48 "$IMG/d1.mbr") == "$(printf '0%.0s' {1..96})" ]] || add "d1.mbr is not protective: $(xxd -s 446 -l 64 -p -c 64 "$IMG/d1.mbr")"
[[ $(size_of "$MIN" 3) -eq $((NEWBYTES / 512)) ]] || add "size of partition 3: $(size_of "$MIN" 3)"
clean_end
note "hybrid MBR: d1.mbr is protective, d1.hybrid is there, the disk is hybrid as before" "$why"

# 11. Fast Startup.
FULL=$((62914560 * 512))
fast() { defaults; SIG3=NTFS FAKE_CACHED=sda3 FAKE_HIBR=sda3; }
# No tool that writes got the disk, a partition or a mapping, and each device of
# the disk is under a read-only device. A read-only mount is not a write.
only_read() {
    local w
    w=$(grep -E '^([a-z0-9]+-write|ntfs-3g|ntfs-3g.probe|ntfsresize|ntfsfix) .*(/dev/sda|fogbitlk)' <<< "$CALLS" | grep -v '^ntfs-3g -o ro ')
    [[ -z $w ]] || add "writes: $(tr '\n' ';' <<< "$w")"
    grep -E '^dmsetup create foglayer-(origin|cut)' <<< "$CALLS" | grep -v -- '--readonly' | grep . >/dev/null && add "a device is not read-only"
    [[ ! -e $SANDBOX/mounted ]] || add "a volume is still mounted"
}
stored() { grep "^partclone.* \(/dev/sda$1\|mapper/fogbitlk-sda$1\|mapper/foglayer-cut\)\( \|\$\)" <<< "$CALLS"; }
# captured <text> <names of the case>
captured() {
    run_case
    why=""
    [[ $RC -eq 0 ]] || add "exit $RC: $(grep -A3 'Init Version' <<< "$OUT" | tr '\n' ' ')"
    [[ $OUT == *" * Windows on /dev/sda3"*" was shut down with Fast Startup. FOS only reads this disk, and cleans the copy of Windows in memory."* ]] || add "does not name Fast Startup"
    [[ $OUT == *"$1"* ]] || add "no text: $1"
    only_read
    clean_end
}
SHRUNK=" * /dev/sda3 is shrunk on a temporary layer in memory. The disk is not changed."
CLEANED=" * /dev/sda3 is cleaned on a temporary layer in memory. The disk is not changed."
CUT="partclone.ntfs mapper/foglayer-cut $NEWBYTES SHRUNK"

for pages in both first second; do
    fast; FAKE_PAGES=$pages
    captured "$SHRUNK"
    [[ $(grep '^partclone.ntfs' <<< "$CALLS") == "$CUT"$'\n'"partclone.ntfs /dev/sda4" ]] || add "partclone read: $(grep '^partclone' <<< "$CALLS" | tr '\n' ';')"
    small_tables
    note "Fast Startup, GPT, journal page: $pages: C: is cleaned and shrunk on the layer" "$why"
done
fast
captured "$SHRUNK"
order="$(grep -E '^(ntfs-3g |ntfsfix|umount ntfs|ntfsresize -f(s|ivP)|partclone.ntfs|cryptsetup)|foglayer-snap .*snapshot' <<< "$CALLS" | sed 's/ mapper.*//; s/ foglayer.*//; s/ [0-9]*ki$//' | head -10 | tr '\n' '|')"
[[ $order == "ntfs-3g -o ro /dev/sda3 ntfs|umount ntfs|table|ntfsfix|ntfs-3g -o remove_hiberfile,rw|umount ntfs|ntfsresize -fivP|ntfsresize -fs"*"|ntfsfix -b -d|partclone.ntfs|" ]] || add "order: $order"
[[ $(grep -c '^table foglayer-origin .* linear /dev/sda3 0' <<< "$CALLS") -eq 1 ]] || add "no read-only device over the partition"
grep -q '^/dev/sda3 ntfs$' "$IMG/d1.original.fstypes" || add "fstypes: $(cat "$IMG/d1.original.fstypes")"
[[ $(cat "$IMG/d1.fixed_size_partitions") == 1:2:4 ]] || add "fixed: $(cat "$IMG/d1.fixed_size_partitions")"
cmp -s "$IMG/d1.partitions" "$SANDBOX/table.orig" || add "d1.partitions is not the original table"
note "Fast Startup: the steps are in the measured order, and the image files are as for an ordinary capture" "$why"

# The page file goes only when the image says so, hiberfil.sys always
fast; PRE='ignorepg=0'
captured "$SHRUNK"
grep -q '^ntfs-3g -o remove_hiberfile,rw mapper/foglayer-snap' <<< "$CALLS" || add "hiberfil.sys was not removed"
grep -q '^rm pagefile' <<< "$CALLS" && add "the page file was removed"
note "Fast Startup, ignorepg=0: hiberfil.sys goes and the page file stays" "$why"

# A data partition
fast; DATA=1 RECOVERY=5 FAKE_CACHED="sda3 sda4"
captured "$SHRUNK"
[[ $(grep -c "^$CUT" <<< "$CALLS") -eq 2 && $OUT == *" * /dev/sda4 is shrunk on a temporary layer"* ]] || add "D: is not from the layer"
[[ $(size_of "$MIN" 4) -eq $((NEWBYTES / 512)) ]] || add "size of partition 4: $(size_of "$MIN" 4)"
small_tables
note "Fast Startup, D: in the cache too: both are cleaned and shrunk" "$why"
fast; DATA=1 RECOVERY=5
captured "$SHRUNK"
[[ $(grep -c "^$CUT" <<< "$CALLS") -eq 2 && $(grep -c '^ntfs-3g.probe' <<< "$CALLS") -eq 1 ]] || add "D: is not probed and shrunk"
note "Fast Startup, D: not in the cache: it is shrunk on a layer and its journal is not emptied" "$why"
fast; DATA=1 RECOVERY=5 FAKE_HIBR="sda3 sda4"
captured " * /dev/sda4 is shrunk on a temporary layer in memory."
[[ $OUT == *" * Windows on /dev/sda3 /dev/sda4 was shut down"* ]] || add "does not name both"
[[ $(grep -c '^ntfs-3g -o ro ' <<< "$CALLS") -eq 2 && $(grep -c '^ntfs-3g -o remove_hiberfile,rw mapper/foglayer-snap' <<< "$CALLS") -eq 2 ]] || add "D: was not checked and cleaned"
note "Fast Startup, D: has an older hibernation and a clean journal: checked, and cleaned too" "$why"
fast; DATA=1 RECOVERY=5 FAKE_PROBE=15
captured " * /dev/sda4 keeps its size in this capture: Windows did not shut it down cleanly, or it has errors."
[[ $(stored 4) == *"partclone.ntfs /dev/sda4" && $(size_of "$MIN" 4) -eq 20971520 ]] || add "D: $(stored 4), $(size_of "$MIN" 4)"
note "Fast Startup, D: needs its journal: it is stored as it is" "$why"
fast; FAKE_CACHED="sda3 sda4"
captured " * /dev/sda4 is cleaned on a temporary layer in memory."
grep -qx "partclone.ntfs mapper/foglayer-cut $((1024000 * 512)) ORIGIN" <<< "$CALLS" || add "recovery: $(stored 4)"
[[ $(size_of "$MIN" 4) -eq 1024000 ]] || add "size of partition 4: $(size_of "$MIN" 4)"
note "Fast Startup, the recovery partition in the cache too: cleaned, and it keeps its size" "$why"

# The shrink does not work: clean, with the whole size
whole_size() {
    captured "$CLEANED"
    [[ $OUT == *" * /dev/sda3 keeps its size in this capture: $1."* ]] || add "text: $(grep 'keeps its size' <<< "$OUT")"
    grep -q "^partclone.ntfs mapper/foglayer-cut $FULL ORIGIN" <<< "$CALLS" || add "partclone read: $(stored 3)"
    [[ $(size_of "$MIN" 3) -eq 62914560 ]] || add "size of partition 3: $(size_of "$MIN" 3)"
    [[ $(grep -c '^table foglayer-snap 0 62914560 ' <<< "$CALLS") -eq 2 ]] || add "not a new layer"
    note "Fast Startup, keeps its size: ${2:-$1}" "$why"
}
fast; FAKE_RELOC=300 PRE='layermax=300'; whole_size "not enough memory for a temporary layer (396 MiB needed, 300 MiB free)" "the relocations do not fit"
fast; FAKE_DRY=big; whole_size "it cannot get smaller"
fast; FAKE_DRY=badclust; whole_size "it cannot get smaller" "a bad sector list that cannot shrink"
fast; FAKE_CHECK_FAIL=full; whole_size "it cannot get smaller" "a full volume"
fast; FAKE_SHRINK_FAIL=1; whole_size "the shrink failed"
fast; FAKE_INVALID=volume2; whole_size "the shrink failed" "the layer is full after the shrink"

# Nothing is stored and nothing is written when FOS stops here
HELP="Start Windows, then restart it or run \"shutdown /s /t 0\", and capture again."
fast_stop() {
    run_case
    why=""
    [[ $RC -eq 1 && $OUT == *"$1"* && $OUT == *"$2"* ]] || add "exit $RC: $(grep -A3 'Init Version' <<< "$OUT" | tr '\n' ' ')"
    [[ $(grep -c 'An error has been detected' <<< "$OUT") -eq 1 ]] || add "more than one error"
    grep -q '^partclone' <<< "$CALLS" && add "partclone ran"
    [[ $4 == late || -z $(ls "$IMG") ]] || add "stored: $(ls "$IMG" | tr '\n' ' ')"
    only_read
    clean_end
    note "Fast Startup, stops: $3" "$why"
}
SIGNEDIN="Windows is hibernated with a signed-in user. Start it, sign out or restart, then capture again."
CANNOT="FOS cannot tell if a user is signed in to the hibernated Windows on /dev/sda3."
fast; FAKE_SESSION=signedin; fast_stop "$SIGNEDIN" "Windows is on: /dev/sda3" "hiberfil.sys says that it is a hibernation"
fast; FAKE_SESSION=openhive; fast_stop "$CANNOT" "$HELP" "Fast Startup, but the registry of a user is open"
fast; FAKE_MAGIC=hibr; fast_stop "$CANNOT" "$HELP" "hibr in small letters"
fast; FAKE_SESSION=nohives; fast_stop "$CANNOT" "$HELP" "no NTUSER.DAT"
fast; FAKE_SESSION=badhive; fast_stop "$CANNOT" "$HELP" "an NTUSER.DAT that is no registry file"
fast; FAKE_SESSION=noread; fast_stop "$CANNOT" "$HELP" "an NTUSER.DAT that cannot be read"
fast; FAKE_SESSION=nomount; fast_stop "$CANNOT" "$HELP" "the read-only mount fails"
fast; FAKE_HIBR=""; fast_stop "still has changes for /dev/sda3 in its cache, and this disk has no Windows" "$HELP" "no hiberfil.sys, so the Windows is on another disk"
fast; FAKE_HIBR="" FAKE_WAKE=1; fast_stop "this disk has no Windows that was shut down with Fast Startup" "$HELP" "a hiberfil.sys that is not in use"
fast; FAKE_LOG_FAIL=sda4; fast_stop "FOS cannot read the NTFS journal of /dev/sda4" "couldn't mount volume" "the journal of a partition cannot be read"
fast; HYBRID=1; fast_stop "has a hybrid MBR" "$HELP" "a hybrid MBR"
fast; FAKE_BAD_TABLE=1; fast_stop "The partition table on /dev/sda needs a repair" "FOS only reads the disk" "a partition table that needs a repair"
fast; FAKE_BAD_TABLE=1 PRE='captureautorepair=0'; fast_stop "The partition table on /dev/sda needs a repair" "FOS only reads the disk" "the same with captureautorepair=0"
[[ $OUT != *fixparts* ]]; note "... and it does not tell the admin to repair the table" "$([[ $? -eq 0 ]] || echo "says: $(grep fixparts <<< "$OUT")")"
fast; FAKE_NO_SNAPSHOT="crypt v1.28.0"; fast_stop "FOS could not clean the copy of /dev/sda3 in memory: this FOS kernel has no layer support." "$HELP" "no layer support" late
fast; MEM=1300000; fast_stop "not enough memory for a temporary layer (256 MiB needed, 245 MiB free)." "$HELP" "not enough memory" late
fast; FAKE_CHECK_FAIL=1; fast_stop "the volume check failed" "$HELP" "a damaged volume" late
fast; FAKE_EMPTY_FAIL=1; fast_stop "it could not be mounted" "$HELP" "the journal does not get empty" late
fast; FAKE_HIBER_STAYS=1; fast_stop "hiberfil.sys could not be deleted" "$HELP" "hiberfil.sys stays" late
fast; DATA=ext4 RECOVERY=5 FAKE_JOURNAL=1; fast_stop "Linux was not shut down cleanly: it has open changes on /dev/sda4." "systemctl poweroff" "a Linux with an open journal on the disk"

# windowsSession alone: 0 nobody is signed in, 1 signed in, 2 FOS cannot tell
W="$SANDBOX/windows"
u32() { printf '%08x' "$1" | sed 's/\(..\)\(..\)\(..\)\(..\)/\\x\4\\x\3\\x\2\\x\1/'; }
# hiber <length of the header> <offset> <byte there> [start of the file]
hiber() {
    { printf "${4:-HIBR}"; head -c 8 /dev/zero; printf "$(u32 "$1")"; head -c $(($2 - 16)) /dev/zero; printf "\\x$3\\x08"; head -c 4096 /dev/zero; } > "$W/hiberfil.sys"
}
# hive <file under Users> <first number> <second number>
hive() {
    mkdir -p "$W/Users/${1%/*}"
    { printf 'regf'; printf "$(u32 "$2")$(u32 "$3")"; head -c 500 /dev/zero; } > "$W/Users/$1"
}
CLASS=AppData/Local/Microsoft/Windows/UsrClass.dat
signed_out() {
    rm -rf "$W"; mkdir -p "$W"
    hiber 0x4F0 0x47C 15
    hive Default/NTUSER.DAT 24 24
    hive lab/NTUSER.DAT 172 172
    hive "lab/$CLASS" 46 46
}
session() {
    local got
    ( set +u; . "$SANDBOX/lib/funcs.sh"; windowsSession "$W" ) > "$SANDBOX/out" 2>&1
    got=$?
    why=""
    [[ $got -eq $1 && ! -s $SANDBOX/out ]] || add "$got instead of $1 $(cat "$SANDBOX/out")"
    note "windowsSession: $2" "$why"
}
# <length> <offset> <Fast Startup> <hibernation>, as in the public symbols
while read -r len off on no; do
    signed_out; hiber "$len" "$off" "$on"; session 0 "header $len, Fast Startup ($on)"
    hiber "$len" "$off" "$no"; session 1 "header $len, hibernation ($no)"
done <<'ROWS'
0x3B0 0x34C 01 00
0x3C8 0x354 01 00
0x3D8 0x364 01 00
0x3E0 0x364 01 00
0x448 0x3CC 01 00
0x4D8 0x464 15 14
0x4E0 0x464 15 14
0x4F0 0x47C 15 14
0x4F8 0x47C 15 14
0x500 0x47C 15 14
ROWS
signed_out; hiber 0x448 0x3CC 15; session 2 "header 0x448, a whole byte that is not 0 or 1"
signed_out; hiber 0x508 0x47C 15; session 2 "a header length that FOS does not know"
signed_out; hiber 0x4F0 0x47C 15 hibr; session 2 "hibr in small letters"
signed_out; head -c 8192 /dev/zero > "$W/hiberfil.sys"; session 2 "a hiberfil.sys of zeros"
signed_out; printf HIBR > "$W/hiberfil.sys"; session 2 "a hiberfil.sys that is cut"
signed_out; rm "$W/hiberfil.sys"; session 2 "no hiberfil.sys"
signed_out; hive lab/NTUSER.DAT 144 143; session 2 "Fast Startup, an NTUSER.DAT that is open"
signed_out; hive "lab/$CLASS" 42 41; session 2 "Fast Startup, a UsrClass.dat that is open"
signed_out; hive LAB2/ntuser.dat 9 9; hive LAB2/appdata/LOCAL/microsoft/windows/USRCLASS.DAT 42 41; session 2 "the same with other upper and lower case"
signed_out; mv "$W/Users" "$W/USERS"; session 0 "USERS in capital letters"
signed_out; rm -r "$W/Users/lab"; session 2 "only the Default profile"
signed_out; rm "$W/Users/lab/$CLASS"; session 0 "a profile without a UsrClass.dat"
signed_out; hive lab/Documents/NTUSER.DAT 5 4; session 0 "a copy of a registry file in a folder of the user"
signed_out; ln -s /x "$W/Users/All Users"; ln -s /x "$W/Users/Default User"; ln -s /x "$W/Users/lab/Application Data"; ln -s /x "$W/Users/lab/AppData/Local/History"; session 0 "the links that Windows makes"
signed_out; ln -s /x "$W/Users/moved"; session 2 "a profile that is a link"
signed_out; mv "$W/Users/lab/AppData" "$W/AppData"; ln -s "$W/AppData" "$W/Users/lab/AppData"; session 2 "an AppData that is a link"
signed_out; mv "$W/Users/lab/NTUSER.DAT" "$W/hive"; ln -s "$W/hive" "$W/Users/lab/NTUSER.DAT"; session 2 "an NTUSER.DAT that is a link"
signed_out; mv "$W/Users" "$W/other"; ln -s "$W/other" "$W/Users"; session 2 "Users is a link"
if [[ $(id -u) -ne 0 ]]; then
    signed_out; chmod 000 "$W/Users/lab/AppData/Local"; session 2 "a folder that cannot be listed"
    chmod 755 "$W/Users/lab/AppData/Local"
fi
signed_out; printf '#!/bin/bash\necho "%s"\nexit 1\n' "$W/Users/lab/NTUSER.DAT" > "$STUBBIN/find"; chmod +x "$STUBBIN/find"
( set +u; PATH="$STUBBIN:$PATH"; . "$SANDBOX/lib/funcs.sh"; windowsSession "$W" ); got=$?
rm "$STUBBIN/find"
note "windowsSession: find fails" "$([[ $got -eq 2 ]] || echo "$got instead of 2")"
signed_out; hive lab/open 419 418; echo text > "$W/Users/lab/text"
got=$( set +u; . "$SANDBOX/lib/funcs.sh"; for f in NTUSER.DAT open text none; do isHiveClosed "$W/Users/lab/$f"; echo -n "$? "; done )
note "isHiveClosed: closed, open, no registry file, no file" "$([[ $got == "0 1 2 2 " ]] || echo "$got")"

fast; FAKE_PARTCLONE_FAIL=1; run_case
why=""
[[ $RC -eq 1 && $OUT == *"Failed to complete capture"* ]] || add "exit $RC"
only_read; clean_end
note "Fast Startup: partclone fails, and nothing stays open" "$why"

# sfdisk cannot read the disk at the end: FOS wrote no table, so it writes none now
fast; FAKE_DUMP_FAIL=1
captured "FOS could not check the partition table of /dev/sda at the end of the capture. It did not write to the table."
grep -q '^sfdisk-write /dev/sda' <<< "$CALLS" && add "the table was written"
[[ -e $SANDBOX/nodump ]] || add "sfdisk could read the disk, so the case proves nothing"
note "Fast Startup, the table cannot be read at the end: a warning and no write" "$why"
fast; FAKE_DUMP_FAIL=1 FAKE_PARTCLONE_FAIL=1; run_case
why=""
[[ $RC -eq 1 && $OUT == *"FOS could not check the partition table of /dev/sda again. It did not write to the table."* ]] || add "exit $RC"
[[ $OUT != *"Write these lines"* ]] || add "tells the admin to write the table"
grep -q '^sfdisk-write /dev/sda' <<< "$CALLS" && add "the table was written"
only_read; clean_end
note "Fast Startup, an error and the table cannot be read: no write" "$why"
fast; PRE="$VISTA"
captured "$SHRUNK"
grep -q '^correctVistaMBR' <<< "$CALLS" && add "sector 0 was rewritten"
note "Fast Startup, Vista: sector 0 stays" "$why"

# A Linux on the disk is only read too
fast; DATA=ext4 RECOVERY=5
captured "$SHRUNK"
[[ $OUT == *" * Not shrinking (/dev/sda4) FOS only reads it"* && $(size_of "$MIN" 4) -eq 20971520 ]] || add "partition 4: $(size_of "$MIN" 4)"
grep -q '^partclone.extfs /dev/sda4' <<< "$CALLS" || add "partition 4 is not stored"
note "Fast Startup with a Linux on the disk: it keeps its size and is only read" "$why"

fast; LABEL=dos
captured "$SHRUNK"
[[ $(size_of "$MIN" 3) -eq $((NEWBYTES / 512)) ]] || add "size of partition 3: $(size_of "$MIN" 3)"
note "Fast Startup, MBR" "$why"
fast; SS=4096
captured "$SHRUNK"; small_tables
note "Fast Startup, 4096 byte sectors" "$why"
fast; PRE='imgPartitionType=1'
captured " * /dev/sda3 keeps its size in this capture: it is not part of this capture."
no_layer; [[ $(grep -c '^partclone' <<< "$CALLS") -eq 1 ]] || add "stored: $(grep '^partclone' <<< "$CALLS")"
note "Fast Startup, another partition is chosen: no layer, and the disk is only read" "$why"

# Both: BitLocker with a clear key
fast; SIG3="xx-FVE-FS-xx"
captured "$SHRUNK"
[[ $(stored 3) == "$CUT" ]] || add "partclone read: $(stored 3)"
grep -q '^ntfs-3g -o ro mapper/fogbitlk-sda3 ' <<< "$CALLS" || add "the mapping was not read"
small_tables
note "Fast Startup on a clear key partition" "$why"
fast; SIG3="xx-FVE-FS-xx" FAKE_SESSION=signedin; fast_stop "$SIGNEDIN" "" "a clear key partition with a user signed in"
fast; SIG3="xx-FVE-FS-xx" FAKE_CACHED=""; fast_stop "Windows on it is hibernated or used Fast Startup" "" "a clear key partition with an older hibernation"
# A clear key partition with a journal 2.0 and no hibernation: a power loss, or its
# Windows is on another disk. It is stored whole, as before the Fast Startup step.
for kind in none zeros; do
    defaults; FAKE_CACHED=sda3
    [[ $kind == zeros ]] && FAKE_WAKE=1
    run_case
    why=""
    [[ $RC -eq 0 && $OUT == *" * /dev/sda3 keeps its size in this capture: Windows did not shut it down cleanly, or it has errors."* ]] || add "exit $RC: $(grep -A3 'Init Version' <<< "$OUT" | tr '\n' ' ')"
    full_size; no_writes; clean_end
    note "a clear key partition in the cache, hiberfil.sys: $kind: stored whole" "$why"
done

# No Fast Startup: the journal is read, and nothing else is new
for kind in shutdown empty old; do
    defaults; SIG3=NTFS
    [[ $kind == empty ]] && FAKE_EMPTY_LOG=sda3
    [[ $kind == old ]] && FAKE_HIBR=sda3
    run_case
    why=""
    [[ $RC -eq 0 && $OUT != *"Fast Startup"* && $OUT != *layer* ]] || add "exit $RC"
    [[ $(grep '^ntfscat' <<< "$CALLS") == $'ntfscat -f -i 2 /dev/sda3\nntfscat -f -i 2 /dev/sda4' ]] || add "$(grep '^ntfscat' <<< "$CALLS")"
    no_layer
    grep -q '^ntfs-3g -o remove_hiberfile,rw /dev/sda3' <<< "$CALLS" && grep -q '^ntfsresize -fs .* /dev/sda3' <<< "$CALLS" || add "C: was not shrunk on the disk"
    note "no Fast Startup ($kind): captured as before" "$why"
done

# 10. The real NTFS tools on the volume.
missing=""
for t in mkfs.ntfs ntfscp ntfscat ntfsinfo ntfsresize ntfsfix ntfs-3g.probe partclone.ntfs partclone.restore; do
    PATH="$PATH:/usr/sbin:/sbin" command -v $t >/dev/null || missing="$missing $t"
done
if [[ -n $missing ]]; then
    echo "SKIP: the real NTFS tools: this host has no$missing"
else
    HOSTPATH="$PATH:/usr/sbin:/sbin"
    for t in ntfsresize ntfsfix ntfs-3g.probe partclone.ntfs; do
        mv "$STUBBIN/$t" "$STUBBIN/fake-$t"
        cat > "$STUBBIN/$t" <<STUB
#!/bin/bash
[[ " \$*" == *" \$M/"* ]] || exec "$STUBBIN/fake-$t" "\$@"
log-call "$t \$*"
STUB
    done
    for t in ntfsresize ntfsfix ntfs-3g.probe; do
        echo "exec $(PATH="$HOSTPATH" command -v $t) \"\$@\"" >> "$STUBBIN/$t"
    done
    # Without -N: there is no terminal
    cat >> "$STUBBIN/partclone.ntfs" <<STUB
src="" prev=""
for a in "\$@"; do [[ \$prev == -cs ]] && src=\$a; prev=\$a; done
exec $(PATH="$HOSTPATH" command -v partclone.ntfs) -c -s "\$src" -o - -f 1 -a0 -L "\$SANDBOX/partclone.log" 2>/dev/null > "\$SANDBOX/images/real.img"
STUB
    chmod +x "$STUBBIN"/*
    head -c 5000000 /dev/urandom > "$SANDBOX/data"
    volume='PATH="$HOSTPATH" mkfs.ntfs -Q -F -s 512 -p 239616 "$SANDBOX/volume.img" >/dev/null 2>&1; PATH="$HOSTPATH" ntfscp -q "$SANDBOX/volume.img" "$SANDBOX/data" data.bin 2>/dev/null'
    defaults; STALE="$volume" PRE='ignorepg=0'
    run_case
    why=""
    [[ $RC -eq 0 && $OUT == *"is shrunk on a temporary layer"* ]] || add "exit $RC: $(grep -v '^$' <<< "$OUT" | tail -5) $(tail -5 "$SANDBOX/tmp/foglayer.txt")"
    bytes=$(( $(size_of "$MIN" 3) * 512 ))
    [[ $bytes -gt 0 && $bytes -lt 2000000000 ]] || add "new size: $bytes"
    rm -f "$SANDBOX/restored.img"; truncate -s $bytes "$SANDBOX/restored.img"
    PATH="$HOSTPATH" partclone.restore -s "$SANDBOX/images/real.img" -O "$SANDBOX/restored.img" -L "$SANDBOX/restore.log" > "$SANDBOX/out" 2>&1 || add "partclone.restore: $(tail -3 "$SANDBOX/out")"
    PATH="$HOSTPATH" ntfsresize -f -i "$SANDBOX/restored.img" > "$SANDBOX/out" 2>&1 || add "volume check: $(tail -3 "$SANDBOX/out")"
    PATH="$HOSTPATH" ntfs-3g.probe --readwrite "$SANDBOX/restored.img" || add "the restored volume does not mount"
    PATH="$HOSTPATH" ntfscat "$SANDBOX/restored.img" data.bin 2>/dev/null | cmp -s - "$SANDBOX/data" || add "a file differs"
    clean_end
    note "real NTFS tools: the image restores into a partition of the new size" "$why"
    # The start of the volume is lost, with its boot sector and $MFT.
    defaults; STALE="$volume"'; dd if=/dev/zero of="$SANDBOX/volume.img" bs=1M count=64 conv=notrunc status=none' PRE='ignorepg=0'
    run_case
    why=""
    # The probe refuses it, so FOS does not go on to the size. The real partclone
    # then refuses the whole volume too.
    [[ $OUT == *" * /dev/sda3 keeps its size in this capture: Windows did not shut it down cleanly, or it has errors."* ]] || add "text: $(grep 'keeps its size' <<< "$OUT")"
    [[ $RC -eq 1 && $OUT == *"Failed to complete capture"* ]] || add "exit $RC: $(grep -A1 'Init Version' <<< "$OUT" | tail -1)"
    grep -q '^partclone.ntfs .*mapper/fogbitlk-sda3' <<< "$CALLS" || add "partclone did not get the mapping"
    clean_end
    note "real NTFS tools: a broken volume gets no new size" "$why"
    # The journal as the real ntfscat reads it, and what the real ntfsfix does to it
    cached() {
        chmod 444 "$SANDBOX/log.img"
        ( . "$SANDBOX/lib/funcs.sh"; PATH="$HOSTPATH" isCachedVolume "$SANDBOX/log.img" )
        echo $?
        chmod 644 "$SANDBOX/log.img"
    }
    why=""
    truncate -s 200M "$SANDBOX/log.img"
    PATH="$HOSTPATH" mkfs.ntfs -Q -F -s 512 -p 2048 "$SANDBOX/log.img" >/dev/null 2>&1
    [[ $(cached) -eq 1 ]] || add "a new volume: $(cached)"
    lcn=$(PATH="$HOSTPATH" ntfsinfo -f -v -i 2 "$SANDBOX/log.img" 2>/dev/null | awk '$1 == "0x0" && NF == 3 {print $2; exit}')
    { printf 'RSTR'; head -c 22 /dev/zero; printf '\0\0\2\0'; } | dd of="$SANDBOX/log.img" bs=1 seek=$((lcn * 4096)) conv=notrunc status=none
    [[ $lcn && $(cached) -eq 0 ]] || add "a journal of version 2.0: $(cached)"
    PATH="$HOSTPATH" ntfsfix "$SANDBOX/log.img" > "$SANDBOX/out" 2>&1
    [[ $(cached) -eq 1 ]] || add "after ntfsfix: $(cached)"
    head -c 1048576 /dev/zero | dd of="$SANDBOX/log.img" conv=notrunc status=none
    [[ $(cached) -eq 2 ]] || add "no NTFS: $(cached)"
    note "real NTFS tools: the version of the journal, before and after ntfsfix" "$why"
fi

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
