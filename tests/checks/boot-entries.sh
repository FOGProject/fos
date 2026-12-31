#!/bin/bash
#
# Assertion harness for the UEFI boot entry cleanup (fogproject#3567, ADR-0026).
#
#   tests/checks/boot-entries.sh   # run all cases, exit non-zero on any failure
#
# What it proves: which entries FOS removes after a deploy, with which reason,
# and that it removes nothing without proof from the disk. A wrong removal is a
# computer that does not start, so most cases here are about entries that stay.
#
# Mechanism: each case runs the end of the shipped fog.download (from
# findHDDInfo on) with the shipped completeTasking() and reportToServer(), in a
# sandbox copy with the paths rewritten. So the order of the snapshot, the first
# write, the cleanup and the completion post is the real one. Doubles on PATH
# stand in for the disk and the firmware:
#
#   sfdisk    prints disks/<name>.<phase>.json, or disks/<name>.<phase>.err and
#             exits 1. The phase is "before" until the deploy writes the disk.
#   lsblk     prints lsblk.json.
#   mount     copies fs/<name>/ into the mount point.
#   dd        to efivars replaces the whole file, as SetVariable does.
#   od, dd    can run a hook, which changes a variable in the middle of the run.
#   fog.curl  keeps the report.
#
# The sections run side by side, each in its own sandbox.
#
# fixtures/boot-entries/entries.txt holds one "<number> <hex>" per line, each a
# whole efivarfs file. efibootmgr -v 18 decodes each one, except 000A, which is
# truncated on purpose.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
FIXTURE="$HERE/fixtures/boot-entries/entries.txt"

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

if [[ ! -f $REPO_LIB/bootentry-funcs.sh ]]; then
    echo "FAIL: bootentry-funcs.sh is missing"
    exit 1
fi
command -v jq >/dev/null || { echo "FAIL: jq is missing"; exit 1; }

REAL_DD=$(command -v dd) REAL_OD=$(command -v od) REAL_LS=$(command -v ls)
REAL_STAT=$(command -v stat)
REAL_RM=$(command -v rm) REAL_CAT=$(command -v cat)
export REAL_DD REAL_OD REAL_LS REAL_RM REAL_CAT REAL_STAT

export GUID=8be4df61-93ca-11d2-aa0d-00e098032b8c
OLD=6f1d2c3a-5b7e-4a18-9c42-d0e1f2a3b4c5
NEW=b5a3e0d1-8c24-4f6b-a7d9-1e2f3a4b5c6d
OTHER=e7c9a1b3-2d4f-4e60-8a1c-5b6d7e8f9a0b
ROOT=0b1c2d3e-4f50-4612-9384-a5b6c7d8e9f0

# ---- the sandbox ------------------------------------------------------------

double() {
    { echo '#!/bin/bash'; cat; } > "$S/bin/$1"
    chmod +x "$S/bin/$1"
}
# Makes the sandbox of one section, in the subshell of that section.
sandbox() {
    local lib=""
    S="$(mktemp -d)" || exit 1
    trap 'rm -rf "${S:?}"' EXIT
    VARS="$S/sys/firmware/efi/efivars"
    export S VARS
    mkdir -p "$S/lib" "$S/bin"
    # /tmp/ first: $S is itself under /tmp, so a later rule would be rewritten.
    for lib in "$REPO_LIB"/*.sh; do
        sed -e "s#/tmp/#$S/tmp/#g" \
            -e "s#/usr/share/fog/lib/#$S/lib/#g" \
            -e "s#/sys/firmware/efi#$S/sys/firmware/efi#g" \
            -e "s#/proc/mounts#$S/mounts#g" \
            -e "s#/proc/cmdline#$S/cmdline#g" \
            -e "s#/images/postdownloadscripts/#$S/postdownload/#g" \
            -e "s#\. /bin/fog\.imgcomplete#. $S/fog.imgcomplete#g" \
            "$lib" > "$S/lib/${lib##*/}"
    done
    awk '/^findHDDInfo$/ { on = 1 } on' "$OVERLAY/bin/fog.download" \
        | sed "s#/usr/share/fog/lib/#$S/lib/#g" > "$S/download.sh"
    echo 'echo COMPLETE >> "$S/calls"' > "$S/fog.imgcomplete"

    double flock <<'EOF'
echo "FLOCK $*" >> "$S/calls"
[[ $1 == -w && $FLOCK_BUSY == "$(<"$S/phase")" ]] && exit 1
[[ $1 == -w ]] && shift 2
shift
exec "$@"
EOF
    double sfdisk <<'EOF'
phase=$(<"$S/phase")
echo "SFDISK $phase $*" >> "$S/calls"
[[ $1 == -J ]] || exit 1
f="$S/disks/${2##*/}.$phase"
[[ -f $f.warn ]] && "$REAL_CAT" "$f.warn" >&2
[[ -f $f.json ]] && exec "$REAL_CAT" "$f.json"
# The message is translated. FOS compares the English one.
[[ $LC_ALL == C && -f $f.err ]] && "$REAL_CAT" "$f.err" >&2 || echo "sfdisk: kaputt" >&2
exit 1
EOF
    double lsblk <<'EOF'
case "$1 $2" in
    "-Jlpo KNAME,TYPE,PKNAME,PARTUUID"|"-Jblpo KNAME,TYPE,PKNAME,PARTUUID,SIZE,RM") ;;
    *) exit 0 ;;
esac
[[ -z $LSBLK_FAIL ]] || exit 1
exec "$REAL_CAT" "$S/lsblk.json"
EOF
    double udevadm <<'EOF'
echo "UDEVADM $*" >> "$S/calls"
exit 1
EOF
    double blockdev <<'EOF'
echo "BLOCKDEV $*" >> "$S/calls"
[[ -z $REREAD_FAIL ]]
EOF
    double timeout <<'EOF'
echo "TIMEOUT $1 $2" >> "$S/calls"
[[ -z $READ_SLOW ]] || exit 124
shift
exec "$@"
EOF
    # A full /tmp: the payload file is shorter than its value.
    double stat <<'EOF'
[[ -n $TMP_FULL && ${*: -1} == */.be-payload ]] && { echo 3; exit 0; }
exec "$REAL_STAT" "$@"
EOF
    double mount <<'EOF'
