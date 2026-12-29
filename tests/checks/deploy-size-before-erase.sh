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
#   SEEDS=<n> tests/checks/deploy-size-before-erase.sh   # more random images in 1, SEED=<n>
#                                                        # starts at a seed that failed
#   FOG_TEST_JOBS=<n>   # so many images of 1 at the same time (default: nproc)
#
# What this harness locks:
#
#   1. For a range of disk sizes, FOS stops exactly when the deploy without the check
#      fails: GPT and MBR, sectors of 512 and 4096 bytes, n and mps. Also for images with
#      random sizes. A partition behind the end of an MBR disk gets a warning.
#   2. The error has the size of the disk and the size that the image needs. A disk of
#      that size works, and a disk of 1 MiB less does not.
#      A resizable Windows image on a disk with little more than that gets a warning.
#   3. After a stop, the disk has the same bytes as before, and no other step ran: no
#      health check, no multicast join, no NVMe reformat. Also in a multicast and a
#      debug task.
#   4. What is not known, or an old image, is no reason to stop. Only a sector size
#      that cannot be read is one.
#   5. An NVMe disk that gets another sector size: the check uses the new one.
#   6. An LVM partition on a GPT disk gets its smaller size when the disk is too small for
#      d1.mbr, and only then (fos#342). Nothing else in the table changes.
#   7. The numbers that the check takes from an image are those of the real partclone,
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
    sed -e "s#\([ \"=>]\)/tmp/#\1$S/tmp/#g" -e "s#/usr/share/fog/lib/#$S/lib/#g" -e "s#/proc/cmdline#$S/cmdline#g" -e "s#/proc/meminfo#$S/meminfo#g" "$lib" > "$S/lib/${lib##*/}"
done
echo "type=down" > "$S/cmdline"
echo "MemTotal: 2048 kB" > "$S/meminfo"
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
[[ -f $2 ]] || exit 1
[[ -n $NO_SIZE && $1 == --getsize64 || -n $NO_SECTOR && $1 == --getss ]] && exit 1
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
# An image in this harness is only the header of partclone, see content(). partclone.info
# rounds the size up to a whole block, as the real one does
double partclone.info <<'EOF'
bytes=$(od -An -tu8 -j52 -N8)
printf 'Device size:   41.9 MB = %s Blocks\nBlock size:   4096 Byte\n' $(((bytes + 4095) / 4096)) >&2
EOF
# The storage node of a deploy over HTTPS. It sends a file of the image, and then more, until
# FOS closes the connection
double fog.curl <<'EOF'
echo "$*" >> "$S/requests"
[[ -d $S/node ]] || exit 28
if [[ -n $SLOW ]]; then
    max="$*"
    max="${max##*--max-time }"
    max="${max%% *}"
    [[ $max -ge $SLOW ]] || { sleep "$max"; exit 28; }
    sleep "$SLOW"
