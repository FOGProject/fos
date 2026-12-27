#!/bin/bash
#
# Assertion harness for the capture of a LUKS partition by what is inside (ADR-0032):
# checkSourceLuks() and saveLuksPartition() in funcs.sh, in the real beginUpload() of
# bin/fog.upload, on a pseudo terminal.
#
#   tests/checks/luks-capture.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/luks-capture.sh   # another tree
#
# What this harness locks:
#
#   1. With the passphrase: the image has the inside (ext4, XFS, btrfs, swap, LVM), and a
#      sidecar with the values of the header and no secret of it.
#   2. Nobody at the computer, or Enter: the same files as without this feature, and a
#      line in the task log.
#   3. What FOS cannot make again is copied whole, with the reason: known from the header
#      without a question, or seen after the passphrase.
#   4. A stop, before anything is stored: a wrong passphrase, another failure of
#      cryptsetup, a hibernated Linux, an open journal, a key file in crypttab.
#   5. The partition is never written to, also with a damaged second header. Each call
#      of cryptsetup has --disable-locks, and volumes are activated read-only.
#   6. The passphrase is in no argument, environment, trace, file, report or screen.
#
# Mechanism: tests/lib/capture-source.sh. The containers are files that the real
# cryptsetup made, with a cheap key, and it reads the header and checks the passphrase.
# Only the mapping needs root, so a file stands in for it.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/capture-source.sh"
capture_source jq cryptsetup mke2fs debugfs mkfs.xfs mkfs.btrfs mkswap python3 mkfs.vfat
REALCRYPT="$(PATH="${PATH#"$STUBBIN:"}" command -v cryptsetup)"
export REALCRYPT
mkdir -p "$SANDBOX/mapper"
# The limits of the prompt come from the case, but only when they are the expected ones
sed -e "s#/dev/mapper/#$SANDBOX/mapper/#g" -e 's/ 60 300$/ ${T1:-60} ${T2:-300}/' -e 's/ 300 300$/ ${T2:-300} ${T2:-300}/' -e 's/ + 20000000))/ + 2000000))/' "$SANDBOX/lib/funcs.sh" > "$SANDBOX/new" && mv "$SANDBOX/new" "$SANDBOX/lib/funcs.sh"

# Notes the arguments and the environment of a call, then runs the double or a tool
cat > "$SANDBOX/note" <<'STUB'
echo "${0##*/} $*" >> "$SANDBOX/args"
env >> "$SANDBOX/env"
STUB
cat > "$STUBBIN/cryptsetup" <<'STUB'
#!/bin/bash
. "$SANDBOX/note"
case $1 in
    luksDump) "$REALCRYPT" "$@" | jq "${JSON:-.}" ;;
    -v)
        name="${*: -1}"
        part="${*: -2:1}"
        [[ -e $SANDBOX/mapper/$name ]] && { echo "Device $name already exists." >&2; exit 5; }
        [[ -z $SLOW ]] || { echo CHECKING > /dev/tty; sleep 0.5; }
        [[ -z $OPEN_FAIL ]] || { echo "Not enough available memory to open a keyslot." >&2; exit 3; }
        # The real one, without the mapping
        LC_ALL=C "$REALCRYPT" -v open --test-passphrase "${@:3:$#-4}" "$part" || exit
        cp --sparse=always "$SANDBOX/inside/${part##*/}" "$SANDBOX/mapper/$name"
        ;;
    close)
        [[ -z $CLOSE_FAIL && -z $(ls "$SANDBOX/dev/vg0") && ! -e $SANDBOX/mounted ]] || { echo "Device is still in use." >&2; exit 5; }
        rm "$SANDBOX/mapper/${*: -1}"
        # As measured: it closes, and complains
        echo "Device or resource busy" >&2
        exit 5
        ;;
    *) exit 1 ;;
esac
STUB
cat > "$STUBBIN/dmsetup" <<'STUB'
#!/bin/bash
[[ -e $SANDBOX/mapper/$2 ]]
STUB
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
[[ $1 == --getsz ]] && echo $(($(stat -c %s "$2") / 512)) || echo 107374182400
STUB
for t in lvchange vgchange; do
    sed -i '1a . "$SANDBOX/note"' "$STUBBIN/$t"
