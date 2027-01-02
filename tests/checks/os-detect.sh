#!/bin/bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"
. "$LIB/os-detect.sh"
eval "$(tr -d '\r' < "$LIB/funcs.sh" | sed -n '/^regedString() {/,/^}/p; /^regedAt() {/,/^}/p')"
S="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$S"' EXIT

mkdir -p "$S/linux/etc" "$S/linux/usr/lib" "$S/windows/Windows/system32/config"
cat > "$S/linux/usr/lib/os-release" <<'EOF'
NAME="Rocky Linux"
ID=rocky
VERSION_ID="9.6"
PRETTY_NAME="Rocky Linux 9.6 (Blue Onyx)"
EOF
ln -s ../usr/lib/os-release "$S/linux/etc/os-release"
osDetectLinux "$S/linux" | jq -e '.family=="linux" and .distribution_id=="rocky" and
    .version=="9.6" and .name=="Rocky Linux 9.6 (Blue Onyx)"' >/dev/null
ln -sfn /usr/lib/os-release "$S/linux/etc/os-release"
osDetectLinux "$S/linux" | jq -e '.distribution=="Rocky Linux"' >/dev/null
rm "$S/linux/etc/os-release"
printf 'ID=arch\nNAME="Arch Linux"\n' > "$S/linux/etc/os-release"
osDetectLinux "$S/linux" | jq -e '.version==null and .name=="Arch Linux"' >/dev/null
printf 'ID=zorin\nID_LIKE="ubuntu debian"\nNAME="Zorin OS"\nVERSION_ID="17"\n' > "$S/linux/etc/os-release"
osDetectLinux "$S/linux" | jq -e '.distribution_id=="zorin" and .name=="Zorin OS 17"' >/dev/null
for like in '' 'ID_LIKE="bsd unix"'; do
    printf 'ID=freebsd\n%s\nNAME=FreeBSD\n' "$like" > "$S/linux/etc/os-release"
    rc=0
    osDetectLinux "$S/linux" >/dev/null || rc=$?
    [[ $rc == 3 ]]
done
printf 'ID=bad\nNAME="$(touch %s/executed)"\n' "$S" > "$S/linux/etc/os-release"
rc=0
osDetectLinux "$S/linux" >/dev/null || rc=$?
[[ $rc == 2 && ! -e $S/executed ]]
printf 'ID=bad\000data\nNAME=Bad\n' > "$S/linux/etc/os-release"
rc=0
osDetectLinux "$S/linux" >/dev/null || rc=$?
[[ $rc == 2 ]]
rm "$S/linux/etc/os-release"
ln -s "$S/outside" "$S/linux/etc/os-release"
printf 'ID=outside\nNAME=Outside\n' > "$S/outside"
rc=0
osDetectLinux "$S/linux" >/dev/null || rc=$?
[[ $rc == 2 ]]

hive="$S/windows/Windows/system32/config/SOFTWARE"
printf 'regf\001\000\000\000\001\000\000\000' > "$hive"
truncate -s 4096 "$hive"
regedRun() {
    [[ $1 == "$S/SOFTWARE" && -f $1 ]] || return 1
    local path="$2" key value bytes offset line
    shift 2
    regOut=''
    for key in ProductName EditionID InstallationType CurrentBuildNumber CurrentBuild DisplayVersion; do
        case $key in
            ProductName) value="$productName" ;;
            EditionID) value="$editionId" ;;
            InstallationType) value="$installationType" ;;
            CurrentBuildNumber) value="$currentBuild" ;;
            CurrentBuild) value="$otherBuild" ;;
            DisplayVersion) value="$displayVersion" ;;
        esac
        if [[ -z $value ]]; then
            regOut+=$'\n'"No such value <$key>"
            continue
        fi
        bytes=$( { printf '%s' "$value" | iconv -f UTF-8 -t UTF-16LE; printf '%b' "${stringEnd:-\\000\\000}"; } |
            od -An -v -tx1 -w16 | tr '[:lower:]' '[:upper:]')
        regOut+=$'\n'"Value <$key> of type REG_SZ (1),"
        offset=0
        while IFS= read -r line; do
            printf -v line '\n:%05X %s ' "$offset" "$line"
            regOut+="$line"
            offset=$((offset + 16))
        done <<< "$bytes"
    done
    regOut+=$'\n'"${path#cd }> "
}

