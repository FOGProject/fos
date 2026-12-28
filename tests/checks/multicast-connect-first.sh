#!/bin/bash
#
# Assertion harness for the order of a multicast deploy (fogproject#3538).
#
#   tests/checks/multicast-connect-first.sh
#
# Why this exists. fog.download wrote the partition table first, and
# writeImage() started the first udp-receiver after that. A computer that
# missed the start of the session had lost its disk by then. Now
# mcConnectFirst() joins the session and sees the first data before
# preparePartitions runs, and writeImage() takes the stream that is open.
#
# Two halves are pinned here.
#
#   1. The order. The end of the shipped fog.download runs with the shipped
#      multicast and restore functions. udp-receiver, the decompressor and
#      partclone are stubs. preparePartitions is a stub that writes one line to
#      an event log, so "the disk was not written" is a line that is missing.
#
#   2. The first file. mcFindFirstFile() works it out from the image folder,
#      because the disk has no table yet. For each image layout its answer is
#      compared with the first file the real performRestore() (or
#      restorePartition() for a raw image) hands to writeImage(). So a change to
#      the restore order that forgets mcFindFirstFile() fails here.
#
# FOS_TEST_FUNCS and FOS_TEST_DOWNLOAD point the check at other copies of the
# two files, to prove that it fails on the old code.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
FUNCS="${FOS_TEST_FUNCS:-$OVERLAY/usr/share/fog/lib/funcs.sh}"
DOWNLOAD="${FOS_TEST_DOWNLOAD:-$OVERLAY/bin/fog.download}"

fails=0
checked=0

ck() {
    checked=$((checked + 1))
    if [[ $2 != 1 ]]; then
        echo "FAIL $1"
        fails=$((fails + 1))
    fi
}
# $1 label, $2 got, $3 want
same() {
    ck "$1 (got '$2', want '$3')" "$([[ $2 == "$3" ]] && echo 1 || echo 0)"
}

tmp="$(mktemp -d)" || exit 1
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/dev/vg"

# The real functions, with the /tmp and LV device paths moved into the sandbox.
for fn in mcStartTimeout mcNoSender checkStreamIdentity mcReceiverSettings mcOpenStream \
    mcSavedPartIsExtended mcFindFirstFile mcConnectFirst writeImage \
    getValidRestorePartitions restorePartition performRestore \
    restoreLVMPartition lvmFileName lvmVgcfgFileName getPartitionNumber \
    partitionFileName EBRFileName sfdiskOriginalPartitionFileName; do
    awk "/^$fn\\(\\) *\\{/,/^\\}/" "$FUNCS"
done > "$tmp/fns.raw"
grep -E '^(sfdiskPartitionFileName|sfdiskLegacyOriginalPartitionFileName)\(\)' "$FUNCS" >> "$tmp/fns.raw"
sed -e "s#/tmp/#$tmp/#g" -e "s#/dev/\${vggroup}#$tmp/dev/\${vggroup}#" "$tmp/fns.raw" > "$tmp/fns.sh"

# putDataBack() and everything from the first findHDDInfo to the end of the
# restore: the part of fog.download that decides the order.
{
    awk '/^putDataBack\(\) *\{/,/^\}/' "$DOWNLOAD"
    awk '/^findHDDInfo$/ { on = 1 } /^# completeTasking sources/ { exit } on' "$DOWNLOAD"
} > "$tmp/download.sh"
ck "the order part was lifted from the shipped fog.download" \
    "$(grep -q '|| preparePartitions$' "$tmp/download.sh" && grep -q '^    putDataBack$' "$tmp/download.sh" && echo 1 || echo 0)"

