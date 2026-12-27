#!/bin/bash
#
# Assertion harness for the deploy of a LUKS partition that a capture stored by what is
# inside (ADR-0032): prepareLuksDeploy() and restoreLuksPartition() in funcs.sh, in the
# real order of bin/fog.download, on a pseudo terminal.
#
#   tests/checks/luks-deploy.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/luks-deploy.sh   # another tree
#
# What this harness locks:
#
#   1. With the real cryptsetup: the new container has the UUID, offset, sector size and
#      label of the sidecar, argon2id, and it opens with the new passphrase.
#   2. A file system, swap and LVM go to the mapping, which is closed before the
#      partition table is read again. Each flag of the header comes back.
#   3. Nobody at the computer, an empty or a different passphrase, multicast, a bad
#      field, a partition or disk that is too small, a trial that fails and too little
#      memory for the key: each one stops before the first write.
#   4. The passphrase is in no argument, environment, trace, file, report or screen.
#   5. A raw LUKS image, and an LVM image, deploy without cryptsetup and a question.
#
# Mechanism: tests/lib/deploy-end.sh, with a log of each call in order. PREPARE is the
# step that erases the disk. cryptsetup is a double, except in the cases of 1: a real
# format takes 6 seconds and 1 GiB. The double of open checks the passphrase.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
[[ -f $OVERLAY/usr/share/fog/lib/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $OVERLAY" >&2; exit 2; }
PATH="$PATH:/usr/sbin:/sbin"
for t in python3 jq cryptsetup gawk; do
    command -v "$t" >/dev/null || { echo "FAIL: $t is not installed"; exit 1; }
done
REALCRYPT="$(command -v cryptsetup)"
export REALCRYPT
. "$HERE/../lib/deploy-end.sh"
mkdir -p "$S/mapper" "$S/dev" "$S/image" "$S/secret"
cp "$OVERLAY/usr/share/fog/lib/procsfdisk.awk" "$S/lib/"
for lib in funcs.sh partition-funcs.sh; do
    # A stuck key ends after 2 seconds here, not 20
    sed "s#/dev/mapper/#$S/mapper/#g; s/ + 20000000))/ + 2000000))/" "$S/lib/$lib" > "$S/lib/new" && mv "$S/lib/new" "$S/lib/$lib"
done
# From the first step of the deploy, and with the real error screen
awk '/^imageDisks=""$/ { on = 1 } on' "$S/download.sh" > "$S/end.sh"
grep -q '^prepareLuksDeploy$' "$S/end.sh" || { echo "FAIL: fog.download does not run prepareLuksDeploy"; exit 1; }
awk '/^putDataBack\(\) \{$/ { on = 1 } /^imageDisks=""$/ { exit } on' "$S/download.sh" > "$S/putback.sh"

U=0f0e0d0c-1111-4222-8333-444455556666
SWAPID=36dd4f68-f0d1-44c4-989d-8c38803d2bfa
PVID=WN3LXE-giDA-Oaam-RAXM-gm5y-MBjX-TOxQrq
# Not exported: a child of FOS must not have it
SECRET='qzMARKqz "x" $Z'
# The doubles note what a child process gets
note='echo "${0##*/} $*" >> "$S/calls"; env >> "$S/env"'
double cryptsetup <<EOF
$note
EOF
cat >> "$S/bin/cryptsetup" <<'EOF'
target="${*: -1}"
case $1 in
    luksFormat)
        cat > "$S/secret/key"
        [[ -z $SLOW ]] || { echo FORMATTING > /dev/tty; sleep 0.5; }
        [[ -z $FORMAT_FAIL || $target != *$FORMAT_FAIL* ]] || { echo "Not enough memory" >&2; exit 3; }
        if [[ -n $REAL ]]; then
            [[ $target == /dev/* ]] && target="$S/dev/${target##*/}"
            exec "$REALCRYPT" "${@:1:$#-1}" "$target" < "$S/secret/key"
        fi
        cp "$S/secret/key" "$S/secret/${target##*/}"
        ;;
    luksDump)
        [[ -n $REAL ]] && exec "$REALCRYPT" "$@"
        echo "{\"keyslots\":{\"0\":{\"kdf\":{\"type\":\"argon2id\",\"memory\":${MEMORY:-1048576}}}}}"
        ;;
    -v)
        part="${*: -2:1}"
        if [[ -n $REAL ]]; then
            "$REALCRYPT" open --test-passphrase --key-file=- "$S/dev/${part##*/}" || exit
        else
            cmp -s - "$S/secret/${part##*/}" || exit 2
        fi
        : > "$S/mapper/$target"
        ;;
    close)
        [[ -n $CLOSE_FAIL ]] && { echo "Device is busy" >&2; exit 5; }
        rm "$S/mapper/$target"
        ;;
