# Shared by the checks of what a capture does with the disks and the file systems of
# the source (hibernated-linux.sh, linux-journal.sh, all-disks-image.sh and
# capture-small-files.sh). Sourced, never run.
#
# It runs the real beginUpload() of bin/fog.upload with the real libraries. A
# partition is an image file, $SANDBOX/dev/sda1, that real tools made, so it needs
# no root and no disk. A logical volume is a file too, $SANDBOX/dev/vg0/<name>.
#
#   capture_source <tool...>  makes the sandbox and the doubles. A tool that is
#                             missing fails the check: a skip would read as a pass
#   fresh                     empties the disks and the settings of the last case
#   run_upload [bash code]    runs the capture. Leaves the output in $OUT, the
#                             status in $RC and the call log in $CALLS. The code
#                             runs before beginUpload
#   pv <file>                 makes a partition that is a physical volume
#   note <name> <problem>     prints PASS when the problem is empty
#   add <problem>             adds to $why, the problems of this case
#   finish                    prints the totals. Its status is that of the check
#
# Settings: IMGTYPE (mps), DISKS ("sda", in the order of the capture), OTHERS (disks
# of the computer that are not captured), PARTNR (all), LVM_PART (the partition that
# is a PV), LVS (a line for each volume: name, layout, role, and no role is public),
# PVCOUNT (1), LV_FAIL (a volume that cannot be activated), VG_TWICE (1 when a second
# group has the name vg0: LVM then refuses the name).
#
# The call log has one line for each of these:
#   MOUNT <options> <device>  the double of mount, see there
#   UMOUNT <folder>           the double of umount
#   SCAN                      btrfs looks for the other devices of a file system
#   LV+ <vg/lv>, LV- <vg>     a volume is activated, a group is deactivated
#   VG+ <vg>                  all volumes of a group are activated
#   TABLE <disk>              its table is saved, the first thing that is stored
#   CLONE <type> <device>     partclone reads it. The double keeps a copy of what
#                             it could read then, $SANDBOX/read.<name>
#   SHRINK                    a resizable capture is past its checks