fi
trap '' PIPE
cat "$S/node/${@: -1}" 2>/dev/null
timeout 30 cat /dev/zero 2>/dev/null || touch "$S/closed"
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
reportToServer() { echo "REPORT $*"; }
contentFileUrl() { echo "$1"; }
# The partitions of the disk as "<number> <start> <size> <type>", with the kernel's rules: it
# leaves out a partition behind the end of the disk, and cuts one at the end
diskParts() {
    local sector=$(cat "$S/sector")
    # sgdisk wrote no table to a disk with sectors of 4096 bytes, see its double
    { [[ $imgType == mps && -f $S/tmp/same ]] && "$SFDISK" -d "$S/tmp/same" || "$SFDISK" -d --sector-size "$sector" "$hd"; } 2>/dev/null |
        awk -F'[=, ]+' -v sectors="$(($(stat -c %s "$hd") / sector))" '/start=/ {
            sub(/.*[^0-9]/, "", $1)
            if ($4 + 0 < sectors) print $1, $4, ($4 + $6 > sectors ? sectors - $4 : $6), $8
        }'
}
getPartitions() { parts=$(diskParts | sed 's#^\([0-9]*\).*#/dev/sda\1#'); }
restoreEBR() {
    local start=$(diskParts | sed -n "s/^${1#/dev/sda} \([0-9]*\) .*/\1/p")
    [[ ! -s $2 ]] || dd if="$2" of="$DISK" bs="$(cat "$S/sector")" seek="$start" count=1 2>/dev/null
}
putDataBack() {
    local number start length type file full bytes split=""
    [[ $imgFormat == [246] ]] && split="*"
    restoredParts=""
    while builtin read -r number start length type; do
        [[ $type == [5f] ]] && continue
        length=$((length * $(cat "$S/sector")))
        if [[ -f $imagePath/d1p$number.lvm ]]; then
            # LVM restores its metadata only when pe_start and all extents fit. With less, FOS
            # makes the volume group again, if the image has a smaller size for it
            builtin read -r _ _ _ full bytes < <(grep '^PV' "$imagePath/d1p$number.lvm")
            [[ $length -ge $(((full + ${PE_START:-2048}) * 512)) || -n $bytes && $bytes -lt $full && $length -ge $((bytes * 512)) ]] || handleError "LVM: partition $number is too small"
        else
            file=$(ls "$imagePath/d1p$number.img"$split 2>/dev/null | head -n 1)
            [[ -n $file ]] || continue
            bytes=$(gzip -dcf "$file" | od -An -tu8 -j52 -N8)
            [[ $length -ge ${bytes:-0} ]] || handleError "partclone: partition $number is smaller than source"
        fi
        restoredParts="$restoredParts $number"
    done < <(diskParts)
    [[ -n $restoredParts ]] || handleError "No image file(s) found"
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
    rm -f "$S/tmp/same" "$S/requests" "$S/closed"
    OUT="$(timeout 60 bash "$S/run.sh" 2>&1 </dev/null)"
    RC=$?
    CALLS="$(sed "s#$S/##g" "$S/calls" | tr '\n' '|')"
}
# stopped <name>: it stopped with the error, and the disk is as before
stopped() {
    local bad=""
    [[ $RC -eq 1 ]] || bad="exit $RC"
    [[ $OUT == *"ERROR: The disk $DISK is too small for the image. It has "*" MiB, and the image needs at least "*" MiB."*" Use a larger disk. No disk was erased."* ]] || bad="$bad; the screen: $OUT"
    [[ -z $CALLS ]] || bad="$bad; it did: $CALLS"
    [[ "$(head -c 8 "$DISK")" == "old data" && $(tr -d '\0' < "$DISK" | wc -c) -eq 8 ]] || bad="$bad; the disk is not as before"
    check "$1" "${bad#; }" ""
}
# goes <name>: the check did not stop it. The rest of the deploy can fail, as before
goes() { check "$1" "$(grep -c 'No disk was erased' <<< "$OUT") $(grep -c HEALTH "$S/calls")" "0 1"; }
needed() { sed -n 's/.*the image needs at least \([0-9]*\) MiB.*/\1/p' <<< "$OUT"; }
# warned <name> <partitions> [partitions]: it deployed, and named the partitions that the disk
# does not have, and those that it perhaps does not have
warned() {
    local text="The disk $DISK is too small for all partitions of the image Lab."
    [[ -n $2 ]] && text="$text These will not exist on it: $2."
    [[ -n $3 ]] && text="$text These may not exist on it: $3."
    check "$1" "$RC $(grep -c 'No disk was erased' <<< "$OUT")|$(grep 'Warning\|REPORT' <<< "$OUT")" "0 0| * Warning: $text
REPORT warning $text"
}

