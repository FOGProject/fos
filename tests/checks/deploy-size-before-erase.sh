#!/bin/bash
#
# Assertion harness for fos#340: a deploy to a disk that is too small stops before
# anything is written to it. checkImageFits() in funcs.sh, in the real order of
# bin/fog.download, for "Single Disk - Resizable" (n) and "Multiple Partition Image -
# Single Disk" (mps).
#
#   tests/checks/deploy-size-before-erase.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/deploy-size-before-erase.sh   # another tree
#   SIZES=<n> tests/checks/deploy-size-before-erase.sh   # more disk sizes in 1
#
# What this harness locks:
#
#   1. For a range of disk sizes, FOS stops exactly when the deploy without the check
#      fails: GPT and MBR, sectors of 512 and 4096 bytes, n and mps.
#   2. The error has the size of the disk and the size that the image needs. A disk of
#      that size works, and a disk of 1 MiB less does not.
#   3. After a stop, the disk has the same bytes as before, and no other step ran: no
#      health check, no multicast join, no NVMe reformat. Also in a multicast and a
#      debug task.
#   4. What is not known, or an old image, is no reason to stop.
#   5. An NVMe disk that gets another sector size: the check uses the new one.
#   6. The numbers that the check takes from an image are those of the real partclone,
#      where the host has it.
#
# Mechanism: the disk is a sparse file. preparePartitions() and all below it are the real
# ones, with the real sfdisk and sgdisk. sgdisk knows only sectors of 512 bytes in a
# file, so for 4096 its double gives it a file with the same number of sectors. The
# double of putDataBack() does what partclone does with the sizes: it refuses a
# partition that is smaller than the captured one.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
[[ -f $OVERLAY/usr/share/fog/lib/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $OVERLAY" >&2; exit 2; }
HOSTPATH="$PATH:/usr/sbin:/sbin"
PATH="$HOSTPATH"
for t in sfdisk sgdisk gawk flock gzip; do
    command -v "$t" >/dev/null || { echo "FAIL: $t is not installed"; exit 1; }
done
SFDISK="$(command -v sfdisk)" SGDISK="$(command -v sgdisk)"
export SFDISK SGDISK
S="$(mktemp -d)" || exit 1
export S
trap 'rm -rf "${S:?}"' EXIT
mkdir -p "$S/lib" "$S/bin" "$S/tmp" "$S/image"

PASS=0
FAIL=0
check() {
    if [[ $2 == "$3" ]]; then
        PASS=$((PASS + 1))
        echo "PASS: $1"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n   got:  %s\n   want: %s\n' "$1" "$2" "$3"
    fi
}

cp "$OVERLAY/usr/share/fog/lib/procsfdisk.awk" "$S/lib/"
for lib in "$OVERLAY"/usr/share/fog/lib/*.sh; do
    # /tmp/ first: $S can be under /tmp
    sed -e "s#\([ \"=>]\)/tmp/#\1$S/tmp/#g" -e "s#/usr/share/fog/lib/#$S/lib/#g" -e "s#/proc/cmdline#$S/cmdline#g" "$lib" > "$S/lib/${lib##*/}"
done
echo "type=down" > "$S/cmdline"
awk '/^preparePartitions\(\) \{$/ { on = 1 } /^putDataBack\(\) \{$/ { on = 0 } on' "$OVERLAY/bin/fog.download" > "$S/prepare.sh"
awk '/^imageDisks=""$/ { on = 1 } on' "$OVERLAY/bin/fog.download" > "$S/end.sh"
grep -q '^findHDDInfo$' "$S/end.sh" || { echo "ERROR: cannot read the end of fog.download" >&2; exit 2; }

# ---- the tools ----------------------------------------------------------------
# $S/sector is the sector size of the disk

double() {
    { echo '#!/bin/bash'; cat; } > "$S/bin/$1"
    chmod +x "$S/bin/$1"
}
double blockdev <<'EOF'
[[ -f $2 && -z $NO_SIZE ]] || exit 1
case $1 in
    --getsize64) stat -c %s "$2" ;;
    --getsz) echo $(($(stat -c %s "$2") / 512)) ;;
    --getss|--getpbsz) cat "$S/sector" ;;