# Sends wire.<n> for the n-th receiver of a case.
cat > "$tmp/bin/udp-receiver" <<STUB
#!/bin/bash
echo "RECEIVER" >> "$tmp/events"
cat "$tmp/wire.\$(grep -c RECEIVER "$tmp/events")" 2>/dev/null
STUB
printf '#!/bin/bash\ncat\n' > "$tmp/bin/zstdmt"
# Keeps what each restore got. It reports after it read the stream: the receiver
# starts in the background, so the start of a restore is in no fixed order to it.
cat > "$tmp/bin/partclone.restore" <<STUB
#!/bin/bash
cat > "$tmp/out.new"
echo "RESTORE" >> "$tmp/events"
mv "$tmp/out.new" "$tmp/out.\$(grep -c RESTORE "$tmp/events")"
STUB
printf '#!/bin/bash\necho "SLEEP $1" >> "%s/events"\n' "$tmp" > "$tmp/bin/usleep"
chmod +x "$tmp/bin/"*

# What the lifted code calls and this check does not test.
cat > "$tmp/doubles.sh" <<DOUBLES
handleError() { printf '%s\n' "\$1" > "$tmp/msg"; echo ERROR >> "$tmp/events"; exit 42; }
preparePartitions() { echo PREPARE >> "$tmp/events"; }
mcStreamIdSupported() { :; }
callServer() { serverBody='mclvm mcstreamid'; }
getPartitions() { parts="\$diskparts"; }
getPartType() { parttype=''; [[ \$1 == *"\${extended:-none}" ]] && parttype=0x5; return 0; }
getDiskFromPartition() { disk=/dev/sdz; }
blockdev() { echo 1000; }
dots() { :; }
checkStatus() { [[ \$1 -eq 0 ]] || handleError "\$3"; }
for f in findHDDInfo diskHealthCheck verifySelectedDisk runPartprobe resetFlag \
    debugPause tmpEBRFileName restoreEBR expandPartition fixWin7boot \
    restoreUUIDInformation makeAllSwapSystems restoreHybridMBR \
    restoreHybridMBROnly contentOn vgchange wipefs pvcreate vgcfgrestore \
    udevadm mkswap; do
    eval "\$f() { :; }"
done
contentOn() { return 1; }
DOUBLES

# ---- 1. the order ------------------------------------------------------------

imgdir="$tmp/image"
mkdir -p "$imgdir"
: > "$imgdir/d1p1.img"
: > "$imgdir/d1p2.img"
head -c 300000 /dev/urandom > "$tmp/one"
head -c 200000 /dev/urandom > "$tmp/two"
# The first byte of an old server's stream may be a NUL.
printf '\0' | cat - "$tmp/one" > "$tmp/nul"

header() { printf 'FOGMC1 %-120s\n' "$1"; }

# $1 = mcstreamidcap, the rest are name=value settings for fog.download.
deploy() {
    local cap="$1"
    shift
    rm -f "$tmp/events" "$tmp/msg" "$tmp"/out.* "$tmp/pigz1" "$tmp/mcraw" "$tmp/mcfirst"
    : > "$tmp/events"
    (
        PATH="$tmp/bin:$PATH"
        . "$tmp/fns.sh"
        . "$tmp/doubles.sh"
        port=9000 storageip=10.0.0.1 imgFormat=5 imgType=n imgPartitionType=all
        osClass=linux hd=/dev/sdz disks=/dev/sdz diskparts='/dev/sdz1 /dev/sdz2'
        img=image imagePath="$imgdir" mc=yes mcastMaxWait=10 mcstreamidcap="$cap"
        nombr="" isdebug="" imgLegacy=""
        for setting in "$@"; do
            declare "$setting"
        done
        . "$tmp/download.sh"
        # A leftover open stream would hold the session.
        { true <&9; } 2>/dev/null && echo FD9OPEN >> "$tmp/events"
    ) >/dev/null 2>&1 </dev/null
}
events() { tr '\n' ' ' < "$tmp/events" | sed 's/ $//'; }
msg() { cat "$tmp/msg" 2>/dev/null; }

