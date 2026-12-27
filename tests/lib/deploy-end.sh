# shellcheck shell=bash
#
# Sandbox for a check that runs the end of a deploy: putDataBack in the shipped
# fog.download and what follows, with the shipped performRestore(),
# getValidRestorePartitions(), restorePartition(), completeTasking() and
# reportToServer(), in a sandbox copy with the paths rewritten. Sourced by
# tests/checks/fast-startup-off.sh and tests/checks/hostname.sh.
#
# The caller sets OVERLAY and defines its own reged double. It can add to
# $S/doubles.sh. Doubles on PATH stand in for the disk:
#
#   lsblk     prints the partitions of a disk from parts/<disk>
#   blkid     prints ntfs for a partition that has a folder in fs/
#   ntfs-3g   makes the mount point a link to fs/<partition>
#
# A hive file holds the name of a hive in the fixture of the caller, and "done"
# after a write.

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

S="$(mktemp -d)" || exit 1
export S
trap 'rm -rf "${S:?}"' EXIT

double() {
    { echo '#!/bin/bash'; cat; } > "$S/bin/$1"
    chmod +x "$S/bin/$1"
}
mkdir -p "$S/lib" "$S/bin" "$S/tmp"
# /tmp/ first: $S is itself under /tmp, so a later rule would be rewritten.
for lib in "$OVERLAY"/usr/share/fog/lib/*.sh; do
    sed -e "s#/tmp/#$S/tmp/#g" \
        -e "s#/usr/share/fog/lib/#$S/lib/#g" \
        -e "s#/proc/cmdline#$S/cmdline#g" \
        -e "s#/images/postdownloadscripts/#$S/postdownload/#g" \
        -e "s#\. /bin/fog\.imgcomplete#. $S/fog.imgcomplete#g" \
        -e "s#\([\" ]\)/ntfs\([/ ]\)#\1$S/ntfs\2#g" \
        "$lib" > "$S/lib/${lib##*/}"
done
awk '/^putDataBack\(\) \{$/ { on = 1 } on' "$OVERLAY/bin/fog.download" > "$S/download.sh"
echo 'echo COMPLETE >> "$S/calls"' > "$S/fog.imgcomplete"

double lsblk <<'EOF'
disk=${*: -1}
while read -r part; do echo "$part part"; done < "$S/parts/${disk##*/}"
EOF
double blkid <<'EOF'
part=${*: -1}
[[ -d $S/fs/${part##*/} ]] && echo "ID_FS_TYPE=ntfs"
exit 0
EOF
double ntfs-3g <<'EOF'
echo "MOUNT $*" >> "$S/calls"
part=${3##*/}
[[ $1 == -o && $2 == remove_hiberfile,rw && $4 == "$S/ntfs" ]] || exit 1
if [[ " $MOUNT_FAIL " == *" $part "* || -e $S/mounted ]]; then
    echo "NTFS signature is missing."
    exit 1
fi
rmdir "$S/ntfs" && ln -s "$S/fs/$part" "$S/ntfs"
touch "$S/mounted"
EOF
double umount <<'EOF'
[[ -e $S/mounted && $1 == "$S/ntfs" ]] || exit 1
echo UMOUNT >> "$S/calls"
rm "$S/ntfs" "$S/mounted"
mkdir "$S/ntfs"
EOF
double timeout <<'EOF'
echo "TIMEOUT $1 $2 $3 $4" >> "$S/calls"
shift 3
exec "$@"
EOF
double fog.curl <<'EOF'
for a in "$@"; do
    case $a in type=*|text=*) echo "REPORT $a" >> "$S/calls" ;; esac
done
EOF
double usleep <<< 'exit 0'
# What the lifted code calls and these checks do not test.
cat > "$S/doubles.sh" <<'EOF'
say() { echo "$*" >> "$S/calls"; }
findHDDInfo() { :; }
checkImageDisks() { :; }
verifyImageDisks() { :; }
diskHealthCheck() { :; }
verifySelectedDisk() { :; }
mcConnectFirst() { :; }
preparePartitions() { :; }
runPartprobe() { :; }
writeImage() { say "WRITE $2"; }
resetFlag() { :; }
getDiskFromPartition() { disk=/dev/sda; }
expandPartition() { :; }
restoreEBR() { :; }
fixWin7boot() { :; }
restoreUUIDInformation() { :; }
makeAllSwapSystems() { :; }
restoreHybridMBR() { :; }
contentCleanup() { :; }
killStatusReporter() { :; }
fosScriptsFromServer() { return 1; }
handleError() { say "HANDLEERROR $1"; exit 1; }
handleWarning() { say "HANDLEWARNING $1"; }
EOF

# Puts a Windows with the named hive on a partition.
windows() { mkdir -p "$S/fs/$1/Windows/System32/config"; echo "$2" > "$S/fs/$1/Windows/System32/config/SYSTEM"; }
# What the hive on a partition holds now.
hive() { cat "$S/fs/$1/Windows/System32/config/SYSTEM"; }
# One disk: sda1 is the ESP, sda2 is Windows, sda3 is an NTFS recovery
# partition. The image holds the three of them. $1 is the hive
fresh() {
    rm -rf "${S:?}/fs" "$S/parts" "$S/image" "$S/ntfs" "$S/mounted" "$S/postdownload"
    mkdir -p "$S/fs/sda3/Recovery" "$S/parts" "$S/image" "$S/ntfs" "$S/postdownload"
    printf '/dev/sda%s\n' 1 2 3 > "$S/parts/sda"
    # x is a raw image.
    touch "$S/image/"{d1p{1,2,3}.img,x}
    windows sda2 "$1"
}
# Runs the deploy. $@ are name=value settings for the shell of fog.download.
# OPTION is for the kernel line, as from the server.
deploy() {
    : > "$S/calls"
    echo "loglevel=3 web=http://fog.example/fog/ type=down $OPTION" > "$S/cmdline"
    (
        ulimit -t 30
        PATH="$S/bin:$PATH"
        . "$S/lib/funcs.sh"
        . "$S/doubles.sh"
        hd=/dev/sda disks=/dev/sda imgType=n imgPartitionType=all osClass=winmodern
        mc=no nombr="" isdebug="" contentDeploy=0 imgFormat=0 img=x imagePath="$S/image"
        for setting in "$@"; do
            declare "$setting"
        done
        . "$S/download.sh"
        echo END >> "$S/calls"
    ) > "$S/out" 2>&1 </dev/null
}
calls() { grep "$1" "$S/calls" | tr '\n' '|' | sed "s#$S##g; s/|\$//"; }
mounts() { grep '^MOUNT' "$S/calls" | cut -d' ' -f4 | tr '\n' ' ' | sed 's/ $//'; }
ends() { tail -2 "$S/calls" | tr '\n' ' ' | sed 's/ $//'; }