esac
EOF
double sfdisk <<'EOF'
echo "sfdisk $*" >> "$S/calls"
exec "$SFDISK" --sector-size "$(cat "$S/sector")" "$@"
EOF
double sgdisk <<'EOF'
echo "sgdisk $*" >> "$S/calls"
# The real one sleeps for a second after each write
[[ $1 == -gl ]] || exec dd if=/dev/zero of="$2" bs=512 count=34 2>/dev/null
[[ $(cat "$S/sector") == 512 ]] && exec "$SGDISK" "$@"
rm -f "$S/tmp/same"
truncate -s $(($(stat -c %s "$3") / 8)) "$S/tmp/same"
exec "$SGDISK" -gl "$2" "$S/tmp/same"
EOF
# The disk is a file, which dd would cut
double dd <<EOF
[[ " \$* " == *" of=\$DISK "* ]] && set -- "\$@" conv=notrunc
exec $(command -v dd) "\$@"
EOF
double nvme <<'EOF'
[[ $1 == id-ns ]] && printf 'lbaf  0 : ms:0   lbads:9  rp:0x2 (in use)\nlbaf  1 : ms:0   lbads:12 rp:0x1\n'
[[ $1 == format ]] || exit 0
echo "nvme $*" >> "$S/calls"
[[ -n $FORMAT_FAIL ]] && exit 1
echo 4096 > "$S/sector"
EOF
# An image in this harness is the text "DEVICE <bytes>". partclone.info prints that size
# as the real one does, see 6
double partclone.info <<'EOF'
read -r word bytes
[[ $word == DEVICE ]] || { echo "Partclone fail, please check /dev/null !"; exit 1; }
printf 'Partclone v0.3.56 http://partclone.org\nShowing info of image (-)\nFile system:  NTFS\nDevice size:   41.9 MB = %s Blocks\nSpace in use:   7.8 MB = 1906 Blocks\nFree Space:    34.1 MB = 8334 Blocks\nBlock size:   512 Byte\n\n' $((bytes / 512)) >&2
EOF
double zstdmt <<< '[[ $1 == -dc ]] && exec gzip -dc'
double pigz <<< '[[ $1 == -dc ]] && exec gzip -dc'
for t in udevadm umount usleep; do double "$t" <<< 'exit 0'; done

