#!/bin/bash
#
# Assertion harness for the growth of XFS partitions, and of XFS and btrfs in LVM, on
# a deploy to a larger disk (fos#346): expandPartition(), expandLVMPartition() and
# growMounted() in funcs.sh.
#
#   tests/checks/xfs-grow.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/xfs-grow.sh   # another tree
#
# Mechanism: a sandbox copy of the library, with /tmp and the device paths of the
# volumes under the sandbox. Each external tool is a double that logs its call, so the
# order can be compared. mount and umount keep the state of each folder, and the grow
# doubles refuse a folder that is not mounted, as the real tools do.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
LIB="$OVERLAY/usr/share/fog/lib"
[[ -f $LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $LIB" >&2; exit 2; }

S="$(mktemp -d)"
trap 'rm -rf "$S"' EXIT
export S
mkdir -p "$S/bin" "$S/tmp" "$S/image" "$S/dev/vg0"
cp "$LIB/partition-funcs.sh" "$S/partition-funcs.sh"
sed -e "s#/tmp/#$S/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $S/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $LIB/ipv6-funcs.sh#" \
    -e "s#lvdev=\"/dev/#lvdev=\"$S/dev/#g" \
    "$LIB/funcs.sh" > "$S/funcs.sh"
grep -q "lvdev=\"$S/dev/" "$S/funcs.sh" || { echo "ERROR: the volume paths in funcs.sh changed shape" >&2; exit 2; }

double() { { echo '#!/bin/bash'; echo 'echo "${0##*/} $*" >> "$S/calls"'; cat; } > "$S/bin/$1"; chmod +x "$S/bin/$1"; }
double mount <<'EOF'
[[ $FAIL == mount ]] && { echo "mount: wrong fs type" >&2; exit 32; }
[[ -d ${*: -1} ]] || exit 32
echo "${*: -2:1}" > "$S/mounted"
EOF
double umount <<'EOF'
[[ $1 == /ntfs ]] && exit 0
[[ $FAIL == umount ]] && { echo "umount: target is busy" >&2; exit 32; }
rm "$S/mounted"
EOF
double xfs_growfs <<'EOF'
[[ -d $1 && -e $S/mounted ]] || { echo "xfs_growfs: $1 is not a mounted XFS filesystem" >&2; exit 1; }
[[ $FAIL == grow ]] && { echo "xfs_growfs: XFS_IOC_FSGROWFSDATA xfsctl failed" >&2; exit 1; }
echo "$(< "$S/mounted")" >> "$S/grown"
echo "data size unchanged, skipping"
EOF
double btrfs <<'EOF'
[[ $1 == filesystem && $2 == resize && $3 == max && -e $S/mounted ]] || exit 1
[[ $FAIL == grow ]] && { echo "ERROR: unable to resize" >&2; exit 1; }
echo "$(< "$S/mounted")" >> "$S/grown"
EOF
# What parted prints for an XFS partition with free space after it
double parted <<'EOF'
echo " 2      1050kB  5000MB  4999MB  xfs"
echo "        5000MB  9999MB  4999MB  Free Space"
EOF
double blkid <<'EOF'
awk -v d="${*: -1}" '$1 == d {print "ID_FS_TYPE=" $2}' "$S/types"
EOF
double pvs <<'EOF'
case $* in
    *vg_name*) echo "  vg0" ;;
    *pv_uuid*) echo "  PVID" ;;
    *pe_start*) echo "  2048" ;;
    *) echo "  41940992" ;;
esac
EOF
double vgs <<'EOF'
case $* in
    *pv_count*) echo "  1" ;;
    *vg_extent_size*) echo "  8192" ;;
    *vg_free_count*) echo "  1024" ;;
    *) echo "  VGID" ;;
esac
EOF
double lvs <<'EOF'
case $* in
    *lv_layout*) printf '  linear\n  linear\n  linear\n  linear\n' ;;
    *) printf '  root\n  home\n  data\n  swap\n' ;;
esac
EOF
double blockdev <<'EOF'
[[ $1 == --getsz ]] && echo 83886080
exit 0
EOF
for t in vgscan vgchange vgcfgrestore pvcreate pvresize lvextend udevadm wipefs mkswap e2fsck resize2fs usleep; do
    double "$t" < /dev/null
done

PASS=0
FAILED=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
ko() { echo "FAIL: $1"; FAILED=$((FAILED + 1)); }
# same <name> <got> <wanted>
same() { [[ $2 == "$3" ]] && ok "$1" || { ko "$1"; diff <(echo "$3") <(echo "$2") | sed 's/^/      /'; }; }
screen() { [[ $OUT == *"$2"* ]] && ok "$1" || { ko "$1 (not on the screen: $2)"; sed 's/^/      /' <<< "$OUT"; }; }
no_screen() { [[ $OUT != *"$2"* ]] && ok "$1" || { ko "$1 (on the screen: $2)"; sed 's/^/      /' <<< "$OUT"; }; }
# The calls that mount, grow or unmount, that write a volume, and those of the volume group
steps() { grep -E "^(mount|umount $S|xfs_growfs|btrfs|WRITE|vgchange -an vg0|resize2fs)" "$S/calls" | sed "s#$S##g"; }