echo "MOUNT $*" >> "$S/calls"
dev=${*: -2:1} dir=${*: -1}
[[ $1 == -t && $2 == vfat && $3 == -o && $4 == ro ]] || exit 32
[[ -d $S/fs/${dev##*/} && " $MOUNT_FAIL " != *" ${dev##*/} "* && ! -e $S/mounted ]] || exit 32
cp -a "$S/fs/${dev##*/}/." "$dir/"
echo "$dev" > "$S/mounted"
EOF
    double umount <<'EOF'
echo "UMOUNT $*" >> "$S/calls"
[[ -e $S/mounted && $1 == "$S/tmp/"* ]] || exit 1
find "$1" -mindepth 1 -delete
"$REAL_RM" -f "$S/mounted"
[[ -z $HOOK_UMOUNT ]] || . "$S/hook"
EOF
    double ls <<'EOF'
[[ -z $LS_FAIL ]] || exit 2
if [[ -n $LS_HIDE ]]; then
    "$REAL_LS" "$@" | grep -vx "$LS_HIDE"
    exit 0
fi
exec "$REAL_LS" "$@"
EOF
    double cat <<'EOF'
[[ $1 == /dev/* ]] || exec "$REAL_CAT" "$@"
echo "CAT $1 mounted=$("$REAL_CAT" "$S/mounted" 2>/dev/null)" >> "$S/calls"
[[ -z $CAT_FAIL ]]
EOF
    # efivarfs does not seek, and FOS reads each variable whole.
    double od <<'EOF'
var=${*: -1}
[[ $var == "$VARS"/* && " $* " == *" -j"* ]] && exit 1
"$REAL_OD" "$@"
rc=$?
if [[ $var == "$VARS"/* && -n $HOOK_READ ]]; then
    var=${var##*/} var=${var%%-*}
    echo x >> "$S/reads.$var"
    [[ "$var $(wc -l < "$S/reads.$var")" == "$HOOK_READ" ]] && . "$S/hook"
fi
exit $rc
EOF
    double dd <<'EOF'
in="" out="" bs=""
for a in "$@"; do
    case $a in if=*) in=${a#if=} ;; of=*) out=${a#of=} ;; bs=*) bs=${a#bs=} ;; esac
done
if [[ $in == /dev/* ]]; then
    echo "DDREAD $in" >> "$S/calls"
    [[ -z $DISK_DEAD ]]
    exit
fi
[[ $out == "$VARS"/* ]] || exec "$REAL_DD" "$@"
echo "WRITE $("$REAL_OD" -An -tx1 -v "$in" | tr -d ' \n')" >> "$S/calls"
# One write() of the whole value, or efivarfs refuses it.
[[ $bs == "$(stat -c %s "$in")" && " $* " == *" count=1 "* && " $* " == *" iflag=fullblock "* ]] || exit 1
n=$(grep -c ^WRITE "$S/calls")
case $DD_MODE:$n in
    refuse:*) exit 1 ;;
    ignore:*) exit 0 ;;
    trunc:*|trunc1:1) head -c 6 "$in" > "$out" ;;
    gone1:1) "$REAL_RM" -f "$out" ;;
    *) "$REAL_CAT" "$in" > "$out" ;;
esac
[[ -n $HOOK_WRITE ]] && . "$S/hook"
exit 0
EOF
    double rm <<'EOF'
for a in "$@"; do
    [[ $a == "$VARS"/* ]] || continue
    a=${a##*/}
    echo "RM ${a%%-*}" >> "$S/calls"
    [[ ${a%%-*} == "$RM_REFUSE" ]] && exit 1
done
exec "$REAL_RM" "$@"
EOF
    double fog.curl <<'EOF'
echo "REPORT" >> "$S/calls"
for a in "$@"; do
    case $a in
        text=*) printf '%s\n' "${a#text=}" >> "$S/report" ;;
        type=*|taskid=*) echo "$a" >> "$S/report.fields" ;;
        # The token comes on stdin, never as an argument.
        fogtoken@-) echo "fogtoken=$(cat)" >> "$S/report.fields" ;;
    esac
done
EOF
    # What the lifted code calls and this check does not test. Each one that
    # writes a disk moves the phase on.
    cat > "$S/doubles.sh" <<'EOF'
say() { echo "$*" >> "$S/calls"; }
findHDDInfo() { :; }
checkImageDisks() { :; }
verifyImageDisks() { say SAMEDISKS; }
diskHealthCheck() { :; }
verifySelectedDisk() { say VERIFY; }
mcConnectFirst() { say MCJOIN; }
preparePartitions() { say PREPARE; [[ $imgType == dd ]] || echo after > "$S/phase"; [[ -z $DEPLOY_FAILS ]] || handleError "no table"; }
putDataBack() { say RESTORE; echo after > "$S/phase"; restoredParts=/dev/sda9; }
restoreHybridMBROnly() { :; }
contentCleanup() { :; }
killStatusReporter() { :; }
removeFosSecrets() { :; }
fosScriptsFromServer() { return 1; }
getPartitions() { parts=/dev/sda9; }
fsTypeSetting() { fstype=ntfs; }
changeHostname() { say HOSTNAME; }
handleError() { say "HANDLEERROR $1"; exit 1; }
handleWarning() { say "HANDLEWARNING $1"; }
runPartprobe() { say PARTPROBE; }
EOF
}

# ---- fixtures ---------------------------------------------------------------

# Prints a GPT table in the shape of sfdisk -J (util-linux 2.41).
# $1 is the disk, the rest are "<partition>=<id>"
gpt() {
    local disk="$1" sep="" p=""
    shift
    printf '{\n   "partitiontable": {\n      "label": "gpt",\n      "id": "11111111-2222-4333-8444-555555555555",\n      "device": "/dev/%s",\n      "unit": "sectors",\n      "firstlba": 34,\n      "lastlba": 131038,\n      "sectorsize": 512,\n      "partitions": [' "$disk"
    for p in "$@"; do
        printf '%s\n         {\n            "node": "/dev/%s",\n            "start": 2048,\n            "size": 40960,\n            "type": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",\n            "uuid": "%s",\n            "name": "EFI, system"\n         }' "$sep" "${p%%=*}" "$(tr a-f A-F <<< "${p#*=}")"
        sep=","
    done
    printf '\n      ]\n   }\n}\n'
}
# $1 is the disk, $2 the type of its partition
dos() {
    printf '{\n   "partitiontable": {\n      "label": "dos",\n      "id": "0x59722513",\n      "device": "/dev/%s",\n      "unit": "sectors",\n      "sectorsize": 512,\n      "partitions": [\n         {\n            "node": "/dev/%s1",\n            "start": 2048,\n            "size": 129024,\n            "type": "%s"\n         }\n      ]\n   }\n}\n' "$1" "$1" "$2"
}
# $1 is before or after, $2 the disk, the rest as for gpt
table() { local phase="$1"; shift; gpt "$@" > "$S/disks/$1.$phase.json"; }
# $1 is before or after, $2 the disk, $3 the message of sfdisk
notable() {
    rm -f "$S/disks/$2.$1.json"
    echo "sfdisk: /dev/$2: $3" > "$S/disks/$2.$1.err"
}
NOTABLE='does not contain a recognized partition table'
IOERROR='cannot open: Input/output error'
# The rows of lsblk on stdin, "<kname> <type> <pkname> <partuuid>", - for null.
# A size in bytes and "removable" can follow.
devices() {
    jq -Rn '{blockdevices: [inputs | split(" ") | map(if . == "-" then null else . end)
        | {kname: .[0], type: .[1], pkname: .[2], partuuid: .[3],
            size: (.[4] // "67108864" | tonumber), rm: (.[5] == "removable")}]}' > "$S/lsblk.json"
}
# Adds a PCI device. $1 is the address, $2 the class, $3 the driver, if any
pci() {
    local bus="$S/sys/bus/pci"
    mkdir -p "$bus/devices/$1"
    echo "$2" > "$bus/devices/$1/class"
    [[ -n ${3-} ]] || return 0
    mkdir -p "$bus/drivers/$3"
    ln -s "../../drivers/$3" "$bus/devices/$1/driver"
    ln -s "../../devices/$1" "$bus/drivers/$3/$1"
}
# Sets the entries of a case. $@ are the numbers, all of them by default.
entries() {
    local num="" hex=""
    all=()
    rm -f "$VARS"/Boot[0-9A-F]*
    while read -r num hex; do
        [[ $# -eq 0 || " $* " == *" $num "* ]] || continue
        setvar "Boot$num" "$hex"
        all+=("$num")
    done < "$FIXTURE"
    order "${all[@]}"
}
# $1 is the variable, $2 its bytes as hex
setvar() { printf '%b' "$(sed 's/../\\x&/g' <<< "$2")" > "$VARS/$1-$GUID"; }
order() {
    local num="" hex=07000000
    for num in "$@"; do hex+="${num:2:2}${num:0:2}"; done
    setvar BootOrder "$hex"
}
file() { mkdir -p "$S/fs/$1/$(dirname "$2")"; : > "$S/fs/$1/$2"; }
hex() { "$REAL_OD" -An -tx1 -v "$VARS/$1-$GUID" 2>/dev/null | tr -d ' \n'; }

# The main case: a Windows image over a Linux install, 17 entries.
fresh() {
    rm -rf "${S:?}/sys" "${S:?}/disks" "${S:?}/fs" "${S:?}/tmp" "${S:?}/postdownload"
    mkdir -p "$VARS" "$S/disks" "$S/fs" "$S/tmp"
    echo "efivarfs $VARS efivarfs rw 0 0" > "$S/mounts"
    entries "$@"
    setvar BootCurrent 060000000200
    table before sda sda1=$OLD sda2=$ROOT
    table after sda sda1=$NEW sda2=$ROOT
    devices <<< "/dev/sda disk - -
/dev/sda1 part /dev/sda $NEW
/dev/sda2 part /dev/sda $ROOT
/dev/sdb disk - -
/dev/sdb1 part /dev/sdb $OTHER"
    file sda1 EFI/Microsoft/Boot/bootmgfw.efi
    file sda1 EFI/Boot/bootx64.efi
}
# Two target disks. After the deploy, both have the same ID.
two_disks() {
    fresh "$@"
    table before sdc sdc1=$ROOT
    table after sdc sdc1=$NEW
    mkdir -p "$S/fs/sdc1"
}
mpa=(imgType=mpa 'disks=/dev/sda /dev/sdc')
# Runs the deploy. $@ are name=value settings for the shell of fog.download.
# cleanbootentries comes on the kernel line, as from the server.
CMDLINE='cleanbootentries=1'
deploy() {
    rm -f "$S/calls" "$S/report" "$S/report.fields" "$S/out" "$S"/reads.* "$S/mounted"
    : > "$S/calls"
    : > "$S/report"
    echo before > "$S/phase"
    echo "loglevel=3 web=http://fog.example/fog/ type=down $CMDLINE" > "$S/cmdline"
    (
        # A loop that never ends is a failed case, not a test that hangs.
        ulimit -t 30
        ulimit -f 20480
        PATH="$S/bin:$PATH"
        export SYSFS_ROOT="$S/sys"
        . "$S/lib/funcs.sh"
        . "$S/doubles.sh"
        hd=/dev/sda disks=/dev/sda imgType=n imgPartitionType=all osClass=linux
        mc=no nombr="" isdebug="" contentDeploy=0 imagePath=/images/x mac=00:11:22:33:44:55
        for setting in "$@"; do
            declare "$setting"
        done
        . "$S/download.sh"
        echo END >> "$S/calls"
    ) > "$S/out" 2>&1 </dev/null
}
# The line for one entry.
line() { grep "Boot$1\( (\|: \)" "$S/out"; }
# The numbers whose variable is gone.
gone() {
    local num="" out=""
    for num in "${all[@]}"; do [[ -e $VARS/Boot$num-$GUID ]] || out+=" $num"; done
    echo "${out# }"
}
bootorder() {
    local h="" out="" i=0
    h=$(hex BootOrder)
    for ((i = 8; i < ${#h}; i += 4)); do out+=",${h:i+2:2}${h:i:2}"; done
    tr a-f A-F <<< "${out#,}"
}
calls() { grep -c "$1" "$S/calls"; }
last() { tail -1 "$S/out"; }
events() { grep -v '^FLOCK\|^TIMEOUT\|^CAT\|^U*MOUNT' "$S/calls" | tr '\n' ' ' | sed 's/ $//'; }
# "0|" when nothing was touched: no write, no delete, no entry gone.
touched() { echo "$(calls '^WRITE\|^RM')|$(gone)"; }

never="its partition was not on this disk before the deploy"
unreadBefore="FOS could not read the disk before the deploy"
others="FOS cannot read the partitions of another disk"
remain="no other entry would remain in the boot order"
cannot="   Kept Boot0003 (Fedora): FOS cannot read its partition"

# ---- the main case ----------------------------------------------------------

t_main() {
    local num="" changed=""
    local -A was=()
    check "the end of fog.download was lifted" \
        "$(grep -c '^verifySelectedDisk$\|^completeTasking$' "$S/download.sh")" 2
    fresh
    check "17 fixtures" "${#all[@]}" 17
    for num in "${all[@]}"; do was[$num]=$(hex "Boot$num"); done
    deploy
    check "main: the console output" "$(<"$S/out")" ' * Checking the UEFI boot entries
   Kept Boot0000 (Windows Boot Manager): its boot file is on the disk
   Removed Boot0001 (ubuntu): its partition is gone from the disk
   Kept Boot0002 (UEFI PXEv4 (MAC:025E10A0B0C0)): it does not start from a disk partition
   Removed Boot0003 (Fedora): its boot file \EFI\fedora\shimx64.efi is not on the disk
   Kept Boot0005 (UEFI: USB stick): it starts from a USB or network device
   Kept Boot0006 (UEFI Shell): it does not start from a disk partition
   Kept Boot0007 (opensuse-secureboot): its partition is on another disk
   Kept Boot0008 (Old disk): its partition has no GPT ID
   Kept Boot0009 (Two disks): its device path has a form that FOS does not check
   Kept Boot000A: FOS cannot read it
   Kept Boot000B (ubuntu): it is turned off
   Kept Boot000C (Diagnostics): it is a firmware entry
   Kept Boot000D (UEFI Hard Drive): it names no boot file
   Removed Boot000E (debian): its partition is gone from the disk
   Kept Boot000F (rocky): its partition was not on this disk before the deploy
   Kept Boot0010 (UEFI HTTPv4 (MAC:025E10A0B0C0)): it does not start from a disk partition
   Kept Boot0011 (File only): it does not start from a disk partition
 * UEFI boot entries: 3 removed, 14 kept'
    check "main: exactly three variables are gone" "$(gone)" "0001 0003 000E"
    for num in "${all[@]}"; do
        [[ -e $VARS/Boot$num-$GUID && $(hex "Boot$num") != "${was[$num]}" ]] && changed+=" $num"
    done
    check "main: the other variables are unchanged" "$changed" ""
    check "main: BootOrder keeps the order of the rest" "$(bootorder)" \
        "0000,0002,0005,0006,0007,0008,0009,000A,000B,000C,000D,000F,0010,0011"
    check "main: BootOrder keeps its attributes" "$(hex BootOrder | cut -c1-8)" 07000000
    check "main: snapshot, write, one BootOrder write, deletes, report, completion" "$(events)" \
        "VERIFY SFDISK before -J /dev/sda PREPARE RESTORE SFDISK after -J /dev/sda WRITE 0700000000000200050006000700080009000a000b000c000d000f0010001100 RM Boot0001 RM Boot0003 RM Boot000E REPORT COMPLETE END"
    check "main: the report holds the console lines" "$(<"$S/report")" \
        "UEFI boot entries after the deploy:
$(<"$S/out")"
    check "main: the report is a warning" "$(<"$S/report.fields")" "type=warning"
    check "main: one full read, with the partition mounted" "$(grep '^CAT' "$S/calls")" \
        "CAT /dev/sda1 mounted=/dev/sda1"
    check "main: a fresh mount before the full read" \
        "$(grep '^U*MOUNT\|^CAT' "$S/calls" | cut -d' ' -f1 | tr '\n' ' ')" "MOUNT UMOUNT MOUNT CAT UMOUNT "
    check "main: each table is read under flock" "$(calls '^FLOCK\|TIMEOUT -w 30 /dev/sda sfdisk ')" 2
    check "main: the full read has a time limit" "$(grep '^TIMEOUT' "$S/calls")" "TIMEOUT 60 cat"
    check "the library calls no handleError and no handleWarning" \
        "$(grep -v '^ *#' "$REPO_LIB/bootentry-funcs.sh" | grep -c 'handleError\|handleWarning')" 0
}

# ---- when it runs -----------------------------------------------------------

t_callers() {
    local value="" t="" h="" p=""
    for value in '' cleanbootentries= cleanbootentries=0 cleanbootentries=yes cleanbootentries=01 cleanbootentries=true; do
        fresh
        CMDLINE="$value" deploy
        check "'$value': no command, no output" "$(events)|$(<"$S/out")" "VERIFY PREPARE RESTORE COMPLETE END|"
    done

    for t in n mps dd; do
        fresh
        deploy imgType=$t mc=yes
        check "$t, multicast: the snapshot is before the join and the first write" \
            "$(events | sed 's/ RESTORE.*//')" "VERIFY SFDISK before -J /dev/sda MCJOIN PREPARE"
        check "$t, multicast: three entries go" "$(gone)" "0001 0003 000E"
        fresh
        deploy imgType=$t
        check "$t, unicast: the snapshot is before the first write" \
            "$(events | sed 's/ RESTORE.*//')" "VERIFY SFDISK before -J /dev/sda PREPARE"
        check "$t, unicast: three entries go" "$(gone)" "0001 0003 000E"
    done
    check "dd: the kernel reads the new table first" "$(events | sed 's/.*RESTORE //; s/ WRITE.*//')" \
        "UDEVADM settle BLOCKDEV --rereadpt /dev/sda SFDISK after -J /dev/sda"
    # 0003 names the partition that is there. Its file is missing only in the
    # area that the kernel still has from the old table.
    fresh
    REREAD_FAIL=1 deploy imgType=dd
    check "dd: the kernel keeps the old table, so a missing file is no proof" "$(line 0003)|$(gone)" \
        "   Kept Boot0003 (Fedora): FOS cannot read its partition|0001 000E"
    fresh
    table before sdc sdc1=$OLD
    table after sdc sdc1=$NEW
    table before sda sda1=$ROOT
    table after sda sda1=$ROOT
    file sdc1 EFI/Microsoft/Boot/bootmgfw.efi
    devices <<< "/dev/sda1 part /dev/sda $ROOT
/dev/sdc1 part /dev/sdc $NEW
/dev/sdb1 part /dev/sdb $OTHER"
    deploy "${mpa[@]}" mc=yes
    check "mpa, multicast: each disk is in the snapshot, before the join" "$(events | sed 's/ RESTORE.*//')" \
        "VERIFY SFDISK before -J /dev/sda SFDISK before -J /dev/sdc MCJOIN SAMEDISKS PREPARE"
    check "mpa, multicast: the second disk counts" "$(gone)" "0001 0003 000E"
    # The entries are back, on the same disks.
    entries
    deploy "${mpa[@]}"
    check "mpa, unicast: each disk is in the snapshot, before the first write" "$(events | sed 's/ RESTORE.*//')" \
        "VERIFY SFDISK before -J /dev/sda SFDISK before -J /dev/sdc SAMEDISKS PREPARE"
    check "mpa, unicast: the second disk counts" "$(gone)" "0001 0003 000E"

    fresh
    deploy osClass=winmodern
    check "the cleanup is after the hostname change" "$(events | sed 's/.*RESTORE //; s/ SFDISK.*//')" HOSTNAME
    fresh
    deploy DEPLOY_FAILS=1
    check "a deploy that fails removes nothing" "$(touched)|$(events)" \
        "0||VERIFY SFDISK before -J /dev/sda PREPARE HANDLEERROR no table"

    for h in hostless=1 capone=1; do
        fresh
        CMDLINE="cleanbootentries=1 $h fogtoken=abc" deploy
        check "$h with a token: one cleanup, before the completion post" \
            "$(gone)|$(events | sed 's/.*RM Boot000E //')|$(tr '\n' ' ' < "$S/report.fields")" \
            "0001 0003 000E|REPORT COMPLETE|type=warning fogtoken=abc "
    done
    # The new bash of the cleanup gets the task ID too (fogproject#4576).
    fresh
    CMDLINE="cleanbootentries=1" deploy fogtaskid=41
    check "the report of the cleanup names its task" "$(tr '\n' ' ' < "$S/report.fields")" "type=warning taskid=41 "
    fresh
    CMDLINE="cleanbootentries=1" deploy fogtaskid=41 isdebug=yes
    check "the report of the cleanup names no task in a debug task" "$(tr '\n' ' ' < "$S/report.fields")" "type=warning "

    # A post-download script runs in the same shell and can leave anything there.
    fresh
    mkdir -p "$S/postdownload"
    cat > "$S/postdownload/fog.postdownload" <<'EOF'
echo SCRIPT >> "$S/calls"
mkdir -p "$S/fs/sda1/EFI/fedora"
: > "$S/fs/sda1/EFI/fedora/shimx64.efi"
set -efC
shopt -s nocasematch nullglob
IFS=:
EOF
    deploy
    check "a boot file that a post-download script adds counts, and its shell options do not" \
        "$(gone)|$(calls SCRIPT)|$(calls COMPLETE)" "0001 000E|1|1"

    # Every local variable of the library readonly, and functions with the names
    # of its tools and of its own.
    grep '^ *local ' "$REPO_LIB/bootentry-funcs.sh" | grep -oE '\b[A-Za-z]+=' | tr -d = | sort -u > "$S/names"
    check "the names of the library" \
        "$(grep -cx 'name\|node\|char\|id\|kind\|parent\|pos\|hex\|payload\|beHexOf' "$S/names")" 10
    fresh
    mkdir -p "$S/postdownload"
    cat > "$S/postdownload/fog.postdownload" <<'EOF'
echo SCRIPT >> "$S/calls"
while read -r scriptVar; do readonly "$scriptVar=probe"; done < "$S/names"
ls() { :; }
mount() { :; }
od() { :; }
beJudge() { return 0; }
export -f ls mount od beJudge
EOF
    deploy
    check "readonly variables and functions of a post-download script change no decision" \
        "$(gone)|$(calls SCRIPT)|$(calls COMPLETE)|$(last)" "0001 0003 000E|1|1| * UEFI boot entries: 3 removed, 14 kept"
    fresh
    mkdir -p "$S/postdownload"
    file sda1 EFI/fedora/shimx64.efi
    devices <<< "/dev/sda1 part /dev/sda $NEW
/dev/sdb1 part /dev/sdb $OLD"
    echo 'while read -r scriptVar; do readonly "$scriptVar=probe"; done < "$S/names"' > "$S/postdownload/fog.postdownload"
    deploy
    check "readonly variables of a post-download script are no proof" \
        "$(touched)|$(calls COMPLETE)|$(last)" "0||1| * UEFI boot entries: 0 removed, 17 kept"

    fresh
    rm -rf "${S:?}/sys/firmware"
    deploy
    check "BIOS start: its line, no report" "$(<"$S/out")|$(calls REPORT)" \
        " * UEFI boot entries: not checked. This computer did not start in UEFI mode|0"
    for p in imgPartitionType=mbr imgPartitionType=2 nombr=1; do
        fresh
        deploy $p
        check "$p: its line, no report" "$(last)|$(touched)|$(calls REPORT)" \
            " * UEFI boot entries: not checked. This deploy did not write the whole image|0||0"
    done
    fresh
    : > "$S/mounts"
    deploy
    check "no efivarfs: its line, and a report" "$(<"$S/out")|$(touched)|$(calls REPORT)" \
        " * UEFI boot entries: not checked. FOS cannot read the firmware variables|0||1"
    # The last one: it changes the lifted script.
    fresh
    sed -i 's/if \[\[ \$imgType == mpa \]\]; then beSnapshot.*/:/' "$S/download.sh"
    CMDLINE='cleanbootentries=1 beSnapshotRan=1' deploy
    check "no snapshot, and a kernel argument that claims one: its line, and a report" \
        "$(<"$S/out")|$(touched)|$(calls REPORT)|$(calls SFDISK)" \
        " * UEFI boot entries: not checked. FOS has no record of the disk before the deploy|0||1|0"
}

# ---- is the boot file there? ------------------------------------------------

t_file() {
    local fail="" want=""
    # The same image again: the ID is there before and after.
    fresh 0001 0002 000E
    table after sda sda1=$OLD
    file sda1 EFI/ubuntu/shimx64.efi
    file sda1 EFI/debian/shimx64.efi
    deploy
    check "the same image again: nothing goes" "$(last)|$(touched)" " * UEFI boot entries: 0 removed, 3 kept|0|"
    check "a file that is found needs no full read" "$(calls '^CAT')" 0
    rm -rf "${S:?}/fs/sda1/EFI/ubuntu"
    deploy
    check "the same image again, without the file of ubuntu" "$(gone)|$(line 0001)" \
        "0001|   Removed Boot0001 (ubuntu): its boot file \EFI\ubuntu\shimx64.efi is not on the disk"
    fresh 0000 0002 0003
    table before sda sda1=$NEW
    deploy
    check "the same image again, an entry of a system that was added later" "$(gone)" 0003

    fresh
    file sda1 EFI/fedora/shimx64.efi
    deploy
    check "a dual-boot image keeps both entries" "$(gone)" "0001 000E"
    fresh
    mv "$S/fs/sda1/EFI" "$S/fs/sda1/x"
    file sda1 EFI/MICROSOFT/BOOT/BOOTMGFW.EFI
    deploy
    check "the case of the file name does not matter" "$(line 0000)" \
        "   Kept Boot0000 (Windows Boot Manager): its boot file is on the disk"
    fresh
    file sda1 EFI/fedora/shimx64.efi
    LS_HIDE=fedora deploy
    check "a short name that ls does not show" "$(line 0003)|$(calls '^CAT')" \
        "   Kept Boot0003 (Fedora): its boot file is on the disk|0"

    fresh
    MOUNT_FAIL=sda1 deploy
    check "the mount fails" "$(line 0003)|$(gone)|$(calls '^MOUNT')" "$cannot|0001 000E|1"
    fresh
    LS_FAIL=1 deploy
    check "ls fails" "$(line 0003)|$(gone)" "$cannot|0001 000E"
    fresh
    CAT_FAIL=1 deploy
    check "ls hides an unreadable directory block" "$(line 0003)|$(gone)|$(calls '^CAT')" "$cannot|0001 000E|1"
    fresh
    READ_SLOW=1 deploy
    check "the full read does not end in time" "$(line 0003)|$(gone)|$(calls '^COMPLETE')" "$cannot|0001 000E|1"
    fresh
    FLOCK_BUSY=after deploy
    check "another process holds the disk" "$(gone)|$(calls '^WRITE')|$(calls '^COMPLETE')" "|0|1"
    fresh
    TMP_FULL=1 deploy
    check "a full /tmp: no short value goes to the firmware" "$(gone)|$(calls '^WRITE')|$(calls '^COMPLETE')" "|0|1"
    fresh
    echo 'mkdir -p "$S/fs/sda1/EFI/fedora"; : > "$S/fs/sda1/EFI/fedora/shimx64.efi"' > "$S/hook"
    HOOK_UMOUNT=1 deploy
    check "only the second look gives missing" "$(line 0003)" \
        "   Kept Boot0003 (Fedora): its boot file is on the disk"
    # 0001 and 000E now name the partition that is there: two missing files.
    for fail in '' 1; do
        fresh 0001 0002 000E
        table after sda sda1=$OLD
        CAT_FAIL=$fail deploy
        [[ -z $fail ]] && want="0001 000E|1" || want="|1"
        check "two missing files, full read fails='$fail': one full read" "$(gone)|$(calls '^CAT')" "$want"
    done

    two_disks 0002 0003
    deploy "${mpa[@]}"
    check "the ID is on two target disks, the file is on neither" "$(gone)|$(calls '^CAT')" "0003|2"
    two_disks 0002 0003
    file sdc1 EFI/fedora/shimx64.efi
    deploy "${mpa[@]}"
    check "the ID is on two target disks, the file is on one" "$(line 0003)" \
        "   Kept Boot0003 (Fedora): its boot file is on the disk"
    two_disks 0002 0003
    MOUNT_FAIL=sda1 deploy "${mpa[@]}"
    check "the ID is on two target disks, one does not mount" "$(line 0003)" "$cannot"
}

# ---- the form of an entry ---------------------------------------------------

utf16() {
    local i="" t="$1"
    for ((i = 0; i < ${#t}; i++)); do printf '%02x00' "'${t:i:1}"; done
}
# Prints an entry. $1 the option attributes, $2 the nodes, $3 the label
entry() {
    local len=$(((${#2} + 8) / 2))
    printf '07000000%s%02x%02x%s0000%s7fff0400' "$1" $((len % 256)) $((len / 256)) "$(utf16 "${3-X}")" "$2"
}
# Prints a file node with the path $1.
filenode() {
    local data="" len=0
    data="$(utf16 "$1")0000"
    len=$((${#data} / 2 + 4))
    printf '0404%02x%02x%s' $((len % 256)) $((len / 256)) "$data"
}
# Adds an entry that one deploy judges together with the others of the section.
# $1 is the case, $2 the entry, $3 its line, with NUM for the number.
form() {
    local num=""
    num=$(printf '01%02X' "${#forms[@]}")
    forms+=("$1")
    wants+=("${3/NUM/$num}")
    setvar "Boot$num" "$2"
}
t_forms() {
    local -a forms=() wants=()
    local hd="" f="" good="" pad="" sub="" i=0
    # The hard disk node of Boot0003, after the label "Fedora".
    hd=$(sed -n 's/^0003 //p' "$FIXTURE")
    hd=${hd:48:84}
    check "the hard disk node of the fixture" "${hd:0:8}" 04012a00
    f=$(filenode '\EFI\fedora\shimx64.efi')
    good=$(entry 01000000 "$hd$f")
    local removed='   Removed BootNUM (X): its boot file \EFI\fedora\shimx64.efi is not on the disk'
    local form="   Kept BootNUM (X): its device path has a form that FOS does not check"
    local name="   Kept BootNUM (X): FOS cannot read the name of its boot file"
    local unread="   Kept BootNUM: FOS cannot read it"
    fresh 0002

    form "a built entry goes like the fixture" "$good" "$removed"
    for sub in 01 02 0a 12 16 17 19 1a 1d; do
        form "a type 3 node $sub is a disk" "$(entry 01000000 "03${sub}0500aa$hd$f")" "$removed"
    done
    for sub in 05 0b 0c 0f 18 1b; do
        form "a type 3 node $sub is not a disk that FOS checks" "$(entry 01000000 "03${sub}0500aa$hd$f")" \
            "   Kept BootNUM (X): it starts from a USB or network device"
    done
    form "a node after the file" "$(entry 01000000 "$hd${f}04030500aa")" "$form"
    form "a node between the disk and the end, no file" "$(entry 01000000 "${hd}04030500aa")" "$form"
    form "two file nodes" "$(entry 01000000 "$hd$f$f")" "$form"
    form "a file node before the disk" "$(entry 01000000 "$f$hd$f")" "$form"
    form "a hard disk node of the wrong length" "$(entry 01000000 "04012b00${hd:8}00$f")" "$form"
    form "a second path instance" "$(entry 01000000 "$hd${f}7f010400$hd$f")" "$form"
    form "an MBR disk with a GUID signature type" "$(entry 01000000 "${hd:0:80}0102$f")" \
        "   Kept BootNUM (X): its partition has no GPT ID"
    form "a .. part" "$(entry 01000000 "$hd$(filenode '\EFI\..\x.efi')")" "$name"
    form "an empty path" "$(entry 01000000 "$hd$(filenode '')")" "$name"
    form "a path of separators only" "$(entry 01000000 "$hd$(filenode '\')")" "$name"
    form "a file node with no data" "$(entry 01000000 "${hd}04040400")" "$name"
    form "a path with no end" "$(entry 01000000 "${hd}04040800${f:8:8}")" "$name"
    form "a path that is not ASCII" "$(entry 01000000 "${hd}04040a005c00e9000000")" "$name"
    form "a path with a NUL in it" "$(entry 01000000 "${hd}04040c005c00000078000000")" "$name"
    form "a path with slashes finds its file" "$(entry 01000000 "$hd$(filenode '/EFI/Boot/bootx64.efi')")" \
        "   Kept BootNUM (X): its boot file is on the disk"
    form "a category is a firmware entry" "$(entry 01010000 "$hd$f")" \
        "   Kept BootNUM (X): it is a firmware entry"
    form "an ID of zeros proves nothing" "$(entry 01000000 "${hd:0:48}$(printf '00%.0s' {1..16})0202$f")" \
        "   Kept BootNUM (X): $never"
    form "the label shows ? and no escape" "$(entry 01000000 "$hd$f" 'a\n%s'$'\001')" \
        "${removed/(X)/(a\\n%s?)}"
    form "the label stops at 64 characters" "$(entry 01000000 "$hd$f" "$(printf 'x%.0s' {1..80})")" \
        "${removed/(X)/($(printf 'x%.0s' {1..64}))}"
    form "other variable attributes" "06${good:2}" "$unread"
    form "an end node before the stated length" "$(entry 01000000 "$hd${f}7fff0400")" "$unread"
    form "a stated length past the end" "${good:0:16}ff00${good:20}" "$unread"
    form "a node length under 4" "$(entry 01000000 "$hd${f}01010000")" "$unread"
    form "a label with no end" 070000000100000004004100420043004400 "$unread"
    pad=$(printf '00%.0s' $(seq $((8192 - ${#good} / 2))))
    form "8192 bytes" "$good$pad" "$removed"
    form "8193 bytes" "$good${pad}00" "$unread"

    table before sda sda1=00000000-0000-0000-0000-000000000000
    deploy
    for ((i = 0; i < ${#forms[@]}; i++)); do
        check "${forms[i]}" "$(line "$(printf '01%02X' $i)")" "${wants[i]}"
    done
}

# ---- the proof that a partition is gone -------------------------------------

t_proof() {
    local how="" text=""
    fresh
    notable before sda "$IOERROR"
    deploy
    check "sfdisk fails before: its own reason" "$(line 0001)|$(line 000E)|$(line 000F)" \
        "   Kept Boot0001 (ubuntu): $unreadBefore|   Kept Boot000E (debian): $unreadBefore|   Kept Boot000F (rocky): $unreadBefore"
    check "sfdisk fails before: the file check still works" "$(gone)" 0003
    for how in dead json empty protective; do
        fresh 0001 0002
        case $how in
            dead) notable before sda "$NOTABLE" ;;
            json) echo '{ "partitiontable": {' > "$S/disks/sda.before.json" ;;
            empty) : > "$S/disks/sda.before.json" ;;
            protective) dos sda ee > "$S/disks/sda.before.json" ;;
        esac
        [[ $how == dead ]] && export DISK_DEAD=1
        deploy
        unset DISK_DEAD
        check "a failed read before ($how)" "$(line 0001)" "   Kept Boot0001 (ubuntu): $unreadBefore"
    done
    fresh
    notable before sda "$NOTABLE"
    deploy
    check "no table before" "$(line 0001)|$(line 000E)|$(line 000F)" \
        "   Kept Boot0001 (ubuntu): $never|   Kept Boot000E (debian): $never|   Kept Boot000F (rocky): $never"
    fresh 0001 0002
    dos sda 7 > "$S/disks/sda.before.json"
    deploy
    check "an MBR table before" "$(line 0001)" "   Kept Boot0001 (ubuntu): $never"
    # What the disk that was read proves still counts.
    two_disks 0001 0002 000F
    notable before sdc "$IOERROR"
    deploy "${mpa[@]}"
    check "one of two disks not read before" "$(gone)|$(line 000F)" \
        "0001|   Kept Boot000F (rocky): $unreadBefore"

    for how in "$NOTABLE" "$IOERROR" protective; do
        fresh
        notable after sda "$how"
        [[ $how == protective ]] && dos sda ee > "$S/disks/sda.after.json"
        deploy
        check "no readable table after ($how)" "$(<"$S/out")|$(touched)|$(calls REPORT)" \
            " * Checking the UEFI boot entries
 * UEFI boot entries: nothing removed. FOS cannot read the partition table of /dev/sda|0||1"
    done
    fresh
    dos sda 7 > "$S/disks/sda.after.json"
    deploy
    check "an MBR table after: the partitions are gone" "$(gone)" "0001 000E"

    fresh
    devices <<< "/dev/sda1 part /dev/sda $NEW
/dev/sdb1 part /dev/sdb $(tr a-f A-F <<< $OLD)"
    deploy
    check "the old ID on another disk" "$(line 0001)|$(gone)" \
        "   Kept Boot0001 (ubuntu): its partition is on another disk|0003"
    fresh
    devices <<< "/dev/sda1 part /dev/sda $NEW
/dev/sdb1 part /dev/sdb -"
    deploy
    check "a partition of another disk with no PARTUUID" "$(line 0001)|$(line 0003)|$(gone)" \
        "   Kept Boot0001 (ubuntu): $others|   Kept Boot0003 (Fedora): $others|"
    fresh
    devices <<< "/dev/sda1 part /dev/sda -
/dev/sdb disk - -
/dev/sdb1 part /dev/sdb $OTHER"
    deploy
    check "a target partition or a whole disk with no PARTUUID does not matter" "$(gone)" "0001 0003 000E"
    fresh
    LSBLK_FAIL=1 deploy
    check "lsblk fails" "$(line 0001)|$(gone)" "   Kept Boot0001 (ubuntu): $others|"
    for text in '' 'no json'; do
        fresh
        printf '%s' "$text" > "$S/lsblk.json"
        deploy
        check "lsblk prints '$text'" "$(line 0001)|$(gone)" "   Kept Boot0001 (ubuntu): $others|"
    done
    fresh
    table before md126 md126p1=$OLD
    table after md126 md126p1=$NEW
    mkdir -p "$S/sys/block/md126/slaves/sda"
    file md126p1 EFI/Microsoft/Boot/bootmgfw.efi
    devices <<< "/dev/sda1 part /dev/sda $NEW
/dev/md126p1 part /dev/md126 $NEW
/dev/sdb1 part /dev/sdb $OTHER"
    deploy hd=/dev/md126 disks=/dev/md126
    check "a member of a target array is not another disk" "$(gone)" "0001 0003 000E"
}

# ---- BootNext, BootCurrent, BootOrder ---------------------------------------

t_order() {
    local v="" value="" unread=" * UEFI boot entries: nothing removed. FOS cannot read the boot order"
    fresh
    setvar BootNext 070000000100
    deploy
    check "BootNext" "$(line 0001)|$(gone)" "   Kept Boot0001 (ubuntu): the next start uses it|0003 000E"
    fresh
    setvar BootCurrent 060000000E00
    deploy
    check "BootCurrent" "$(line 000E)|$(gone)" "   Kept Boot000E (debian): this start used it|0001 0003"
    fresh
    rm -f "$VARS/BootCurrent-$GUID"
    deploy
    check "BootCurrent can be absent" "$(gone)" "0001 0003 000E"
    for v in BootNext BootCurrent; do
        fresh 0001 0002
        setvar $v 0700000001
        deploy
        check "$v cannot be read" "$(last)|$(touched)" "$unread|0|"
    done
    for value in absent 0700000001 0600000001000200 07000000 07; do
        fresh 0001 0002
        [[ $value == absent ]] && rm -f "$VARS/BootOrder-$GUID" || setvar BootOrder $value
        deploy
        check "BootOrder $value" "$(last)|$(touched)" "$unread|0|"
    done
    fresh
    order 0001 0003 00FE 0001 000A 000E 0000 0001
    deploy
    check "a repeated dead number goes, a number with no variable stays" "$(bootorder)|$(gone)" \
        "00FE,000A,0000|0001 0003 000E"
    fresh
    order 0002 0000
    deploy
    check "dead entries outside the order: no write" "$(calls '^WRITE')|$(gone)" "0|0001 0003 000E"

    fresh 0001 000E
    deploy
    check "only dead entries" "$(<"$S/out")|$(touched)" " * Checking the UEFI boot entries
   Kept Boot0001 (ubuntu): $remain
   Kept Boot000E (debian): $remain
 * UEFI boot entries: 0 removed, 2 kept|0|"
    fresh 0001 0002 000E
    deploy
    check "dead entries and PXE" "$(gone)|$(bootorder)" "0001 000E|0002"
    fresh 0001 000A 000B 000C
    order 0001 000A 000B 000C 00FE
    deploy
    check "an unreadable, off, hidden or absent entry does not count as the last one" "$(line 0001)|$(touched)" \
        "   Kept Boot0001 (ubuntu): $remain|0|"
    fresh 0001 0002
    order 0001
    deploy
    check "an entry outside the order does not count as the last one" "$(line 0001)|$(touched)" \
        "   Kept Boot0001 (ubuntu): $remain|0|"
    fresh 0003 0005
    setvar Boot0005 "$(sed -n 's/^0005 0700000001000000/0700000001010000/p' "$FIXTURE")"
    deploy
    check "an entry with a category does not count as the last one" "$(line 0003)|$(touched)" \
        "   Kept Boot0003 (Fedora): $remain|0|"
}

# ---- a write that goes wrong ------------------------------------------------

t_writes() {
    local mode="" was="" when=""
    local back=" * UEFI boot entries: nothing removed. The firmware stored a wrong boot order. FOS put the old one back"
    local notback=" * UEFI boot entries: nothing removed. The firmware stored a wrong boot order, and FOS could not put the old one back. Check the boot order in the firmware setup"
    local moved=" * UEFI boot entries: nothing removed. The boot order changed during the check"
    local changed="   Kept Boot0001 (ubuntu): it changed during the check"
    for mode in refuse ignore; do
        fresh
        was=$(hex BootOrder)
        DD_MODE=$mode deploy
        check "BootOrder write: $mode" "$(last)|$(calls '^WRITE')|$(calls '^RM')|$(gone)" \
            " * UEFI boot entries: nothing removed. The firmware did not accept the new boot order|1|0|"
        check "BootOrder write: $mode, the order is the old one" "$(hex BootOrder)" "$was"
        check "BootOrder write: $mode, only the kept entries are printed" \
            "$(grep -c '^   Kept' "$S/out")|$(grep -c 'Boot0001\|Boot0003\|Boot000E\|Removed' "$S/out")" "14|0"
    done
    for mode in trunc1 gone1; do
        fresh
        was=$(hex BootOrder)
        DD_MODE=$mode deploy
        check "BootOrder stored wrong once ($mode): the old one is back" \
            "$(last)|$(tail -1 "$S/report")|$(calls '^WRITE')|$(calls '^RM')|$(gone)" "$back|$back|2|0|"
        check "BootOrder stored wrong once ($mode): the old bytes" "$(hex BootOrder)" "$was"
    done
    fresh
    DD_MODE=trunc deploy
    check "BootOrder stored wrong each time" \
        "$(last)|$(tail -1 "$S/report")|$(calls '^WRITE')|$(calls '^RM')|$(gone)" "$notback|$notback|2|0|"

    # After the decision, and after the last read of an entry before the write.
    echo 'printf "%b" "\x07\x00\x00\x00\x02\x00" > "$VARS/BootOrder-$GUID"' > "$S/hook"
    for when in 'Boot0011 1' 'Boot000E 2' 'Boot0000 2'; do
        fresh
        HOOK_READ=$when deploy
        check "BootOrder changes after read $when" \
            "$(last)|$(touched)|$(bootorder)|$(grep -c 'Boot0001\|Removed' "$S/out")" "$moved|0||0002|0"
    done
    fresh
    order 0002 0000
    HOOK_READ='Boot0011 1' deploy
    check "BootOrder changes, and no dead number was in it" "$(last)|$(touched)" "$moved|0|"

    echo 'printf x >> "$VARS/Boot0001-$GUID"' > "$S/hook"
    fresh
    HOOK_READ='Boot0011 1' deploy
    check "an entry changes before the write" "$(line 0001)|$(gone)|$(bootorder | cut -c1-14)|$(last)" \
        "$changed|0003 000E|0000,0001,0002| * UEFI boot entries: 2 removed, 15 kept"
    fresh
    HOOK_WRITE=1 deploy
    check "an entry changes before its rm" "$(line 0001)|$(gone)|$(calls 'RM Boot0001')|$(last)" \
        "   Not removed Boot0001 (ubuntu): it changed during the check. It is no longer in the boot order|0003 000E|0| * UEFI boot entries: 2 removed, 14 kept, 1 not removed"
    echo '"$REAL_RM" -f "$VARS/Boot0001-$GUID"' > "$S/hook"
    fresh
    HOOK_READ='Boot0011 1' deploy
    check "an entry that is gone before the write" "$(line 0001)|$(bootorder | cut -c1-14)" \
        "$changed|0000,0001,0002"
    echo '"$REAL_RM" -f "$VARS/Boot0002-$GUID"' > "$S/hook"
    fresh 0001 0002
    HOOK_READ='Boot0002 1' deploy
    check "the last good entry goes away during the check" "$(line 0001)|$(calls '^WRITE\|^RM')" \
        "   Kept Boot0001 (ubuntu): $remain|0"

    fresh
    RM_REFUSE=Boot0001 deploy
    check "the firmware refuses one delete" "$(line 0001)|$(gone)|$(last)|$(bootorder | cut -c1-9)" \
        "   Not removed Boot0001 (ubuntu): the firmware refused. It is no longer in the boot order|0003 000E| * UEFI boot entries: 2 removed, 14 kept, 1 not removed|0000,0002"
}

# ---- pre-existing orphaned system entries -----------------------------------

t_orphans() {
    local extended='cleanbootentries=1 cleanorphanedbootentries=1'
    local rockyId=0a1b2c3d-4e5f-4601-8273-94a5b6c7d8e9 hexEntry=""
    fresh
    table after sdb sdb1=$OTHER
    CMDLINE="$extended" deploy
    check "extended also removes Rocky, whose known loader was already orphaned" \
        "$(gone)|$(line 000F)" \
        "0001 0003 000E 000F|   Removed Boot000F (rocky): its known system loader references a partition on no connected disk"
    check "extended preserves the relative order and uses one BootOrder write" \
        "$(bootorder)|$(calls '^WRITE')" "0000,0002,0005,0006,0007,0008,0009,000A,000B,000C,000D,0010,0011|1"

    fresh
    CMDLINE="$extended" deploy
    check "an unreadable second disk blocks extra removals only" "$(gone)|$(line 000F)" \
        "0001 0003 000E|   Kept Boot000F (rocky): FOS cannot read the partition table of /dev/sdb"

    fresh
    table after sdb sdb1=$OTHER
    setvar BootNext 070000000f00
    CMDLINE="$extended" deploy
    check "BootNext protects a known orphan" "$(gone)|$(line 000F)" \
        "0001 0003 000E|   Kept Boot000F (rocky): the next start uses it"

    fresh 0002 000F
    table after sdb sdb1=$rockyId
    CMDLINE="$extended" deploy
    check "a partition found directly on another disk protects the entry" "$(line 000F)|$(touched)" \
        "   Kept Boot000F (rocky): its partition is on a connected disk|0|"

    fresh 0002 000F
    table after sdb sdb1=$OTHER
    hexEntry=$(hex Boot000F)
    setvar Boot000F "${hexEntry//7300680069006d00/74006f006f006c00}"
    CMDLINE="$extended" deploy
    check "an unrecognized EFI path is kept" "$(line 000F)|$(touched)" \
        "   Kept Boot000F (rocky): it is not a known system loader with a short GPT device path|0|"

    fresh 0000 0002
    table after sdb sdb1=$OTHER
    table after sda sda2=$ROOT
    devices <<< "/dev/sda disk - -
/dev/sda2 part /dev/sda $ROOT
/dev/sdb disk - -
/dev/sdb1 part /dev/sdb $OTHER"
    CMDLINE="$extended" deploy
    check "a missing Windows Boot Manager partition is eligible" "$(gone)|$(bootorder)" "0000|0002"

    fresh
    table after sdb sdb1=$OTHER
    CMDLINE='cleanorphanedbootentries=1' deploy
    check "the additional flag alone does not run cleanup" "$(touched)" "0|"
}

# ---- when a missing partition is no proof -----------------------------------

# One orphan (000F) and PXE. Every disk can be read, so 000F goes unless the
# case changes something.
orphan() {
    fresh 0002 000F
    table after sdb sdb1=$OTHER
}
# Adds a row to the lsblk of orphan(), in the form that devices() takes.
adddisk() {
    devices <<< "/dev/sda disk - -
/dev/sda1 part /dev/sda $NEW
/dev/sdb disk - -
/dev/sdb1 part /dev/sdb $OTHER
$1"
}
# Runs the deploy. $1 is the case, $2 the reason why 000F stays, or "goes".
orphancase() {
    CMDLINE='cleanbootentries=1 cleanorphanedbootentries=1' deploy
    if [[ $2 == goes ]]; then
        check "$1" "$(gone)" 000F
    else
        check "$1" "$(line 000F | sed 's/.*): //')|$(touched)|$(calls '^COMPLETE')" "$2|0||1"
    fi
}
t_noproof() {
    local label="" disk="" hd="" f="" row="" when=""
    local moved="the connected disks or boot pointers changed during the check"
    local noTable="FOS cannot read the partition table of"
    # The hard disk node of Boot000F, after the label "rocky".
    hd=$(sed -n 's/^000F //p' "$FIXTURE")
    hd=${hd:44:84}
    f=$(filenode '\EFI\rocky\shimx64.efi')

    # The entry.
    orphan
    setvar Boot000F "$(entry 01000000 "$hd$f" rocky)"
    orphancase "a built orphan goes like the fixture" goes
    orphan
    setvar Boot000F "$(entry 01000000 "02010c00d041030a00000000010106000002$hd$f" rocky)"
    orphancase "an orphan with a full device path" "it is not a known system loader with a short GPT device path"
    for label in 'Rocky Recovery' Diagnostics 'OEM Linux' 'PXE rocky' 'USB rocky'; do
        orphan
        setvar Boot000F "$(entry 01000000 "$hd$f" "$label")"
        orphancase "an orphan with the label $label" "it has a protected boot label"
    done
    orphan
    setvar Boot000F "$(entry 01000000 "${hd:0:48}$(printf '00%.0s' {1..16})0202$f" rocky)"
    orphancase "an orphan with an ID of zeros" "its partition ID is not valid"

    # The disks.
    for row in "/dev/dm-0 lvm /dev/sdb -" "/dev/md0 raid1 /dev/sdb -" "/dev/dm-0 crypt /dev/sdb1 -"; do
        orphan
        adddisk "$row"
        read -r disk label _ <<< "$row"
        table after "${disk##*/}" "${disk##*/}p1=$OTHER"
        orphancase "a device of type $label" "FOS does not check the disk $disk of type $label"
    done
    orphan
    echo "The primary GPT table is corrupt, but the backup appears OK, so that will be used." > "$S/disks/sdb.after.warn"
    orphancase "sfdisk reads a disk with a warning" "$noTable /dev/sdb"
    orphan
    notable after sdb "$NOTABLE"
    orphancase "a disk with no partition table" "$noTable /dev/sdb"
    orphan
    table after sdb sdb1=00000000-0000-0000-0000-000000000000
    orphancase "a partition with a bad ID" "$noTable /dev/sdb"
    orphan
    adddisk "/dev/sdc disk - - 0 removable"
    orphancase "an empty card reader does not matter" goes
    orphan
    adddisk "/dev/sdc disk - - 0"
    orphancase "a fixed disk of size 0" "$noTable /dev/sdc"
    orphan
    adddisk "/dev/sdc disk - - 67108864 removable"
    orphancase "a removable disk that is not empty" "$noTable /dev/sdc"
    for disk in mmcblk0boot0 mmcblk0boot1 mmcblk1rpmb; do
        orphan
        adddisk "/dev/$disk disk - -"
        orphancase "the eMMC area $disk does not matter" goes
    done
    orphan
    adddisk "/dev/mmcblk0 disk - -"
    orphancase "an eMMC disk matters" "$noTable /dev/mmcblk0"
    orphan
    echo 'no json' > "$S/lsblk.json"
    CMDLINE='cleanbootentries=1 cleanorphanedbootentries=1' deploy
    check "lsblk prints no JSON: no message of jq on the screen" "$(touched)|$(grep -c '^jq:' "$S/out")" "0||0"

    # The storage controllers.
    orphan
    pci 0000:00:02.0 0x030000
    pci 0000:00:17.0 0x010601 ahci
    echo 0 > "$S/sys/bus/pci/devices/0000:00:17.0/remapped_nvme"
    pci 0000:01:00.0 0x010802 nvme
    mkdir -p "$S/sys/bus/pci/devices/0000:01:00.0/nvme/nvme0/nvme0n1"
    mkdir -p "$S/sys/bus/thunderbolt/devices/0-0"
    echo 1 > "$S/sys/bus/thunderbolt/devices/0-0/authorized"
    pci 0000:02:00.0 0x0c0400 lpfc
    pci 0000:03:00.0 0x0c0330
    orphancase "each storage controller has a driver" goes
    orphan
    pci 0000:00:17.0 0x010601 ahci
    echo 1 > "$S/sys/bus/pci/devices/0000:00:17.0/remapped_nvme"
    orphancase "ahci counts a hidden NVMe disk" "the storage controller 0000:00:17.0 can hide an NVMe disk from FOS"
    # A read of a folder fails for root too.
    orphan
    pci 0000:00:17.0 0x010601 ahci
    mkdir "$S/sys/bus/pci/devices/0000:00:17.0/remapped_nvme"
    orphancase "the count of ahci cannot be read" "the storage controller 0000:00:17.0 can hide an NVMe disk from FOS"
    for label in 0x010400 0x010802 0x080501 0x0c0400; do
        orphan
        pci 0000:00:0e.0 $label
        orphancase "a PCI device of class $label with no driver" "FOS has no driver for the storage controller 0000:00:0e.0"
    done
    orphan
    pci 0000:01:00.0 0x010802 nvme
    mkdir -p "$S/sys/bus/pci/devices/0000:01:00.0/nvme/nvme0"
    orphancase "an NVMe controller with a driver and no disk" "FOS sees no disk on the NVMe controller 0000:01:00.0"
    orphan
    mkdir -p "$S/sys/bus/thunderbolt/devices/0-1"
    echo 0 > "$S/sys/bus/thunderbolt/devices/0-1/authorized"
    orphancase "a Thunderbolt device that is not allowed" "FOS cannot see behind the Thunderbolt device 0-1"
    orphan
    mkdir -p "$S/sys/bus/pci/devices/0000:00:0e.0/class"
    orphancase "a PCI class that cannot be read" "FOS cannot read the type of the PCI device 0000:00:0e.0"

    # A change after the first scan. The first case proves that the hook runs.
    orphan
    echo 'echo HOOK >> "$S/calls"' > "$S/hook"
    HOOK_READ='Boot000F 1' orphancase "nothing changes after the first scan" goes
    check "the hook of the second scan ran" "$(calls '^HOOK')" 1
    orphan
    gpt sdb sdb1=0a1b2c3d-4e5f-4601-8273-94a5b6c7d8e9 > "$S/sdb.new"
    echo '"$REAL_CAT" "$S/sdb.new" > "$S/disks/sdb.after.json"' > "$S/hook"
    HOOK_READ='Boot000F 1' orphancase "the second scan finds other partitions" "$moved"
    for when in BootNext BootCurrent; do
        orphan
        echo "printf '%b' '\\x07\\x00\\x00\\x00\\x0f\\x00' > \"\$VARS/$when-\$GUID\"" > "$S/hook"
        HOOK_READ='Boot000F 1' orphancase "$when names the orphan after the first scan" "$moved"
    done
    orphan
    pci 0000:00:17.0 0x010601 ahci
    echo '"$REAL_RM" "$S/sys/bus/pci/devices/0000:00:17.0/driver"' > "$S/hook"
    HOOK_READ='Boot000F 1' orphancase "a controller loses its driver after the first scan" "$moved"
}

# ---- run --------------------------------------------------------------------

out="$(mktemp -d)" || exit 1
trap 'rm -rf "${out:?}"' EXIT
sections="main callers file forms proof order writes orphans noproof"
for t in $sections; do
    (
        sandbox
        "t_$t"
        echo "$PASS $FAIL" > "$out/$t.count"
    ) > "$out/$t" 2>&1 &
done
wait
for t in $sections; do
    cat "$out/$t"
    # A section that died has no count.
    p=0 f=1
    if [[ -s $out/$t.count ]]; then
        read -r p f < "$out/$t.count"
    else
        echo "FAIL: the section $t did not finish"
    fi
    PASS=$((PASS + p)) FAIL=$((FAIL + f))
done
echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
