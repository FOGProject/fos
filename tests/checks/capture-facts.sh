#!/bin/bash
#
# Assertion harness for what a capture tells the FOG server about each partition
# (fogproject#4025): the capture facts in funcs.sh, their calls in bin/fog.upload, and
# the last post in bin/fog.imgcomplete.
#
#   tests/checks/capture-facts.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/capture-facts.sh   # another tree
#
# What this harness locks:
#
#   1. mps, mpa, a single partition and dd: the disks, numbers and sizes of the source,
#      and for each partition the file system, the encryption, how it is stored and why
#      it is raw.
#   2. LUKS and LVM: what is encrypted in the image, and what FOS cannot tell.
#   3. Resizable, clear key BitLocker and Fast Startup: the size from before the shrink,
#      each partition once, and d1.fixed_size_partitions as it is at the end.
#   4. A failure in this code stops nothing: then there are no facts. The image files and
#      the reads of the disk are the same as without the facts.
#   5. The post: without facts or a token it is the same as before. With them the token is
#      in no argument. A server or proxy that refuses the facts does not stop the capture.
#
# Mechanism: the rigs of luks-capture.sh (part 1, 2 and 4) and capture-layer.sh (part 3),
# with the real end of fog.upload. The real blkid reads real file systems in files in the
# first one. Part 5 runs the real fog.imgcomplete, callServer() and fog.curl.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
TOTALS="$(mktemp)"
trap 'rm -f "$TOTALS"' EXIT

# What fog.upload does around beginUpload, without completeTasking
upload_end() {
    rewrite "$OVERLAY/bin/fog.upload" | awk '/^completeTasking$/ {exit} after {print} /^beginUpload\(\) \{/ {f = 1} f && /^\}/ {after = 1}' > "$SANDBOX/end.sh"
    grep -q '^closeStaleLayer$' "$SANDBOX/end.sh" && grep -q '^beginUpload$' "$SANDBOX/end.sh" || { echo "ERROR: cannot read the end of fog.upload" >&2; exit 2; }
}
# The JSON in the field that FOS posts
json() {
    [[ -s $SANDBOX/tmp/capturefacts.post ]] || return 0
    python3 -c 'import base64, sys, urllib.parse; print(base64.b64decode(urllib.parse.unquote(sys.stdin.read().strip()), validate=True).decode())' < "$SANDBOX/tmp/capturefacts.post"
}
# One line for each disk and partition
facts() {
    json | jq -r '.disks[] | "disk \(.number) \(.size)", (.partitions[]
        | "\(.number) \(.size) \(.fs) \(.encryption) \(.method) resize=\(.resize) encrypted=\(.encrypted)"
        + if .reason == "" then "" else " (\(.reason))" end)'
}
# expect <name> <lines>
expect() {
    [[ $RC -eq 0 ]] || add "exit $RC: $(tail -5 <<< "$OUT" | tr '\n' '|')"
    [[ $(facts) == "$2" ]] || add "facts: $(facts | tr '\n' '|')"
    note "$1" "$why"
}
no_facts() {
    [[ $RC -eq 0 ]] || add "exit $RC: $(tail -5 <<< "$OUT" | tr '\n' '|')"
    [[ ! -s $SANDBOX/tmp/capturefacts.post ]] || add "facts: $(facts | tr '\n' '|')"
    note "$1" "$why"
}
PLAIN="resize=false encrypted=false"
UNKNOWN="unknown raw resize=false encrypted=null (FOS found no file system that it knows)"

(
. "$HERE/luks-capture.sh"
upload_end
# Each device has its own size
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
[[ -z $BLOCKDEV_FAIL ]] || exit 1
case $1:$2 in
    --getsz:*) echo $(($(stat -c %s "$2") / 512)) ;;
    *:*/sda) echo 107374182400 ;;
    *:*/sdc) echo 214748364800 ;;
    *) stat -c %s "$2" ;;