# run <deploy|capture> <what fails> <code>
run() {
    : > "$S/calls"; : > "$S/grown"; : > "$S/reports"
    rm -f "$S/mounted"
    OUT="$(
        export PATH="$S/bin:$PATH" FAIL="$2"
        . "$S/funcs.sh"
        eval "real_$(declare -f handleError)"
        handleError() { echo "ABORT: $*"; exit 1; }
        handleWarning() { echo "BANNER: $*"; }
        reportToServer() { echo "$1 $2" >> "$S/reports"; }
        getDiskFromPartition() { disk=/dev/sda; }
        writeImage() { echo "WRITE $2" >> "$S/calls"; }
        # For performRestore
        getValidRestorePartitions() { restoreparts="/dev/sda1 /dev/sda2 /dev/sda3"; }
        restorePartition() { echo "WRITE $1" >> "$S/calls"; }
        restoreEBR() { :; }
        restoreUUIDInformation() { :; }
        makeAllSwapSystems() { :; }
        restoreHybridMBR() { :; }
        [[ $1 == deploy ]] && type=down || type=up
        imgType=n
        imgFormat=5
        osid=50
        determineOS "$osid"
        eval "$3"
        echo RETURNED
    )" 2>&1
}

# /boot, / and a fixed size partition, all XFS
printf '/dev/sda%s xfs\n' 1 2 3 > "$S/types"
one='mount -t xfs -o nouuid /dev/sda2 /tmp/grow
xfs_growfs /tmp/grow
umount /tmp/grow'

# 1. One partition
run deploy "" 'expandPartition /dev/sda2 ""'
same "1. an XFS partition is mounted, grown on the folder and unmounted" "$(steps)" "$one"
screen "1. the line for the partition" "Resizing xfs volume (/dev/sda2)"
screen "1. the line says Done" "Done"
screen "1. the deploy goes on" RETURNED
no_screen "1. it does not say that XFS cannot be expanded" "cannot be expanded"
no_screen "1. no Failed and no warning" Failed
same "1. FOS does not call parted" "$(grep -c '^parted' "$S/calls")" 0
same "1. nothing in the task log" "$(cat "$S/reports")" ""

