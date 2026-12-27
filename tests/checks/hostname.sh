#!/bin/bash
#
# Assertion harness for the host name that a deploy writes into Windows, and for
# the message of clearMountedDevices().
#
#   tests/checks/hostname.sh   # run all cases, exit non-zero on any failure
#
# What it proves: only the partitions that this deploy wrote are mounted; the
# name goes into the control set that Windows starts with, and into 001; Done
# means that the hive reads back with the new name; nothing is written when a
# key or a value is not there; and the deploy goes on after each failure.
#
# Mechanism: each case runs the end of the shipped fog.download in the sandbox of
# tests/lib/deploy-end.sh. The reged double finds the hive and the commands in
# fixtures/hostname/reged.txt and prints what the real reged printed. Other
# commands are a failed case.
#
# The fixture holds "### <hive> <before|done> <exit status>", the commands after
# "< ", and the output of one run of reged 140201 (the version that FOS builds),
# called by setHostnameInHive(). The hives were made from usr/share/fog/BCD.
#
# With a real reged on PATH, the last section makes such hives and runs
# setHostnameInHive() on them.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# A red-proof run points FOS_TEST_ROOT at an older overlay.
OVERLAY="${FOS_TEST_ROOT:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
export FIXTURE="$HERE/fixtures/hostname/reged.txt"