done
# The folder of a file system is $SANDBOX/roots/<device>, and <device>.top for the top
# subvolume of btrfs
cat > "$STUBBIN/mount" <<'STUB'
#!/bin/bash
. "$SANDBOX/note"
dev="${*: -2:1}"
folder="$SANDBOX/roots/${dev##*/}"
[[ $* == *subvolid=5* ]] && folder="$folder.top"
[[ $dev != "$MOUNT_FAIL" && ! -e $SANDBOX/mounted ]] || exit 32
touch "$SANDBOX/mounted"
rmdir "${*: -1}"
[[ -d $folder ]] && cp -a "$folder" "${*: -1}" || mkdir "${*: -1}"
STUB
cat > "$STUBBIN/umount" <<'STUB'
#!/bin/bash
[[ ${*: -1} == */fogluks && -e $SANDBOX/mounted ]] || exit 1
rm -rf "${*: -1}" "$SANDBOX/mounted"
mkdir "${*: -1}"
STUB
PVID=WN3LXE-giDA-Oaam-RAXM-gm5y-MBjX-TOxQrq
export PVID
sed -i "s/PVUUID/$PVID/" "$STUBBIN/pvs"
sed -i "s/LVUUID/$PVID/" "$STUBBIN/lvs"
sed -i 's/^\[\[ \$\* == \*pv_count/[[ $* == *vg_uuid* ]] \&\& { echo "  $PVID"; exit; }\n&/' "$STUBBIN/vgs"
sed -i 's/^case \$\* in$/&\n    *"-o lv_name -S"*) awk '"'"'{print "  " $1}'"'"' <<< "$LVS" ;;/' "$STUBBIN/lvs"
chmod +x "$STUBBIN"/*

# The containers and what is inside
SECRET='qzMARKqz "x" $Z'
OTHER='qzMARKqz second'
printf '%s' "$SECRET" > "$SANDBOX/key1"
printf '%s' "$OTHER" > "$SANDBOX/key2"
M="$SANDBOX/make"
mkdir -p "$M"
U1=0f0e0d0c-1111-4222-8333-444455556661
U2=0f0e0d0c-1111-4222-8333-444455556662
# container <name> <key file> <uuid> <options>
container() {
    local name="$1" key="$2" uuid="$3"
    shift 3
    truncate -s 20M "$M/$name"
    "$REALCRYPT" luksFormat -q --uuid "$uuid" --pbkdf-force-iterations "${ITER:-4}" --key-file="$key" "$@" "$M/$name" 2>/dev/null || { echo "ERROR: cannot make $name" >&2; exit 2; }
}
cheap=(--type luks2 --pbkdf-memory 1024)
container one "$SANDBOX/key1" $U1 "${cheap[@]}" --offset 32768 --sector-size 512 --label 'my disk ö'
container two "$SANDBOX/key2" $U2 "${cheap[@]}" --offset 8192 --sector-size 4096
container cbc "$SANDBOX/key1" $U1 "${cheap[@]}" --cipher aes-cbc-essiv:sha256 --key-size 256
ITER=1000 container luks1 "$SANDBOX/key1" $U1 --type luks1
ITER=1000 container pbkdf2 "$SANDBOX/key1" $U1 --type luks2 --pbkdf pbkdf2
cp "$M/two" "$M/mixed"
"$REALCRYPT" luksAddKey -q --pbkdf pbkdf2 --pbkdf-force-iterations 1000 --key-file="$SANDBOX/key2" "$M/mixed" "$SANDBOX/key1"
cp "$M/one" "$M/damaged"
dd if=/dev/zero of="$M/damaged" bs=4096 seek=4 count=1 conv=notrunc 2>/dev/null
truncate -s 8M "$M/ext4" "$M/swap" "$M/hibernated" "$M/vfat" "$M/zero"
mke2fs -q -t ext4 "$M/ext4" 2>/dev/null
cp "$M/ext4" "$M/dirty"
debugfs -w -R "feature needs_recovery" "$M/dirty" >/dev/null 2>&1
truncate -s 320M "$M/xfs"; mkfs.xfs -q "$M/xfs"
truncate -s 160M "$M/btrfs" "$M/btrfs2" "$M/btrfs3"
mkfs.btrfs -q "$M/btrfs"
mkfs.btrfs -q -m single -d single "$M/btrfs2" "$M/btrfs3"
SWAPID=36dd4f68-f0d1-44c4-989d-8c38803d2bfa
mkswap -q -U $SWAPID "$M/swap" 2>/dev/null
cp "$M/swap" "$M/hibernated"
printf 'S1SUSPEND\0' | dd of="$M/hibernated" bs=1 seek=4086 conv=notrunc 2>/dev/null
mkfs.vfat "$M/vfat" >/dev/null
pv "$M/lvm"

export OPEN_FAIL CLOSE_FAIL JSON T1 T2 SLOW
clean() {
    fresh
    rm -rf "$SANDBOX/inside" "$SANDBOX/roots" "$SANDBOX"/mapper/* "$SANDBOX/mounted"
    mkdir -p "$SANDBOX/inside" "$SANDBOX/roots"
    OPEN_FAIL="" CLOSE_FAIL="" JSON="" T1="" T2="" SLOW="" IMGFOLDER=""
    cp "$M/ext4" "$SANDBOX/dev/sda1"
}
# luks <partition> <container> <inside> [<crypttab line>]
luks() {
    cp --sparse=always "$M/$2" "$SANDBOX/dev/$1"
    cp --sparse=always "$M/$3" "$SANDBOX/inside/$1"
    [[ -z $4 ]] || crypttab "fogluks-$1" "$4"
}
# crypttab <folder in roots> <line>
crypttab() { mkdir -p "$SANDBOX/roots/$1/etc"; printf '# a comment\n\n%s\n' "$2" > "$SANDBOX/roots/$1/etc/crypttab"; }
# capture <code> [<wait for> <keys>]... Runs run_upload on a terminal
export -f run_upload
capture() {
    export CODE="trap - INT; exec > /dev/tty 2>&1; contentUpReportError() { :; }; usleep() { echo \"<wait \$1>\"; [[ -z \$SLOW || \$1 != 5000000 ]] || sleep 0.5; }; $1"
    shift
    rm -f "$SANDBOX/args" "$SANDBOX/env" "$SANDBOX/trace"
    touch "$SANDBOX/args" "$SANDBOX/env"
    before=$(cd "$SANDBOX/dev" && sha256sum sd* 2>/dev/null)
    export IMGTYPE DISKS OTHERS PARTNR
    # sane: handleError sets that. The outer shell looks at the terminal, also after Ctrl-C
    python3 "$HERE/../lib/pty-type.py" "$SANDBOX/screen" 'trap : INT; stty sane; modes=$(stty -g); ulimit -t 60; run_upload "$CODE"
        [[ $(stty -g) == "$modes" ]] && echo same > "$SANDBOX/modes" || stty -a > "$SANDBOX/modes"; exit $RC' "$@"
    RC=$?
    [[ $(cat "$SANDBOX/modes") == same ]] || add "the terminal is not as before: $(tr '\n' ' ' < "$SANDBOX/modes")"
    OUT="$(tr -d '\r' < "$SANDBOX/screen")"
    CALLS="$(cat "$SANDBOX/calls")"
    ARGS="$(sed "s#$SANDBOX/##g" "$SANDBOX/args")"
    FILES="$(cd "$SANDBOX/images" && LC_ALL=C ls | tr '\n' ' ')"
    # In each case, also one that fails
    [[ $(cd "$SANDBOX/dev" && sha256sum sd* 2>/dev/null) == "$before" ]] || add "a disk was written to"
    [[ -z $(ls "$SANDBOX/mapper") ]] || add "a mapping is still open"
    [[ -z $(ls "$SANDBOX/dev/vg0") ]] || add "the volume group is still active"
    [[ $(grep '^cryptsetup' <<< "$ARGS" | grep -vc -- --disable-locks) -eq 0 ]] || add "cryptsetup without --disable-locks: $(grep '^cryptsetup' <<< "$ARGS" | grep -v -- --disable-locks | head -1)"
    [[ $(grep '^cryptsetup.* open' <<< "$ARGS" | grep -vc -- --readonly) -eq 0 ]] || add "open without --readonly"
    [[ $(grep '^\(lv\|vg\)change -ay' <<< "$ARGS" | grep -vc 'read_only_volume_list=\["vg0"\]') -eq 0 ]] || add "a volume was activated writable"
    [[ -z $(leak) ]] || add "the passphrase is in $(leak)"
}
leak() { grep -rlF qzMARKqz "$SANDBOX" --exclude='key[12]' --exclude-dir=make | sed "s#$SANDBOX/##" | tr '\n' ' '; }
ASK="Passphrase for the encrypted partition"
KEY1=("$ASK" "$SECRET\n")
stored() { [[ $RC -eq 0 ]] || add "exit $RC: $(tail -5 <<< "$OUT" | tr '\n' '|')"; [[ $FILES == "$1 " ]] || add "stored: $FILES"; }
# raw <partition> <reason>: copied whole, and the task log says why
raw() {
    stored "d1p1.img d1p2.img"
    grep -qx "CLONE imager sda2" <<< "$CALLS" || add "not copied whole: $(grep CLONE <<< "$CALLS" | tr '\n' '|')"
    grep -qF "The encrypted partition $SANDBOX/dev/sda2 is copied whole, so each clone has the encryption key and the passphrase of this computer. Reason: $1" <<< "$OUT" || add "no reason on the screen: $(grep Reason <<< "$OUT")"
    [[ $OUT == *"<warning reported: The encrypted partition $SANDBOX/dev/sda2 is copied whole"* ]] || add "no line in the task log"
}
# stopped <text>: an error, and nothing is stored
stopped() {
    [[ $RC -eq 1 ]] || add "exit $RC"
    [[ $OUT == *"$1"* ]] || add "no text: $1 in: $(grep -A1 'Init Version' <<< "$OUT" | tail -1)"
    grep -qE '^(TABLE|CLONE|SHRINK)' <<< "$CALLS" && add "went on: $(grep -m1 -E '^(TABLE|CLONE|SHRINK)' <<< "$CALLS")"
    [[ -z $FILES ]] || add "stored: $FILES"
}
sidecar() { [[ $(sed "s#$SANDBOX/#/dev/#" "$SANDBOX/images/d1p2.lvm") == "$1" ]] || add "sidecar: $(tr '\n' '|' < "$SANDBOX/images/d1p2.lvm")"; }
LABEL1=$(printf 'my disk ö' | base64)
HEAD1="LUKSFORMAT 1
LUKS 2 $U1 32768 512 16384
LABEL $LABEL1
FLAGS -
OTHERKEYS 0
CRYPTTAB ok"
TAB1="root UUID=$U1 none luks,discard"
NEW="d1p1.img d1p2.img d1p2.luks.img d1p2.lvm d1p2.lvm.vgcfg"

# capture-facts.sh sources this file for the rig above
[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0

echo "=== 1. What is inside"
for t in mps mpa; do
    clean; IMGTYPE=$t; luks sda2 one ext4 "$TAB1"
    capture 'exec 2>"$SANDBOX/trace"; set -x' "${KEY1[@]}"
    [[ $t == mpa ]] && NEW1="d1.size $NEW" || NEW1="$NEW"
    stored "$NEW1"
    sidecar "$HEAD1
FS extfs d1p2.luks.img -"
    grep -q '^+.*cryptsetup -v open' "$SANDBOX/trace" && add "the trace goes on while the passphrase is known"
    cmp -s "$SANDBOX/read.fogluks-sda2" "$M/ext4" || add "partclone read something else"
    [[ $(cat "$SANDBOX/images/d1p2.img") == "This image needs a newer FOS" && ! -s $SANDBOX/images/d1p2.lvm.vgcfg ]] || add "the files for an older FOS"
    grep -q '^mount -t ext4 -o ro,noload,nodev,nosuid,noexec mapper/fogluks-sda2 ' <<< "$ARGS" || add "mount: $(grep ^mount <<< "$ARGS")"
    [[ $OUT == *"<warning reported: FOS stores the files of the encrypted partition $SANDBOX/dev/sda2. The image is NOT encrypted on the server."*"<warning reported: The files also cross the network to the storage node without encryption (NFS)."* ]] || add "no line about the image"
    [[ $OUT == *"Keyboard layout: us"* ]] || add "no keyboard layout"
    note "$t: ext4, its files, the sidecar and the trace" "$why"
done
clean; luks sda2 one xfs "$TAB1"
capture "" "${KEY1[@]}"
stored "$NEW"
sidecar "${HEAD1/16384/655360}
FS xfs d1p2.luks.img -"
grep -q '^mount -t xfs -o ro,norecovery,nouuid,nodev,nosuid,noexec ' <<< "$ARGS" || add "mount: $(grep ^mount <<< "$ARGS")"
note "XFS" "$why"
for where in fogluks-sda2 fogluks-sda2.top/root fogluks-sda2.top/@; do
    clean; luks sda2 one btrfs; crypttab "$where" "$TAB1"
    capture "" "${KEY1[@]}"
    stored "$NEW"
    sidecar "${HEAD1/16384/327680}
FS btrfs d1p2.luks.img -"
    [[ $(grep -c '^mount -t btrfs -o ro,rescue=nologreplay,\(subvolid=5,\)\?nodev,nosuid,noexec ' <<< "$ARGS") -eq 2 ]] || add "mount: $(grep ^mount <<< "$ARGS")"
    note "btrfs, crypttab in ${where#fogluks-sda2}" "$why"
done
clean; luks sda2 one ext4 "$TAB1"
# Only for the lines of this function. The rest stores to the share
capture 'contentUpOn() { [[ ${FUNCNAME[1]} == checkSourceLuks ]]; }' "${KEY1[@]}"
stored "$NEW"
[[ $OUT == *"The image is NOT encrypted on the server."* && $OUT != *"(NFS)"* ]] || add "the line about NFS"
note "over HTTPS: no line about NFS" "$why"
clean; luks sda2 one ext4 "$TAB1"
capture 'savePartclone() { [[ $1 == */fogluks-sda2 ]] && echo "OTHER" >> "$imagePath/d1p2.lvm"; }' "${KEY1[@]}"
[[ $RC -eq 1 && $OUT == *"Could not store the description of the encrypted partition $SANDBOX/dev/sda2"* ]] || add "exit $RC"
note "the sidecar on the share is not what FOS wrote" "$why"
clean; luks sda2 one swap
capture "" "${KEY1[@]}"
stored "d1p1.img d1p2.img d1p2.lvm d1p2.lvm.vgcfg"
sidecar "${HEAD1/ ok/ unknown}
FS swap - $SWAPID"
[[ $OUT == *"<warning reported: FOS could not find in /etc/crypttab how Linux opens $SANDBOX/dev/sda2."* ]] || add "no warning"
note "swap, and no crypttab: a warning" "$why"
lvminside() {
    clean; luks sda2 one lvm
    LVM_PART="$SANDBOX/mapper/fogluks-sda2" LVS=$'  root linear    \n  swap linear    '
    cp "$M/ext4" "$SANDBOX/lv/root"; cp "$M/${1:-swap}" "$SANDBOX/lv/swap"
    crypttab root "$TAB1"
}
lvminside
capture "" "${KEY1[@]}"
stored "d1p1.img d1p2.img d1p2.lvm d1p2.lvm.vgcfg d1p2.root.img"
sidecar "${HEAD1/16384/8192}
PV $PVID /dev/mapper/fogluks-sda2 2097152 2097152
VG vg0 $PVID 8192
LV root $PVID 204800 204800 extfs d1p2.root.img -
LV swap $PVID 204800 204800 swap - $SWAPID"
grep -q 'CLONE extfs vg0/root' <<< "$CALLS" || add "the volume was not read"
grep -q '^vgchange -ay --config ' <<< "$ARGS" && grep -q '^lvchange -ay --config ' <<< "$ARGS" || add "not activated"
note "LVM: each volume, activated read-only" "$why"
clean; luks sda2 one ext4 "$TAB1"; JSON='.config.flags = ["allow-discards","no-read-workqueue"] | .keyslots["1"] = .keyslots["0"] | .keyslots["2"] = .keyslots["0"] | .tokens = {"0": {"type": "systemd-tpm2"}, "1": {"type": "systemd-recovery"}}'
capture "" "${KEY1[@]}"
stored "$NEW"
sidecar "$(sed 's/FLAGS -/FLAGS allow-discards,no-read-workqueue/; s/OTHERKEYS 0/OTHERKEYS 2/' <<< "$HEAD1")
FS extfs d1p2.luks.img -"
[[ $OUT == *"<warning reported: Other key slots of $SANDBOX/dev/sda2: 2 (systemd-recovery, systemd-tpm2). They are not in the image."* ]] || add "the other keys are not named"
note "flags of the header, and other key slots" "$why"
clean; DISKS="sda sdb" IMGTYPE=mpa; luks sda2 one ext4 "$TAB1"$'\n'"data /dev/disk/by-uuid/$U2 - luks"; luks sdb1 two ext4
capture "" "$ASK $SANDBOX/dev/sda2" "$SECRET\n" "$ASK $SANDBOX/dev/sdb1" "wrong\n" "$ASK $SANDBOX/dev/sdb1" "$OTHER\n"
stored "d1.size d1p1.img d1p2.img d1p2.luks.img d1p2.lvm d1p2.lvm.vgcfg d2.size d2p1.img d2p1.luks.img d2p1.lvm d2p1.lvm.vgcfg"
sidecar "$HEAD1
FS extfs d1p2.luks.img -"
grep -q "^LUKS 2 $U2 8192 4096 16384$" "$SANDBOX/images/d2p1.lvm" && grep -qx "CRYPTTAB ok" "$SANDBOX/images/d2p1.lvm" || add "sidecar 2: $(tr '\n' '|' < "$SANDBOX/images/d2p1.lvm")"
note "two disks with two passphrases, one crypttab" "$why"
clean; luks sda2 one ext4 "$TAB1"; luks sda3 one ext4
capture "" "${KEY1[@]}"
stored "$NEW d1p3.img d1p3.luks.img d1p3.lvm d1p3.lvm.vgcfg"
[[ $(grep -c "$ASK" <<< "$OUT") -eq 1 ]] || add "asked again"
note "one passphrase for two partitions: one question" "$why"