esac
STUB
chmod +x "$STUBBIN/blockdev"
cp "$STUBBIN/partclone.imager" "$STUBBIN/partclone.fat"
export BLOCKDEV_FAIL=""
# beginUpload is then the whole end of fog.upload
END='findHDDInfo() { :; }; diskHealthCheck() { :; }
    eval "$(declare -f beginUpload | sed "1s/beginUpload/storeAll/")"
    wholeEnd() { beginUpload() { storeAll; }; . "$SANDBOX/end.sh"; beginUpload() { wholeEnd; }; }
    beginUpload() { wholeEnd; }'
# up [<code>]: a capture where nobody types
up() { run_upload "$END; $1"; }
part() { cp --sparse=always "$M/$2" "$SANDBOX/dev/$1"; }
volumes() { LVM_PART="$SANDBOX/dev/sda2"; part sda2 lvm; LVS="$1"; }

echo "=== 1. Disks, numbers and sizes"
clean; part sda2 vfat; part sda3 swap; part sda4 zero; part sda5 zero
EXTENDED='getPartType() { parttype=""; [[ $1 != */sda5 ]] || parttype=0x5; }'
up "$EXTENDED"
expect "mps: each partition but the extended one" "disk 1 107374182400
1 8388608 ext4 none used $PLAIN
2 8388608 vfat none used $PLAIN
3 8388608 swap none uuid $PLAIN
4 8388608 null $UNKNOWN"
clean; part sda2 vfat; PARTNR=2
up
[[ $(json) == '{"v":1,"disks":[{"number":1,"size":107374182400,"partitions":[{"number":2,"size":8388608,"fs":"vfat","encryption":"none","method":"used","reason":"","resize":false,"encrypted":false}]}]}' ]] || add "$(json)"
note "a single partition, and the names of the fields" "$why"
two_disks() { clean; IMGTYPE=mpa DISKS="sda sdb sdc"; luks sda2 luks1 ext4; part sdc1 xfs; }
TWO="disk 1 107374182400
1 8388608 ext4 none used $PLAIN
2 20971520 null luks raw resize=false encrypted=true (it is LUKS version 1)
disk 2 214748364800
1 335544320 xfs none used $PLAIN"
two_disks
up
expect "mpa: two disks, and one without partitions that is not in the image" "$TWO"
two_disks
up "wholeEnd"
[[ $(grep -c 'CLONE xfs sdc1' <<< "$CALLS") -eq 2 ]] || add "not two captures"
expect "mpa, a second capture in the same session: each partition once, with its reason" "$TWO"
clean; part sda5 zero; luks sda2 luks1 ext4; truncate -s 1M "$SANDBOX/dev/sda"; IMGTYPE=dd
up "$EXTENDED"
RAW="resize=false encrypted=false (the image type is Raw Image)"
expect "dd: each partition is raw, for the type of the image" "disk 1 107374182400
1 8388608 ext4 none raw $RAW
2 20971520 null luks raw ${RAW/=false (/=true (}"
clean; truncate -s 1M "$SANDBOX/dev/sda"; rm "$SANDBOX/dev/sda1"; IMGTYPE=dd
up
expect "dd: a disk without partitions" "disk 1 107374182400"
clean
up 'getPartType() { parttype=3CB8E202-3B7E-47DD-8A3C-7FF2A13CFCEC; }'
expect "ChromeOS" "disk 1 107374182400
1 8388608 ext4 none raw $PLAIN (it is a ChromeOS kernel or root partition)"
clean; BLOCKDEV_FAIL=1
up
expect "a size that cannot be read" "disk 1 null
1 null ext4 none used $PLAIN"
BLOCKDEV_FAIL=""

echo "=== 2. LUKS and LVM"
inner() {
    capture "$END" "${KEY1[@]}"
    expect "LUKS2 with the passphrase: $1" "disk 1 107374182400
1 8388608 ext4 none used $PLAIN
2 20971520 $2 $PLAIN"
}
clean; luks sda2 one ext4 "$TAB1"; inner "ext4" "ext4 luks used"
clean; luks sda2 one swap; inner "swap" "swap luks uuid"
clean; luks sda2 one lvm; LVM_PART="$SANDBOX/mapper/fogluks-sda2" LVS=$'root linear\nswap linear'
cp "$M/ext4" "$SANDBOX/lv/root"; cp "$M/swap" "$SANDBOX/lv/swap"; crypttab root "$TAB1"
inner "LVM" "LVM2_member luks used"
clean; luks sda2 one ext4
capture "$END" "$ASK" "\n"
expect "LUKS2 and Enter" "disk 1 107374182400
1 8388608 ext4 none used $PLAIN
2 20971520 null luks raw resize=false encrypted=true (Enter was pressed without a passphrase)"
lvm() {
    up "$3"
    expect "LVM: $1" "disk 1 107374182400
1 8388608 ext4 none used $PLAIN
2 4194304 LVM2_member $2"
}
clean; volumes $'root linear\nswap linear'; cp "$M/ext4" "$SANDBOX/lv/root"; cp "$M/swap" "$SANDBOX/lv/swap"
lvm "each volume by its files" "none used $PLAIN"
clean; volumes $'root linear\ndata linear'; cp "$M/ext4" "$SANDBOX/lv/root"; cp "$M/one" "$SANDBOX/lv/data"
lvm "LUKS in a volume" "luks mixed resize=false encrypted=true (these volumes were copied raw: data)"
clean; volumes $'data linear'; cp "$M/one" "$SANDBOX/lv/data"
lvm "only a LUKS volume" "luks raw resize=false encrypted=true (these volumes were copied raw: data)"
clean; volumes $'root linear\na linear\nb linear'; cp "$M/ext4" "$SANDBOX/lv/root"; cp "$M/zero" "$SANDBOX/lv/a"; cp "$M/zero" "$SANDBOX/lv/b"
lvm "volumes that FOS does not know" "unknown mixed resize=false encrypted=null (these volumes were copied raw: a, b)"
clean; volumes ""
lvm "no volume, or none that FOS can list" "unknown used resize=false encrypted=null" 'lvs() { :; }'
clean; volumes $'root linear'; cp "$M/ext4" "$SANDBOX/lv/root"; PVCOUNT=2
lvm "a second disk" "unknown raw resize=false encrypted=null (volume group vg0 spans 2 physical volumes)"
clean; volumes $'root linear'; cp "$M/ext4" "$SANDBOX/lv/root"
lvm "skiplvm=1" "unknown raw resize=false encrypted=null (the kernel argument skiplvm=1 is set)" "skiplvm=1"

echo "=== 4. A failure stops nothing"
normal() { clean; part sda2 vfat; part sda3 swap; }
normal
up 'jq() { return 1; }'
no_facts "jq fails"
normal
up 'captureFacts="$SANDBOX/none/facts"'
no_facts "the file cannot be made"
if [[ $EUID -ne 0 ]]; then
    normal
    up 'checkHibernatedOtherDisks() { chmod 400 "$captureFacts"; }'
    no_facts "a line is lost: no facts, and not a part of them"
fi
normal
up 'contentUpOn() { [[ ${FUNCNAME[1]} != savePart* ]]; }; checkSourceLuks() { :; }; contentPutStaged() { rm -f "$imagePath"/*; }'
expect "HTTPS: the facts are ready before the staged files go" "disk 1 107374182400
1 8388608 ext4 none used $PLAIN
2 8388608 vfat none used $PLAIN
3 8388608 swap none uuid $PLAIN"
normal
files() { (cd "$SANDBOX/images" && sha256sum *); echo "$CALLS"; }
up 'resetCaptureFacts() { :; }'
[[ ! -e $SANDBOX/tmp/capturefacts ]] || add "the control has facts"
before="$(files)"
up
[[ -s $SANDBOX/tmp/capturefacts.post ]] || add "no facts, so the case proves nothing"
[[ $(files) == "$before" ]] || add "$(diff <(echo "$before") <(files) | head -5)"
note "the image files and the reads of the disk are the same with the facts" "$why"
normal
order=$(grep -nE '^(closeStaleLayer|resetCaptureFacts|findHDDInfo|beginUpload|finishCaptureFacts|if contentUpOn; then|completeTasking)$' "$OVERLAY/bin/fog.upload" | cut -d: -f2 | tail -n 7 | tr '\n' '|')
[[ $order == "closeStaleLayer|resetCaptureFacts|findHDDInfo|beginUpload|finishCaptureFacts|if contentUpOn; then|completeTasking|" ]] || add "$order"
for f in resetCaptureFacts noteCaptureFact startCaptureFacts rawFact addCaptureFact finishCaptureFacts captureFactsField; do
    body=$(. "$SANDBOX/lib/funcs.sh" >/dev/null 2>&1; declare -f $f)
    [[ -n $body && $body != *handleError* ]] || add "$f is missing, or calls handleError"
done
note "the order in fog.upload, and no call of handleError" "$why"

echo "=== 5. The post"
# The real fog.curl. curl fails as each case says, by the number of the call
sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" "$OVERLAY/bin/fog.curl" > "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"
export CURL_WRITEOUT="$HERE/../lib/curl-writeout.sh"
cat > "$STUBBIN/curl" <<'STUB'
#!/bin/bash
. "$CURL_WRITEOUT"
n=$(( $(cat "$SANDBOX/post/n") + 1 ))
echo $n > "$SANDBOX/post/n"
printf '%s\n' "$@" > "$SANDBOX/post/args.$n"
env > "$SANDBOX/post/env.$n"
[[ $* != *"--data-binary @-"* ]] || cat > "$SANDBOX/post/body.$n"
answer=$(cut -d' ' -f$n <<< "$ANSWERS")
[[ -n $REFUSE ]] && grep -q capturefacts "$SANDBOX/post/body.$n" && answer="$REFUSE"
case ${answer:-200} in
    200) printf '##' ;;
    error) printf 'the server says no'; answer=200 ;;
    reset) exit 56 ;;