[[ -f $OVERLAY/usr/share/fog/lib/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $OVERLAY" >&2; exit 2; }
[[ -s $FIXTURE ]] || { echo "ERROR: cannot find $FIXTURE" >&2; exit 2; }

REAL_REGED=$(command -v reged)
# The sandbox, the doubles for the disk, check(), fresh() and deploy().
. "$HERE/../lib/deploy-end.sh"

double reged <<'EOF'
export cmds="$(cat)"
[[ $# -eq 2 && $1 == -e && -f $2 ]] || { echo "BADARGS $*" >> "$S/calls"; exit 1; }
read -r name state < "$2"
step=read
[[ $cmds == *$'\ny' ]] && step=write
echo "REGED $step" >> "$S/calls"
[[ -n $REGED_EXIT ]] && exit "$REGED_EXIT"
[[ $step == write && -n $REGED_NOWRITE ]] && exit "$REGED_NOWRITE"
head="$name ${state:-before}" awk '
    /^### / { if (hit) exit; key = $2 " " $3; rc = $4; got = ""; incmds = 1; next }
    incmds && /^< / { got = got (got == "" ? "" : "\n") substr($0, 3); next }
    incmds { incmds = 0; hit = (key == ENVIRON["head"] && got == ENVIRON["cmds"]) }
    hit
    END { exit hit ? rc : 99 }' "$FIXTURE"
rc=$?
[[ $rc -eq 99 ]] && echo "BADCOMMANDS" >> "$S/calls"
[[ $step == write && $rc -eq 2 ]] && echo "$name done" > "$2"
exit $rc
EOF

OPTION=''
name() { deploy hostname="${NAME-NEWNAME}" hostearly="${EARLY-1}" "$@"; }
said() { grep -i 'hostname' "$S/out" | sed 's/\.\.\.\.*/ /' | tr '\n' '|' | sed 's/|$//'; }
DONE=" * Changing hostname Done"
FAILED=" * Changing hostname Failed| * Failed to change hostname"
# $1 is the case. One warning, and the deploy went on.
warned() {
    check "$1: Failed, one warning, and the deploy goes on" \
        "$(said)|$(calls '^REPORT\|^HANDLE')|$(ends)|$(ls "$S/mounted" 2>/dev/null)" \
        "$FAILED|REPORT type=warning|REPORT text=Failed to change hostname on /dev/sda2|COMPLETE END|"
}

# ---- when it runs, and where ------------------------------------------------

fresh change
name
check "the name is written and read back" "$(hive sda2)|$(said)|$(calls '^BAD\|^REPORT\|^HANDLE')" "change done|$DONE|"
check "the mounts, before the completion post" "$(mounts)|$(ends)" "/dev/sda2 /dev/sda3|COMPLETE END"

fresh change
NAME='' name
check "no name: no mount, no reged" "$(calls '^MOUNT\|^REGED')|$(said)|$(ends)" "||COMPLETE END"
fresh change
EARLY=0 name
check "hostearly=0: no mount, no reged" "$(calls '^MOUNT\|^REGED')|$(said)|$(ends)" "||COMPLETE END"

fresh change
name imgPartitionType=mbr
check "MBR only: no mount" "$(calls '^MOUNT\|^REGED')|$(ends)" "|COMPLETE END"

fresh change
windows sda3 change
name imgPartitionType=3 nombr=1
check "one partition: the other Windows is not mounted" "$(mounts)|$(hive sda2)|$(hive sda3)" "/dev/sda3|change|change done"

fresh change
echo /dev/sda4 >> "$S/parts/sda"
windows sda4 change
name nombr=1
check "a partition that the image does not hold is not mounted" "$(mounts)|$(hive sda4)" "/dev/sda2 /dev/sda3|change"

fresh change
echo /dev/sdb1 > "$S/parts/sdb"
windows sdb1 change
name imgType=dd 'disks=/dev/sda /dev/sdb'
check "a raw image: only the disk that it was written to" \
    "$(mounts)|$(hive sda2)|$(hive sdb1)" "/dev/sda2 /dev/sda3|change done|change"
fresh change
name imgType=dd imgPartitionType=1 nombr=1
check "a raw image with one partition chosen: nothing is mounted" "$(mounts)|$(hive sda2)" "|change"

fresh change
printf '/dev/sdb%s\n' 1 2 > "$S/parts/sdb"
touch "$S/image/d2p1.img"
windows sdb1 set2
windows sdb2 change
name imgType=mpa 'disks=/dev/sda /dev/sdb'
check "two disks: what the image holds on each" \
    "$(mounts)|$(hive sda2)|$(hive sdb1)|$(hive sdb2)" "/dev/sda2 /dev/sda3 /dev/sdb1|change done|set2 done|change"

# The hives here are names, not registry files, so the state comes from a double.
# capture-layer.sh has the cases of isHiveClosed().
echo 'isHiveClosed() { return ${HIVE_STATE:-0}; }' >> "$S/doubles.sh"
OPENWARN="Windows on /dev/sda2 was not fully shut down when this image was captured. At its first start it can undo the new computer name. Capture the image again after a restart or a full shutdown of Windows, or let the FOG agent set the name."
fresh change
HIVE_STATE=1 name
check "the registry was open at the capture: the name is written, a warning, no Done" \
    "$(hive sda2)|$(said)|$(grep '^ \* Windows' "$S/out")|$(calls '^REPORT\|^HANDLE\|^BAD')|$(ends)" \
    "change done| * Changing hostname Warning| * $OPENWARN|REPORT type=warning|REPORT text=$OPENWARN|COMPLETE END"
fresh change
HIVE_STATE=1 REGED_NOWRITE=0 name
warned "the registry was open and reged writes nothing"

for class in vista winother win7; do
    fresh change
    name osClass=$class
    check "$class: the name is written" "$(hive sda2)" "change done"
done
fresh change
mkdir -p "$S/fs/sda2/WINDOWS/system32/config"
echo change > "$S/fs/sda2/WINDOWS/system32/config/system"
name osClass=xp
check "xp: its own path" "$(cat "$S/fs/sda2/WINDOWS/system32/config/system")|$(hive sda2)" "change done|change"
fresh change
name osClass=other
check "osid 99: the mount, and no registry" "$(mounts)|$(calls ^REGED)" "/dev/sda2 /dev/sda3|"
fresh change
name osClass=linux
check "linux: no mount" "$(mounts)" ""

# ---- the hives --------------------------------------------------------------

fresh same
name
check "the same name again: Done, and no write" "$(said)|$(calls '^REGED write\|^BAD\|^REPORT')" "$DONE|"
fresh set2
name
check "control set 2: written" "$(hive sda2)|$(said)|$(calls '^BAD\|^REPORT')" "set2 done|$DONE|"
fresh fifteen
NAME=ABCDEFGHIJKLMNO name
check "a name of 15 characters: written" "$(hive sda2)|$(said)|$(calls '^BAD\|^REPORT')" "fifteen done|$DONE|"
for hive in nokeys dword; do
    fresh $hive
    name
    check "hive '$hive': no write" "$(hive sda2)|$(calls '^REGED write\|^BAD')" "$hive|"
    warned "hive '$hive'"
done
fresh nokeyset
name
warned "the control set that Windows starts with has no name"

# ---- failures ---------------------------------------------------------------

for rc in 0 1 124; do
    fresh change
    REGED_EXIT=$rc name
    warned "reged exits $rc and prints nothing"
done
for rc in 0 2; do
    fresh change
    REGED_NOWRITE=$rc name
    check "the write exits $rc and changes nothing: it was tried" "$(calls '^REGED write')" "REGED write"
    warned "the write exits $rc and changes nothing"
done
fresh change
MOUNT_FAIL="sda2 sda3" name
check "no mount: a warning for each, and the deploy goes on" \
    "$(calls '^REPORT text\|^HANDLE\|^REGED')|$(ends)" \
    "REPORT text=Failed to change hostname. Could not mount /dev/sda2: NTFS signature is missing.|REPORT text=Failed to change hostname. Could not mount /dev/sda3: NTFS signature is missing.|COMPLETE END"

# ---- clearMountedDevices ----------------------------------------------------

# $1 is the exit status of reged. Prints the word at the end of the line.
cleared() {
    fresh change
    : > "$S/calls"
    echo "type=up" > "$S/cmdline"
    (
        export REGED_EXIT=$1
        PATH="$S/bin:$PATH"
        . "$S/lib/funcs.sh"
        . "$S/doubles.sh"
        osClass=winmodern isdebug=""
        clearMountedDevices /dev/sda2
    ) 2>&1 </dev/null | sed -n 's/.*(.dev.sda2)\.*//p'
}
check "clearMountedDevices: reged wrote the hive" "$(cleared 2)" "Done"
check "clearMountedDevices: reged wrote nothing" "$(cleared 0)" "Nothing changed"
check "clearMountedDevices: reged could not open the hive" "$(cleared 1)" "Failed"

# ---- a real reged -----------------------------------------------------------

if [[ -z $REAL_REGED ]]; then
    echo "SKIP: no reged on PATH, so no run on a real hive"
else
    H="$S/SYSTEM"
    real() { printf '%s\n' "$@" q y | timeout 30 "$REAL_REGED" -e "$H" 2>/dev/null; }
    TCP='Services\Tcpip\Parameters' COMP='Control\ComputerName\ComputerName'
    # $1 is Current, $2 the old name, the rest are the control sets that exist
    realHive() {
        local current="$1" old="$2" n="" s=""
        shift 2
        cp "$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/BCD" "$H"
        real 'nk Select' 'cd \Select' 'nv 4 Current' 'ed Current' "$current" >/dev/null
        for n in "$@"; do
            s="\\ControlSet00$n"
            real "nk ControlSet00$n" "cd $s" 'nk Services' 'cd Services' 'nk Tcpip' 'cd Tcpip' 'nk Parameters' \
                "cd $s" 'nk Control' 'cd Control' 'nk ComputerName' 'cd ComputerName' 'nk ComputerName' >/dev/null
            real "cd $s\\$TCP" 'nv 1 NV Hostname' 'ed NV Hostname' "$old" 'nv 1 Hostname' 'ed Hostname' "$old" \
                "cd $s\\$COMP" 'nv 1 ComputerName' 'ed ComputerName' "$old" >/dev/null
        done
        cp "$H" "$H.before"
    }
    # $1 is the new name. Prints the status, and whether the hive changed.
    realRun() {
        local rc=0
        (. "$S/lib/funcs.sh"; setHostnameInHive "$H" "$1") >/dev/null 2>&1
        rc=$?
        cmp -s "$H" "$H.before" && echo "$rc same" || echo "$rc written"
    }
    # The three values of control set $1: the length and the text of each.
    realNames() {
        real "cd \\ControlSet00$1\\$TCP" 'cat NV Hostname' 'cat Hostname' "cd \\ControlSet00$1\\$COMP" 'cat ComputerName' \
            | awk '/> Value / { len = $(NF - 1); getline; printf "%s:%s ", len, $0 }'
    }
    realHive 1 OLDNAME 1
    check "real hive: a new name" "$(realRun NEWNAME)|$(realNames 1)" "0 written|16:NEWNAME 16:NEWNAME 16:NEWNAME "
    cp "$H" "$H.before"
    check "real hive: the same name again" "$(realRun NEWNAME)" "0 same"
    realHive 1 PC 1
    check "real hive: 15 characters over 2" "$(realRun ABCDEFGHIJKLMNO)|$(realNames 1)" \
        "0 written|32:ABCDEFGHIJKLMNO 32:ABCDEFGHIJKLMNO 32:ABCDEFGHIJKLMNO "
    realHive 1 ABCDEFGHIJKLMNO 1
    check "real hive: 2 characters over 15" "$(realRun PC)|$(realNames 1)" "0 written|6:PC 6:PC 6:PC "
    realHive 2 OLDNAME 1 2
    check "real hive: control set 2, and 1 too" "$(realRun NEWNAME)|$(realNames 2)|$(realNames 1)" \
        "0 written|16:NEWNAME 16:NEWNAME 16:NEWNAME |16:NEWNAME 16:NEWNAME 16:NEWNAME "
    realHive 1 OLDNAME
    check "real hive: no control set" "$(realRun NEWNAME)" "1 same"
    # Each is a reged command. As the host name it must stay a name.
    for word in q ls nk debug; do
        realHive 1 OLDNAME 1
        check "real hive: the name '$word'" "$(realRun $word)|$(realNames 1 | tr -d '0-9')" "0 written|:$word :$word :$word "
    done
    head -c 9000 /dev/zero > "$H"
    cp "$H" "$H.before"
    check "real hive: not a hive" "$(realRun NEWNAME)" "1 same"
fi

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