echo "=== 2. Nobody, and Enter"
clean; luks sda2 one ext4; T1=0.3
capture ""
raw "nobody typed its passphrase."
note "nobody types: as before, with a line" "$why"
clean; luks sda2 one ext4; luks sda3 two ext4; T1=0.3
capture ""
[[ $(grep -c "$ASK" <<< "$OUT") -eq 1 && $FILES == "d1p1.img d1p2.img d1p3.img " ]] || add "asked $(grep -c "$ASK" <<< "$OUT") times, stored $FILES"
note "nobody types: no second question" "$why"
clean; luks sda2 one ext4; luks sda3 two ext4
capture 'stty() { command stty "$@"; [[ $1 != -echo ]] || sleep 0.3; }' "Type the passphrase" "hold:a"
[[ $RC -eq 0 && $FILES == "d1p1.img d1p2.img d1p3.img " && $OUT != *"$ASK"* ]] || add "exit $RC, stored $FILES"
[[ $(grep -c '<warning reported: The encrypted partition .*/dev/sda[23] is copied whole.* Reason: a key of the keyboard is stuck\.>' <<< "$OUT") -eq 2 ]] || add "the reason: $(grep Reason <<< "$OUT")"
note "a stuck key: as before, with a line" "$why"
clean; luks sda2 one ext4
capture 'drainLuksKeys() { [[ $((++drains)) -ne 2 ]]; }' "$ASK" "wrong\n"
stopped "Nobody finished typing the passphrase for $SANDBOX/dev/sda2, for example 5 minutes without a key, so the capture stops."
note "a key gets stuck after a wrong passphrase: never a raw copy" "$why"
clean; luks sda2 one ext4
capture "" "$ASK" "\n"
raw "Enter was pressed without a passphrase."
note "Enter: as before, with a line" "$why"
clean; luks sda2 one ext4
capture "" "$ASK" "wrong\n" "$ASK" "\n"
raw "Enter was pressed without a passphrase."
note "Enter after a wrong passphrase" "$why"
clean; luks sda2 one ext4; PARTNR=1
capture ""
[[ $FILES == "d1p1.img " && $OUT != *"$ASK"* && -z $ARGS ]] || add "stored $FILES, calls $ARGS"
note "a partition that is not stored: no question, no cryptsetup" "$why"
clean
capture ""
[[ $FILES == "d1p1.img " && -z $ARGS && $OUT != *encrypted* ]] || add "stored $FILES, calls $ARGS"
note "a disk without LUKS: no cryptsetup" "$why"

