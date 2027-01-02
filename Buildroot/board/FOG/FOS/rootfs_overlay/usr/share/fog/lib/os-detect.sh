# Read offline OS metadata on one explicitly selected disk. See docs/os-detection.md.

# os-release is data. Decode its quoting without sourcing it or expanding anything.
osDetectLinux() {
    local root="$1" file="$1/etc/os-release" line key value quote decoded char i
    local -A fields=()
    if [[ ! -e $file && ! -L $file ]]; then
        file="$root/usr/lib/os-release"
        if [[ ! -e $file && ! -L $file ]]; then
            [[ ! -e $root/etc/fstab && ( ! -d $root/etc || ! -d $root/usr ) ]] && return 1
            return 2
        fi
    fi
    # Resolve a conventional absolute vendor link inside the offline root.
    if [[ -L $file && $file == "$root/etc/os-release" &&
        $(readlink "$file") == /usr/lib/os-release ]]; then
        file="$root/usr/lib/os-release"
    fi
    file=$(readlink -f -- "$file") || return 2
    [[ $file == "$root/"* && -f $file && ! -e $root/etc/initrd-release ]] || return 2
    local size
    size=$(stat -c %s -- "$file") || return 2
    (( size > 0 && size <= 65536 )) || return 2
    # Bash drops NULs when reading text. Reject them before parsing.
    LC_ALL=C tr -d '\000' < "$file" | cmp -s -- "$file" - || return 2
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^[[:blank:]]*(#.*)?$ ]] && continue
        [[ $line =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || return 2
        key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
        case $key in ID|ID_LIKE|NAME|VERSION_ID|PRETTY_NAME) ;; *) continue ;; esac
        quote=${value:0:1}
        case $quote in
            "'"|'"')
                [[ ${#value} -ge 2 && ${value: -1} == "$quote" ]] || return 2
                value=${value:1:-1}
                decoded=''
                for ((i=0; i<${#value}; i++)); do
                    char=${value:i:1}
                    [[ $char != "$quote" ]] || return 2
                    if [[ $quote == '"' && $char == '\' ]]; then
                        i=$((i + 1))
                        char=${value:i:1}
                        case $char in '"'|'\'|'$'|'`') ;; *) return 2 ;; esac
                    elif [[ $quote == '"' && ( $char == '$' || $char == '`' ) ]]; then
                        return 2
                    fi
                    decoded+="$char"
                done
                value="$decoded"
                ;;
            *) [[ $value =~ ^[a-zA-Z0-9._-]*$ ]] || return 2 ;;
        esac
        [[ ${#value} -le 240 && ! $value =~ [[:cntrl:]] ]] || return 2
        fields[$key]="$value"
    done < "$file"
    [[ ${fields[ID]:-} =~ ^[a-z0-9._-]+$ && ${fields[NAME]:-} =~ [^[:space:]] &&
        ${fields[VERSION_ID]:-} =~ ^[a-zA-Z0-9._-]*$ ]] || return 2
    # Other systems also publish os-release. Require an identified Linux
    # distribution and reject Debian ports whose metadata names another kernel.
    # A distribution that is not in the list counts when ID_LIKE names one that
    # is, such as Zorin OS (ubuntu debian) or EndeavourOS (arch).
    local id known=0
    local -a ids=()
    read -ra ids <<< "${fields[ID]} ${fields[ID_LIKE]:-}"
    for id in "${ids[@]}"; do
        case $id in
            almalinux|alpine|amzn|arch|centos|debian|fedora|gentoo|kali|linuxmint|manjaro|nixos|ol|opensuse*|pop|raspbian|rhel|rocky|sles|sled|suse|ubuntu|void) known=1 ;;
        esac
    done
    (( known )) || return 3
    case ${fields[NAME],,} in *hurd*|*freebsd*) return 3 ;; esac
    local version="${fields[VERSION_ID]:-}" name="${fields[NAME]}"
    jq -cn --arg id "${fields[ID]}" --arg name "$name" --arg version "$version" \
        --arg display "${fields[PRETTY_NAME]:-$name${version:+ $version}}" \
        '{family:"linux", distribution_id:$id, distribution:$name,
          version:($version | select(length > 0) // null), name:$display}' || return 2
}

# A Btrfs volume often holds the system in a subvolume, beside snapshots of it
# and container layers. The volume is mounted at its top level.
#
# A system counts when it is in the default subvolume (openSUSE), or when its
# own fstab names its subvolume for "/" (Fedora, Ubuntu). At the top level it
# also counts when its fstab names none. One that names another subvolume is a
# snapshot when the same distribution is there. Otherwise the result is unclear.
osDetectBtrfs() {
    local root="$1" list default path wanted id rc
    local -a paths=('')
    default=$(btrfs subvolume get-default "$root") || return 2
    if [[ $default == *' path '* ]]; then default="${default#* path }"; else default=''; fi
    list=$(btrfs subvolume list "$root") || return 2
    while IFS= read -r path; do
        [[ $path != *' path '* ]] || paths+=("${path#* path }")
    done <<< "$list"
    : > "$2/btrfs" || return 2
    for path in "${paths[@]}"; do
        rc=0
        osDetectLinux "$root${path:+/$path}" > "$2/btrfs.one" || rc=$?
        (( rc != 1 )) || continue
        if [[ -z $default || $path != "$default" ]]; then
            wanted=$(osDetectFstabSubvolume "$root${path:+/$path}")
            if [[ $path == */* ]]; then
                [[ $wanted == "$path" ]] || continue
            elif [[ -n $wanted && $wanted != "$path" ]]; then
                (( rc == 0 )) || return 2
                id=$(osDetectLinux "$root/$wanted" | jq -r .distribution_id) || return 2
                [[ -n $id && $id == "$(jq -r .distribution_id "$2/btrfs.one")" ]] || return 2
                continue
            fi
        fi
        (( rc == 0 )) || return "$rc"
        cat -- "$2/btrfs.one" >> "$2/btrfs" || return 2
    done
    [[ -s $2/btrfs ]] || return 1
    cat -- "$2/btrfs"
}

# Prints the subvolume that the fstab of an installation names for "/".
osDetectFstabSubvolume() {
    local file="$1/etc/fstab" device target type options _ option
    local -a list=()
    [[ -f $file && ! -L $file ]] || return 0
    while read -r device target type options _; do
        [[ $device != '#'* && $target == / && $type == btrfs ]] || continue
        IFS=, read -ra list <<< "$options"
        for option in "${list[@]}"; do
            [[ $option == subvol=* ]] || continue
            option=${option#subvol=}
            printf '%s' "${option#/}"
            return 0
        done
    done < "$file"
}

# regedString provides the hive's UTF-16LE bytes. Reject malformed strings and
# control characters before including a value in the capture result.
osDetectRegistryString() {
    regedString "$1" || return "$?"
    # Some writers pad a terminated UTF-16 string with one additional zero byte.
    # Ignore only padding after a complete terminator.
    if (( ${#regValue} % 4 == 2 )) && [[ $regValue == *000000 ]]; then
        regValue=${regValue:0:-2}
    fi
    [[ $regValue =~ ^([0-9A-F]{4})+$ && ${#regValue} -le 2048 ]] || return 2
    local i unit code low
    local -a codepoints=()
    for ((i=0; i<${#regValue}; i+=4)); do
        unit=${regValue:i:4}
        code=$((16#${unit:2:2}${unit:0:2}))
        # Some REG_SZ values omit the final NUL. The stored byte count
        # already bounds the string. Reject NULs embedded within it.
        (( code == 0 && i == ${#regValue} - 4 )) && break
        if (( code >= 0xd800 && code <= 0xdbff )); then
            i=$((i + 4))
            unit=${regValue:i:4}
            [[ ${#unit} == 4 ]] || return 2
            low=$((16#${unit:2:2}${unit:0:2}))
            (( low >= 0xdc00 && low <= 0xdfff )) || return 2
            code=$((0x10000 + (code - 0xd800) * 1024 + low - 0xdc00))
        fi
        (( code >= 32 && (code < 127 || code >= 160) &&
            (code < 0xd800 || code > 0xdfff) )) || return 2
        codepoints+=("$code")
    done
    printf '%s\n' "${codepoints[@]}" | jq -Rsr 'split("\n") | map(select(length > 0) | tonumber) | implode'
}

osDetectWindows() (
    local root="$1" hive key='\Microsoft\Windows NT\CurrentVersion'
    local copy="$2/SOFTWARE" regOut='' regValue='' product edition installation build alternate release generation name kind size header
    local -a windows=() hives=()
    shopt -s nocaseglob nullglob
    windows=("$root"/[W]indows)
    (( ${#windows[@]} )) || return 1
    [[ ${#windows[@]} == 1 && -d ${windows[0]} && ! -L ${windows[0]} ]] || return 2
    hives=("${windows[0]}"/[S]ystem32/[c]onfig/[S]OFTWARE)
    [[ ${#hives[@]} == 1 ]] || return 2
    hive=$(readlink -f -- "${hives[0]}") || return 2
    [[ $hive == "$root/"* && -f $hive ]] || return 2
    size=$(stat -c %s -- "$hive") || return 2
    (( size >= 4096 && size <= 268435456 )) || return 2
    # A hive with mismatched sequence numbers can need transaction-log replay.
    # Its base hive alone is not authoritative.
    header=$(od -An -v -tx1 -N12 -- "$hive") || return 2
    header=${header// /}
    [[ $header =~ ^72656766[0-9a-f]{16}$ && ${header:8:8} == "${header:16:8}" ]] || return 2
    # reged first opens the hive read-write, and its read-only retry is not
    # reliable on NTFS-3G. Only hand it a temporary copy in FOS RAM.
    cp -- "$hive" "$copy" || return 2
    local regStatus=0
    regedRun "$copy" "cd $key" 'hex ProductName' 'hex EditionID' 'hex InstallationType' \
        'hex CurrentBuildNumber' 'hex CurrentBuild' 'hex DisplayVersion' q || regStatus=$?
    rm -f -- "$copy" || return 2
    (( regStatus == 0 )) || return 2
    regedAt "$key" || return 2
    product=$(osDetectRegistryString ProductName) || return 2
    edition=$(osDetectRegistryString EditionID) || return 2
    installation=$(osDetectRegistryString InstallationType) || return 2
    build=$(osDetectRegistryString CurrentBuildNumber) || { [[ $? == 1 ]] || return 2; }
    alternate=$(osDetectRegistryString CurrentBuild) || { [[ $? == 1 ]] || return 2; }
    [[ -z $alternate || -z $build || $alternate == "$build" ]] || return 2
    build=${build:-$alternate}
    [[ $build =~ ^[1-9][0-9]{3,5}$ && $edition =~ ^[a-zA-Z0-9._-]+$ ]] || return 2
    release=$(osDetectRegistryString DisplayVersion) || { [[ $? == 1 ]] || return 2; }
    [[ -z $release || $release =~ ^[0-9]{2}H[12]$ ]] || return 2

    case $installation in
        Client)
            kind=client
            case $build in
                7600|7601) generation=7 ;;
                9200) generation=8 ;;
                9600) generation=8.1 ;;
                10240|10586|14393|15063|16299|17134|17763|18362|18363|19041|19042|19043|19044|19045) generation=10 ;;
                22000|22621|22631|26100|26200|26300|28000) generation=11 ;;
                *) return 2 ;;
            esac
            if [[ $generation == 11 && $product == 'Windows 10 '* ]]; then
                name="Windows 11 ${product#Windows 10 }"
            elif [[ $product == "Windows $generation "* || $product == "Windows $generation" ]]; then
                name="$product"
            else
                return 2
            fi
            ;;
        Server|'Server Core')
            kind=server
            case $build in
                7600|7601) generation='Server 2008 R2' ;;
                9200) generation='Server 2012' ;;
                9600) generation='Server 2012 R2' ;;
                14393) generation='Server 2016' ;;
                17763) generation='Server 2019' ;;
                20348) generation='Server 2022' ;;
                26100) generation='Server 2025' ;;
                *) return 2 ;;
            esac
            [[ $product =~ ^(Microsoft\ )?Windows\ Server([[:space:]]|$) ]] || return 2
            if [[ $product =~ (^|[[:space:]])(20[0-9]{2})([[:space:]]|$) &&
                $generation != "Server ${BASH_REMATCH[2]}"* ]]; then
                return 2
            fi
            [[ $generation == *' R2' || $product != *' R2'* ]] || return 2
            [[ $generation != *' R2' || $product != *'Server 20'* || $product == *' R2'* ]] || return 2
            name="$product"
            ;;
        *) return 2 ;;
    esac
    [[ -z $release || $name == *" $release" ]] || name+=" $release"
    jq -cn --arg kind "$kind" --arg generation "$generation" --arg name "$name" \
        --arg product "$product" --arg edition "$edition" --argjson build "$build" --arg release "$release" \
        '{family:"windows", kind:$kind, generation:$generation, name:$name,
          product_name:$product, edition_id:$edition, build:$build,
          version:($release | select(length > 0) // null)}' || return 2
)

# Only drivers/options that suppress on-disk recovery may be used here.
osDetectVolume() {
    local volume="$1" fs options reader record rc
    # Exit 2 covers an unrecognized signature or inaccessible device. An empty
    # partition gives exit 0 and no type, because blkid knows its table entry.
    if ! fs=$(blkid -p -s TYPE -o value -- "$volume" 2>/dev/null) || [[ -z $fs ]]; then
        osDetectIssue "$volume" unrecognized_volume
        return
    fi
    options=ro,nosuid,nodev,noexec
    case $fs in
        BitLocker|crypto_LUKS) osDetectIssue "$volume" encrypted; return ;;
        swap|swsuspend) return 0 ;;
        LVM2_member)
            if [[ -n $lvmPv ]]; then
                osDetectIssue "$volume" unsupported_lvm
            else
                osDetectLvm "$volume"
            fi
            return
            ;;
        ntfs) options+=,norecover; reader=osDetectWindows ;;
        ext2|ext3|ext4) fs=ext4; options+=,noload; reader=osDetectLinux ;;
        xfs) options+=,norecovery,nouuid; reader=osDetectLinux ;;
        # Data, vendor tools or the boot files of a Raspberry Pi. Only a folder
        # "Windows" can be an installation here, and then the reader decides.
        vfat|exfat) reader=osDetectWindows ;;
        btrfs) options+=,rescue=nologreplay,subvolid=5; reader=osDetectBtrfs ;;
        f2fs) options+=,norecovery; reader=osDetectLinux ;;
        *) osDetectIssue "$volume" unsupported_filesystem; return ;;
    esac

    if [[ $fs == ntfs ]]; then
        ntfs-3g -o "$options" "$volume" "$probeRoot" >/dev/null 2>&1 || {
            osDetectIssue "$volume" mount_failed
            return
        }
    elif ! mount -t "$fs" -o "$options" -- "$volume" "$probeRoot" >/dev/null 2>&1; then
        osDetectIssue "$volume" mount_failed
        return
    fi
    mounted=1
    if [[ $fs == btrfs ]]; then
        # The other disks of this file system were not selected.
        local -a members=("/sys/fs/btrfs"/*/"devices/$(basename -- "$(readlink -f -- "$volume")")")
        # A name with no match stays as the pattern, which does not exist.
        [[ ! -e ${members[0]} ]] || members=("${members[0]%/*}"/*)
        if [[ ! -e ${members[0]} ]] || (( ${#members[@]} != 1 )); then
            umount -- "$probeRoot" >/dev/null 2>&1 || return 1
            mounted=0
            osDetectIssue "$volume" unsupported_filesystem
            return
        fi
    fi
    rc=0
    record=$("$reader" "$probeRoot" "$work" 2>/dev/null) || rc=$?
    umount -- "$probeRoot" >/dev/null 2>&1 || return 1
    mounted=0
    case $rc in
        0) jq -c --arg volume "$volume" '. + {volume:$volume}' <<< "$record" >> "$work/candidates" ;;
        1) return 0 ;;
        3) osDetectIssue "$volume" unsupported_os ;;
        *) osDetectIssue "$volume" invalid_metadata ;;
    esac
}

# LVM reports and activates only this PV. Restrict activation to public linear
# LVs from a complete, single-PV VG, and verify the resulting block device is RO.
# Changing LV permissions with lvchange -pr would write VG metadata.
osDetectLvm() {
    local pv="$1" groups rows vg uuid name lvUuid path layout role active mapping
    groups=$(vgs --readonly --devices "$pv" --noheadings --separator '|' \
        -o vg_name,vg_uuid,pv_count,vg_missing_pv_count 2>/dev/null) || {
        osDetectIssue "$pv" unsupported_lvm
        return
    }
    local groupPattern='^[[:blank:]]*([a-zA-Z0-9+_.-]+)\|([a-zA-Z0-9-]+)\|1\|0[[:blank:]]*$'
    if [[ ! $groups =~ $groupPattern ]]; then
        osDetectIssue "$pv" unsupported_lvm
        return
    fi
    vg=${BASH_REMATCH[1]} uuid=${BASH_REMATCH[2]}
    rows=$(lvs --devices "$pv" --noheadings --separator '|' \
        -o lv_name,lv_uuid,lv_layout,lv_role,lv_active -S "vg_uuid=$uuid" 2>/dev/null) || {
        osDetectIssue "$pv" unsupported_lvm
        return
    }
    [[ -n $rows ]] || { osDetectIssue "$pv" unsupported_lvm; return; }
    while IFS='|' read -r name lvUuid layout role active; do
        name="${name#"${name%%[![:blank:]]*}"}"
        active="${active%"${active##*[![:blank:]]}"}"
        if [[ ! $name =~ ^[a-zA-Z0-9+_.-]+$ || ! $lvUuid =~ ^[a-zA-Z0-9-]+$ ||
            $layout != linear || $role != public || -n $active ]]; then
            osDetectIssue "$pv" unsupported_lvm
            continue
        fi
        local selector="vg_uuid=$uuid && lv_name=$name"
        lvmPv="$pv"
        lvmSelector="$selector"
        # The activation config is process-local. Disable metadata backups and
        # monitoring as well so a short probe cannot start background work.
        if lvchange --devices "$pv" --activationmode complete --monitor n -ay \
            --config "activation{read_only_volume_list=[\"$vg/$name\"]} backup{backup=0 archive=0}" \
            -S "$selector" >/dev/null 2>&1; then
            path="/dev/$vg/$name"
            mapping=$(dmsetup info -c --noheadings -o uuid "$path" 2>/dev/null) || mapping=''
            if [[ $mapping =~ ^[[:blank:]]*LVM-${uuid//-/}${lvUuid//-/}[[:blank:]]*$ &&
                $(blockdev --getro "$path" 2>/dev/null) == 1 ]]; then
                osDetectVolume "$path" || return 1
            else
                osDetectIssue "$pv" activation_failed
            fi
        else
            osDetectIssue "$pv" activation_failed
        fi
        lvchange --devices "$pv" -an -S "$selector" >/dev/null 2>&1 || return 1
        lvmPv='' lvmSelector=''
    done <<< "$rows"
}

osDetectIssue() {
    jq -cn --arg volume "$1" --arg reason "$2" '{volume:$volume, reason:$reason}' >> "$work/issues"
}

# Return one JSON document. Nonzero means the probe itself could not complete
# safely. Consumers must use the exit status and status == "detected".
detectInstalledOS() (
    local disk work probeRoot tree entries volume parttype busy mounted=0 lvmPv='' lvmSelector=''
    [[ $# == 1 && $1 == /dev/* ]] || return 2
    disk=$(readlink -f -- "$1") || return 2
    [[ $disk == /dev/* && -b $disk ]] || return 2
    export LC_ALL=C
    work=$(mktemp -d /tmp/fog-os-detect.XXXXXX) || return 1
    probeRoot="$work/root"
    trap '
        if (( mounted )); then umount -- "$probeRoot" >/dev/null 2>&1 || exit 1; fi
        if [[ -n $lvmSelector ]]; then
            lvchange --devices "$lvmPv" -an -S "$lvmSelector" >/dev/null 2>&1 || exit 1
        fi
        rm -f -- "$work/candidates" "$work/issues" "$work/SOFTWARE" "$work/btrfs" "$work/btrfs.one" || exit 1
        rmdir -- "$probeRoot" "$work" || exit 1
    ' EXIT
    trap 'exit 1' HUP INT TERM
    mkdir -- "$probeRoot" || return 1
    : > "$work/candidates" && : > "$work/issues" || return 1

    tree=$(lsblk --json --paths --tree -o KNAME,TYPE,PARTTYPE,MOUNTPOINTS -- "$disk") || return 1
    entries=$(jq -er --arg disk "$disk" '
      .blockdevices | select(length == 1) | .[0] |
      select(.kname == $disk and .type == "disk") |
      def row: [.kname, (.parttype // "-"),
                (if any(.mountpoints[]?; . != null) or any(.children[]?; .type != "part")
                 then "busy" else "free" end)] | @tsv;
      if any(.mountpoints[]?; . != null) or any(.children[]?; .type != "part")
      then row
      elif (.children // [] | length) == 0 then row
      else .children[] | row end
    ' <<< "$tree") || return 2
    while IFS=$'\t' read -r volume parttype busy; do
        case ${parttype,,} in
            # Extended MBR containers, EFI, BIOS boot, and Microsoft reserved.
            0x5|0xf|0x85|0xef|c12a7328-f81f-11d2-ba4b-00a0c93ec93b|21686148-6449-6e6f-744e-656564454649|e3c9e316-0b5c-4db8-817d-f92df00215ae)
                continue ;;
        esac
        if [[ $busy == busy ]]; then
            osDetectIssue "$volume" in_use || return 1
        else
            osDetectVolume "$volume" || return 1
        fi
    done <<< "$entries"
    jq -cn --arg disk "$disk" --slurpfile candidates "$work/candidates" --slurpfile issues "$work/issues" '
        {schema_version:1, disk:$disk, candidates:$candidates, issues:$issues,
         status:(if ($candidates|length) > 1 then "ambiguous"
                 elif ($issues|length) > 0 then "incomplete"
                 elif ($candidates|length) == 1 then "detected"
                 else "unknown" end)}'
)