# 2. The restore of a disk: /boot and /, each after its image
run deploy "" 'fixed_size_partitions=":3"; performRestore /dev/sda "$S/image" all ""'
same "2. both XFS partitions grow, each after its image, and the fixed one does not" "$(steps)" "WRITE /dev/sda1
${one//sda2/sda1}
WRITE /dev/sda2
$one
WRITE /dev/sda3"
screen "2. the fixed partition" "Not expanding (/dev/sda3) fixed size"
screen "2. the restore goes on" RETURNED

# 3. handleError can run it a second time, and the size can be right already: xfs_growfs
#    says "data size unchanged" then, and exits 0
run deploy "" 'expandPartition /dev/sda2 ""; expandPartition /dev/sda2'
same "3. a second run is the same again" "$(steps)" "$one
$one"
no_screen "3. no error on the second run" Failed
same "3. nothing in the task log" "$(cat "$S/reports")" ""

# 4. Each failure is one warning, and the deploy goes on
for bad in mount grow umount; do
    run deploy $bad 'expandPartition /dev/sda2 ""'
    screen "4. $bad fails: the deploy goes on" RETURNED
    no_screen "4. $bad fails: no error" ABORT
    no_screen "4. $bad fails: no banner that holds the deploy" BANNER
    screen "4. $bad fails: the line says Failed" "Failed"
    same "4. $bad fails: one warning on the screen" "$(grep -c '\* Warning:' <<< "$OUT")" 1
    same "4. $bad fails: one warning in the task log" "$(grep -c '^warning ' "$S/reports")" 1
    grep -q "/dev/sda2.*sudo xfs_growfs /" "$S/reports" && ok "4. $bad fails: it names the device and the command" || ko "4. $bad fails: it names the device and the command ($(cat "$S/reports"))"
    grep -q "Reason: .*[a-z]" "$S/reports" && ok "4. $bad fails: it has the reason" || ko "4. $bad fails: it has the reason ($(cat "$S/reports"))"
done
run deploy mount 'expandPartition /dev/sda2 ""'
same "4. nothing grows after a failed mount" "$(steps)" "mount -t xfs -o nouuid /dev/sda2 /tmp/grow"
run deploy grow 'expandPartition /dev/sda2 ""'
same "4. a failed growth is unmounted" "$(steps)" "$one"

# 5. A capture
run capture "" 'expandPartition /dev/sda2 ""'
same "5. a capture does not mount or grow an XFS partition" "$(steps)" ""
screen "5. the capture goes on" RETURNED

# 6. LVM: ext4, XFS, btrfs and swap
printf '%s %s\n' /dev/sda3 LVM2_member "$S/dev/vg0/root" xfs "$S/dev/vg0/home" btrfs "$S/dev/vg0/data" ext4 "$S/dev/vg0/swap" swap > "$S/types"
touch "$S"/dev/vg0/{root,home,data,swap}
cat > "$S/image/d1p3.lvm" <<'EOF'
LVMFORMAT 2
PV PVID /dev/sda3 41940992 41940992
VG vg0 VGID 8192
LV root ROOTID 8388608 8388608 xfs d1p3.root.img -
LV home HOMEID 8388608 8388608 btrfs d1p3.home.img -
LV data DATAID 8388608 8388608 extfs d1p3.data.img -
LV swap SWAPID 4194304 4194304 swap - SWAPUUID
EOF
printf '\t\t\tpe_start = 2048\n\t\t\tpe_count = 5119\n' > "$S/image/d1p3.lvm.vgcfg"
touch "$S"/image/d1p3.{root,home,data}.img
volumes='mount -t xfs -o nouuid /dev/vg0/root /tmp/grow
xfs_growfs /tmp/grow
umount /tmp/grow
mount -t btrfs /dev/vg0/home /tmp/grow
btrfs filesystem resize max /tmp/grow
umount /tmp/grow
resize2fs /dev/vg0/data
vgchange -an vg0'
run deploy "" 'restoreLVMPartition /dev/sda3 1 "$S/image" ""; expandPartition /dev/sda3 ""'
same "6. XFS and btrfs in LVM grow after the images and before the group is closed" "$(steps)" "WRITE /dev/vg0/root
WRITE /dev/vg0/home
WRITE /dev/vg0/data
vgchange -an vg0
$volumes"
grep -q '^lvextend .*/vg0/root' "$S/calls" && ok "6. the deploy made the volume larger" || ko "6. the deploy made the volume larger"
screen "6. the line for the XFS volume" "Resizing xfs volume ($S/dev/vg0/root)"
screen "6. the line for the btrfs volume" "Resizing btrfs volume ($S/dev/vg0/home)"
screen "6. the deploy goes on" RETURNED
no_screen "6. no Failed" Failed

# 7. Each failure in LVM: one warning for each volume, and the rest is done
for bad in mount grow umount; do
    run deploy $bad 'expandPartition /dev/sda3 ""'
    screen "7. $bad fails in LVM: the deploy goes on" RETURNED
    no_screen "7. $bad fails in LVM: no error" ABORT
    same "7. $bad fails in LVM: one warning for each volume" "$(sed "s#$S##; s/.* on \([^ ]*\)\. .*run: \(.*\) (for.*/\1 \2/" "$S/reports")" "/dev/vg0/root sudo xfs_growfs /
/dev/vg0/home sudo btrfs filesystem resize max /"
    same "7. $bad fails in LVM: ext4 grows and the group is closed" "$(steps | tail -n 2)" "$(tail -n 2 <<< "$volumes")"
done

# 8. The capture opens the volumes again to grow ext4 back
run capture "" 'expandPartition /dev/sda3 ""'
same "8. a capture mounts no volume and grows ext4 only" "$(steps)" "$(tail -n 2 <<< "$volumes")"
screen "8. the capture goes on" RETURNED

# 9. An error in a deploy: the real handleError grows the partitions, as before, but it
#    does not mount XFS, or btrfs in LVM: the image can be half written
printf '/dev/sda%s %s\n' 1 xfs 2 ext4 >> "$S/types"
run deploy "" 'getPartitions() { parts="/dev/sda1 /dev/sda2 /dev/sda3"; }; hd=/dev/sda; real_handleError "partclone failed" yes'
screen "9. the error screen" "partclone failed"
no_screen "9. handleError ends the task" RETURNED
same "9. after an error only ext4 grows" "$(steps)" "resize2fs /dev/sda2
$(tail -n 2 <<< "$volumes")"
same "9. no warning about the growth" "$(grep -c growing "$S/reports")" 0

# 10. btrfs on a partition is as before: its own folder, and a failure stops
echo "/dev/sda2 btrfs" > "$S/types"
run deploy "" 'expandPartition /dev/sda2 ""'
same "10. a btrfs partition" "$(steps)" 'mount -t btrfs /dev/sda2 /tmp/btrfs
btrfs filesystem resize max /tmp/btrfs
umount /tmp/btrfs'
run deploy grow 'expandPartition /dev/sda2 ""'
screen "10. a btrfs partition that does not grow stops the deploy" "ABORT: Could not resize btrfs partition"

echo "$PASS passed, $FAILED failed"
[[ $FAILED -eq 0 ]]