echo "=== 3. Copied whole"
header() {
    capture ""
    raw "$2"
    [[ $OUT == *"$ASK"* ]] && add "asked"
    note "from the header: $1" "$why"
}
clean; luks sda2 luks1 ext4; header "LUKS1" "it is LUKS version 1."
clean; luks sda2 cbc ext4; header "another cipher" "it uses the cipher aes-cbc-essiv:sha256."
clean; luks sda2 pbkdf2 ext4; header "only pbkdf2" "none of its key slots uses argon2id."
while IFS='|' read -r name json text; do
    clean; luks sda2 one ext4; JSON="$json"
    header "$name" "$text"
done <<'EOF'
OPAL|.segments["0"] = {"type": "hw-opal", "offset": "16777216", "sector_size": 512}|the disk encrypts it itself (OPAL).
dm-integrity|.segments["0"].integrity = {"type": "hmac(sha256)"}|it uses dm-integrity.
EOF
json='.config.requirements.mandatory = ["online-reencrypt-v2"]'
clean; luks sda2 one ext4; JSON="$json"; header "a reencrypt" "a change of its encryption (cryptsetup reencrypt) is not finished."
clean; luks sda2 one ext4; JSON='.segments["1"] = .segments["0"]'; header "two segments" "a change of its encryption (cryptsetup reencrypt) is not finished."
for offset in 16777728 67112960 1044480; do
    clean; luks sda2 one ext4; JSON=".segments[\"0\"].offset = \"$offset\""; header "data at $offset" "its data starts at an unusual place."
