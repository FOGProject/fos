#!/bin/bash
# The Windows password reset (fos#396), with the real bin/fog.chntpw and doubles
# for the tools.
#
#  1. An NTFS partition is mounted with ntfs-3g and remove_hiberfile, as in the
#     other tasks. No mount goes without a type.
#  2. A mount that fails is told on the screen, with the reason.
#  3. The exit status of chntpw decides: 2 is a written file, 0 is an account
#     that is not there, 1 is an error.
#  4. The partition is unmounted before the task says that it is complete.
#  5. A task that changed no password ends in an error.
#  6. A BitLocker partition is named and never mounted.
#
# Usage: bash tests/checks/password-reset.sh
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT
fails=0
note() {
    if [[ $2 == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=1; fi
}

cat > "$WORK/funcs.sh" <<'EOS'
clearScreen() { :; }; displayBanner() { :; }; debugPause() { :; }; startOrStop() { :; }
dots() { printf '%s... ' "$*"; }
getHardDisk() { hd=/dev/zz; }; getPartitions() { parts="$PARTS"; }
hasBitlockerSignature() { [[ $1 == *locked* ]]; }
fsTypeSetting() { case $1 in *win*|*data*) fstype=ntfs ;; *esp*) fstype=fat ;; *) fstype=imager ;; esac; }
getSAMLoc() { sam=""; [[ $mounted != *win* ]] || sam="$SAM"; }
ntfs-3g() { log "ntfs-3g $1 $2 ${3##*/}"; domount "$3"; }
mount() { log "mount $*"; domount "${@: -2:1}"; }
domount() { [[ $1 != *bad* ]] || { echo "the reason"; return 1; }; mounted=$1; }
umount() { [[ -z $mounted ]] || log "umount ${mounted##*/}"; mounted=""; [[ -z $UMOUNTBAD ]]; }
chntpw() { log "chntpw $2"; return "${RC:-2}"; }
log() { echo "$*" >> "$LOG"; }
handleError() { log ERROR; echo "ERROR $1"; exit 1; }
EOS
: > "$WORK/sam"
echo 'log COMPLETE' > "$WORK/complete"
sed -e "s#/usr/share/fog/lib/funcs.sh#$WORK/funcs.sh#; s#/bin/fog.nonimgcomplete#$WORK/complete#; s#/usr/share/fog/lib/EOFCHNTPW#/dev/null#" \
    -e "s#/ntfs#$WORK/ntfs#g; s#/tmp/mount-output#$WORK/mount-output#g" "$OVERLAY/bin/fog.chntpw" > "$WORK/run"
run() { # run <partition>...: what the task did; the screen goes to $WORK/screen
    : > "$WORK/log"
    PARTS="$*" LOG="$WORK/log" SAM="$WORK/sam" winuser=bob bash "$WORK/run" > "$WORK/screen" 2>&1
    sed "s#$WORK##g" "$WORK/log" | paste -sd'|'
}
says() { grep -q "$1" "$WORK/screen" && echo yes; }
win="ntfs-3g -o remove_hiberfile,rw win|chntpw bob"

note "NTFS is mounted with ntfs-3g and remove_hiberfile" "$(run win)" "$win|umount win|COMPLETE"
note "only NTFS and FAT are mounted, always with a type" "$(run msr esp win)" "mount -t vfat -o rw esp /ntfs|umount esp|$win|umount win|COMPLETE"
note "each Windows on the disk is changed" "$(run win data win2)" \
    "$win|umount win|ntfs-3g -o remove_hiberfile,rw data|umount data|${win/win|/win2|}|umount win2|COMPLETE"
note "a mount that fails stops the task" "$(run badwin)" "ntfs-3g -o remove_hiberfile,rw badwin|ERROR"
note "the screen has the reason" "$(says 'Reason: the reason')" yes
note "an unmount that fails is not called complete" "$(UMOUNTBAD=1 run win)" "$win|umount win|ERROR"
note "an account that is not there is an error" "$(RC=0 run win)" "$win|umount win|ERROR"
note "the screen says that no password was changed" "$(says 'No password was changed')" yes
note "chntpw could not open the file" "$(RC=1 run win)" "$win|ERROR"
note "a disk without Windows is an error" "$(run data)" "ntfs-3g -o remove_hiberfile,rw data|umount data|ERROR"
note "BitLocker is never mounted" "$(run lockedwin)" "ERROR"
note "the screen names the BitLocker partition" "$(says 'BitLocker is on: lockedwin')" yes
note "a BitLocker data partition does not stop the rest" "$(run lockeddata win)" "$win|umount win|COMPLETE"

# The class: no script of FOS mounts a disk without naming the type
note "no mount in the overlay goes without a type" \
    "$(cd "$OVERLAY" && grep -rnIE '(^|[;&|(] *|if !? *|! *)mount +(-o|"?\$|/dev)' bin usr/share/fog etc | grep -v 'remount,')" ""

exit $fails