capture_source() {
    local here t
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    OVERLAY="${OVERLAY:-$here/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
    [[ -f $OVERLAY/usr/share/fog/lib/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $OVERLAY" >&2; exit 2; }
    PATH="$PATH:/usr/sbin:/sbin"
    for t in blkid gawk "$@"; do
        command -v "$t" >/dev/null || { echo "FAIL: $t is not installed (on Debian the checks need util-linux, fdisk, gdisk, gawk, e2fsprogs, xfsprogs, btrfs-progs, ntfs-3g and python3)"; exit 1; }
    done
    SANDBOX="$(mktemp -d)" || exit 1
    trap 'rm -rf "$SANDBOX"' EXIT
    export SANDBOX
    STUBBIN="$SANDBOX/bin"
    mkdir -p "$STUBBIN" "$SANDBOX/lib"
    cp "$OVERLAY"/usr/share/fog/lib/* "$SANDBOX/lib/" 2>/dev/null
    for t in funcs.sh partition-funcs.sh; do
        rewrite "$OVERLAY/usr/share/fog/lib/$t" > "$SANDBOX/lib/$t"
    done
    rewrite "$OVERLAY/bin/fog.upload" | awk '/^beginUpload\(\) \{/,/^\}/' > "$SANDBOX/beginUpload.sh"
    grep -q partclone.imager "$SANDBOX/beginUpload.sh" || { echo "ERROR: cannot read beginUpload() from fog.upload" >&2; exit 2; }

    cat > "$STUBBIN/lsblk" <<'STUB'
#!/bin/bash
[[ $* == *SIZE,MODEL* ]] && { echo 'SIZE="100G" MODEL="Disk Model"'; exit 0; }
for f in "${@: -1}"[0-9]* "${@: -1}"p[0-9]*; do [[ -f $f ]] && echo "$f part"; done
STUB
    cat > "$STUBBIN/pvs" <<'STUB'
#!/bin/bash
[[ ${*: -1} == "$LVM_PART" ]] || exit 5
case $* in
    *vg_name*) echo "  vg0" ;;
    *vg_uuid*) echo "  7hU3aX-VGID" ;;
    *pv_uuid*) echo "  PVUUID" ;;
    *pv_size*) echo "  2097152" ;;
esac
STUB
    # What each LVM double does first. A group is chosen by its name, or with -S by its
    # UUID. $lv is then <group>/<volume>, or the group.
    cat > "$SANDBOX/lvmgroup" <<'STUB'
lv=$(sed -n 's/^.* -S vg_uuid="7hU3aX-VGID"\( && lv_name="\(.*\)"\)\?$/vg0\/\2/p' <<< " $*")
lv="${lv%/}"
if [[ -z $lv && -n $VG_TWICE ]]; then
    echo "  Multiple VGs found with the same name: skipping vg0" >&2
    exit 5
fi
lv="${lv:-${*: -1}}"
STUB
    cat > "$STUBBIN/vgs" <<'STUB'
#!/bin/bash
. "$SANDBOX/lvmgroup"
[[ $* == *pv_count* ]] && echo "  ${PVCOUNT:-1}" || echo "  8192"
STUB
    cat > "$STUBBIN/lvs" <<'STUB'
#!/bin/bash
. "$SANDBOX/lvmgroup"
case $* in
    *lv_name,lv_layout*) awk '{print "  " $1, $2, ($3 ? $3 : "public")}' <<< "$LVS" ;;
    *lv_layout,lv_role*) awk '{print "  " $2, ($3 ? $3 : "public")}' <<< "$LVS" ;;
    *lv_layout*) awk '{print "  " $2 "    "}' <<< "$LVS" ;;
    *lv_name,lv_uuid*) awk '{print "  " $1 " LVUUID 204800"}' <<< "$LVS" ;;
esac
STUB
    # An active volume has its device, and one that is not active has none
    cat > "$STUBBIN/lvchange" <<'STUB'
#!/bin/bash
. "$SANDBOX/lvmgroup"
echo "LV+ $lv" >> "$SANDBOX/calls"
[[ $lv == "$LV_FAIL" ]] && exit 5
mv "$SANDBOX/lv/${lv#*/}" "$SANDBOX/dev/$lv"
STUB
    cat > "$STUBBIN/vgchange" <<'STUB'
#!/bin/bash
. "$SANDBOX/lvmgroup"
if [[ $1 == -ay ]]; then
    echo "VG+ $lv" >> "$SANDBOX/calls"
    mv "$SANDBOX"/lv/* "$SANDBOX/dev/$lv/"
else
    echo "LV- $lv" >> "$SANDBOX/calls"
    mv "$SANDBOX/dev/$lv"/* "$SANDBOX/lv/"
fi 2>/dev/null
exit 0
STUB
    for t in extfs xfs btrfs imager; do
        cat > "$STUBBIN/partclone.$t" <<'STUB'
#!/bin/bash
src="" prev=""
for a in "$@"; do [[ $prev == @(-cs|-s) ]] && src=$a; prev=$a; done
echo "CLONE ${0##*.} ${src#"$SANDBOX/dev/"}" >> "$SANDBOX/calls"
cp --sparse=always "$src" "$SANDBOX/read.${src##*/}"
STUB
    done
    cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
[[ $1 == --getsize64 ]] && echo 107374182400
exit 0
STUB
    # The kernel replays a journal at a mount. The double does it: it copies the file
    # $SANDBOX/replayed over the device. MOUNT_FAIL is a device that does not mount,
    # NO_REPLAY=1 is a mount that leaves the journal as it is.
    cat > "$STUBBIN/mount" <<'STUB'
#!/bin/bash
dev="${*: -2:1}"
echo "MOUNT ${*:1:$#-2} ${dev#"$SANDBOX/dev/"}" >> "$SANDBOX/calls"
if [[ $dev == "$MOUNT_FAIL" ]]; then
    echo "mount: mounting $dev on ${*: -1} failed: Structure needs cleaning" >&2
    exit 255
fi
[[ -n $NO_REPLAY ]] || cp --sparse=always "$SANDBOX/replayed" "$dev"
STUB
    # UMOUNT_FAIL=1 is a file system that does not unmount
    cat > "$STUBBIN/umount" <<'STUB'
#!/bin/bash
echo "UMOUNT ${*: -1}" >> "$SANDBOX/calls"
[[ -z $UMOUNT_FAIL ]]
STUB
    # The real btrfs, but a scan needs a kernel and root
    REALBTRFS="$(command -v btrfs)"
    cat > "$STUBBIN/btrfs" <<'STUB'
#!/bin/bash
[[ $* == "device scan" ]] && { echo SCAN >> "$SANDBOX/calls"; exit 0; }
exec "$REALBTRFS" "$@"
STUB
    for t in udevadm usleep vgscan vgcfgbackup flock; do
        printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/$t"
    done
    chmod +x "$STUBBIN"/*
    export PATH="$STUBBIN:$PATH"
    export LVM_PART PVCOUNT LVS LV_FAIL VG_TWICE MOUNT_FAIL UMOUNT_FAIL NO_REPLAY REALBTRFS
    PASS=0
    FAIL=0
}
rewrite() {
    sed -e "s#\([ \"=>]\)/tmp/#\1$SANDBOX/tmp/#g" \
        -e "s#/usr/share/fog/lib#$SANDBOX/lib#g" \
        -e "s#/dev/\(\$lvm_vggroup\|\$sourceGroup\|\${vggroup}\)/#$SANDBOX/dev/\1/#g" "$1"
}
fresh() {
    rm -rf "$SANDBOX/dev" "$SANDBOX/lv" "$SANDBOX"/read.*
    mkdir -p "$SANDBOX/dev/vg0" "$SANDBOX/lv"
    IMGTYPE=mps DISKS=sda OTHERS="" PARTNR=all
    LVM_PART="" LVS="" PVCOUNT="" LV_FAIL="" VG_TWICE="" MOUNT_FAIL="" UMOUNT_FAIL="" NO_REPLAY=""
    why=""
}
run_upload() {
    local pre="$1"
    rm -rf "$SANDBOX/images" "$SANDBOX/tmp"
    mkdir -p "$SANDBOX/images" "$SANDBOX/tmp"
    : > "$SANDBOX/calls"
    OUT="$(
        set +u
        . "$SANDBOX/lib/funcs.sh"
        . "$SANDBOX/beginUpload.sh"
        reportToServer() { echo "<$1 reported: $2>"; }
        getDiskFromPartition() { disk="${1%%[0-9]*}"; }
        savePartitionTablesAndBootLoaders() { echo "TABLE ${1##*/}" >> "$SANDBOX/calls"; }
        uploadFormat() { : > "$2.000"; formatPID=""; }
        contentUpOn() { return 1; }
        captureSpaceLine() { :; }
        # The first step of a resizable capture after its checks
        countPartTypes() { echo "SHRINK" >> "$SANDBOX/calls"; exit 0; }
        type=up
        disks=$(printf "$SANDBOX/dev/%s " $DISKS)
        hd="${disks%% *}"
        # As getHardDisk leaves it
        allDisks=$(printf "$SANDBOX/dev/%s\n" $DISKS $OTHERS)
        osid=50
        determineOS "$osid" >/dev/null
        percent=5
        imgPartitionType="$PARTNR"
        imgType="$IMGTYPE"
        imagePath="$SANDBOX/images"
        img=test
        eval "$pre"
        beginUpload 2>&1
    )"
    RC=$?
    CALLS="$(cat "$SANDBOX/calls")"
}
# pv <file>: the label of an LVM physical volume, as blkid checks it. pvcreate
# takes no plain file.
pv() {
    python3 - "$1" <<'PY'
import struct, sys
label = struct.pack('<I', 32) + b'LVM2 001' + b'0123456789abcdefghijklmnopqrstuv'
label += bytes(492 - len(label))
crc = 0xf597a6cf
for byte in label:
    crc ^= byte
    for _ in range(8):
        crc = crc >> 1 ^ (0xedb88320 if crc & 1 else 0)
with open(sys.argv[1], 'wb') as f:
    f.write(bytes(512) + b'LABELONE' + struct.pack('<QI', 1, crc) + label)
    f.truncate(4 << 20)  # blkid looks for no LVM on a device as small as a floppy
PY
    [[ $(blkid -po udev "$1") == *LVM2_member* ]] || { echo "ERROR: blkid sees no physical volume" >&2; exit 2; }
}
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"; PASS=$((PASS + 1))
    else
        echo "FAIL: $1"; echo "      $2"; FAIL=$((FAIL + 1))
    fi
}
add() { why="${why:+$why; }$1"; }
finish() {
    echo "----"
    echo "$PASS passed, $FAIL failed"
    [[ $FAIL -eq 0 ]]
}