done
clean; luks sda2 one ext4; JSON='.config.flags = ["no-journal"]'; header "an unknown flag" "its header has an option that FOS does not know (no-journal)."
clean; luks sda2 one ext4; JSON='empty'; header "a header that cannot be read" "FOS cannot read its header."
inside() {
    capture "" "${KEY1[@]}"
    raw "$2"
    note "after the passphrase: $1" "$why"
}
for t in vfat:vfat zero:"not known" one:crypto_LUKS; do
    clean; luks sda2 one "${t%%:*}"; inside "${t#*:}" "FOS cannot store what is in it by its files (fogluks-sda2: ${t#*:})."
done
clean; luks sda2 one btrfs2; inside "btrfs on two devices" "the btrfs in it uses more than one device."
clean; luks sda2 mixed ext4; inside "a pbkdf2 slot" "the passphrase opens a key slot without argon2id, as GRUB needs it."
clean; luks sda2 one ext4 "root UUID=$U1 /boot/key luks"; mkdir -p "$SANDBOX/roots/fogluks-sda2/boot/grub"; touch "$SANDBOX/roots/fogluks-sda2/boot/grub/grub.cfg"; inside "GRUB starts from it, with a key file" "GRUB opens it to start Linux."
lvminside; mkdir -p "$SANDBOX/roots/root/grub2"; touch "$SANDBOX/roots/root/grub2/grub.cfg"; inside "a volume that is /boot" "GRUB opens it to start Linux."
lvminside; PVCOUNT=2; inside "a second PV" "volume group vg0 spans 2 physical volumes."
lvminside; LVS+=$'\n  pool thin,pool '; inside "a thin pool" "volume group vg0 contains non-linear volumes (thin/RAID/cache/snapshot)."
lvminside vfat; inside "FAT in a volume" "FOS cannot store what is in it by its files (swap: vfat)."
lvminside; LV_FAIL=vg0/swap; inside "a volume that cannot be activated" "FOS cannot read each volume in it."
lvminside
capture "skiplvm=1" "${KEY1[@]}"
raw "the kernel argument skiplvm=1 is set, so FOS does not store the LVM volumes in it."
note "after the passphrase: LVM with skiplvm=1" "$why"
clean; luks sda2 one ext4 "$TAB1"; mkdir -p "$SANDBOX/roots/x/grub"; touch "$SANDBOX/roots/x/grub/grub.cfg"; ln -s "$SANDBOX/roots/x" "$SANDBOX/roots/fogluks-sda2/boot"
capture "" "${KEY1[@]}"
stored "$NEW"
note "a symlink as /boot is not followed" "$why"