# ---- the images -----------------------------------------------------------------
# table <file> <label> <sector size> <MiB of the disk> <start,size,type>...: MiB, or sectors
# with PER=1. A size of 0 is left out, so that the numbers of the others stay. Makes $S/source
table() {
    local file="$1" label="$2" per=${PER:-$((MIB / $3))} sector="$3" mib="$4" part start size type n=0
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
# number <value> <bytes>: as the file formats have it, the lowest byte first
number() {
    local i
    for ((i = 0; i < $2; i++)); do printf "\\x$(printf %02x $(($1 >> 8 * i & 255)))"; done
}
# header <bytes>: the header of a partclone image of an NTFS partition, up to the blocks
header() {
    printf 'partclone-image\0%s\0\0\0\0\0\0\0\0%s\xde\xc0%s\0\0\0\0\0\0\0\0\0\0\0\0' 0.3.56 0002 NTFS
    number "$1" 8
    number $(($1 / 4096)) 8
}
# content <partition> <KiB>: the image of a partition of this size
content() { header $(($2 * 1024)) > "$S/image/d1p$1.img"; }
# unused <first sector> <last sector>: d1.mbr gets an entry without a type, as fdisk leaves
# it. gzip knows how to make the checksums
unused() {
    local file="$S/image/d1.mbr" at sum
    sum() { gzip -1c | tail -c 8 | head -c 4; }
    { number "$1" 8; number "$2" 8; } | dd of="$file" bs=1 seek=$((1536 + 128 * 9 + 32)) conv=notrunc 2>/dev/null
    for at in 512 1024; do
        tail -c +1537 "$file" | head -c 16384 | sum | dd of="$file" bs=1 seek=$((at + 88)) conv=notrunc 2>/dev/null
        number 0 4 | dd of="$file" bs=1 seek=$((at + 16)) conv=notrunc 2>/dev/null
        tail -c +$((at + 1)) "$file" | head -c 92 | sum > "$S/tmp/sum"
        dd if="$S/tmp/sum" of="$file" bs=1 seek=$((at + 16)) conv=notrunc 2>/dev/null
    done
}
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

[[ -n $ONE ]] || echo "=== 1. The check says the same as the deploy without it"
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
# odd <kind> <seed>: an image with random sizes, most of them not a multiple of the 8 sectors
# of an NTFS cluster, on disks near each end of a partition. "changed" was captured as
# Resizable, and its type is now Not Resizable
odd() {
    local label="${1%% *}" how="${1#* }" seed="$2" sector=512
    local a b c gap low mib start2 start3 size with="" without="" bad="" fit=0 small=0 i
    local tables=() sizes=()
    RANDOM=$seed
    rm -rf "$S/image"
    mkdir "$S/image"
    SECTOR=512 SETUP=""
    [[ $how == n ]] || SETUP="imgType=mps"
    a=$((20480 + RANDOM % 20000)) low=$((100000 + RANDOM * 2)) b=$((low + 20000 + RANDOM * 5)) c=$((8192 + RANDOM))
    gap=$((RANDOM % 3 * RANDOM))
    start2=$((2048 + a + RANDOM % 9))
    [[ $label == dos ]] || start2=$(((start2 + 2047) / 2048 * 2048))
    start3=$((start2 + b + gap))
    [[ $label == dos ]] || start3=$(((start3 + 2047) / 2048 * 2048))
    mib=$(((start3 + c + 33 + 2047) / 2048 + RANDOM % 3 * 20))
    [[ $label == dos ]] && tables=(,7 ,7 ,27)
    PER=1 FIRST=2048 table "$S/image/d1.partitions" "$label" 512 $mib 2048,$a"${tables[0]}" $start2,$b"${tables[1]}" $start3,$c"${tables[2]}"
    [[ $how == mps ]] && low=$b || {
        # The capture moves the partitions of a GPT together
        [[ $label == gpt ]] && start3=$(((start2 + low + 2047) / 2048 * 2048))
        PER=1 FIRST=2048 table "$S/image/d1.minimum.partitions" "$label" 512 $mib 2048,$a"${tables[0]}" $start2,$low"${tables[1]}" $start3,$c"${tables[2]}"
        echo 1:3 > "$S/image/d1.fixed_size_partitions"
    }
    mbr "$label" 512
    header $((a * 512)) > "$S/image/d1p1.img"
    header $((low * 512)) > "$S/image/d1p2.img"
    header $(((c - RANDOM % 2 * RANDOM % 4096) * 512)) > "$S/image/d1p3.img"
    # A file of an older capture, which this format does not read
    [[ $((RANDOM % 2)) -eq 0 ]] || header $((mib * MIB)) > "$S/image/d1p2.img.000"
    [[ $label == dos || $((RANDOM % 2)) -eq 0 ]] || unused $((mib * 1024)) $((mib * 4096))
    for i in $((start2 + low)) $((start3 + c)) $((start3 + c + 33)) $((start3 + c + 2048)) $start3 $((mib * 2048)); do
        sizes+=($((i - 1)) $i $((i + 1)))
    done
    sizes+=($((mib * 2048 + 1000000)) $((start2 + low - 5000)) $((start2 + b)) $((start3 + c / 2)))
    for ((i = 0; i < ${SIZES:-4}; i++)); do
        size=${sizes[RANDOM % ${#sizes[@]}]}
        both $((size * 512))
        [[ $with == "$without" ]] || bad="$bad $size sectors: with $with, without $without;"
        [[ $without -eq 0 ]] && fit=$((fit + 1)) || small=$((small + 1))
    done
    check "random sizes, $1, seed $seed: $fit sizes work and $small do not" "$bad" ""
}
# sgdisk sleeps in each deploy, so the images are copies of this script at the same time
if [[ -n $ONE ]]; then
    IFS='|' read -r what name with <<< "$ONE"
    "$what" "$name" "$with"
    [[ $FAIL -eq 0 ]]
    exit
fi
for sector in 512 4096; do
    for name in "${IMAGES[@]}"; do echo "compare|$name|$sector"; done
done > "$S/copies"
SEED=${SEED:-$RANDOM}
for ((i = 0; i < ${SEEDS:-2}; i++)); do
    for name in "gpt n" "dos n" "gpt mps" "dos mps" "gpt changed" "dos changed"; do echo "odd|$name|$((SEED + i))"; done
done >> "$S/copies"
mkdir "$S/copy"
export SCRIPT="${BASH_SOURCE[0]}"
xargs -d '\n' -P "${FOG_TEST_JOBS:-$(nproc)}" -I{} bash -c 'ONE="$1" bash "$SCRIPT" > "$S/copy/$1" 2>&1; echo "exit $?" >> "$S/copy/$1"' _ {} < "$S/copies"
while read -r copy; do
    grep '^PASS\|^FAIL\|^   ' "$S/copy/$copy"
    PASS=$((PASS + $(grep -c '^PASS' "$S/copy/$copy")))
    FAIL=$((FAIL + $(grep -c '^FAIL' "$S/copy/$copy")))
    # A copy that ended without a result, or with an error in its own code
    if ! grep -q '^PASS\|^FAIL' "$S/copy/$copy" || grep -qv '^PASS\|^FAIL\|^   \|^exit' "$S/copy/$copy"; then
        FAIL=$((FAIL + 1))
        echo "FAIL: the copy $copy did not finish as it should. It printed:"
        sed 's/^/   /' "$S/copy/$copy"
    fi
done < "$S/copies"
# same <name> <bytes>...: the check and the deploy agree on these disks
same() {
    local name="$1" size bad="" with="" without=""
    shift
    for size in "$@"; do
        both "$size"
        [[ $with == "$without" ]] || bad="$bad $size: with $with, without $without;"
    done
    check "$name" "$bad" ""
}
# empty [settings]: an image without files
empty() { rm -rf "$S/image"; mkdir "$S/image"; SECTOR=512 SETUP="$1"; }
# A last partition up to the end of the disk, of a size that is no whole number of clusters
empty
PER=1 table "$S/image/d1.partitions" dos 512 400 63,819137,7
cp "$S/image/d1.partitions" "$S/image/d1.minimum.partitions"
mbr dos
header $((819137 * 512)) > "$S/image/d1p1.img"
same "MBR, 819137 sectors: a disk of the same size and near it" $((400 * MIB - 512)) $((400 * MIB)) $((400 * MIB + 512))
empty
PER=1 FIRST=2048 table "$S/image/d1.partitions" gpt 512 400 2048,40960 43008,776159
cp "$S/image/d1.partitions" "$S/image/d1.minimum.partitions"
mbr gpt 512
echo 1 > "$S/image/d1.fixed_size_partitions"
header $((776159 * 512)) > "$S/image/d1p2.img"
same "GPT, 776159 sectors: a disk of the same size and near it" $((399 * MIB)) $((400 * MIB)) $((400 * MIB + 512)) $((401 * MIB))
# Rounded up, no disk is large enough for the first partition, and the check would let all go
empty
PER=1 table "$S/image/d1.partitions" dos 512 400 2048,40961,27 43264,775936,7
PER=1 table "$S/image/d1.minimum.partitions" dos 512 400 2048,40961,27 43264,204800,7
mbr dos
echo 1 > "$S/image/d1.fixed_size_partitions"
header $((40961 * 512)) > "$S/image/d1p1.img"
header $((204800 * 512)) > "$S/image/d1p2.img"
deploy $((80 * MIB))
stopped "a fixed partition of 40961 sectors, and a disk that is too small for the other one"
# An MBR that is not resizable: a partition behind the end of the disk is lost, as before
empty "imgType=mps"
table "$S/image/d1.partitions" dos 512 500 1,20,7 21,200,7 479,20,27
mbr dos
content 1 20480; content 2 204800; content 3 20480
deploy $((300 * MIB)) "$SETUP"
warned "a recovery partition behind the end of the disk" "partition 3"
same "   sizes from its middle partition on" $((215 * MIB)) $((221 * MIB)) $((479 * MIB)) $((480 * MIB)) $((489 * MIB)) $((499 * MIB))
deploy $((200 * MIB)) "$SETUP"
stopped "   the partition in the middle does not fit"
check "   the need: a disk with all partitions" "$(needed)" 499
deploy $((500 * MIB)) "$SETUP"
check "   no warning on a disk with all partitions" "$RC $(grep -c 'Warning' <<< "$OUT")" "0 0"
# An old image has a file for the extended partition, of 1 KiB
empty "imgType=mps; osid=50; osClass=linux"
table "$S/image/d1.partitions" dos 512 500 1,200,83 460,39,5 0,0 0,0 461,18,82 480,18,83
mbr dos
content 1 204800; content 2 1; content 5 18432; content 6 18432
dd if="$S/source" of="$S/image/d1p2.ebr" skip=$((460 * 2048)) count=1 2>/dev/null
deploy $((300 * MIB)) "$SETUP"
warned "an extended partition behind the end of the disk, with a file of 1 KiB" "partition 2, partition 5, partition 6"
printf -v end '%s ' $((460 * MIB + 512)) $((470 * MIB)) $((479 * MIB)) $((485 * MIB)) $((498 * MIB)) $((499 * MIB))
same "   disks that cut the extended partition or one in it" $end
deploy $((485 * MIB)) "$SETUP"
warned "   the first logical partition is left, and the next one depends on the old disk" "" "partition 6"
empty "imgType=mps; osid=50; osClass=linux"
table "$S/image/d1.partitions" dos 512 500 1,100,83 101,300,5 420,60,83 0,0 102,50,83 153,50,83 204,190,83
mbr dos
content 1 102400; content 5 51200; content 6 51200; content 7 1024
dd if="$S/source" of="$S/image/d1p2.ebr" skip=$((101 * 2048)) count=1 2>/dev/null
deploy $((300 * MIB)) "$SETUP"
warned "a primary partition is lost, and logical partitions perhaps" "partition 3" "partition 6, partition 7"
deploy $((419 * MIB)) "$SETUP"
warned "   also those that end before the end of the disk" "partition 3" "partition 6, partition 7"
# No partition with a file is left, so the deploy would restore nothing
empty "imgType=mps"
table "$S/image/d1.partitions" dos 512 500 1,20,7 400,90,7
mbr dos
content 2 92160
deploy $((300 * MIB)) "$SETUP"
stopped "the only partition with a file is behind the end of the disk"
check "   the need" "$(needed)" 490
same "   sizes near it" $((400 * MIB)) $((400 * MIB + 512)) $((490 * MIB - 512)) $((490 * MIB))
deploy $((300 * MIB)) "$SETUP; imgPartitionType=mbr"
warned "   only the table: no file has to fit" "partition 2"
empty "imgType=mps; osid=50; osClass=linux"
table "$S/image/d1.partitions" dos 512 500 1,20,82 200,290,5 0,0 0,0 400,80,83
mbr dos
content 2 1; content 5 81920
dd if="$S/source" of="$S/image/d1p2.ebr" skip=$((200 * 2048)) count=1 2>/dev/null
deploy $((300 * MIB)) "$SETUP"
stopped "only an extended partition with a file of 1 KiB is on the disk"
rm "$S/image/d1p2.ebr"
deploy $((300 * MIB)) "$SETUP"
goes "   without its EBR file, the disk can have a logical partition from before"
empty "imgType=mps"
table "$S/image/d1.partitions" dos 512 500 100,390,7
mbr dos
content 1 1024
deploy $((90 * MIB)) "$SETUP"
stopped "the only partition is behind the end of the disk"
# The type of the image was Resizable at the capture
for name in "gpt windows" "dos windows" "dos last"; do
    image "$name"
    SETUP="imgType=mps"
    same "$name, now Not Resizable" $((130 * MIB)) $((160 * MIB)) $((162 * MIB)) $((200 * MIB)) $((300 * MIB)) $((400 * MIB))
done
image "gpt windows"
unused 700000 800000
same "an entry of the GPT without a type, with old numbers" $((161 * MIB)) $((162 * MIB)) $((200 * MIB)) $((390 * MIB))
image "gpt windows"
header $((300 * MIB)) > "$S/image/d1p2.img.000"
same "a file of an older capture beside the one that the deploy reads" $((161 * MIB)) $((200 * MIB))
SETUP="imgFormat=6"
for file in "$S"/image/d1p?.img*; do gzip -c "$file" > "$S/new"; mv "$S/new" "$file"; done
same "   and in a format that has more files" $((161 * MIB)) $((200 * MIB))
# sgdisk does not check a disk of the old size
FIRST=2048 image "gpt mps"
table "$S/image/d1.partitions" gpt 512 243 1,20 21,221 >/dev/null
rm "$S"/image/d1p[23].img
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
check "the text" "$(grep ERROR <<< "$OUT")" "ERROR: The disk $DISK is too small for the image. It has 130 MiB, and the image needs at least 162 MiB. The operating system needs free space on top of that to start. Use a larger disk. No disk was erased. (checkImageFits)"

echo "=== 2b. Little free space for Windows: a warning, and the deploy goes on"
# The image needs 162 MiB. Half of 40 MiB of memory is 20 MiB
echo "MemTotal: 40960 kB" > "$S/meminfo"
room="The disk $DISK is only just large enough for the image Lab. Windows needs about 20 MiB of free space for its page file and its hibernation file, and may not start. Use a larger disk if it does not."
for mib in 162 181; do
    deploy $((mib * MIB))
    check "a disk of $mib MiB" "$RC $(grep 'Warning\|REPORT' <<< "$OUT")" "0  * Warning: $room
REPORT warning $room"
done
# quiet <name> <MiB> [settings]
quiet() {
    deploy $(($2 * MIB)) "$3"
    check "$1: no warning" "$RC $(grep -c 'Warning\|REPORT' <<< "$OUT")" "0 0"
}
quiet "a disk of 182 MiB" 182
echo "MemTotal: 4194304 kB" > "$S/meminfo"
deploy $((200 * MIB))
check "a disk that is smaller than the free space that Windows needs" "$RC $(grep -c '^REPORT warning.*about 2048 MiB' <<< "$OUT")" "0 1"
: > "$S/meminfo"
quiet "the memory is not known" 162
echo "MemTotal: 40960 kB" > "$S/meminfo"
deploy $((162 * MIB)) "imgPartitionType=mbr"
check "only the partition table: no warning" "$(grep -c 'Warning\|REPORT' <<< "$OUT")" 0
# Windows at its full size: the disk has only the room of the image, but as before the capture
cp "$S/image/d1.partitions" "$S/image/d1.minimum.partitions"
content 2 348160
echo "MemTotal: 81920 kB" > "$S/meminfo"
quiet "an image that was not made smaller, on a disk of the old size" 400
echo "MemTotal: 40960 kB" > "$S/meminfo"
image "gpt linux"
quiet "Linux" 172 "$SETUP"
image "gpt mps"
quiet "an image that is not resizable" 250 "$SETUP"
echo "MemTotal: 2048 kB" > "$S/meminfo"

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
check "a disk that is large enough: the check comes before the health check and the join" "$RC ${CALLS%%|sgdisk*}" "0 HEALTH|JOIN|sfdisk -d sda"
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
# A volume group that cannot get smaller also needs the 1 MiB before its first extent
sed -i 's/696320/245760/' "$S/image/d1p2.lvm"
deploy $((141 * MIB)) "osid=50; osClass=linux"
stopped "LVM that cannot get smaller, MBR: no room for pe_start"
check "   the need" "$(needed)" 142
deploy $((142 * MIB)) "osid=50; osClass=linux"
check "   a disk of the need works" "$RC" 0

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
    # That one does stop the deploy: the end of the boot loader depends on it
    NO_SECTOR=1 deploy $((400 * MIB))
    check "$name, the sector size cannot be read: it stops before every write" "$RC $(grep -c "Could not read the sector size of $DISK, so FOS did not write to it. Check this disk. No disk was erased." <<< "$OUT") $CALLS$(tr -d '\0' < "$DISK")" "1 1 old data"
done
# Over HTTPS the files in the image folder are empty
HTTPS="ctUrl=https://node/ ctPin=pin ctToken=token ctManifest=sum"
image "dos last"
mkdir "$S/node"
mv "$S"/image/d1p?.img "$S/node/"
: > "$S/image/d1p1.img"; : > "$S/image/d1p2.img"
deploy $((LOW * MIB)) "$HTTPS"
stopped "HTTPS: the node sends the start of the image files"
# The limit is the time left of 10 seconds, so a busy computer sends less than 10
check "   the requests" "$(sed -E 's/--max-time [1-9] /--max-time 10 /' "$S/requests")" "$(printf -- '--node-pin pin -sf --max-time 10 -H @/tmp/fogcontent.hdr d1p%s.img\n' 1 2)"
check "   FOS closed the connection" "$(ls "$S/closed")" "$S/closed"
deploy $((141 * MIB)) "$HTTPS"
goes "   a disk that is large enough"
# Three partitions, and a node that needs 6 seconds for each
image "gpt windows"
SETUP="$HTTPS"
mv "$S"/image/d1p?.img "$S/node/"
: > "$S/image/d1p1.img"; : > "$S/image/d1p2.img"; : > "$S/image/d1p3.img"
begin=$SECONDS
SLOW=6 deploy $((300 * MIB)) "$HTTPS"
goes "HTTPS: a slow node"
check "   10 seconds for all partitions together" "$(wc -l < "$S/requests") $((SECONDS - begin < 17))" "2 1"
image "dos last"
: > "$S/image/d1p1.img"; : > "$S/image/d1p2.img"
rm -rf "$S/node"
deploy $((LOW * MIB)) "$HTTPS"
goes "HTTPS: the node does not answer, so the size of the partition is not known"
check "   it asks only once" "$(wc -l < "$S/requests")" 1
deploy $((LOW * MIB))
goes "the image file is empty"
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

echo "=== 6. LVM on a GPT disk that is smaller than d1.mbr wants (fos#342)"
# lvm <MiB of the partition> <smallest MiB> <sector size> [start,size,type]: ESP, LVM, and a
# partition behind it. The capture makes only the entry in the minimum table smaller
lvm() {
    empty "osid=50; osClass=linux"
    SECTOR="$3"
    table "$S/image/d1.partitions" gpt "$3" 400 1,20 "21,$1" $4
    if [[ $3 == 512 ]]; then
        "$SFDISK" -q --part-label "$S/source" 1 'EFI, size= 5'
        "$SFDISK" -q --part-label "$S/source" 2 'my lvm, start= 9'
        "$SFDISK" -q --part-type "$S/source" 2 E6D6D379-F507-44C2-A23C-238F2A3DF928
        "$SFDISK" -q --part-attrs "$S/source" 2 'RequiredPartition GUID:63'
        printf 'boot code' | dd of="$S/source" conv=notrunc 2>/dev/null
        "$SFDISK" -d "$S/source" 2>/dev/null | sed "s#$S/source#/dev/sda#" > "$S/image/d1.partitions"
    fi
    awk -v least=$(($2 * MIB / $3)) '/^\/dev\/sda2 / { sub(/size= *[0-9]+/, "size=" least) } 1' "$S/image/d1.partitions" > "$S/image/d1.minimum.partitions"
    mbr gpt "$3"
    echo 1 > "$S/image/d1.fixed_size_partitions"
    content 1 20480
    # Without the 2048 sectors before the first extent, as pvs has it
    printf 'LVMFORMAT 2\nPV x /dev/sda2 %s %s\n' $(($1 * 2048 - 2048)) $(($2 * 2048)) > "$S/image/d1p2.lvm"
    printf '\t\t\tpe_start = 2048\n' > "$S/image/d1p2.lvm.vgcfg"
}
# entries <file>: the ID of the disk, and each partition without its place
entries() { sed -n 's/^label-id/&/p; s/^[^ ]*\([0-9]\) : .*size= *[0-9]*,/\1/p' "$1"; }
# The commands of a deploy with this table
# The first commands of a deploy. Before the erase it reads the table one time, to
# find the record of a capture that was cut off (fos#360)
tableWrites() { sed 's/|sfdisk -d sda|/|/; s/|sfdisk.*/|/' <<< "$CALLS"; }
commands() { echo "HEALTH|sgdisk -Z sda|sgdisk -z sda|sgdisk -gl $1 sda|"; }
for sector in 512 4096; do
    lvm 378 120 $sector
    image="$(cd "$S/image" && md5sum ./*)"
    deploy $((100 * MIB)) "$SETUP"
    stopped "sectors of $sector bytes: a disk of 100 MiB"
    need=$(needed)
    check "   the need: the LVM partition at its smallest size" "$need" 142
    deploy $((need * MIB - MIB)) "$SETUP"
    stopped "   1 MiB less than the need"
    bad=""
    # Without the size check, the deploy itself decides
    for size in $((need * MIB - MIB)) $((need * MIB - 65536)) $((need * MIB)) $((200 * MIB)) $((399 * MIB)) $((400 * MIB)) $((500 * MIB)); do
        deploy $size "$SETUP"; with=$RC
        [[ $RC -eq 0 || $OUT == *"No disk was erased."* ]] || with="after the erase"
        deploy $size "$SETUP; imageFits() { :; }"
        [[ $with == "$RC" ]] || bad="$bad $size: with $with, without $RC;"
    done
    check "   the check and the deploy agree near the need" "$bad" ""
    for mib in $need 300 399; do
        deploy $((mib * MIB)) "$SETUP"
        check "   $mib MiB: deployed, with the smaller table" "$RC $(tableWrites)" "0 $(commands tmp/d1.smaller.mbr)"
        "$SFDISK" -d --sector-size $sector "$DISK" 2>/dev/null > "$S/tmp/new"
        [[ $sector == 4096 ]] || check "   the ID of the disk, and the GUIDs, types, names and attributes" "$(entries "$S/tmp/new")" "$(entries "$S/image/d1.partitions")"
        check "   the LVM partition fills the disk" "$(awk -F'[=, ]+' -v most=$((mib * MIB / sector)) -v mib=$((MIB / sector)) '/^[^ ]*2 : / { end = $4 + $6; print $4 / mib, (end < most && end > most - 3 * mib) }' "$S/tmp/new")" "21 1"
        [[ $sector == 4096 ]] || check "   the boot code" "$(head -c 9 "$DISK")" "boot code"
    done
    truncate -s 0 "$S/tmp/gpt"; truncate -s $((400 * MIB * 512 / sector)) "$S/tmp/gpt"
    "$SGDISK" -gl "$S/tmp/d1.smaller.mbr" "$S/tmp/gpt" >/dev/null 2>&1
    check "   the smaller table is a valid one" "$? $("$SGDISK" -v "$S/tmp/gpt" 2>&1 | grep -c 'No problems found')" "0 1"
    check "   the files of the image are as before" "$(cd "$S/image" && md5sum ./*)" "$image"
    for mib in 400 500; do
        deploy $((mib * MIB)) "$SETUP"
        check "   $mib MiB: the same commands as before, with d1.mbr" "$RC $(tableWrites)" "0 $(commands image/d1.mbr)"
    done
done
lvm 378 120 512
deploy $((200 * MIB)) "$SETUP; gzip() { return 1; }"
check "the smaller table cannot be made: it stops before the erase" "$RC $(grep -c 'ERROR: Could not make a partition table with smaller LVM partitions .* No disk was erased' <<< "$OUT") $CALLS$(head -c 8 "$DISK")" "1 1 old data"
deploy $((400 * MIB)) "$SETUP; gzip() { return 1; }; smallerGPT=/nothing"
check "   a disk that is large enough does not need it" "$RC" 0
sed -i 's/^\(PV .*\) [0-9]*$/\1 307200/' "$S/image/d1p2.lvm"
deploy $((160 * MIB)) "$SETUP"
stopped "the volume group needs 150 MiB, and the minimum table has 120"
need=$(needed)
deploy $((${need:-0} * MIB)) "$SETUP"
check "   a disk of the need works, 1 MiB more than the volume group and the ESP" "$need $RC" "172 0"
# full <name> <pe_start> <MiB>: 94 extents of 4 MiB, all in use. The need, and that it is right
full() {
    deploy $(($3 * MIB - MIB)) "$SETUP; PE_START=$2"
    stopped "a full volume group, $1: 1 MiB less than the need"
    check "   the need" "$(needed)" "$3"
    deploy $(($3 * MIB)) "$SETUP; PE_START=$2"
    check "   a disk of the need works" "$RC" 0
}
lvm 378 376 512
sed -i 's/^PV .*/PV x \/dev\/sda2 770048 770048/' "$S/image/d1p2.lvm"
full "pe_start 2048" 2048 399
sed -i 's/^PV .*/PV x \/dev\/sda2 770048/; 1s/2/1/' "$S/image/d1p2.lvm"
deploy $((398 * MIB)) "$SETUP"
stopped "   and in format 1"
sed -i 's/^PV .*/PV x \/dev\/sda2 770048 770048/; 1s/1/2/' "$S/image/d1p2.lvm"
echo "# no pe_start" > "$S/image/d1p2.lvm.vgcfg"
full "unreadable pe_start" 2048 399
echo "pe_start = 4096" > "$S/image/d1p2.lvm.vgcfg"
full "pe_start 4096" 4096 400
lvm 378 120 512
deploy $((200 * MIB)) "$SETUP; imgType=mps"
stopped "not resizable: the LVM partition keeps its size"
check "   the need" "$(needed)" 400
sed -i '1s/.*/LUKSFORMAT 1/' "$S/image/d1p2.lvm"
deploy $((200 * MIB)) "$SETUP"
stopped "LVM in a LUKS partition: it keeps its size"
check "   the need" "$(needed)" 400
rm "$S/image/d1p2.lvm"
content 2 $((120 * 1024))
deploy $((200 * MIB)) "$SETUP"
stopped "a raw copy of the partition: it keeps its size"
check "   the need" "$(needed)" 400
lvm 300 120 512 321,40
content 3 40960
deploy $((361 * MIB)) "$SETUP"
stopped "a partition behind the LVM partition keeps its place"
check "   the need" "$(needed)" 362
deploy $((362 * MIB)) "$SETUP"
check "   a disk of the need: d1.mbr" "$RC $(tableWrites)" "0 $(commands image/d1.mbr)"

echo "=== 7. The real partclone"
if PATH="$HOSTPATH" type partclone.imager partclone.restore partclone.extfs mke2fs >/dev/null 2>&1; then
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
    # limit <name> <bytes>: partclone.restore accepts this size and not 512 bytes less, and
    # the check takes the same number from the image
    limit() {
        local less
        for less in 0 512; do
            rm -f "$S/part"
            truncate -s $(($2 - less)) "$S/part"
            PATH="$HOSTPATH" partclone.restore --ignore_crc -s "$S/image/d1p2.img" -O "$S/part" -Nf 1 -L "$S/tmp/log" >/dev/null 2>&1
            check "$1: partclone.restore to $less bytes less" $? $((less > 0))
        done
        check "   the check has this size" "$(PATH="$S/bin:$PATH" bash -c '. "$S/lib/funcs.sh"; partcloneSize' < "$S/image/d1p2.img")" "$2"
    }
    limit "ext" $((90 * MIB))
    # The old version 1 of the image: 256 blocks of 4096 bytes. The device has a size of its
    # own: larger, or smaller when the last block is not whole
    for size in $((MIB + 512)) $((MIB - 2048)); do
        {
            printf 'partclone-image%s\0\0\0\0\0\0\0\0\0\0\0%s\0\0' NTFS 0001
            number 4096 4; number $size 8; number 256 8; number 1 8
            head -c 4096 /dev/zero
            printf '\1'; head -c 255 /dev/zero
            printf BiTmAgIc
            head -c 4100 /dev/zero
        } > "$S/image/d1p2.img"
        limit "version 1, a device of $size bytes" $((size < MIB ? size : MIB))
    done
    if PATH="$HOSTPATH" type partclone.ntfs mkfs.ntfs >/dev/null 2>&1; then
        rm "$S/fs"
        truncate -s $((40961 * 512)) "$S/fs"
        PATH="$HOSTPATH" mkfs.ntfs -FQ -s 512 -p 2048 -H 255 -S 63 "$S/fs" >/dev/null 2>&1
        PATH="$HOSTPATH" partclone.ntfs -c -s "$S/fs" -O "$S/image/d1p2.img" -L "$S/tmp/log" >/dev/null 2>&1
        limit "NTFS, 40961 sectors" $((40961 * 512))
    else
        echo "SKIP: the NTFS case: this host has no partclone.ntfs or mkfs.ntfs"
    fi
else
    echo "SKIP: the cases with the real partclone: this host has not all of its tools"
fi

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