esac
EOF
double dmsetup <<'EOF'
[[ -e $S/mapper/$2 ]]
EOF
double blockdev <<'EOF'
case $1 in
    --getss) echo "${SECTOR:-512}" ;;
    --getsize64) echo $((${DISK_MIB:-200} * 1048576)) ;;
    --getsz)
        case $2 in
            /dev/sda) echo $((${DISK_MIB:-200} * 2048)) ;;
            *) echo "${PART:-79872}" ;;
        esac
        ;;
esac
EOF
double pvs <<'EOF'
[[ -e $S/vgmade ]] && echo "  vg0"
EOF
double vgs <<< 'echo "  0"'
for t in wipefs mkswap pvcreate vgcfgrestore vgchange pvresize lvextend; do
    double "$t" <<< "$note"
done
double udevadm <<< 'exit 0'
# For makeSwapSystem: an MBR table with the type 82 for each partition, and what blkid
# finds in one, from HOLDS
double flock <<< 'shift; exec "$@"'
double sfdisk <<'EOF'
printf '/dev/sda%s : start=        2048, size=       79872, type=82\n' 1 2 3
EOF
mv "$S/bin/blkid" "$S/bin/blkid.type"
double blkid <<'EOF'
[[ $* == *"-s TYPE"* ]] || exec blkid.type "$@"
[[ $HOLDS == many ]] && exit 8
[[ -n $HOLDS ]] && echo "$HOLDS" || exit 2
EOF
grep -v '^handleError()\|^makeAllSwapSystems()\|^contentCleanup()\|^runPartprobe()\|^preparePartitions()\|^verifySelectedDisk()\|^mcConnectFirst()\|^writeImage()' "$S/doubles.sh" > "$S/doubles2.sh"
cat >> "$S/doubles2.sh" <<'EOF'
preparePartitions() { say PREPARE; }
verifySelectedDisk() { say "VERIFY${luksTty:+ with hidden keys}"; }
mcConnectFirst() { say JOIN; }
runPartprobe() { say "REREAD [$(ls "$S/mapper")]"; }
writeImage() { say "WRITE $1 $2 [$(ls "$S/mapper")]"; [[ -z $WRITE_FAIL ]] || handleError "partclone failed"; }
contentCleanup() { say "CLEANUP $(declare -p luksPass luksTyped 2>/dev/null | wc -l)"; }
nvmeMatchingLbaf() { :; }
sectorSizeMismatchHint() { :; }
printClientAddresses() { :; }
growSourceBackOnError() { :; }
restoreSourceTableOnError() { :; }
restoreHybridSourceOnError() { :; }
fogBrokenLimits() { :; }
getDiskFromPartition() { disk=/dev/sda; }
hasGPT() { hasgpt=0; }
EOF
# The tables of the image: sda1 is the ESP, sda2 /boot, sda3 LUKS. 79872 sectors are 39 MiB
table() {
    cat <<EOF
label: gpt
label-id: 96F58E7F-2C6E-4B12-AC7C-F0903E1DED54
device: /dev/sda
unit: sectors
first-lba: 34
last-lba: 409566
sector-size: 512

/dev/sda1 : start=        2048, size=       20480, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
/dev/sda2 : start=       22528, size=       $1, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
/dev/sda3 : start=       $((22528 + $1)), size=       79872, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
EOF
}
# image <last lines of the sidecar>. The settings: LABEL, FLAGS, OTHER, TAB, HEAD
image() {
    rm -rf "${S:?}/image" "$S"/dev/* "$S"/mapper/* "$S/secret" "$S/env" "$S/trace" "$S/vgmade" "$S"/tmp/* "$S/mounted"
    mkdir -p "$S/image" "$S/parts" "$S/fs" "$S/secret"
    printf '/dev/sda%s\n' 1 2 3 > "$S/parts/sda"
    table 40960 > "$S/image/d1.partitions"
    table 20480 > "$S/image/d1.minimum.partitions"
    echo ":1:3" > "$S/image/d1.fixed_size_partitions"
    touch "$S/image/"{d1.mbr,d1p1.img,d1p2.img,d1p3.luks.img,d1p3.lvm.vgcfg,d1p3.root.img}
    echo "This image needs a newer FOS" > "$S/image/d1p3.img"
    printf '%s\n' "LUKSFORMAT 1" "${HEAD:-LUKS 2 $U 32768 512 47104}" "LABEL ${LABEL:--}" "FLAGS ${FLAGS:--}" "OTHERKEYS ${OTHER:-0}" "CRYPTTAB ${TAB:-ok}" "$@" > "$S/image/d1p3.lvm"
}
FS="FS extfs d1p3.luks.img -"
cat > "$S/run.sh" <<'EOF'
PATH="$S/bin:$PATH"
. "$S/lib/funcs.sh"
. "$S/doubles2.sh"
hd=/dev/sda disks=/dev/sda imgType=mps imgPartitionType=all osClass=linux
mc=no nombr="" isdebug="" contentDeploy=0 imgFormat=5 img=x imagePath="$S/image" web=http://fog/
eval "$SETTINGS"
. "$S/putback.sh"
[[ -z $TRACE ]] || { exec 2> "$S/trace"; set -x; }
. "$S/end.sh"
echo END >> "$S/calls"
EOF
# deploy <settings> [<wait for> <keys>]... Sets RC, CALLS (without the ESP and /boot) and
# SCREEN. SETTINGS is code for the shell of fog.download
deploy() {
    export SETTINGS="$1"
    shift
    : > "$S/calls"; : > "$S/env"
    echo "loglevel=3 type=down" > "$S/cmdline"
    # sane: handleError sets that. The outer shell looks at the terminal, also after Ctrl-C
    python3 "$HERE/../lib/pty-type.py" "$S/screen" 'trap : INT; stty sane; modes=$(stty -g); ulimit -t 60; bash "$S/run.sh"; rc=$?
        [[ $(stty -g) == "$modes" ]] && echo same > "$S/modes" || stty -a > "$S/modes"; exit $rc' "$@"
    RC=$?
    MODES="$(cat "$S/modes")"
    CALLS="$(sed -e "s#$S/##g" "$S/calls" | grep -v '^UMOUNT\|^REPORT type\|image/d1p[12].img')"
    SCREEN="$(tr -d '\r' < "$S/screen")"
}
NEW=("New passphrase: " "$SECRET\n" "Type it again: " "$SECRET\n")
# The marker must be nowhere in the sandbox but in the notes of the double
leak() { grep -rlF qzMARKqz "$S" --exclude-dir=secret --exclude=run.sh --exclude='doubles*' | sed "s#$S/##" | tr '\n' ' '; }
# refused <name> <text on the screen>
refused() {
    local bad=""
    [[ $RC -eq 1 ]] || bad="exit $RC"
    [[ $SCREEN == *"$2"* ]] || bad="$bad; the screen has no: $2"
    [[ $SCREEN == *"No disk was erased."* ]] || bad="$bad; it does not say that no disk was erased"
    [[ $(grep -cE '^(PREPARE|JOIN|VERIFY|WRITE|wipefs|mkswap|pvcreate|END)|luksFormat.*/dev/sda|cryptsetup .*open' "$S/calls") -eq 0 ]] || bad="$bad; it wrote: $CALLS"
    [[ -z $(leak) ]] || bad="$bad; the passphrase is in $(leak)"
    [[ $MODES == same ]] || bad="$bad; the terminal is not as before: $MODES"
    check "$1" "${bad#; }" ""
}

