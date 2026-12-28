#!/bin/bash
#
# Assertion harness for faststartupoff=1: a Partclone deploy turns off Fast
# Startup in the Windows it wrote (fogproject#3790 does it for WIM images).
#
#   tests/checks/fast-startup-off.sh   # run all cases, exit non-zero on any failure
#
# What it proves: when FOS touches the registry, on which partitions, with which
# reged commands, and that the deploy goes on after each failure.
#
# Mechanism: each case runs the end of the shipped fog.download in the sandbox of
# tests/lib/deploy-end.sh. The reged double takes only the commands that were
# proven on a real hive, and prints what the real reged printed for them. The
# hive file holds the name of a hive in fixtures/fast-startup-off/reged.txt.
#
# The fixture holds "### <hive> <step> <exit status>" and then the output of one
# run of reged 140201 (the version that FOS builds), called by
# setHiberbootOff(). The hives were made from usr/share/fog/BCD with nk and nv.
#
# The double cannot show that reged still does the same. So with a real reged on
# PATH, the last section makes such hives and runs setHiberbootOff() on them.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# A red-proof run points FOS_TEST_ROOT at an older overlay.
OVERLAY="${FOS_TEST_ROOT:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
export FIXTURE="$HERE/fixtures/fast-startup-off/reged.txt"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }
[[ -s $FIXTURE ]] || { echo "ERROR: cannot find $FIXTURE" >&2; exit 2; }

REAL_REGED=$(command -v reged)
# The sandbox, the doubles for the disk, check(), fresh() and deploy().
. "$HERE/../lib/deploy-end.sh"

double reged <<'EOF'
cmds=$(cat; echo x)
cmds=${cmds%x}
[[ $# -eq 2 && $1 == -e && -f $2 ]] || { echo "BADARGS $*" >> "$S/calls"; exit 1; }
read -r name done < "$2"
set=1
[[ $name == set2 ]] && set=2
key="cd \\ControlSet00$set\\Control\\Session Manager\\Power"
nl=$'\n'
case $cmds in
    "cd \\Select${nl}hex Current${nl}q$nl") step=select ;;
    "$key${nl}hex HiberbootEnabled${nl}q$nl") step=read; [[ -n $done ]] && step=after ;;
    "$key${nl}nv 4 HiberbootEnabled${nl}ed HiberbootEnabled${nl}0${nl}q${nl}y$nl") step=write ;;
    *) echo "BADCOMMANDS $cmds" >> "$S/calls"; exit 1 ;;
esac
echo "REGED $step" >> "$S/calls"
[[ $step == "$REGED_HANG" ]] && exit 124
[[ $step == "$REGED_NOWRITE" ]] && exit 0
[[ $step == write && -z $REGED_LIES ]] && echo "$name done" > "$2"
awk -v h="### $name $step " '
    index($0, "### ") == 1 { on = (index($0, h) == 1); if (on) rc = $4; next }
    on
    END { exit rc }' "$FIXTURE"
EOF
echo 'changeHostname() { say "HOSTNAME $1"; }' >> "$S/doubles.sh"
OPTION='faststartupoff=1'
# The console lines of the function.
said() { grep 'Fast Startup' "$S/out" | sed 's/\.\.\.\.*/ /'; }
noTouch() { calls '^MOUNT\|^REGED\|^TIMEOUT\|^REPORT\|^BAD'; }

NOREG="Fast Startup was not turned off. The registry could not be changed:"
NOWIN="Fast Startup was not turned off. No Windows found on the deployed partitions"
# $1 is the case, $2 the reason. The deploy went on, with one warning.
warned() {
    check "$1: one line on the console and one warning" \
        "$(grep '^ \* Fast' "$S/out")|$(calls ^REPORT)" " * $2|REPORT type=warning|REPORT text=$2"
    check "$1: the deploy goes on, with nothing mounted" \
        "$(ends)|$(calls ^HANDLE)|$(ls "$S/mounted" 2>/dev/null)" "COMPLETE END||"
}

# ---- when it runs -----------------------------------------------------------

check "the end of fog.download was lifted" "$(grep -c '^completeTasking$\|^putDataBack() {$' "$S/download.sh")" 2

fresh one
echo 'echo SCRIPT >> "$S/calls"' > "$S/postdownload/fog.postdownload"
deploy
check "on: Fast Startup goes off in the deployed Windows" "$(hive sda2)" "one done"
check "on: the console" "$(said)" " * Turning off Fast Startup (/dev/sda2) Done"
check "on: after the scripts and the host name, before the completion post" \
    "$(calls '^SCRIPT\|^HOSTNAME\|^MOUNT\|^UMOUNT\|^REGED\|^COMPLETE\|^BAD\|^REPORT')" \
    "SCRIPT|HOSTNAME /dev/sda2|HOSTNAME /dev/sda3|MOUNT -o remove_hiberfile,rw /dev/sda2 /ntfs|REGED select|REGED read|REGED write|REGED after|UMOUNT|MOUNT -o remove_hiberfile,rw /dev/sda3 /ntfs|UMOUNT|COMPLETE"