cat > "$S/run.sh" <<'EOF'
PATH="$S/bin:$PATH"
. "$S/lib/funcs.sh"
say() { echo "$*" >> "$S/calls"; }
handleError() { echo "ERROR: $1"; exit 1; }
dots() { :; }
findHDDInfo() { :; }
closeStaleLuks() { :; }
diskHealthCheck() { say HEALTH; }
verifySelectedDisk() { :; }
mcConnectFirst() { say JOIN; }
# A debug task waits for a key
read() { [[ $1 == -p ]] || builtin read "$@"; }
restoreHybridMBROnly() { :; }
forgetLuksPass() { :; }
contentCleanup() { :; }
completeTasking() { say COMPLETE; }
putDataBack() {
    local number start length sectors part file bytes
    sectors=$(($(stat -c %s "$hd") / $(cat "$S/sector")))
    # sgdisk wrote no table to a disk with sectors of 4096 bytes, see its double
    { [[ $imgType == mps && $(cat "$S/sector") == 4096 ]] && cat "$imagePath/d1.partitions" || sfdisk -d "$hd" 2>/dev/null; } |
        sed -n 's/^[^ ]*[^0-9]\([0-9]\+\) : start= *\([0-9]\+\), size= *\([0-9]\+\).*/\1 \2 \3/p' > "$S/tmp/parts"
    for file in "$imagePath"/d1p*.img*; do
        [[ -f $file ]] || continue
        part="${file##*/d1p}"
        builtin read -r number start length < <(grep "^${part%%.*} " "$S/tmp/parts")
        [[ -n $number ]] || handleError "no partition ${part%%.*}"
        [[ $((start + length)) -gt $sectors ]] && length=$((sectors - start))
        builtin read -r _ bytes < <(gzip -dcf "$file" | tr -d '\0')
        [[ -z $bytes || $((length * $(cat "$S/sector"))) -ge $bytes ]] || handleError "partclone: partition $number is smaller than source"
    done
    restoredParts=all
}
hd="$DISK" disks="$DISK" osid=9 img=Lab type=down mc=no nombr="" isdebug="" imgFormat=3 imgLegacy="" imgType=n
imgPartitionType=all imagePath="$S/image" contentDeploy=0 fixed_size_partitions="" ismajordebug=0
determineOS "$osid" >/dev/null
eval "$SETTINGS"
. "$S/prepare.sh"
[[ -z $WITHOUT ]] || checkImageFits() { :; }
. "$S/end.sh"
EOF
MIB=1048576
export DISK="$S/sda"
# deploy <bytes of the disk> [settings]: sets RC, OUT and CALLS. The disk has old data
deploy() {
    export SETTINGS="$2"
    rm -f "$DISK"
    printf 'old data' > "$DISK"
    truncate -s "$1" "$DISK"
    echo "${SECTOR:-512}" > "$S/sector"
    : > "$S/calls"
    OUT="$(timeout 60 bash "$S/run.sh" 2>&1 </dev/null)"
    RC=$?
    CALLS="$(sed "s#$S/##g" "$S/calls" | tr '\n' '|')"
}
# stopped <name>: it stopped with the error, and the disk is as before
stopped() {
    local bad=""
    [[ $RC -eq 1 ]] || bad="exit $RC"
    [[ $OUT == *"ERROR: The disk $DISK is too small for the image. It has "*" MiB, and the image needs "*" MiB. Use a larger disk. No disk was erased."* ]] || bad="$bad; the screen: $OUT"
    [[ -z $CALLS ]] || bad="$bad; it did: $CALLS"
    [[ "$(head -c 8 "$DISK")" == "old data" && $(tr -d '\0' < "$DISK" | wc -c) -eq 8 ]] || bad="$bad; the disk is not as before"
    check "$1" "${bad#; }" ""
}
# goes <name>: the check did not stop it. The rest of the deploy can fail, as before
goes() { check "$1" "$(grep -c 'No disk was erased' <<< "$OUT") $(grep -c HEALTH "$S/calls")" "0 1"; }
needed() { sed -n 's/.*the image needs \([0-9]*\) MiB.*/\1/p' <<< "$OUT"; }