echo "=== 4. Stops"
clean; luks sda2 one ext4
capture "" "$ASK" "a\n" "$ASK" "b\n" "$ASK" "c\n"
stopped "Three wrong passphrases for $SANDBOX/dev/sda2, so the capture stops."
note "three wrong passphrases" "$why"
clean; luks sda2 one ext4; T2=0.4
capture "" "$ASK" "a"
stopped "Nobody finished typing the passphrase for $SANDBOX/dev/sda2, for example 5 minutes without a key, so the capture stops."
note "somebody starts and goes away: never a raw copy" "$why"
clean; luks sda2 one ext4; T2=0.4
capture "" "$ASK" "wrong\n"
stopped "Nobody finished typing the passphrase for $SANDBOX/dev/sda2, for example 5 minutes without a key, so the capture stops."
note "somebody goes away after a wrong passphrase" "$why"
clean; luks sda2 one ext4; OPEN_FAIL=1
capture "" "${KEY1[@]}"
stopped "This is not a wrong passphrase (cryptsetup exit code 3)."
[[ $OUT == *"Not enough available memory to open a keyslot."* ]] || add "not the text of cryptsetup"
[[ $(grep -c "$ASK" <<< "$OUT") -eq 1 ]] || add "asked again"
note "another failure of cryptsetup: one try" "$why"
clean; luks sda2 one ext4; CLOSE_FAIL=1
capture "" "${KEY1[@]}"
[[ $RC -eq 1 && $OUT == *"Could not close the encrypted partition"* && -z $FILES ]] || add "exit $RC, $FILES"
note "it does not close" "${why#a mapping is still open}"
clean; luks sda2 one hibernated
capture "" "${KEY1[@]}"
stopped "Linux on this computer is hibernated"
note "a hibernated Linux" "$why"
lvminside hibernated
capture "" "${KEY1[@]}"
stopped "Linux on this computer is hibernated"
note "a hibernated Linux in LVM" "$why"
clean; luks sda2 one dirty
capture "" "${KEY1[@]}"
stopped "Linux on $SANDBOX/dev/sda2 was not shut down cleanly ($SANDBOX/mapper/fogluks-sda2). Start Linux, shut it down with: systemctl poweroff, then capture again. Or press Enter at the passphrase for a raw copy."
note "an open journal" "$why"
# The passphrase of sda2 opens sda3, so there was no question for sda3
clean; luks sda2 one ext4 "$TAB1"; luks sda3 one dirty
capture "" "${KEY1[@]}"
stopped "Linux on $SANDBOX/dev/sda3 was not shut down cleanly ($SANDBOX/mapper/fogluks-sda3). Start Linux, shut it down with: systemctl poweroff, then capture again. Or press Enter at each passphrase question for a raw copy."
note "an open journal, and no question for this partition" "$why"
lvminside; cp "$M/dirty" "$SANDBOX/lv/root"
capture "" "${KEY1[@]}"
stopped "was not shut down cleanly ($SANDBOX/dev/vg0/root)."
note "an open journal in LVM" "$why"
clean; IMGTYPE=n; luks sda2 one ext4 "root UUID=$U1 /key"
capture "" "${KEY1[@]}"
stopped "Linux opens $SANDBOX/dev/sda2 with the key file /key, so a clone would not start. Set the key to none in /etc/crypttab,"
note "n: a key file stops before the shrink" "$why"
clean; IMGTYPE=n; luks sda2 one ext4 "$TAB1"
capture "" "${KEY1[@]}"
[[ $RC -eq 0 && $CALLS == *SHRINK* ]] || add "exit $RC $CALLS"
note "n: goes on to the shrink of the other partitions" "$why"
clean; luks sda2 one ext4 "$TAB1"
capture "partclone.extfs() { return 1; }" "${KEY1[@]}"
[[ $RC -eq 1 && $OUT == *"Failed to complete capture"* ]] || add "exit $RC"
note "partclone fails: nothing stays open" "$why"
lvminside
capture "savePartclone() { [[ \$1 == */vg0/root ]] && handleError broke; }" "${KEY1[@]}"
[[ $RC -eq 1 && $OUT == *broke* ]] || add "exit $RC"
note "the same with an active volume" "$why"
lvminside
capture "probeLVMPartition() { lvm_vggroup=vg0; lvm_unsupported=''; [[ -z \$2 && \$((++probes)) -gt 2 ]] && lvm_unsupported=changed; }" "${KEY1[@]}"
[[ $RC -eq 1 && ! -e $SANDBOX/read.fogluks-sda2 && $OUT == *"FOS cannot read the LVM volumes in the encrypted partition any more: changed"* ]] || add "exit $RC, $FILES"
note "LVM that changed after the check is not stored raw and open" "$why"