check "on: each reged run has a time limit" "$(calls ^TIMEOUT)" \
    "TIMEOUT -k 2 30 reged|TIMEOUT -k 2 30 reged|TIMEOUT -k 2 30 reged|TIMEOUT -k 2 30 reged"

fresh one
OPTION="faststartupoff=1 hostless=1 fogtoken=abc" deploy
check "hostless: the hive, the host name and the completion post" \
    "$(hive sda2)|$(calls '^HOSTNAME\|^REGED\|^COMPLETE\|^END')" \
    "one done|REGED select|REGED read|REGED write|REGED after|COMPLETE"

for value in '' faststartupoff= faststartupoff=0 faststartupoff=01 faststartupoff=yes faststartupoff=true; do
    fresh one
    OPTION="$value" deploy
    check "'$value': no command, no line" "$(noTouch)|$(said)|$(ends)" "||COMPLETE END"
done
for class in vista winother win7 winmodern; do
    fresh one
    deploy osClass=$class
    check "$class: Fast Startup goes off" "$(hive sda2)" "one done"
done
for class in xp win98 linux mac other; do
    fresh one
    deploy osClass=$class
    check "$class: no command, no line" "$(noTouch)|$(said)|$(ends)" "||COMPLETE END"
done
check "a capture does not call it" \
    "$(awk '/^completeTasking\(\)/ {f=1} f && /^        up\)/ {u=1} u && /^            ;;/ {exit} u' "$REPO_LIB/funcs.sh" | grep -c turnOffFastStartup)" 0

# ---- which partitions -------------------------------------------------------

fresh one
deploy imgPartitionType=mbr
check "MBR only: no command, no line" "$(noTouch)|$(said)|$(ends)" "||COMPLETE END"

fresh one
windows sda3 one
deploy imgPartitionType=3 nombr=1
check "one partition: only that one is mounted" "$(mounts)|$(hive sda2)|$(hive sda3)" "/dev/sda3|one|one done"

# With nombr the table on the disk stays, so it can hold more than the image.
fresh one
echo /dev/sda4 >> "$S/parts/sda"
windows sda4 one
deploy nombr=1
check "a partition that the image does not hold is not mounted" \
    "$(mounts)|$(hive sda2)|$(hive sda4)" "/dev/sda2 /dev/sda3|one done|one"
OPTION="faststartupoff=1 restoredParts=/dev/sda4" deploy nombr=1
check "restoredParts on the kernel line does not count" "$(mounts)" "/dev/sda2 /dev/sda3"

fresh one
printf '/dev/sdb%s\n' 1 2 > "$S/parts/sdb"
touch "$S/image/d2p1.img"
windows sdb1 set2
windows sdb2 one
deploy imgType=mpa 'disks=/dev/sda /dev/sdb'
check "two disks: what the image holds on each" \
    "$(mounts)|$(hive sda2)|$(hive sdb1)|$(hive sdb2)" "/dev/sda2 /dev/sda3 /dev/sdb1|one done|set2 done|one"

# getHardDisk() leaves the other disks in $disks too, with Host Primary Disk set.
fresh one
echo /dev/sdb1 > "$S/parts/sdb"
windows sdb1 one
deploy imgType=dd 'disks=/dev/sda /dev/sdb'
check "a raw image: only the disk that it was written to" \
    "$(mounts)|$(hive sda2)|$(hive sdb1)" "/dev/sda2 /dev/sda3|one done|one"

# restorePartition() writes nothing in these two, and the deploy stops:
# tests/checks/nothing-written.sh.
fresh one
deploy imgType=dd imgPartitionType=1 nombr=1
check "a raw image with one partition chosen: nothing is written or mounted" \
    "$(calls ^WRITE)|$(mounts)|$(hive sda2)" "||one"
fresh one
rm "$S/image/"*
touch "$S/image/sys.img.000"
deploy osClass=winother imgPartitionType=2 nombr=1
check "a legacy image without a file for the partition: nothing is written or mounted" \
    "$(calls ^WRITE)|$(mounts)|$(hive sda2)" "||one"

fresh one
deploy mc=yes
check "multicast: Fast Startup goes off" "$(hive sda2)" "one done"

# ---- the hives --------------------------------------------------------------

for name in missing set2 noselect high; do
    fresh $name
    deploy
    check "hive '$name': written" "$(hive sda2)|$(said)|$(calls '^BAD\|^REPORT')" \
        "$name done| * Turning off Fast Startup (/dev/sda2) Done|"
done
fresh zero
deploy
check "hive 'zero': done, and no write" "$(said)|$(calls '^REGED\|^BAD\|^REPORT')" \
    " * Turning off Fast Startup (/dev/sda2) Done|REGED select|REGED read"
for name in nokey text nohive; do
    fresh $name
    deploy
    check "hive '$name': no write" "$(calls '^REGED\|^BAD')" "REGED select|REGED read"
    warned "hive '$name'" "$NOREG /dev/sda2"
done