esac
curl_writeout "${answer:-200}" "" "$@"
STUB
printf '#!/bin/bash\necho 44454C4C-4C00-1034-8044-C4C04F435431\n' > "$STUBBIN/dmidecode"
chmod +x "$STUBBIN"/*
rewrite "$OVERLAY/bin/fog.imgcomplete" > "$SANDBOX/imgcomplete.sh"
TOKEN=$(printf 'a1%.0s' {1..32})
export ANSWERS REFUSE
# post <type> <facts> <token>
post() {
    rm -rf "$SANDBOX/post"
    mkdir -p "$SANDBOX/post" "$SANDBOX/tmp"
    echo 0 > "$SANDBOX/post/n"
    rm -f "$SANDBOX"/tmp/{capturefacts.post,fogreport.vars}
    [[ -z $2 ]] || echo "$2" > "$SANDBOX/tmp/capturefacts.post"
    [[ -z $3 ]] || echo "export fogreporttoken='$3'" > "$SANDBOX/tmp/fogreport.vars"
    why=""
    OUT="$(
        set +u
        . "$SANDBOX/lib/funcs.sh"
        handleError() { echo "STOPPED: $1"; exit 1; }
        mac=02:00:00:00:0e:11 type=$1 osid=9 web=http://fog.example/fog/ fogtoken=5f3b
        . "$SANDBOX/imgcomplete.sh" 2>&1
    )"
    RC=$?
    N=$(cat "$SANDBOX/post/n")
    [[ $RC -eq 0 ]] || add "exit $RC: $(tail -2 <<< "$OUT")"
    grep -rqF "$TOKEN" "$SANDBOX"/post/{args,env}.* && add "the token is in an argument or the environment"
    [[ $OUT != *"$TOKEN"* ]] || add "the token is on the screen"
}
same_as_before() { [[ $(cat "$SANDBOX/post/args.$1") == "$PLAINARGS" && $(cat "$SANDBOX/post/body.$1") == "$BODY" ]] || add "call $1 is not the post of before: $(cat "$SANDBOX/post/"{args,body}".$1" | tr '\n' ' ')"; }
with_facts() { [[ $(cat "$SANDBOX/post/body.$1" 2>/dev/null) == "$BODY&capturefacts=eyJ2Ijox%3D&fogreporttoken=$TOKEN" ]] || add "call $1: $(cat "$SANDBOX/post/body.$1" 2>&1)"; }
BODY="sysuuid=44454c4c-4c00-1034-8044-c4c04f435431&mac=02:00:00:00:0e:11&type=up&osid=9&fogtoken=5f3b"
PLAINARGS="-Ls
-w

%header{x-fog-host-mac}
%header{x-fog-task}
%header{x-fog-next}
%header{x-fog-shutdown}
%{http_code}
--data-binary
@-
http://fog.example/fog/service/Post_Stage2.php"
F=eyJ2Ijox%3D
ANSWERS="" REFUSE=""
post up "" "$TOKEN"
[[ $N -eq 1 ]] || add "$N calls"; same_as_before 1
note "no facts: the same post" "$why"
post up $F ""
[[ $N -eq 1 ]] || add "$N calls"; same_as_before 1
note "no token: the same post" "$why"
post up $F "not a token"
[[ $N -eq 1 ]] || add "$N calls"; same_as_before 1
note "a token file that is not valid: the same post" "$why"
post up $F "$TOKEN"
[[ $N -eq 1 ]] || add "$N calls"; with_facts 1
note "facts and a token: both on stdin" "$why"
post down $F "$TOKEN"
[[ $N -eq 1 && $(cat "$SANDBOX/post/body.1") == "${BODY/up&osid=9/down}" ]] || add "a deploy sends facts: $(cat "$SANDBOX/post/body.1")"
grep -q capturefacts "$SANDBOX/post/args.1" && add "a deploy sends facts"
note "a deploy sends no facts" "$why"
for code in 400 403 413; do
    REFUSE=$code
    post up $F "$TOKEN"
    [[ $N -eq 2 ]] || add "$N calls"; with_facts 1; same_as_before 2
    note "HTTP $code for the facts: the next try goes without them" "$why"
done
for code in 500 reset error; do
    REFUSE=$code
    post up $F "$TOKEN"
    [[ $N -le 11 ]] || add "$N calls"; with_facts 1; with_facts 2; same_as_before "$N"
    note "each post with the facts ends in '$code': the capture completes without them" "$why"
done
REFUSE="" ANSWERS="error 500 200"
post up $F "$TOKEN"
[[ $N -eq 3 ]] || add "$N calls"; with_facts 3
note "a server that has a problem for a moment gets the facts at the next try" "$why"
echo "$PASS $FAIL" >> "$TOTALS"
)

(
. "$HERE/capture-layer.sh"
upload_end
# blkid -s TYPE -o value, from the same table
mv "$STUBBIN/blkid" "$STUBBIN/blkid-udev"
cat > "$STUBBIN/blkid" <<'STUB'
#!/bin/bash
[[ $* == *"-s TYPE -o value"* ]] || exec blkid-udev "$@"
blkid-udev "$@" | sed -n 's/^ID_FS_TYPE=//p'
STUB
# After the first write to the table, a partition has another size
mv "$STUBBIN/blockdev" "$STUBBIN/blockdev-file"
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
[[ $1 == --getsize64 && $2 == /dev/sda? ]] && grep -q '^sfdisk-write /dev/sda' "$SANDBOX/calls" && { echo 4096; exit; }
exec blockdev-file "$@"
STUB
chmod +x "$STUBBIN"/*
whole_upload() { . "$SANDBOX/end.sh"; }
# The rig has no file for the partitions 1 and 2, so their size cannot be read
C=$((62914560 * 512)) D=$((20971520 * 512)) R=$((1024000 * 512))
FIRST="disk 1 $((104857600 * 512))
1 null vfat none used $PLAIN
2 null null $UNKNOWN"
RECOVER="$R ntfs none used $PLAIN"
GROWS="resize=true encrypted=false"
resizable() {
    run_case whole_upload
    why=""
    [[ -z $3 ]] || [[ $OUT == *"$3"* ]] || add "no text: $3"
    clean_end
    expect "$1" "$FIRST
$2"
}
echo "=== 3. Resizable"
defaults; resizable "a clear key partition, from the layer" "3 $C ntfs bitlocker used $GROWS
4 $RECOVER" "is shrunk on a temporary layer"
SECOND=1; resizable "a second capture in the same session: each partition once" "3 $C ntfs bitlocker used $GROWS
4 $RECOVER" "is shrunk on a temporary layer"
defaults; FAKE_PROBE=15; resizable "a clear key partition, with its whole size" "3 $C ntfs bitlocker used $GROWS
4 $RECOVER" "/dev/sda3 keeps its size"
defaults; SIG3=NTFS DATA=1 RECOVERY=5; resizable "shrunk on the disk: the sizes from before" "3 $C ntfs none used $GROWS
4 $D ntfs none used $GROWS
5 $RECOVER"
[[ $(grep -c '^sfdisk-write /dev/sda' <<< "$CALLS") -gt 0 ]]
note "... and the table was written, so the case proves it" "$([[ $? -eq 0 ]] || echo "no write")"
fast() { defaults; SIG3=NTFS FAKE_CACHED=sda3 FAKE_HIBR=sda3; }
fast; DATA=1 RECOVERY=5 FAKE_CACHED="sda3 sda4"; resizable "Fast Startup: C: and D: from the layer" "3 $C ntfs none used $GROWS
4 $D ntfs none used $GROWS
5 $RECOVER" "/dev/sda4 is shrunk on a temporary layer"
fast; FAKE_DRY=big; resizable "Fast Startup: C: cleaned, with its whole size" "3 $C ntfs none used $GROWS
4 $RECOVER" "/dev/sda3 is cleaned on a temporary layer"
fast; DATA=1 RECOVERY=5 FAKE_PROBE=15; resizable "Fast Startup: D: stored as it is" "3 $C ntfs none used $GROWS
4 $D ntfs none used $GROWS
5 $RECOVER" "/dev/sda4 keeps its size"
defaults; FAKE_CACHED=sda3 FAKE_HIBR=sda3; resizable "Fast Startup in a clear key partition" "3 $C ntfs bitlocker used $GROWS
4 $RECOVER" "is shrunk on a temporary layer"
defaults; PRE='imgPartitionType=3'
run_case whole_upload
why=""
expect "a single partition" "disk 1 $((104857600 * 512))
3 $C ntfs bitlocker used $GROWS"
# The last list counts: a shrink that does not work adds its partition
defaults; SIG3=NTFS DATA=1 RECOVERY=5 PRE='eval "$(declare -f shrinkPartition | sed "1s/shrinkPartition/realShrink/")"; shrinkPartition() { realShrink "$@"; [[ $1 != */sda4 ]] || echo "$(cat "$imagePath/d1.fixed_size_partitions"):4" > "$imagePath/d1.fixed_size_partitions"; }'
resizable "a partition that becomes fixed at the shrink" "3 $C ntfs none used $GROWS
4 $D ntfs none used $PLAIN
5 $RECOVER"
defaults; PRE='uploadFormat() { : > "$2"; formatPID=""; }; contentUpOn() { return 0; }; contentPutStaged() { log-call staged; rm -f "$imagePath"/*; }'
run_case whole_upload
why=""
[[ $CALLS == *staged* && -z $(ls "$IMG") ]] || add "nothing was sent"
expect "HTTPS: d1.fixed_size_partitions is read before it goes" "$FIRST
3 $C ntfs bitlocker used $GROWS
4 $RECOVER"
echo "$PASS $FAIL" >> "$TOTALS"
)

echo "----"
awk '{p += $1; f += $2} END {printf "%d passed, %d failed\n", p, f; exit !(NR == 2 && f == 0)}' "$TOTALS"