echo "=== 1. The real cryptsetup"
export REAL=1
LABEL="$(printf 'my "disk" ö' | base64)" HEAD="LUKS 2 $U 4096 4096 75776" image "$FS"
truncate -s $((79872 * 512)) "$S/dev/sda3"
TRACE=1 deploy 'TRACE=1' "${NEW[@]}"
check "the deploy ends" "$RC $(tail -n 1 <<< "$CALLS")" "0 END"
json=$("$REALCRYPT" luksDump --dump-json-metadata "$S/dev/sda3")
check "UUID and label" "$(blkid -p -s UUID -o value "$S/dev/sda3")|$(blkid -p -s LABEL -o value "$S/dev/sda3")" "$U|my \"disk\" ö"
check "offset, sector size, cipher, key and slot" "$(jq -r '[.segments["0"].offset, .segments["0"].sector_size, .segments["0"].encryption, .keyslots["0"].key_size, .keyslots["0"].kdf.type, .keyslots["0"].af.hash, (.keyslots | length)] | join(" ")' <<< "$json")" "2097152 4096 aes-xts-plain64 64 argon2id sha256 1"
check "the trial has the same settings as the partition" "$(grep luksFormat <<< "$CALLS" | sed 's# [^ ]*$##' | sort -u | wc -l)" 1
printf '%s' "$SECRET" | "$REALCRYPT" open --test-passphrase --key-file=- "$S/dev/sda3"
check "it opens with the new passphrase" $? 0
check "the passphrase is nowhere, also not in the trace" "$(leak)|$(grep -c luksFormat "$S/trace")" "|0"
rm -rf "$S/dev/sda3"
unset REAL

