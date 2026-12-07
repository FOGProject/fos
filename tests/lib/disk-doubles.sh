# Shared by the firmware harnesses in tests/checks/ (firmware-update.sh and
# firmware-dbx.sh). Sourced, never run.
#
# A host's disks, modeled on files in $SANDBOX/devs, so no double ever touches
# a real device:
#
#   lsblk  prints $SANDBOX/blockdevs, one "<KNAME> <TYPE>" line per device.
#   blkid -po udev  prints ID_PART_ENTRY_TYPE from devs/<name>.type.
#   dd  reads devs/<name>.img in place of /dev/<name>, with the real dd
#       ($REAL_DD).
#   mount  copies devs/<name>.fs into the mount point. It fails for the device
#       that FAKE_MOUNT_FAIL names (for example sda1).
#   umount  copies a read-write mount back, so what a task writes on the ESP
#       is still there at the next "boot". A read-only mount writes nothing
#       back.
#
# Each double logs its calls in $SANDBOX/<name>.calls, and mount keeps the
# live mounts in $SANDBOX/mounts.
#
#   write_disk_doubles <bin dir>   writes the five doubles
#   disk <name>                    adds a whole disk
#   part <name> <type> <OEM ID>    adds a partition whose bytes 3-10 are the
#                                  OEM ID, with an empty EFI/Boot when the type
#                                  is the ESP's

ESP_TYPE=c12a7328-f81f-11d2-ba4b-00a0c93ec93b
BASIC_TYPE=ebd0a0a2-b9e5-4433-87c0-68b6b72699c7

write_disk_doubles() {
    cat > "$1/lsblk" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/lsblk.calls"
cat "$SANDBOX/blockdevs" 2>/dev/null
EOF
    cat > "$1/blkid" <<'EOF'
#!/bin/bash
dev=${*: -1}
t="$SANDBOX/devs/${dev##*/}.type"
[[ -f $t ]] || exit 2
echo "ID_PART_ENTRY_SCHEME=gpt"
echo "ID_PART_ENTRY_TYPE=$(cat "$t")"
EOF
    cat > "$1/dd" <<'EOF'
#!/bin/bash
args=()
for a in "$@"; do
    if [[ $a == if=/dev/* ]]; then
        echo "${a#if=}" >> "$SANDBOX/dd.calls"
        a="if=$SANDBOX/devs/${a##*/}.img"
    fi
    args+=("$a")
done
exec "$REAL_DD" "${args[@]}"
EOF
    cat > "$1/mount" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/mount.calls"
opts="" prev=""
for a in "$@"; do [[ $prev == -o ]] && opts=$a; prev=$a; done
dev=${*: -2:1} dir=${*: -1}
fs="$SANDBOX/devs/${dev##*/}.fs"
[[ -d $fs && -d $dir && ${FAKE_MOUNT_FAIL:-} != "${dev##*/}" ]] || { echo "mount: $dir: wrong fs type" >&2; exit 32; }
cp -a "$fs/." "$dir/"
echo "$dir ${dev##*/} $opts" >> "$SANDBOX/mounts"
EOF
    cat > "$1/umount" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/umount.calls"
dir=$1
line=$(grep -m1 "^$dir " "$SANDBOX/mounts" 2>/dev/null) || exit 1
read -r _ name opts <<< "$line"
if [[ $opts == *rw* ]]; then
    rm -rf "$SANDBOX/devs/$name.fs"
    mkdir -p "$SANDBOX/devs/$name.fs"
    cp -a "$dir/." "$SANDBOX/devs/$name.fs/"
fi
find "$dir" -mindepth 1 -delete
grep -v "^$dir " "$SANDBOX/mounts" > "$SANDBOX/mounts.tmp"
mv "$SANDBOX/mounts.tmp" "$SANDBOX/mounts"
EOF
    chmod +x "$1/lsblk" "$1/blkid" "$1/dd" "$1/mount" "$1/umount"
}

disk() {
    echo "/dev/$1 disk" >> "$SANDBOX/blockdevs"
    head -c 512 /dev/zero > "$SANDBOX/devs/$1.img"
}

part() {
    echo "/dev/$1 part" >> "$SANDBOX/blockdevs"
    echo "$2" > "$SANDBOX/devs/$1.type"
    { printf '\xeb\x58\x90%s' "$3"; head -c 500 /dev/zero; } > "$SANDBOX/devs/$1.img"
    [[ $2 == "$ESP_TYPE" ]] && mkdir -p "$SANDBOX/devs/$1.fs/EFI/Boot"
    return 0
}
