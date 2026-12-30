#!/bin/bash
#
# Assertion harness for four texts of the task screen that said something false
# (fos#349).
#
#   tests/checks/deploy-screen.sh   # run all cases, exit non-zero on any failure
#
# What it proves:
#
#   1. "Inserting Extended partitions" ends in Skipped and the reason when the
#      table of the image ends past the end of the disk. Each other failure of
#      sfdisk is Failed. Both files of the image, Original and Legacy.
#   2. fog.checkin shows the banner once, also when fog.download sources it twice.
#   3. After handleError, the last line of S99fog says "after an error". The
#      choice between power-off and reboot stays.
#   4. "Send method" names what FOS uses, and fog.checkin does not print it.
#
# Mechanism: the sandbox of tests/lib/deploy-end.sh, which has /tmp and the kernel
# line in its own folder. Part 1 runs the shipped
# restorePartitionTablesAndBootLoaders(). Parts 2 and 4 run the shipped
# fog.checkin inside the shipped fog.download, fog.upload and fog.inventory, until
# the first step after the text. Part 3 runs the shipped handleError() in a child
# shell, then the end block of S99fog.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# A red-proof run points FOS_TEST_ROOT at an older overlay.
OVERLAY="${FOS_TEST_ROOT:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"

[[ -f $OVERLAY/usr/share/fog/lib/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $OVERLAY" >&2; exit 2; }
. "$HERE/../lib/deploy-end.sh"

# What is on the screen, one line after the other, without the dots.
screen() { sed -e 's/\.\.\.*/ /' -e 's/^ \* //' "$S/out" | grep "$1" | tr '\n' '|' | sed 's/|$//'; }

echo "=== 1. The extended partitions"

double flock <<'EOF'
shift
exec "$@"
EOF
double sfdisk <<< 'cat > /dev/null; exit $SFDISK'
double blockdev <<< '[[ $1 == --getsize64 && -n $BYTES ]] && echo "$BYTES"'
# $1 is the file name, $2 the exit code of sfdisk, $3 the bytes of the disk.
# The table is on stdin.
insert() {
    fresh one
    touch "$S/image/d1.mbr"
    cat > "$S/image/$1"
    : > "$S/cmdline"
    (
        PATH="$S/bin:$PATH"
        export SFDISK="$2" BYTES="$3"
        . "$S/lib/funcs.sh"
        . "$S/doubles.sh"
        validateImageSectorSize() { :; }
        clearPartitionTables() { :; }
        getDesiredPartitionTableType() { table_type=MBR; }
        restoreGRUB() { :; }
        type=down nombr="" isdebug="" osClass=winmodern
        restorePartitionTablesAndBootLoaders /dev/sda 1 "$S/image" 9 all
    ) > "$S/out" 2>&1 </dev/null
    screen 'Inserting\|table of the image'
}
# The largest end is 6144 sectors, and it is not the end of the last line.
# $1 is a line for the head
table() {
    cat <<EOF
label: dos
device: /dev/sda
unit: sectors
$1
/dev/sda1 : start=        2048, size=        1024, type=7, bootable
/dev/sda2 : start=        3072, size=        3072, type=5
/dev/sda5 : start=        3136, size=        1024, type=7
EOF
}
WHY="The table of the image ends past the end of this disk."
for arm in "Original d1.partitions" "Legacy d1.original.partitions"; do
    read -r name file <<< "$arm"
    line="Inserting Extended partitions ($name)"
    check "$name: sfdisk writes the table" "$(table | insert "$file" 0 $((6144 * 512)))" "$line Done"
    check "$name: the table is one sector larger than the disk" \
        "$(table | insert "$file" 1 $((6143 * 512)))" "$line Skipped|$WHY"
    check "$name: another failure, the table fits exactly" \
        "$(table | insert "$file" 1 $((6144 * 512)))" "$line Failed"
    check "$name: sectors of 4096 bytes, too large" \
        "$(table 'sector-size: 4096' | insert "$file" 1 $((6143 * 4096)))" "$line Skipped|$WHY"
    check "$name: sectors of 4096 bytes, another failure" \
        "$(table 'sector-size: 4096' | insert "$file" 1 $((6144 * 4096)))" "$line Failed"
    check "$name: the size of the disk cannot be read" "$(table | insert "$file" 1 "")" "$line Failed"
    check "$name: a file with no partition" "$(echo junk | insert "$file" 1 512)" "$line Failed"
done

echo "=== 2 and 4. The banner and the send method"

mkdir "$S/whole"
for name in checkin download upload inventory; do
    sed -e "s#/tmp/#$S/tmp/#g" -e "s#/usr/share/fog/lib/#$S/whole/#g" \
        -e "s#\. /bin/fog\.#. $S/whole/fog.#g" -e "s#/proc/cmdline#$S/cmdline#g" \
        "$OVERLAY/bin/fog.$name" > "$S/whole/fog.$name"
done
mv "$S/whole/fog.inventory" "$S/inventory.sh"
# The first step after the text, in a deploy and in a capture
echo 'echo STOP; exit 0' > "$S/whole/fog.inventory"
echo '[[ $type == up ]] && { echo STOP; exit 0; }' > "$S/whole/fog.checkimgvar"
for name in mount checkmount checkmountdrivesize; do
    : > "$S/whole/fog.$name"
done
cat > "$S/whole/funcs.sh" <<'EOF'
. "$S/lib/funcs.sh"
. "$S/doubles.sh"
clearScreen() { echo CLEAR; }
displayBanner() { echo BANNER; }
verifyNetworkConnection() { :; }
determineOS() { :; }
sbStateField() { :; }
# The first check-in gets the answer $FIRST
callServer() { serverBody="${FIRST:-##@GO}"; FIRST=""; }
stageContentImage() { :; }
contentOn() { [[ $HTTPS == 1 ]]; }
readContentUpVars() { [[ $HTTPS == 1 ]]; }
contentUpOn() { [[ $HTTPS == 1 ]]; }
getMACAddresses() { :; }
getHardDisk() { echo STOP; exit 0; }
EOF
echo 'fwRunUpdates() { :; }; fwStageCheckIn() { fwVerifyRequired=1; }; firmwareVerificationPost() { :; }' > "$S/whole/fwupd-funcs.sh"
double dmidecode <<< 'echo 0123'
# $1 is the script. $@ are name=value settings for its shell.
whole() {
    local script="$1"
    shift
    echo "web=http://fog.example/fog/" > "$S/cmdline"
    (
        ulimit -t 30
        PATH="$S/bin:$PATH"
        isdebug="" imgType=n imgPartitionType=all img=x mac=00:00:5e:00:53:01
        for setting in "$@"; do
            declare "$setting"
        done
        . "$script"
    ) > "$S/out" 2>&1 </dev/null
    screen 'CLEAR\|BANNER\|Send method\|STOP'
}
D="$S/whole/fog.download"
check "one check-in: one banner" "$(whole "$D" type=down mc=no)" "CLEAR|BANNER|Send method NFS|STOP"
check "a minimum firmware, so two check-ins: one banner" \
    "$(whole "$D" type=down mc=no fwfirst=1 "FIRST=##@VERIFY")" "CLEAR|BANNER|Send method NFS|STOP"
check "   both check-ins did run" "$(grep -c 'Attempting to check in' "$S/out")" 2
check "multicast with a firmware step: the one check-in has the banner" \
    "$(whole "$D" type=down mc=yes fwfirst=mc)" "CLEAR|BANNER|Send method UDPCAST|STOP"
echo '. "$S/whole/fog.checkin"; . "$S/whole/fog.checkin"' > "$S/twice.sh"
check "fog.checkin two times in one shell: one banner, no send method" \
    "$(whole "$S/twice.sh" type=down mc=no)" "CLEAR|BANNER"
check "deploy over HTTPS" "$(whole "$D" type=down mc=no HTTPS=1)" "CLEAR|BANNER|Send method HTTPS|STOP"
check "deploy, multicast" "$(whole "$D" type=down mc=yes)" "CLEAR|BANNER|Send method UDPCAST|STOP"
check "deploy, multicast with HTTPS values" "$(whole "$D" type=down mc=yes HTTPS=1)" "CLEAR|BANNER|Send method UDPCAST|STOP"
check "deploy, torrent" "$(whole "$D" type=down mc=bt)" "CLEAR|BANNER|Send method Torrent-CAST|STOP"
check "capture over HTTPS" "$(whole "$S/whole/fog.upload" type=up HTTPS=1)" "CLEAR|BANNER|Send method HTTPS|STOP"
check "capture over NFS" "$(whole "$S/whole/fog.upload" type=up)" "CLEAR|BANNER|Send method NFS|STOP"
check "an inventory task has no send method" "$(whole "$S/inventory.sh" deployed=1)" "CLEAR|BANNER|STOP"

echo "=== 3. The last line"

# From after the task to the end of the choice, as shutdown-at-checkout.sh does
sed -n '/^        resolveShutdown$/,/^        fi$/p' "$OVERLAY/etc/init.d/S99fog" | sed "s#/tmp/#$S/tmp/#g" > "$S/end.sh"
check "the end block of S99fog is there" "$(grep -c 'echo " \* ' "$S/end.sh")" 2
# A task in a child shell, as bin/fog and its scripts are. $1 is its command
task() {
    : > "$S/cmdline"
    PATH="$S/bin:$PATH" bash -c '
        . "$S/lib/funcs.sh"
        reportToServer() { :; }
        printClientAddresses() { :; }
        '"$1" > "$S/out" 2>&1 </dev/null
}
# $1 is shutdown=
ending() {
    (
        resolveShutdown() { :; }
        poweroff() { echo POWEROFF; }
        reboot() { echo "REBOOT $*"; }
        shutdown="$1"
        . "$S/end.sh"
    ) > "$S/out" 2>&1
    screen .
}
rm -f "$S/tmp/fog.error"
task ':'
check "no error, reboot" "$(ending 0)" "Rebooting system as task is complete|REBOOT -f"
check "no error, power-off" "$(ending 1)" "Powering off system as task is complete|POWEROFF"
: > "$S/tmp/fog.unfinished"
check "an open firmware task, reboot" "$(ending 0)" "Rebooting system. The task is not complete.|REBOOT -f"
check "an open firmware task, power-off" "$(ending 1)" "Powering off system. The task is not complete.|POWEROFF"
rm -f "$S/tmp/fog.unfinished"
check "only fog.fwupdate and startOrStop write that file" "$(cd "$OVERLAY" && grep -rl 'fog\.unfinished' . | sort | tr '\n' ' ')" "./bin/fog.fwupdate ./etc/init.d/S99fog ./usr/share/fog/lib/funcs.sh "
task 'handleError "It broke"'
check "handleError still exits with 1" $? 1
check "an error, reboot" "$(ending 0)" "Rebooting system after an error|REBOOT -f"
check "an error, power-off" "$(ending 1)" "Powering off system after an error|POWEROFF"
rm -rf "${S:?}/tmp"
task 'handleError "It broke"'
check "the file cannot be made: handleError goes on" "$? $(grep -c 'It broke' "$S/out")" "1 1"
check "   and the screen does not show that" "$(grep -c 'fog\.error' "$S/out")" 0

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