installationType=Client editionId=Professional displayVersion='' otherBuild=''
while IFS='|' read -r currentBuild productName generation; do
    osDetectWindows "$S/windows" "$S" | jq -e --arg generation "$generation" \
        '.family=="windows" and .kind=="client" and .generation==$generation and
         .edition_id=="Professional"' >/dev/null
done <<'EOF'
7601|Windows 7 Professional|7
9200|Windows 8 Pro|8
9600|Windows 8.1 Pro|8.1
19045|Windows 10 Pro|10
26100|Windows 10 Pro|11
EOF
currentBuild=26100 displayVersion=24H2 productName='Windows 10 Pro'
stringEnd='\000\000\000'
osDetectWindows "$S/windows" "$S" | jq -e '.name=="Windows 11 Pro 24H2" and
    .product_name=="Windows 10 Pro" and .build==26100' >/dev/null
unset stringEnd
[[ ! -e $S/SOFTWARE ]]
productName='Windows 11 Pro Éducation 😀'
osDetectWindows "$S/windows" "$S" | jq -e '.name=="Windows 11 Pro Éducation 😀 24H2"' >/dev/null
productName='Windows Server 2025 Datacenter' editionId=ServerDatacenter installationType='Server Core'
osDetectWindows "$S/windows" "$S" | jq -e '.kind=="server" and .generation=="Server 2025" and
    .edition_id=="ServerDatacenter"' >/dev/null
productName='Windows Server 2022 Datacenter'
rc=0
osDetectWindows "$S/windows" "$S" >/dev/null || rc=$?
[[ $rc == 2 ]]
productName='Windows Server 2025 Datacenter' otherBuild=20348
rc=0
osDetectWindows "$S/windows" "$S" >/dev/null || rc=$?
[[ $rc == 2 ]]
otherBuild='' currentBuild=88000
rc=0
osDetectWindows "$S/windows" "$S" >/dev/null || rc=$?
[[ $rc == 2 ]]
printf 'regf\001\000\000\000\002\000\000\000' | dd of="$hive" conv=notrunc status=none
currentBuild=26100
rc=0
osDetectWindows "$S/windows" "$S" >/dev/null || rc=$?
[[ $rc == 2 ]]

# A volume with no Windows folder is not an issue, and one with no type is.
blkid() { printf '%s' "$volumeType"; }
mount() { :; }
umount() { :; }
work="$S/work" probeRoot="$S/volume" mounted=0 lvmPv=''
mkdir -p "$work" "$probeRoot/HP_TOOLS"
while IFS='|' read -r volumeType folder want; do
    : > "$work/issues"
    rm -rf -- "$probeRoot/Windows"
    [[ -z $folder ]] || mkdir "$probeRoot/$folder"
    osDetectVolume /dev/fixture1
    [[ $(jq -r .reason "$work/issues") == "$want" ]]
done <<'EOF'
vfat||
exfat||
vfat|Windows|invalid_metadata
||unrecognized_volume
zfs_member||unsupported_filesystem
EOF

# The subvolume that the fstab names for "/".
while IFS='|' read -r line want; do
    printf '# / btrfs subvol=comment\n%s\n' "$line" > "$S/linux/etc/fstab"
    [[ $(osDetectFstabSubvolume "$S/linux") == "$want" ]]
done <<'EOF'
UUID=1 / btrfs subvol=root,compress=zstd:1 0 0|root
UUID=1 / btrfs defaults,subvol=/@ 0 1|@
UUID=1 / btrfs defaults 0 0|
UUID=1 / btrfs subvol=*,ro 0 0|*
UUID=1 /home btrfs subvol=home 0 0|
UUID=1 / ext4 defaults 0 1|
EOF
echo "OS detection metadata checks passed"