echo "=== crypttab"
tab() {
    local want="$1" line="$2"
    clean; luks sda2 one ext4 "$line"
    capture "blkid() { case \$* in *PART_ENTRY_UUID*) echo ABCD-01 ;; *) command blkid \"\$@\" ;; esac; }" "${KEY1[@]}"
    case $want in
        ok|unknown) stored "$NEW"; grep -qx "CRYPTTAB $want" "$SANDBOX/images/d1p2.lvm" || add "$(grep CRYPTTAB "$SANDBOX/images/d1p2.lvm")" ;;
        *) stopped "$want" ;;
    esac
    note "${line//"$SANDBOX"/} -> ${want//"$SANDBOX"/}" "$why"
}
for source in "UUID=$U1" "UUID=\"${U1^^}\"" "/dev/disk/by-uuid/$U1" "LABEL=x" "PARTUUID=abcd-01" "/dev/disk/by-partuuid/abcd-01" "$SANDBOX/dev/sda2"; do
    [[ $source == LABEL=x ]] && { tab unknown "root LABEL=x /etc/key"; continue; }
    tab "with the key file /etc/key, so a clone would not start. Set the key to none" "root $source /etc/key luks"
done
tab ok "root UUID=$U1"
tab ok "root UUID=$U1 -"
tab ok "root UUID=$U1 cryptkey luks,keyscript=decrypt_keyctl"
tab "(fixate-volume-key= in /etc/crypttab), so a clone would not start. Remove that option" "root UUID=$U1 none luks,fixate-volume-key=abc"
tab "only with one key slot (key-slot= or keyslot= in /etc/crypttab), but a clone has its passphrase in slot 0 and would not start. Remove that option" "root UUID=$U1 none luks,key-slot=1,discard"
tab "only with one key slot" "root UUID=$U1 none keyslot=2"
tab ok "root UUID=$U1 none luks,keyslot=0,discard"
tab ok "root UUID=$U1 none luks,key-slot=0"
tab "with a script (keyscript= in /etc/crypttab), so a clone would not start. Remove that option" "root UUID=$U1 none luks,keyscript=/lib/x,discard"
tab "with a script" "root UUID=$U1 cryptkey luks,keyscript=/x/not_decrypt_keyctl"
tab ok "root UUID=$U1 cryptkey luks,keyscript=/lib/cryptsetup/scripts/decrypt_keyctl,discard"
tab unknown "data UUID=$U2 /etc/key luks"
tab unknown "#root UUID=$U1 /etc/key luks"
clean; luks sda2 one ext4 "$TAB1"; mkdir -p "$SANDBOX/roots/x"; mv "$SANDBOX/roots/fogluks-sda2/etc/crypttab" "$SANDBOX/roots/x/"; ln -s "$SANDBOX/roots/x/crypttab" "$SANDBOX/roots/fogluks-sda2/etc/crypttab"
capture "" "${KEY1[@]}"
grep -qx "CRYPTTAB unknown" "$SANDBOX/images/d1p2.lvm" || add "FOS followed the link"
note "a symlink is not followed" "$why"
clean; luks sda2 one ext4 "$TAB1"; mv "$SANDBOX/roots/fogluks-sda2/etc" "$SANDBOX/roots/x"; ln -s "$SANDBOX/roots/x" "$SANDBOX/roots/fogluks-sda2/etc"
capture "" "${KEY1[@]}"
grep -qx "CRYPTTAB unknown" "$SANDBOX/images/d1p2.lvm" || add "FOS followed the link"
note "a symlink as /etc is not followed" "$why"
clean; luks sda2 one ext4 "root UUID=$U1 /key"; MOUNT_FAIL="$SANDBOX/mapper/fogluks-sda2"
capture "" "${KEY1[@]}"
stored "$NEW"
grep -qx "CRYPTTAB unknown" "$SANDBOX/images/d1p2.lvm" || add "no unknown"
note "a file system that does not mount: goes on, unknown" "$why"
clean; IMGTYPE=mpa DISKS="sda sdb"; luks sda2 one ext4 "$TAB1"$'\n'"data UUID=$U2 /etc/data.key"; luks sdb1 two ext4
capture "" "$ASK" "$SECRET\n" "$ASK" "$OTHER\n"
stopped "Linux opens $SANDBOX/dev/sdb1 with the key file /etc/data.key, so a clone would not start."
[[ $OUT != *"FOS stores the files of"* && $OUT != *"(NFS)"* ]] || add "it says that FOS stores the files"
note "a crypttab on one disk that has the key file of the other" "$why"