# The wait comes before the receiver: one that starts before the sender never
# joins. Between the join and the restore there is no wait.
join="SLEEP 10000000 RECEIVER"
normal="$join PREPARE RESTORE RECEIVER RESTORE"

{ header d1p1.img; cat "$tmp/one"; } > "$tmp/wire.1"
{ header d1p2.img; cat "$tmp/two"; } > "$tmp/wire.2"
deploy yes
same "a correct first stream: join, write the table, restore, one receiver per stream" "$(events)" "$normal"
ck "the first stream arrives complete and without its header" "$(cmp -s "$tmp/one" "$tmp/out.1" && echo 1 || echo 0)"
ck "the second stream arrives complete and without its header" "$(cmp -s "$tmp/two" "$tmp/out.2" && echo 1 || echo 0)"

# A late computer meets the stream of the second partition.
cp "$tmp/wire.2" "$tmp/wire.1"
deploy yes
same "the second partition's stream: the disk is never written" "$(events)" "$join ERROR"
ck "it is reported as a late join" "$([[ $(msg) == *'joined the multicast session too late'*'already sending d1p2.img'*'starts with d1p1.img'* ]] && echo 1 || echo 0)"
ck "and the message says that the disk is untouched" "$([[ $(msg) == *'wrote nothing to the disk'* ]] && echo 1 || echo 0)"

: > "$tmp/wire.1"
for cap in yes no; do
    deploy "$cap"
    same "mcstreamid=$cap, no data: the disk is never written" "$(events)" "$join ERROR"
    ck "mcstreamid=$cap, no data: the message says no sender answered within 720 seconds" \
        "$([[ $(msg) == *'No multicast sender answered on port 9000 within 720 seconds'* ]] && echo 1 || echo 0)"
    ck "mcstreamid=$cap, no data: the message says that the disk is untouched" \
        "$([[ $(msg) == *'wrote nothing to the disk'* ]] && echo 1 || echo 0)"
done

# An older server: no header, and the first byte goes back in front.
cp "$tmp/nul" "$tmp/wire.1"
cp "$tmp/two" "$tmp/wire.2"
deploy no mcastMaxWait=
same "an older server: join before the table is written" "$(events)" "$normal"
ck "an older server: the first stream arrives complete, NUL byte included" "$(cmp -s "$tmp/nul" "$tmp/out.1" && echo 1 || echo 0)"
ck "an older server: the second stream arrives complete" "$(cmp -s "$tmp/two" "$tmp/out.2" && echo 1 || echo 0)"

# The table on the disk decides what is restored. Here it has no partition 1,
# so writeImage must still refuse the stream that was accepted for d1p1.img.
{ header d1p1.img; cat "$tmp/one"; } > "$tmp/wire.1"
deploy yes diskparts=/dev/sdz2
same "writeImage checks the open stream against the file it restores" "$(events)" "$join PREPARE ERROR"
ck "and does not claim that the disk is untouched" "$([[ $(msg) == *mismatch* && $(msg) != *'wrote nothing'* ]] && echo 1 || echo 0)"

# One partition: no table is written, and the stream is that partition's.
{ header d1p2.img; cat "$tmp/two"; } > "$tmp/wire.1"
deploy yes imgPartitionType=2 nombr=1
same "one partition: join, then restore" "$(events)" "$join RESTORE"

{ header d1p1.img; cat "$tmp/one"; } > "$tmp/wire.1"
{ header d1p2.img; cat "$tmp/two"; } > "$tmp/wire.2"
for debug in yes Y; do
    deploy yes isdebug=$debug
    same "isdebug=$debug keeps the old order and the old wait" "$(events)" \
        "PREPARE SLEEP 10000000 RECEIVER RESTORE RECEIVER RESTORE"
done

deploy yes imgPartitionType=mbr
same "an MBR only deploy joins no session" "$(events)" "PREPARE"