echo "=== 2. What goes into the container"
format="cryptsetup luksFormat -q --type luks2 --uuid $U --offset 32768 --sector-size 512 --cipher aes-xts-plain64 --key-size 512 --hash sha256 --pbkdf argon2id --key-file=-"
start="$format tmp/fogluks.trial
cryptsetup luksDump --dump-json-metadata tmp/fogluks.trial
VERIFY
PREPARE"
open="cryptsetup -v open --type luks2 --disable-locks --key-file=- /dev/sda3 fogluks-sda3"
image "$FS"
deploy "" "${NEW[@]}"
check "a file system: all steps in order" "$(grep -v '^REREAD \[\]\|^REPORT' <<< "$CALLS")" "$start
$format /dev/sda3
$open
wipefs -a mapper/fogluks-sda3
WRITE image/d1p3.luks.img mapper/fogluks-sda3 [fogluks-sda3]
cryptsetup close --disable-locks fogluks-sda3
CLEANUP 0
COMPLETE
END"
check "   no re-read of the table while it is open" "$(grep -c 'REREAD \[f' "$S/calls")" 0
check "   the passphrase is nowhere" "$(leak)" ""
check "   the screen shows the layout" "$(grep -c 'Keyboard layout: us$' <<< "$SCREEN")" 1
image "$FS"
deploy "imgFormat=6 keymap=de" "${NEW[@]}"
check "a split image, a German keyboard" "$(grep '^WRITE' <<< "$CALLS")|$(grep -c 'Keyboard layout: de' <<< "$SCREEN")" 'WRITE image/d1p3.luks.img* mapper/fogluks-sda3 [fogluks-sda3]|1'
image "FS swap - $SWAPID"
deploy "" "${NEW[@]}"
check "swap" "$(grep '^mkswap\|^WRITE' <<< "$CALLS")" "mkswap -U $SWAPID mapper/fogluks-sda3"
image "FS swap - -"
deploy "" "${NEW[@]}"
check "swap without a UUID" "$(grep '^mkswap\|^WRITE' <<< "$CALLS")" "mkswap mapper/fogluks-sda3"
lvmlines=("PV $PVID $S/mapper/fogluks-sda3 47104 47104" "VG vg0 $PVID 8192" "LV root $PVID 32768 32768 extfs d1p3.root.img -" "LV swap_1 $PVID 8192 8192 swap - $SWAPID")
image "${lvmlines[@]}"
sed "s#/dev/\${vggroup}/#$S/vg/#; s#\"/dev/\$vggroup#\"$S/vg#" "$S/lib/funcs.sh" > "$S/lib/new" && mv "$S/lib/new" "$S/lib/funcs.sh"
mkdir -p "$S/vg" && touch "$S/vg/root" "$S/vg/swap_1"
# 47104, and 2048 before the first extent
PART=49152 deploy "" "${NEW[@]}"
check "LVM of the same size: the metadata comes back" "$(grep -vE 'luksDump|luksFormat|^(REREAD|REPORT|VERIFY|PREPARE|CLEANUP|COMPLETE|END)' <<< "$CALLS")" "$open
vgchange -an
wipefs -a mapper/fogluks-sda3
pvcreate -ff -y --uuid $PVID --restorefile image/d1p3.lvm.vgcfg mapper/fogluks-sda3
vgcfgrestore -f image/d1p3.lvm.vgcfg vg0
vgchange -ay vg0
pvresize mapper/fogluks-sda3
WRITE image/d1p3.root.img vg/root [fogluks-sda3]
mkswap -U $SWAPID vg/swap_1
vgchange -an vg0
cryptsetup close --disable-locks fogluks-sda3"
image "${lvmlines[@]}"
PART=79872 deploy "" "${NEW[@]}"
check "LVM on a larger partition grows" "$RC $(grep -c '^pvresize mapper/fogluks-sda3$' <<< "$CALLS")" "0 1"
for flag in allow-discards:--allow-discards same-cpu-crypt:--perf-same_cpu_crypt submit-from-crypt-cpus:--perf-submit_from_crypt_cpus \
    no-read-workqueue:--perf-no_read_workqueue no-write-workqueue:--perf-no_write_workqueue high_priority:--perf-high_priority \
    allow-discards,no-read-workqueue:"--allow-discards --perf-no_read_workqueue"; do
    FLAGS="${flag%%:*}" image "$FS"
    deploy "" "${NEW[@]}"
    check "the flag ${flag%%:*} comes back" "$(grep ' open ' <<< "$CALLS")" "cryptsetup -v open --type luks2 --disable-locks ${flag#*:} --persistent --key-file=- /dev/sda3 fogluks-sda3"
    # cryptsetup must know each option
    LC_ALL=C cryptsetup open ${flag#*:} --persistent --test-passphrase /nonexistent 2>&1 | grep -q 'nknown option' && check "   cryptsetup has the option" no yes
done
OTHER=2 TAB=unknown image "$FS"
deploy "" "${NEW[@]}"
check "the warnings of the capture come again, in the task log too" "$(grep -c 'REPORT text=Other key slots of /dev/sda3 on the captured computer: 2\.\|REPORT text=FOS could not find in /etc/crypttab how Linux opens /dev/sda3\.' <<< "$CALLS") $(grep -c 'Other key slots of\|could not find in /etc/crypttab' <<< "$SCREEN")" "2 2"
check "NFS: a line on the screen and in the task log" "$(grep -c 'REPORT text=The files of the encrypted partitions cross .*(NFS)\.' <<< "$CALLS") $(grep -c 'without encryption (NFS)' <<< "$SCREEN")" "1 1"
image "$FS"
deploy 'contentOn() { [[ ${FUNCNAME[1]} == prepareLuksDeploy ]]; }' "${NEW[@]}"
check "over HTTPS: no line about NFS" "$RC $(grep -c '(NFS)' <<< "$SCREEN")" "0 0"
image "$FS"
deploy "imgType=n" "${NEW[@]}"
check "a resizable image" "$RC $(grep -c '^WRITE' <<< "$CALLS")" "0 1"
image "$FS"
deploy "imgPartitionType=3 nombr=1" "${NEW[@]}"
check "one partition" "$RC $(grep -c '^WRITE\|^PREPARE' <<< "$CALLS")" "0 1"
image "$FS"
deploy "imgPartitionType=2 nombr=1"
check "another partition: no question" "$RC $(grep -c 'cryptsetup\|assphrase' "$S/calls" "$S/screen" | tr '\n' ' ')" "0 $S/calls:0 $S/screen:0 "
image "$FS"
deploy "" "New passphrase: " "wrong\n" "again: " "other\n" "New passphrase: " "\n" "${NEW[@]}"
check "the third try counts" "$RC $(grep -c 'not the same\|empty passphrase' <<< "$SCREEN")" "0 2"

echo "=== Keys at the wrong time"
# leak looks at the screen too. An echo without a text comes after each prompt
EARLY='qzMARKqz early\n'
early='echo() { builtin echo "$@"; [[ $# -gt 0 && $* != *"Type a new passphrase"* ]] || { builtin echo GAP; sleep 0.5; }; }'
image "$FS"
SLOW=1 deploy "$early" "GAP" "$EARLY" "New passphrase: " "$SECRET\n" "GAP" "$EARLY" "again: " "$SECRET\n" "GAP" "$EARLY" "FORMATTING" "$EARLY"
check "before the first prompt, between the two, and during the trial" "$RC $(grep -c '^WRITE' <<< "$CALLS") $(leak)|$MODES" "0 1 |same"
image "$FS"
SLOW=1 deploy "" "${NEW[@]}" "FORMATTING" 'qzMARKqz early' 0.1 '\x03'
check "Ctrl-C during the trial" "$RC $(grep -c 'PREPARE\|^WRITE' <<< "$CALLS") $(leak)|$MODES" "130 0 |same"
image "$FS"
SLOW=1 FORMAT_FAIL=trial deploy "" "${NEW[@]}" "FORMATTING" "$EARLY"
refused "the trial fails while keys come" "This computer cannot make the encrypted partition."
image "$FS"
SLOW=1 FORMAT_FAIL=trial deploy "isdebug=yes" "Press [Enter]" "$EARLY" "${NEW[@]}" "FORMATTING" "$EARLY" "Press [Enter]" "shown again\n"
check "a debug task: the echo is on at the pause of the error" "$RC $(grep -c 'shown again' <<< "$SCREEN") $(leak)|$MODES" "1 1 |same"

echo "=== 3. Before the first write"
image "$FS"
deploy "" "New passphrase: " "a\n" "again: " "b\n" "New passphrase: " "a\n" "again: " "\n" "New passphrase: " "\n"
refused "three tries that differ or are empty" "Three tries without the same passphrase twice."
cp "$S/lib/funcs.sh" "$S/lib/long"
sed 's/ 300 300$/ 0.4 0.4/' "$S/lib/long" > "$S/lib/funcs.sh"
image "$FS"
deploy ""
refused "nobody types" "Nobody typed the new passphrase."
image "$FS"
deploy "" "New passphrase: " "$SECRET\n"
refused "nobody types it again" "Nobody typed the new passphrase."
image "$FS"
deploy "" "New passphrase: " "a"
refused "somebody does not finish" "Nobody finished typing the new passphrase, for example 5 minutes without a key."
mv "$S/lib/long" "$S/lib/funcs.sh"
image "$FS"
deploy 'stty() { command stty "$@"; [[ $1 != -echo ]] || { echo READY; sleep 0.3; }; }' "" 'hold:a'
refused "a stuck key" "A key of the keyboard is stuck, so nobody can type the new passphrase. Check the keyboard, then deploy again."
image "$FS"
deploy "mc=yes"
refused "multicast" "Multicast cannot deploy this image. Cancel the session, then deploy it with unicast."
image "$FS"
deploy "readonly luksPass=1" 2>/dev/null
check "a locked name" "$RC $(grep -c 'locks the name luksPass' <<< "$SCREEN") $(grep -c PREPARE <<< "$CALLS")" "1 1 0"
sed -i.bak 's/^LUKSFORMAT 1/LUKSFORMAT 2/' "$S/image/d1p3.lvm"
deploy ""
refused "a newer format" "Update FOS, then deploy again."
image "$FS"
MEMORY=65535 deploy "" "${NEW[@]}"
refused "memory for the key below the floor" "too little free memory to protect the passphrase"
image "$FS"
MEMORY=65536 deploy "" "${NEW[@]}"
check "memory on the floor goes on, with a line" "$RC $(grep -c 'uses 64 MiB of memory, less than normal' <<< "$SCREEN")" "0 1"
image "$FS"
MEMORY=524288 deploy "" "${NEW[@]}"
check "memory of 512 MiB has no line" "$RC $(grep -c 'less than normal' <<< "$SCREEN")" "0 0"
image "$FS"
FORMAT_FAIL=trial deploy "" "${NEW[@]}"
refused "the trial fails" "This computer cannot make the encrypted partition."
# Sizes: 32768 + 47104 = 79872 sectors
HEAD="LUKS 2 $U 32768 512 47112" image "$FS"
for how in "" "imgType=mpa" "imgType=n"; do
    deploy "$how"
    refused "8 sectors too few (${how:-imgType=mps})" "The encrypted partition 3 needs 40 MiB, but it has only 39 MiB on /dev/sda."
done
image "$FS"
PART=79871 deploy "imgPartitionType=3 nombr=1"
refused "one partition, one sector too few" "The encrypted partition 3 needs 39 MiB"
# All Disks: only disk 2 has a LUKS partition
HEAD="LUKS 2 $U 32768 512 47112" image "$FS"
mv "$S/image/d1p3.lvm" "$S/image/d2p3.lvm"
sed 's/sda/sdb/' "$S/image/d1.partitions" > "$S/image/d2.partitions"
deploy 'imgType=mpa disks="/dev/sda /dev/sdb"'
refused "8 sectors too few on disk 2" "The encrypted partition 3 needs 40 MiB, but it has only 39 MiB on /dev/sdb."
HEAD="LUKS 2 $U 32768 4096 47104" image "$FS"
PART=79876 deploy "imgPartitionType=3 nombr=1"
refused "a partition that is not a multiple of the sector size" "The size of partition 3 on /dev/sda is not a multiple of 4096 bytes, as its encryption needs."
image "$FS"
DISK_MIB=60 deploy ""
refused "a disk that is too small (mps)" "The disk /dev/sda is too small for the image."
# Without the GPT, the kernel cuts partition 3: it starts at 31 MiB
image "$FS"
sed -i 's/^label: gpt/label: dos/; /^first-lba/d; /^last-lba/d; s/type=.*/type=83/' "$S/image/d1.partitions"
DISK_MIB=60 deploy ""
refused "the end of an MBR disk cuts the partition (mps)" "The encrypted partition 3 needs 39 MiB, but it has only 29 MiB on /dev/sda."
image "$FS"
DISK_MIB=50 deploy "imgType=n"
refused "a disk that is too small (n)" "The encrypted partition 3 needs 39 MiB"
for how in "" "imgType=n"; do
    image "$FS"
    sed -i '/sda3/d' "$S"/image/d1.*partitions
    deploy "$how"
    refused "the table of the image has no such partition (${how:-imgType=mps})" "FOS cannot tell how large partition 3 is on /dev/sda, or the image does not fit."
done
image "$FS"
SECTOR=4096 deploy ""
check "another sector size of the disk" "$RC $(grep -c 'Sector size mismatch' <<< "$SCREEN") $(grep -c 'No disk was erased\.' <<< "$SCREEN") $(grep -c PREPARE <<< "$CALLS")" "1 1 1 0"
bad() {
    local name="$1"
    deploy "" 2>/dev/null
    refused "bad sidecar: $name" "The description of the encrypted partition 3 (d1p3.lvm) is not valid."
}
for head in "2 $U 2040 512 47104" "2 $U 131080 512 47104" "2 $U 32769 512 47104" "2 $U 08192 512 47104" "2 $U 32768 256 47104" "2 $U 32768 4096 47100" \
    "2 $U 32768 512 0" "2 --help 32768 512 47104" "2 $U 32768 512 47104 --x" "2 $U 32768 512" "1 $U 32768 512 47104" "2 $U 32768 512 \$(id)"; do
    HEAD="LUKS $head" image "$FS"; bad "LUKS ${head/$U/UUID}"
done
LABEL='a;b' image "$FS"; bad "a label that is not base64"
FLAGS=no-journal image "$FS"; bad "a flag that FOS does not know"
FLAGS='allow-discards --key-file' image "$FS"; bad "a flag with an option"
OTHER=x image "$FS"; bad "a number of key slots"
TAB=no image "$FS"; bad "a crypttab state"
image "FS ntfs d1p3.luks.img -"; bad "a file system that is not supported"
image "FS extfs ../../etc/x.luks.img -"; bad "a file in another folder"
image "FS swap - -L"; bad "an option for mkswap"
image; bad "no line about the inside"
image "$FS" "$FS"; bad "two lines about the inside"
image "PV $PVID $S/mapper/fogluks-sda3 47104 47104" "VG -x $PVID 8192" "LV root $PVID 32768 32768 extfs d1p3.root.img -"; bad "a volume group with the name of an option"
image "PV $PVID $S/mapper/fogluks-sda3 47104 47104" "VG vg0 $PVID 8192" "LV ../x $PVID 32768 32768 extfs d1p3.root.img -"; bad "a volume with a path"

echo "=== After the first write"
image "$FS"
FORMAT_FAIL=sda3 deploy "" "${NEW[@]}"
check "the format fails: the deploy fails" "$RC $(grep -c 'Could not make the encrypted partition /dev/sda3' <<< "$SCREEN") $(grep -c '^WRITE' <<< "$CALLS") $(leak)" "1 1 0 "
image "$FS"
WRITE_FAIL=1 deploy "" "${NEW[@]}"
check "partclone fails: nothing stays open" "$RC $(ls "$S/mapper" | wc -l) $(leak)" "1 0 "
image "$FS"
CLOSE_FAIL=1 deploy "" "${NEW[@]}"
check "it does not close: the deploy fails" "$RC $(grep -c 'Could not close the encrypted partition /dev/sda3' <<< "$SCREEN")" "1 1"
image "$FS"
deploy 'preparePartitions() { say PREPARE; sed -i "s/ 32768 512/ 32768 --x/" "$S/image/d1p3.lvm"; }' "${NEW[@]}"
check "the share changes the sidecar after the checks" "$RC $(grep -c 'changed during the deploy\. The disk is erased already\. Deploy again when no capture or replication of this image runs\.' <<< "$SCREEN") $(grep -c '^WRITE\|luksFormat.*sda3' <<< "$CALLS")" "1 1 0"
image "$FS"
deploy 'imgPartitionType=3 nombr=1; verifySelectedDisk() { rm "$S/image/d1p3.lvm"; }' "${NEW[@]}"
check "the same with one partition: the disk is not erased" "$RC $(grep -c 'changed during the deploy\. Deploy again when' <<< "$SCREEN") $(grep -c '^WRITE\|luksFormat.*sda3' <<< "$CALLS")" "1 1 0"
for change in 'rm "$S/image/d1p3.lvm"' 'sed -i 1s/.*/LVMFORMAT\ 2/ "$S/image/d1p3.lvm"'; do
    image "$FS"
    deploy "preparePartitions() { say PREPARE; $change; }" "${NEW[@]}"
    check "it is not LUKS any more: $change" "$RC $(grep -c 'The description of the encrypted partition /dev/sda3 changed during the deploy' <<< "$SCREEN") $(grep -c '^WRITE.*sda3\|pvcreate' <<< "$CALLS")" "1 1 0"
done
image "$FS"
mv "$S/image/d1p3.lvm" "$S/later"
deploy 'preparePartitions() { say PREPARE; mv "$S/later" "$S/image/d1p3.lvm"; }'
check "it is LUKS only after the checks" "$RC $(grep -c 'changed during the deploy' <<< "$SCREEN") $(grep -c '^WRITE.*sda3\|cryptsetup' <<< "$CALLS")" "1 1 0"
image "$FS"
deploy 'preparePartitions() { say PREPARE; cp "$S/image/d1p3.lvm" "$S/image/d1p2.lvm"; }' "${NEW[@]}"
check "the same next to a partition that was checked" "$RC $(grep -c 'encrypted partition /dev/sda2 changed during the deploy' <<< "$SCREEN") $(grep -c 'luksFormat.*sda' <<< "$CALLS")" "1 1 0"
# All files go away. In All Disks, a disk without files is left out
for how in mps mpa; do
    image "$FS"
    touch "$S/image/d1.original.swapuuids"
    [[ $how == mpa ]] && rm "$S"/image/d1p[12].img
    deploy "imgType=$how; preparePartitions() { say PREPARE; rm \"\$S\"/image/d1p3.*; }" "${NEW[@]}"
    check "all files of it are gone ($how)" "$RC $(grep -c 'encrypted partition 3 on /dev/sda changed during the deploy' <<< "$SCREEN") $(grep -c '^mkswap\|^WRITE\|^COMPLETE' <<< "$CALLS")" "1 1 0"
done
# swapcase <name> <mkswap for sda3> <in sda3>: sda3 has the type 82
swapcase() {
    touch "$S/image/d1.original.swapuuids"
    HOLDS="$3" deploy "imgType=n" "${@:4}"
    check "$1" "$RC $(grep '^mkswap.*sda3' <<< "$CALLS")" "0 $2"
}
export HOLDS
image "$FS"; swapcase "type 82: a new container stays" "" crypto_LUKS "${NEW[@]}"
image "$FS"; rm "$S/image/d1p3.lvm"; swapcase "type 82: a raw LUKS image stays" "" crypto_LUKS
image "$FS"; rm "$S/image/d1p3.lvm"; swapcase "type 82: more than one signature stays" "" many
image "$FS"; rm "$S/image/d1p3.lvm"; swapcase "type 82: a swap image becomes swap, as before" "mkswap /dev/sda3" swap
image "$FS"; rm "$S/image/d1p3.lvm"; swapcase "type 82: a swap image of a hibernated Linux too, as before" "mkswap /dev/sda3" swsuspend
image "$FS"; rm "$S/image/d1p3.lvm"; swapcase "type 82: an image with nothing in it becomes swap, as before" "mkswap /dev/sda3" ""
image "$FS"; rm "$S"/image/d1p3.*; swapcase "type 82: no file in the image, an old ext4 of the target becomes swap" "mkswap /dev/sda3" ext4
HOLDS=""
image "$FS"
touch "$S/mapper/fogluks-sda9"
deploy "" "${NEW[@]}"
check "a mapping of an earlier task is closed first" "$RC $(head -n 1 <<< "$CALLS")" "0 cryptsetup close --disable-locks fogluks-sda9"

echo "=== 5. Images of before"
image "$FS"
rm "$S/image/d1p3.lvm"
deploy ""
check "a raw LUKS image: as before, no question" "$RC $(grep 'cryptsetup\|WRITE' <<< "$CALLS") $(grep -c assphrase <<< "$SCREEN")" "0 WRITE image/d1p3.img /dev/sda3 [] 0"
image "$FS"
printf '%s\n' "LVMFORMAT 2" "${lvmlines[@]/$S\/mapper\/fogluks-/\/dev\/}" > "$S/image/d1p3.lvm"
PART=49152 deploy ""
check "an LVM image: as before, no question" "$RC $(grep -c 'cryptsetup' <<< "$CALLS") $(grep -c assphrase <<< "$SCREEN") $(grep pvcreate <<< "$CALLS")" "0 0 0 pvcreate -ff -y --uuid $PVID --restorefile image/d1p3.lvm.vgcfg /dev/sda3"

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