echo "=== Keys at the wrong time"
# capture looks for the marker on the screen, and at the modes of the terminal
EARLY='qzMARKqz early\n'
early='echo() { builtin echo "$@"; [[ $* != *"Type the passphrase to store"* ]] || sleep 0.5; }'
clean; luks sda2 one ext4 "$TAB1"; SLOW=1
capture "$early" "Type the passphrase" "$EARLY" "$ASK" "wrong\n" "CHECKING" "$EARLY" "$ASK" "$SECRET\n" "CHECKING" "$EARLY"
stored "$NEW"
note "before the first prompt, and while FOS checks the passphrase" "$why"
clean; DISKS="sda sdb" IMGTYPE=mpa; luks sda2 one ext4 "$TAB1"$'\n'"data UUID=$U2 none"; luks sdb1 two ext4; SLOW=1
capture "" "$ASK" "$SECRET\n" "CHECKING" "$EARLY" "CHECKING" "$EARLY" "$ASK" "$OTHER\n" "CHECKING" "$EARLY"
[[ $RC -eq 0 && $FILES == *"d1p2.luks.img"*"d2p1.luks.img"* ]] || add "exit $RC, $FILES"
[[ $(grep -c '^<wait 5000000>$' <<< "$OUT") -eq 1 ]] || add "waits: $(grep '^<wait' <<< "$OUT" | tr '\n' ' ')"
grep -A3 'without encryption (NFS)' <<< "$OUT" | tail -3 | grep -q '^<wait 5000000>$' || add "no wait after the last line"
note "also between two partitions. One wait, after the last line" "$why"
clean; luks sda2 one ext4; T1=0.3 SLOW=1
capture "" "<wait 5000000" "$EARLY"
raw "nobody typed its passphrase."
note "somebody comes too late, and types during the wait" "$why"
clean; luks sda2 one ext4; T1=0.3 SLOW=1
capture "" "<wait 5000000" 'qzMARKqz early' 0.1 '\x03'
[[ $RC -eq 130 && -z $FILES && $CALLS != *TABLE* ]] || add "exit $RC, stored $FILES"
note "Ctrl-C during the wait" "$why"
clean; luks sda2 one ext4; SLOW=1
capture "" "$ASK" "$SECRET\n" "CHECKING" 'qzMARKqz early' 0.1 '\x03'
[[ $RC -eq 130 && -z $FILES && $CALLS != *TABLE* ]] || add "exit $RC, stored $FILES"
note "Ctrl-C while FOS checks the passphrase" "$why"
clean; luks sda2 one ext4; SLOW=1 OPEN_FAIL=1
capture "" "$ASK" "$SECRET\n" "CHECKING" "$EARLY"
stopped "FOS could not open the encrypted partition"
[[ $OUT != *"<wait 5000000"* ]] || add "it waits"
note "a stop while keys come" "$why"
clean; luks sda2 one ext4; SLOW=1 OPEN_FAIL=1
capture "isdebug=yes" "Press [Enter]" "\n" "$ASK" "$SECRET\n" "CHECKING" "$EARLY" "Press [Enter]" "shown again\n"
[[ $RC -eq 1 && $OUT == *"Press [Enter]"*"shown again"* ]] || add "exit $RC, no echo at the pause"
note "a debug task: the echo is on at the pause of the error" "$why"
clean; luks sda2 one ext4; SLOW=1 OPEN_FAIL=1
capture "isdebug=yes; trap 'echo \"<read: \$REPLY>\"' EXIT" "Press [Enter]" "\n" "$ASK" "$SECRET\n" "CHECKING" "$EARLY" "Press [Enter]" "\n"
[[ $RC -eq 1 && $OUT == *"<read: >"* ]] || add "exit $RC, the pause read: $(grep '^<read' <<< "$OUT")"
note "   and the pause does not read the keys of before" "$why"
clean; luks sda2 luks1 ext4
capture ""
[[ $(grep -c '^<wait 5000000>$' <<< "$OUT") -eq 1 ]] || add "waits: $(grep '^<wait' <<< "$OUT" | tr '\n' ' ')"
note "only a raw copy: the same wait" "$why"
for lock in luksPass luksKey; do
    for box in luks1 cbc; do
        clean; luks sda2 $box ext4; SLOW=1
        capture "readonly $lock=1" "<wait 5000000" "$EARLY"
        [[ $RC -eq 0 && $FILES == "d1p1.img d1p2.img " && $OUT != *"locks the name"* && $OUT != *"readonly variable"* ]] || add "exit $RC, stored $FILES"
        note "a raw copy without a question goes on with a locked name ($box, $lock)" "$why"
    done
done
clean; luks sda2 one ext4
capture "readonly luksPass=1"
stopped "A kernel argument locks the name luksPass"
note "with a question, a locked name stops the capture" "$why"
clean
capture ""
[[ $RC -eq 0 && $OUT != *"<wait 5000000"* ]] || add "exit $RC, or it waits"
note "no LUKS partition: no wait" "$why"

echo "=== 5. The partition is only read"
clean; luks sda2 damaged ext4 "$TAB1"
capture "" "${KEY1[@]}"
stored "$NEW"
note "a damaged second header stays as it is" "$why"
clean; luks sda2 damaged dirty
capture "" "${KEY1[@]}"
stopped "was not shut down cleanly"
note "also after an error" "$why"
cp "$M/damaged" "$SANDBOX/control"
"$REALCRYPT" luksDump "$SANDBOX/control" >/dev/null 2>&1
cmp -s "$SANDBOX/control" "$M/damaged" && add "it did not change"
note "control: without --disable-locks, luksDump repairs it" "$why"

echo "=== The order in fog.upload"
clean
order=$(grep -nE '^(closeStaleLuks|findHDDInfo|beginUpload|forgetLuksPass|completeTasking)$' "$OVERLAY/bin/fog.upload" | cut -d: -f2 | tr '\n' ' ')
[[ $order == "closeStaleLuks findHDDInfo beginUpload forgetLuksPass completeTasking " ]] || add "$order"
note "a stale mapping is closed first, and the passphrase is gone before the end" "$why"
clean; touch "$SANDBOX/mapper/fogluks-sda9"
capture "closeStaleLuks"
grep -q "^cryptsetup close --disable-locks fogluks-sda9$" <<< "$ARGS" || add "not closed: $ARGS"
note "closeStaleLuks closes it" "$why"

finish