# The hives here are names, not registry files, so the state comes from a double.
# capture-layer.sh has the cases of isHiveClosed().
echo 'isHiveClosed() { return ${HIVE_STATE:-0}; }' >> "$S/doubles.sh"
OPENWARN="Windows on /dev/sda2 was not fully shut down when this image was captured. At its first start it can undo the Fast Startup setting. Capture the image again after a restart or a full shutdown of Windows."
fresh one
HIVE_STATE=1 deploy
check "the registry was open at the capture: written, a warning, no Done" \
    "$(hive sda2)|$(said | head -1)|$(grep '^ \* Windows' "$S/out")|$(calls '^REPORT\|^HANDLE\|^BAD')|$(ends)" \
    "one done| * Turning off Fast Startup (/dev/sda2) Warning| * $OPENWARN|REPORT type=warning|REPORT text=$OPENWARN|COMPLETE END"

# ---- failures ---------------------------------------------------------------

for step in select read write after; do
    fresh one
    REGED_HANG=$step deploy
    warned "reged hangs at $step" "$NOREG /dev/sda2"
done
fresh one
REGED_NOWRITE=write deploy
warned "reged writes nothing" "$NOREG /dev/sda2"
fresh one
REGED_LIES=1 deploy
check "the write exits 2 and the value is still 1: read back" "$(calls ^REGED)" \
    "REGED select|REGED read|REGED write|REGED read"
warned "the write exits 2 and the value is still 1" "$NOREG /dev/sda2"
check "a failure: the dots line ends in Failed" "$(said | head -1)" " * Turning off Fast Startup (/dev/sda2) Failed"

fresh one
MOUNT_FAIL=sda3 deploy
check "a partition that does not mount is skipped" "$(hive sda2)|$(calls ^REPORT)|$(ends)" "one done||COMPLETE END"
fresh one
MOUNT_FAIL=sda2 deploy
warned "the Windows partition does not mount" "$NOWIN. Could not mount: /dev/sda2"
fresh one
rm -r "$S/fs/sda2/Windows"
deploy
warned "no Windows" "$NOWIN"
fresh one
rm -r "$S/fs"
deploy
check "no NTFS partition: nothing is mounted" "$(mounts)" ""
warned "no NTFS partition" "$NOWIN"
fresh one
rm -r "$S/fs/sda2/Windows"
OPTION="faststartupoff=1 hostless=1" deploy
check "hostless without a token: a failure ends the script as before" \
    "$(calls '^REPORT\|^HANDLE\|^COMPLETE\|^END')" "REPORT type=warning|REPORT text=$NOWIN"

# ---- a real reged -----------------------------------------------------------

if [[ -z $REAL_REGED ]]; then
    echo "SKIP: no reged on PATH, so no run on a real hive"
else
    H="$S/SYSTEM"
    real() { printf '%s\n' "$@" q y | timeout 30 "$REAL_REGED" -e "$H" 2>/dev/null; }
    # $1 is the control set, $2 the value (- for none), $3 nokey for no Power key
    realHive() {
        cp "$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/BCD" "$H"
        real 'nk Select' 'cd \Select' 'nv 4 Current' 'ed Current' "$1" >/dev/null
        real "nk ControlSet00$1" "cd \\ControlSet00$1" 'nk Control' 'cd Control' 'nk Session Manager' >/dev/null
        [[ $3 == nokey ]] || real "cd \\ControlSet00$1\\Control\\Session Manager" 'nk Power' >/dev/null
        [[ $2 == - ]] || real "cd \\ControlSet00$1\\Control\\Session Manager\\Power" \
            'nv 4 HiberbootEnabled' 'ed HiberbootEnabled' "$2" >/dev/null
        cp "$H" "$H.before"
    }
    # Prints the status, whether the hive changed, and the four bytes of the value.
    realRun() {
        local rc=0
        (. "$S/lib/funcs.sh"; setHiberbootOff "$H") >/dev/null 2>&1
        rc=$?
        cmp -s "$H" "$H.before" && echo -n "$rc same " || echo -n "$rc written "
        real "cd \\ControlSet00$1\\Control\\Session Manager\\Power" 'hex HiberbootEnabled' \
            | sed -n 's/^:00000  \(.. .. .. ..\) .*/\1/p'
    }
    realHive 1 1; check "real hive: value 1" "$(realRun 1)" "0 written 00 00 00 00"
    realHive 1 -; check "real hive: value missing" "$(realRun 1)" "0 written 00 00 00 00"
    realHive 1 0; check "real hive: value 0" "$(realRun 1)" "0 same 00 00 00 00"
    realHive 1 65536; check "real hive: value 65536" "$(realRun 1)" "0 written 00 00 00 00"
    realHive 2 1; check "real hive: control set 2" "$(realRun 2)" "0 written 00 00 00 00"
    realHive 1 - nokey; check "real hive: no Power key" "$(realRun 1)" "1 same "
fi

echo
echo "passed: $PASS   failed: $FAIL"
[[ $FAIL -eq 0 ]]
