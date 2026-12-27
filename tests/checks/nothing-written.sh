#!/bin/bash
#
# Assertion harness for a deploy that writes nothing: it must end in an error,
# never in the completion post.
#
#   tests/checks/nothing-written.sh   # run all cases, exit non-zero on any failure
#
# What it proves:
#
#   1. A raw image with one partition chosen stops after the check-in, before the
#      firmware step and before every write.
#   2. One partition chosen, without a file in the image: the error names it.
#   3. Nothing restored at all: an error after the restore.
#   4. The deploys that restore something, and MBR only, still finish.
#
# Mechanism: the sandbox of tests/lib/deploy-end.sh runs the end of the shipped
# fog.download. For 1 the whole of fog.download runs, with the same doubles.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# A red-proof run points FOS_TEST_ROOT at an older overlay.
OVERLAY="${FOS_TEST_ROOT:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"

[[ -f $OVERLAY/usr/share/fog/lib/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $OVERLAY" >&2; exit 2; }
. "$HERE/../lib/deploy-end.sh"

cat >> "$S/doubles.sh" <<'EOF'
changeHostname() { :; }
restoreHybridMBR() { say HYBRID; }
getPartType() { parttype=0x7; [[ " $EXTENDED " == *" $1 "* ]] && parttype=0x5; }
restoreLVMPartition() { say "LVM $1"; }
EOF
OPTION=""
# What was written, the error, and how the script ended.
result() { calls '^WRITE\|^LVM\|^HANDLE\|^COMPLETE\|^END'; }
NONE="This deploy restored no partition. The image x has no data for the partitions that it had to restore"
# $1 is the case, $2 the start of the error. Nothing written, one error, the end.
stopped() {
    local got
    got=$(result)
    check "$1" "$([[ $got == "HANDLEERROR $2"* && $got != *'|'* ]] && echo stopped || echo "$got")" stopped
}
ALL="WRITE /dev/sda1|WRITE /dev/sda2|WRITE /dev/sda3|COMPLETE|END"

# ---- a raw image with one partition chosen ----------------------------------

# The whole script. The part before the restore needs these doubles too.
sed -e "s#/usr/share/fog/lib/#$S/whole/#g" -e "s#\. /bin/fog\.#. $S/whole/fog.#g" \
    -e "s#^imagePath=.*#imagePath=$S/image#" \
    "$OVERLAY/bin/fog.download" > "$S/whole.sh"
mkdir "$S/whole"
cat > "$S/whole/funcs.sh" <<'EOF'
. "$S/lib/funcs.sh"
. "$S/doubles.sh"
dots() { :; }
findHDDInfo() { hd=/dev/sda; disks=/dev/sda; }
stageContentImage() { :; }
contentOn() { return 1; }
contentNamePlain() { return 0; }
getMACAddresses() { :; }
restorePartitionTablesAndBootLoaders() { say TABLE; }
prepareResizeDownloadPartitions() { say TABLE; }
EOF
echo 'fwRunUpdates() { say FIRMWARE; }; fwStageCheckIn() { say CHECKIN; }' > "$S/whole/fwupd-funcs.sh"
echo 'say CHECKIN' > "$S/whole/fog.checkin"
for name in checkimgvar mount checkmount inventory; do
    : > "$S/whole/fog.$name"
done
double fog.statusreporter <<< 'exit 0'
# $1 is fwfirst, $2 the image type, $3 the partition choice
whole() {
    fresh one
    : > "$S/calls"
    echo "web=http://fog.example/fog/ type=down fwfirst=$1 imgType=$2 imgPartitionType=$3" > "$S/cmdline"
    (
        ulimit -t 30
        PATH="$S/bin:$PATH"
        hd=/dev/sda disks=/dev/sda osClass=winmodern img=x mac=00:00:5e:00:53:01
        . "$S/whole.sh"
    ) > "$S/out" 2>&1 </dev/null
}
RAW='HANDLEERROR A Raw Image can only be deployed as a whole, and Image Partition is "Partition 2 only". Set Image Partition to "Everything" on the image. This deploy wrote nothing to the disk'
for first in 0 1 mc; do
    whole $first dd 2
    got=$(calls .)
    check "raw image, partition 2 chosen, fwfirst=$first: stops after the check-in, before the firmware" \
        "${got%% (*}" "CHECKIN|$RAW"
done
whole 1 dd 10
check "raw image, partition 10 chosen: stops" "$(calls . | grep -c 'Partition 10 only')" 1
whole 1 dd mbr
check "raw image, MBR only: stops" "$(calls . | grep -c 'Partition Table and MBR only')$(calls 'FIRMWARE\|^WRITE\|^TABLE\|^COMPLETE')" 1
whole 1 dd all
check "raw image, everything: finishes" "$(calls 'CHECKIN\|FIRMWARE\|^WRITE\|^HANDLE\|^COMPLETE')" \
    "CHECKIN|FIRMWARE|WRITE /dev/sda|COMPLETE"
whole 1 n 2
check "another image type, partition 2 chosen: finishes" "$(calls 'CHECKIN\|FIRMWARE\|^WRITE\|^HANDLE\|^COMPLETE')" \
    "CHECKIN|FIRMWARE|WRITE /dev/sda2|COMPLETE"

# ---- one partition chosen, without a file -----------------------------------

fresh one
rm "$S/image/"*
touch "$S/image/sys.img.000"
deploy osClass=winother imgPartitionType=2 nombr=1
stopped "legacy image, no file for partition 2: the error names it" \
    "The image has no file for the chosen partition 2 (/dev/sda2): "
fresh one
rm "$S/image/d1p2.img"
deploy imgPartitionType=2 nombr=1
stopped "no file for partition 2: the older error of performRestore() stays" "No image file(s) found"

# ---- nothing restored -------------------------------------------------------

fresh one
rm "$S/image/"*
touch "$S/image/sys.img.000"
deploy osClass=winother
stopped "everything, and no file fits: an error" "$NONE"
fresh one
rm "$S/image/"*
deploy imgType=dd
stopped "raw image without its file: an error" "$NONE"
fresh one
export EXTENDED=/dev/sda2
deploy imgPartitionType=2 nombr=1
stopped "only an extended partition chosen: an error" "$NONE"
OPTION="restoredParts=/dev/sda1" deploy imgPartitionType=2 nombr=1
stopped "restoredParts on the kernel line does not count" "$NONE"

# ---- deploys that still finish ----------------------------------------------

deploy
check "everything, one partition is extended" "$(result)" "WRITE /dev/sda1|WRITE /dev/sda3|COMPLETE|END"
export EXTENDED=""
for mc in no yes; do
    for type in n mps mpa; do
        fresh one
        deploy imgType=$type mc=$mc
        check "$type, everything, multicast $mc" "$(result)" "$ALL"
    done
    fresh one
    deploy imgType=dd mc=$mc
    check "raw image, multicast $mc" "$(result)" "WRITE /dev/sda|COMPLETE|END"
done
for class in xp vista win7 winother linux mac other; do
    fresh one
    deploy osClass=$class
    check "$class, everything" "$(result)" "$ALL"
done
fresh one
rm "$S/image/d1p1.img" "$S/image/d1p3.img"
deploy
check "everything, two partitions have no file (swap)" "$(result)" "WRITE /dev/sda2|COMPLETE|END"
fresh one
deploy imgPartitionType=2 nombr=1
check "one partition with a file" "$(result)" "WRITE /dev/sda2|COMPLETE|END"
for type in n mps mpa; do
    fresh one
    rm "$S/image/"*
    deploy imgType=$type imgPartitionType=mbr
    check "$type, MBR only: finishes" "$(result)" "COMPLETE|END"
done
for choice in all 2; do
    fresh one
    rm "$S/image/"*
    touch "$S/image/d1p2.lvm"
    deploy osClass=linux imgPartitionType=$choice
    check "only an LVM partition, '$choice'" "$(result)" "LVM /dev/sda2|COMPLETE|END"
done

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