cp "$tmp/one" "$imgdir/d1p1.img"
deploy yes mc=no diskparts=/dev/sdz1
same "a unicast deploy starts no receiver and keeps its wait" "$(events)" "PREPARE SLEEP 3000000 RESTORE"
ck "a unicast deploy restores the file" "$(cmp -s "$tmp/one" "$tmp/out.1" && echo 1 || echo 0)"

# ---- 2. the first file, per image layout -------------------------------------

# $1 = label, $2 = the expected name, $3 = the files of the image folder, then
# name=value settings.
first_case() {
    local label="$1" want="$2" files="$3" got="" real="" f=""
    shift 3
    rm -rf "$imgdir" "$tmp/first" "$tmp/msg"
    mkdir -p "$imgdir"
    for f in $files; do
        : > "$imgdir/$f"
    done
    [[ -n $sidecar ]] && printf '%s\n' "$sidecar" > "$imgdir/$sidecarname" && : > "$imgdir/$sidecarname.vgcfg"
    [[ -n $table ]] && printf '%s\n' "$table" > "$imgdir/$tablename"
    got=$(
        . "$tmp/fns.sh"
        . "$tmp/doubles.sh"
        imgFormat=5 imgType=n imgPartitionType=all osClass=linux img=image nombr=""
        for setting in "$@"; do
            declare "$setting"
        done
        mcFindFirstFile "$imgdir" >/dev/null 2>&1
        echo "$? ${mcfirstfile##*/}"
    )
    [[ -s $tmp/msg ]] && got="error"
    # The real restore, with a writeImage that reports its file and stops.
    (
        . "$tmp/fns.sh"
        . "$tmp/doubles.sh"
        writeImage() { echo "${1##*/}" > "$tmp/first"; exit 0; }
        hd=/dev/sdz disks="/dev/sdz" diskparts='/dev/sdz1 /dev/sdz2 /dev/sdz3 /dev/sdz5 /dev/sdz10'
        imgFormat=5 imgType=n imgPartitionType=all osClass=linux img=image nombr=""
        for setting in "$@"; do
            declare "$setting"
        done
        path="$imgdir"
        # preparePartitions does this for an XP image that is one file.
        [[ $osClass == xp && $imgType == n && $nombr != 1 && -f $path/$img ]] && path="$path/$img"
        if [[ $imgType == dd ]]; then
            restorePartition "$hd" 1 "$path/${img}*" yes
        else
            performRestore "$disks" "$path" "$imgPartitionType" yes
        fi
    ) >/dev/null 2>&1 </dev/null
    [[ -e $tmp/first ]] && real=$(cat "$tmp/first")
    same "$label" "$got" "$want"
    [[ $want == '0 '* ]] && want="${want#0 }" || want=""
    same "$label: the real restore agrees" "$real" "$want"
}
sidecar="" table="" sidecarname=d1p1.lvm tablename=d1.partitions

first_case "n" "0 d1p1.img" "d1p1.img d1p2.img"
first_case "n, partition 10 sorts after 2" "0 d1p2.img" "d1p10.img d1p2.img"
first_case "n, split format" "0 d1p1.img*" "d1p1.img.000 d1p1.img.001 d1p2.img.000" imgFormat=6
first_case "n, partition 1 has no file" "0 d1p3.img" "d1p3.img d1p5.img"
first_case "n, one partition chosen" "0 d1p2.img" "d1p1.img d1p2.img" imgPartitionType=2 nombr=1
first_case "mps" "0 d1p1.img" "d1p1.img d1p2.img" imgType=mps
first_case "mpa starts with disk 1" "0 d1p2.img" "d2p1.img d1p2.img" imgType=mpa
first_case "mpa, one partition chosen" "0 d1p2.img" "d1p1.img d1p2.img d2p2.img" imgType=mpa imgPartitionType=2 nombr=1
first_case "dd" "0 image*" "image.000 image.001" imgType=dd diskparts=
first_case "legacy, sys only" "0 sys.img.*" "sys.img.000 sys.img.001" osClass=win7 win7partcnt=1
first_case "legacy, rec and sys" "0 rec.img.000" "rec.img.000 sys.img.000" osClass=win7 win7partcnt=2
first_case "legacy, two rec and sys" "0 rec.img.000" "rec.img.000 rec.img.001 sys.img.000" osClass=winmodern win7partcnt=3
first_case "legacy, partition 3 chosen" "0 sys.img.*" "rec.img.000 rec.img.001 sys.img.000" osClass=win7 imgPartitionType=3 nombr=1
first_case "win7 without the legacy files" "0 d1p1.img" "d1p1.img d1p2.img" osClass=win7
first_case "xp, a folder of partitions" "0 d1p1.img" "d1p1.img" osClass=xp
first_case "xp, one file in the folder" "0 image" "image" osClass=xp
first_case "no file at all" "error" "readme"