# ---- the images -----------------------------------------------------------------
# table <file> <label> <sector size> <MiB of the disk> <start,size,type>...: MiB, a
# size of 0 is left out, so that the numbers of the others stay. Makes $S/source
table() {
    local file="$1" label="$2" per=$((MIB / $3)) sector="$3" mib="$4" part start size type n=0
    shift 4
    rm -f "$S/source"
    truncate -s "${mib}M" "$S/source"
    {
        printf 'label: %s\nunit: sectors\n' "$label"
        [[ $label == gpt ]] && echo "first-lba: ${FIRST:-$per}"
        echo
        for part in "$@"; do
            n=$((n + 1))
            IFS=, read -r start size type <<< "$part"
            printf '/dev/sda%s : start=%s, size=%s%s\n' "$n" $((start * per)) $((size * per)) "${type:+, type=$type}"
        done
    } > "$S/script"
    "$SFDISK" -q --sector-size "$sector" "$S/source" < "$S/script" >/dev/null 2>&1 || { echo "ERROR: sfdisk made no table" >&2; exit 2; }
    "$SFDISK" -d --sector-size "$sector" "$S/source" 2>/dev/null | sed "s#$S/source#/dev/sda#" > "$file"
}
# The d1.mbr of $S/source. For sectors of 4096 bytes, from a disk of 512 with the same
# sector numbers: the file has no sector size
mbr() {
    if [[ $1 == dos ]]; then
        head -c 512 "$S/source" > "$S/image/d1.mbr"
    else
        [[ $2 == 512 ]] || {
            truncate -s $(($(stat -c %s "$S/source") / 8)) "$S/same"
            "$SFDISK" -q "$S/same" < "$S/script" >/dev/null 2>&1
            mv "$S/same" "$S/source"
        }
        "$SGDISK" -b "$S/image/d1.mbr" "$S/source" >/dev/null
    fi
}
# content <partition> <KiB>: the image of a partition of this size
content() { echo "DEVICE $(($2 * 1024))" > "$S/image/d1p$1.img"; }
# image <name> [sector size]: sets SECTOR, SETUP (settings of the deploy), and LOW and
# HIGH, the MiB of the disks to try
image() {
    rm -rf "$S/image"
    mkdir "$S/image"
    SECTOR="${2:-512}" SETUP="" LOW=100 HIGH=420
    local l="${1%% *}"
    case $1 in
        "gpt windows")
            # ESP, Windows (shrunk from 340 to 120), recovery
            table "$S/image/d1.partitions" gpt "$SECTOR" 400 1,20 21,340 361,20
            table "$S/image/d1.minimum.partitions" gpt "$SECTOR" 400 1,20 21,120 141,20
            mbr gpt "$SECTOR"
            echo 1:3 > "$S/image/d1.fixed_size_partitions"
            content 1 20480; content 2 122880; content 3 20480
            ;;
        "gpt linux")
            # ESP, ext4 with 5 percent of room, swap
            table "$S/image/d1.partitions" gpt "$SECTOR" 400 1,20 21,340 361,30
            table "$S/image/d1.minimum.partitions" gpt "$SECTOR" 400 1,20 21,120 141,30
            mbr gpt "$SECTOR"
            echo 1:3 > "$S/image/d1.fixed_size_partitions"
            content 1 20480; content 2 116736
            SETUP="osid=50; osClass=linux"
            ;;
        "dos windows")
            # The partitions stay where they are in the minimum table
            table "$S/image/d1.partitions" dos "$SECTOR" 400 1,20,7 21,340,7 361,20,27
            table "$S/image/d1.minimum.partitions" dos "$SECTOR" 400 1,20,7 21,120,7 361,20,27
            mbr dos
            echo 1:3 > "$S/image/d1.fixed_size_partitions"
            content 1 20480; content 2 122880; content 3 20480
            ;;
        "dos last")
            table "$S/image/d1.partitions" dos "$SECTOR" 400 1,20,7 21,370,7
            table "$S/image/d1.minimum.partitions" dos "$SECTOR" 400 1,20,7 21,120,7
            mbr dos
            echo 1 > "$S/image/d1.fixed_size_partitions"
            content 1 20480; content 2 122880
            ;;
        "dos linux")
            # ext4 with 5 percent of room, and swap in an extended partition
            table "$S/image/d1.partitions" dos "$SECTOR" 400 1,340,83 341,40,5 0,0 0,0 342,38,82
            table "$S/image/d1.minimum.partitions" dos "$SECTOR" 400 1,120,83 341,40,5 0,0 0,0 342,38,82
            mbr dos
            echo 5 > "$S/image/d1.fixed_size_partitions"
            content 1 116736
            touch "$S/image/d1p2.ebr"
            SETUP="osid=50; osClass=linux"
            ;;
        "gpt mps")
            table "$S/image/d1.partitions" gpt "$SECTOR" 250 1,20 21,200 221,20
            mbr gpt "$SECTOR"
            content 1 20480; content 2 204800; content 3 20480
            SETUP="imgType=mps" LOW=150 HIGH=280
            ;;
        "dos mps")
            # The last partition has a file system of 10 of its 20 MiB
            table "$S/image/d1.partitions" dos "$SECTOR" 250 1,20,7 21,200,7 221,20,7
            mbr dos
            content 1 20480; content 2 204800; content 3 10240
            SETUP="imgType=mps" LOW=150 HIGH=280
            ;;
        *) echo "ERROR: no image $1" >&2; exit 2 ;;
    esac
}
IMAGES=("gpt windows" "gpt linux" "dos windows" "dos last" "dos linux" "gpt mps" "dos mps")

echo "=== 1. The check says the same as the deploy without it"
# both <bytes>: sets with and without to 0 (works) or 1. A deploy that the check lets
# through is the deploy without it
both() {
    deploy "$1" "$SETUP"; with=$RC; without=$RC
    if [[ $OUT == *"No disk was erased."* ]]; then
        WITHOUT=1 deploy "$1" "$SETUP"; without=$RC
    elif [[ $RC -ne 0 ]]; then
        with="after the erase"
    fi
}
# compare <name of the image> <sector size>
compare() {
    local need size i with="" without="" bad="" fit=0 small=0
    image "$1" "$2"
    deploy $((LOW * MIB)) "$SETUP"
    stopped "$1, sectors of $2 bytes: a disk of $LOW MiB"
    need=$(needed)
    [[ -n $need ]] || return
    for size in $(
        for ((i = 0; i < ${SIZES:-4}; i++)); do echo $(((LOW + (HIGH - LOW) * i / ${SIZES:-4}) * MIB)); done
        # Near the limit, also sizes that are not a multiple of 1 MiB
        for i in -1024 -512 -256 -64 0 64 1024; do echo $((need * MIB + i * 1024)); done
    ); do
        both "$size"
        [[ $with == "$without" ]] || bad="$bad $((size / 1024)) KiB: with $with, without $without;"
        [[ $size -ne $((need * MIB)) || $without -eq 0 ]] || bad="$bad $need MiB does not work;"
        [[ $size -ne $((need * MIB - MIB)) || $without -eq 1 ]] || bad="$bad 1 MiB less than $need works;"
        [[ $without -eq 0 ]] && fit=$((fit + 1)) || small=$((small + 1))
    done
    check "   the limit is $need MiB: $fit sizes work and $small do not" "$bad" ""
}
# sgdisk sleeps in each deploy, so each image is a copy of this script at the same time
if [[ -n $ONE ]]; then
    compare "${ONE%|*}" "${ONE#*|}"
    [[ $FAIL -eq 0 ]]
    exit
fi
for sector in 512 4096; do
    for name in "${IMAGES[@]}"; do
        ONE="$name|$sector" bash "${BASH_SOURCE[0]}" > "$S/one.$name.$sector" 2>&1 &
    done