# An old image holds a file for the extended partition, and no restore takes it.
for tableline in '/dev/sda1 : start= 2048, size= 100, type=5' '/dev/sda1 : start= 2048, size= 100, Id= f'; do
    table="$tableline"
    first_case "an extended partition is skipped (${tableline##*, })" "0 d1p5.img" "d1p1.img d1p5.img" extended=sdz1
done
table='/dev/sda1 : start= 2048, size= 100, type=5'
tablename=d1.original.partitions
first_case "an extended partition is skipped (legacy table)" "0 d1p5.img" "d1p1.img d1p5.img" extended=sdz1
tablename=d1.partitions
table='/dev/sda15 : start= 2048, size= 100, type=5
/dev/sda1 : start= 2048, size= 100, type=7'
first_case "partition 15 is not partition 5 or 1" "0 d1p1.img" "d1p1.img"
table=""

lv="LVMFORMAT 2
PV PVUUID /dev/sda1 1000 900
VG vg VGUUID 8192"
: > "$tmp/dev/vg/swap"; : > "$tmp/dev/vg/none"; : > "$tmp/dev/vg/root"; : > "$tmp/dev/vg/home"
sidecar="$lv
LV swap U1 10 10 swap - SWAPUUID
LV none U2 10 10 ext4 -
LV root U3 10 10 ext4 d1p1.root.img
LV home U4 10 10 ext4 d1p1.home.img"
first_case "LVM takes the first volume with an image" "0 d1p1.root.img" "d1p1.root.img d1p1.home.img d1p2.img"
first_case "LVM, split format" "0 d1p1.root.img*" "d1p1.root.img.000 d1p1.home.img.000" imgFormat=6
sidecar="LVMFORMAT 1
PV PVUUID /dev/sda1 1000
VG vg VGUUID 8192
LV swap U1 10 swap - SWAPUUID
LV root U3 10 ext4 d1p1.root.img"
first_case "LVM format 1" "0 d1p1.root.img" "d1p1.root.img"
sidecar="$lv
LV swap U1 10 10 swap - SWAPUUID"
first_case "LVM with swap only, then a partition" "0 d1p2.img" "d1p2.img"
first_case "LVM with swap only and nothing else restores no stream" "1 " ""
sidecar="LVMFORMAT 9"
first_case "a newer LVM format stops the deploy" "error" "d1p2.img"
sidecarname=d1p2.lvm
got=$(
    . "$tmp/fns.sh"
    . "$tmp/doubles.sh"
    : > "$imgdir/d1p1.img"
    mv "$imgdir/d1p1.lvm" "$imgdir/d1p2.lvm"
    imgFormat=5 imgType=n imgPartitionType=all osClass=linux
    mcFindFirstFile "$imgdir"
    echo "${mcfirstfile##*/}"
)
same "a newer LVM format after the first partition is left to its own restore" "$got" "d1p1.img"

if [[ $fails -gt 0 ]]; then
    echo "multicast-connect-first: $fails of $checked checks failed"
    exit 1
fi
echo "multicast-connect-first: $checked checks passed"
exit 0