done
wait
grep -h '^PASS\|^FAIL\|^   \|ERROR' "$S/one."*
PASS=$(cat "$S/one."* | grep -c '^PASS')
FAIL=$(cat "$S/one."* | grep -c '^FAIL\|^ERROR')
[[ $((PASS + FAIL)) -ge $((4 * ${#IMAGES[@]})) ]] || FAIL=$((FAIL + 1))
# sgdisk does not check a disk of the old size
FIRST=2048 image "gpt mps"
table "$S/image/d1.partitions" gpt 512 243 1,20 21,221 >/dev/null
rm "$S/image/"*.img
"$SGDISK" -a 1 -n 3:495616:497630 "$S/source" >/dev/null 2>&1
"$SGDISK" -b "$S/image/d1.mbr" "$S/source" >/dev/null
"$SFDISK" -d "$S/source" 2>/dev/null | sed "s#$S/source#/dev/sda#" > "$S/image/d1.partitions"
bad=""
for size in $((243 * MIB - 512)) $((243 * MIB)) $((243 * MIB + 512)) $((244 * MIB)); do
    both $size
    [[ $with == "$without" ]] || bad="$bad $size: with $with, without $without;"
done
check "a GPT without free space at the end, on a disk of the old size and near it" "$bad" ""
# LVM: the minimum table has a smaller partition than d1.mbr, which sgdisk restores first
image "gpt windows"
sed -i 's/\(sda2 : .*size= *\)[0-9]*/\1 122880/' "$S/image/d1.minimum.partitions"
content 2 61440
bad=""
for size in $((130 * MIB)) $((161 * MIB)) $((162 * MIB)); do
    both $size
    [[ $with == "$without" ]] || bad="$bad $size: with $with, without $without;"
done
check "a minimum table that is smaller than d1.mbr" "$bad" ""

echo "=== 2. The error"
image "gpt windows"
deploy $((130 * MIB + 512 * 1024))
check "the text" "$(grep ERROR <<< "$OUT")" "ERROR: The disk $DISK is too small for the image. It has 130 MiB, and the image needs 162 MiB. Use a larger disk. No disk was erased. (checkImageFits)"

echo "=== 3. Nothing is written before the stop"
for name in "gpt windows" "dos last" "gpt mps" "dos mps"; do
    for how in "mc=yes" "isdebug=yes" "mc=yes; isdebug=yes" "imgPartitionType=mbr"; do
        # Only the tables: the last partition of an MBR is cut, and no file has to fit
        [[ $how == *=mbr && $name == dos* ]] && continue
        image "$name"
        deploy $((LOW * MIB)) "$SETUP; $how"
        stopped "$name, $how"
    done
done
image "gpt windows"
deploy $((400 * MIB)) "mc=yes"
check "a disk that is large enough: the check comes before the health check and the join" "$RC ${CALLS%%|sgdisk*}" "0 HEALTH|JOIN"
for format in 0 2 3 4 5 6; do
    image "dos last"
    for file in "$S/image/"d1p?.img; do
        [[ $format == [34] ]] || { gzip -c "$file" > "$file.z"; mv "$file.z" "$file"; }
        [[ $format == [246] ]] && mv "$file" "$file.000"
    done
    deploy $((LOW * MIB)) "imgFormat=$format"
    stopped "image format $format"
done
# LVM: 80 MiB, the smallest size of the volume group
image "dos last"
rm "$S/image/d1p2.img"
printf 'LVMFORMAT 2\nPV x /dev/sda2 696320 245760\n' > "$S/image/d1p2.lvm"
deploy $((LOW * MIB)) "osid=50; osClass=linux"
stopped "LVM: the partition is smaller than the smallest size in the sidecar"
deploy $((141 * MIB)) "osid=50; osClass=linux"
goes "LVM: just large enough"

echo "=== 4. It goes on as before"
for name in "dos last" "gpt windows"; do
    image "$name"
    for how in "nombr=1; imgPartitionType=2" "imgType=dd" "osClass=mac"; do
        deploy $((LOW * MIB)) "$how"
        goes "$name, $how"
    done
    for file in d1.partitions d1.minimum.partitions d1.mbr; do
        image "$name"
        rm "$S/image/$file"
        deploy $((LOW * MIB))
        goes "$name, no $file"
    done
    image "$name"
    mv "$S/image/d1.partitions" "$S/image/d1.original.partitions"
    deploy $((LOW * MIB))
    goes "$name, the old name of the table"
    image "$name"
    touch "$S/image/sys.img.000"
    deploy $((LOW * MIB))
    goes "$name, an old Windows 7 image"
    image "$name"
    touch "$S/image/Lab"
    deploy $((LOW * MIB)) "osid=1; osClass=xp"
    goes "$name, an old Windows XP image"
    image "$name"
    NO_SIZE=1 deploy $((LOW * MIB))
    goes "$name, the size of the disk cannot be read"
done
image "dos last"
: > "$S/image/d1p2.img"
deploy $((LOW * MIB))
goes "the image file is empty, as in a deploy over HTTPS: the size of the partition is not known"
image "dos last"
deploy $((LOW * MIB)) "imgFormat=1"
goes "Partimage"
image "dos last"
sed -i '/^sector-size/d' "$S"/image/d1.*partitions
deploy $((LOW * MIB))
stopped "no sector size in the tables: the one of the disk counts"
# A table that fits on no disk: the size is not the problem
image "dos windows"
sed -i 's/^\(.*sda2 : start= *\)[0-9]*/\1 2048/' "$S/image/d1.partitions" "$S/image/d1.minimum.partitions"
content 2 999999999
deploy $((300 * MIB))
goes "an image that fits on no disk"
image "gpt windows"
head -c 1100 "$S/image/d1.mbr" > "$S/image/new"
mv "$S/image/new" "$S/image/d1.mbr"
deploy $((400 * MIB))
goes "a d1.mbr that is cut"

echo "=== 5. The sector size"
DISK="$S/nvme0n1"
for name in "gpt windows" "dos last" "gpt mps"; do
    image "$name" 4096
    # Now the disk has 512
    SECTOR=512 deploy $((LOW * MIB)) "$SETUP; usleep() { :; }"
    stopped "$name: an NVMe disk that is too small is not reformatted"
    need=$(needed)
    SECTOR=4096 deploy $((LOW * MIB)) "$SETUP"
    check "   the need is the same as on a disk of 4096" "$need" "$(needed)"
    SECTOR=512 deploy $((${need:-0} * MIB + MIB)) "$SETUP"
    check "   an NVMe disk that is large enough is reformatted and deployed" "$RC $(grep -c '^nvme format' "$S/calls")" "0 1"
done
DISK="$S/sda"
image "gpt windows" 4096
SECTOR=512 deploy $((LOW * MIB))
check "another disk: the error is about the sector size" "$RC $(grep -c 'ERROR: Sector size mismatch' <<< "$OUT") $(grep -c 'too small' <<< "$OUT")|$CALLS" "1 1 0|"

echo "=== 6. The real partclone"
if PATH="$HOSTPATH" command -v partclone.imager partclone.info partclone.restore partclone.extfs mke2fs >/dev/null; then
    rm -f "$S/bin/partclone.info"
    image "dos last"
    truncate -s 120M "$S/fs"
    PATH="$HOSTPATH" partclone.imager -c -s "$S/fs" -o - -L "$S/tmp/log" 2>/dev/null | gzip -1 > "$S/image/d1p2.img"
    rm "$S/image/d1p1.img"
    deploy $((LOW * MIB)) "imgFormat=0"
    stopped "a raw copy of 120 MiB"
    check "   the need" "$(needed)" 141
    rm "$S/image/d1p2.img"
    mke2fs -Fq "$S/fs" 90M >/dev/null 2>&1
    PATH="$HOSTPATH" partclone.extfs -c -s "$S/fs" -O "$S/image/d1p2.img" -L "$S/tmp/log" >/dev/null 2>&1
    deploy $((LOW * MIB))
    stopped "a file system of 90 MiB in a partition of 120 MiB"
    check "   the need" "$(needed)" 111
    for less in 0 512; do
        rm -f "$S/part"
        truncate -s $((90 * MIB - less)) "$S/part"
        PATH="$HOSTPATH" partclone.restore --ignore_crc -s "$S/image/d1p2.img" -O "$S/part" -Nf 1 -L "$S/tmp/log" >/dev/null 2>&1
        check "   partclone.restore to $less bytes less" $? $((less > 0))
    done
else
    echo "NOTE: partclone is not installed, so these cases did not run"
fi

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
