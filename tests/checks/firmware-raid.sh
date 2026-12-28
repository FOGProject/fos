#!/bin/bash
#
# Assertion harness for Intel firmware RAID handling (fogproject#2269).
#
#   tests/checks/firmware-raid.sh   # run all cases, exit non-zero on any failure
#
# An unregistered host cannot carry mdraid=true, so a Dell shipped with
# "RAID On" and an Intel RST array could not deploy to the array. Two parts
# fix that, and this harness locks both:
#
#   1. assembleFirmwareRaid() (called by S99fog when mdraid is not true or
#      false) assembles only IMSM containers and their volumes, only when
#      mdadm reports an Intel RAID platform, and always with --no-degraded.
#      Native md and DDF arrays in the same scan stay out of the config.
#   2. getHardDisk() never chooses a whole disk that an md device holds. The
#      md volume is chosen instead. This applies to any md array, so it also
#      fixes a whole-disk native array assembled by mdraid=true, where the
#      first member used to win. When every disk is a held member (the volume
#      did not start), a capture or a deploy stops with an error, and any
#      other task still gets the members.
#
# Mechanism mirrors tests/checks/primary-disk-dedup.sh: source a sandbox copy
# of the library, PATH-shadow mdadm, lsblk and blockdev, and point
# /sys/block at a fake tree for the real mdHolders(). The getHardDisk() cases
# then override mdHolders() and handleError(). The mdadm --examine --scan
# lines are copied from mdadm 4.3's printers, not written from memory:
# super-intel.c brief_examine_super_imsm() prints
#   ARRAY metadata=imsm UUID=%s
# and brief_examine_subarrays_imsm() then prints, for each volume,
#   ARRAY /dev/md/%.16s container=%s member=%d UUID=%s
# with the container's own UUID. Examine.c calls the first, then the second.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#/tmp/mdadm\.imsm\.conf#$SANDBOX/mdadm.imsm.conf#" \
    -e "s#/sys/block/#$SANDBOX/sys/block/#" \
    -e "s#/sys/bus/pci/devices/#$SANDBOX/sys/bus/pci/devices/#" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

# A fake PCI tree for intelRaidControllers(). The vendor and class values are
# the ones the Precision 3640 in fogproject#2269 reports: the Comet Lake
# PCH-H controller 00:17.0 in RAID mode (class 0x010400) and its USB host
# (0x0c0330). A non-Intel RAID card (0x10de) must not count.
mkpci() { # mkpci <addr> <vendor> <class>
    mkdir -p "$SANDBOX/sys/bus/pci/devices/$1"
    echo "$2" > "$SANDBOX/sys/bus/pci/devices/$1/vendor"
    echo "$3" > "$SANDBOX/sys/bus/pci/devices/$1/class"
}
mkpci 0000:00:14.0 0x8086 0x0c0330
mkpci 0000:00:17.0 0x8086 0x010400
mkpci 0000:01:00.0 0x10de 0x010400

# A fake sysfs for the real mdHolders(): nvme0n1 is held by the container and
# the volume, sda by an LVM device-mapper volume (whole-disk PV), sdb by
# nothing.
mkdir -p "$SANDBOX/sys/block/nvme0n1/holders/md126" \
         "$SANDBOX/sys/block/nvme0n1/holders/md127" \
         "$SANDBOX/sys/block/sda/holders/dm-0" \
         "$SANDBOX/sys/block/sdb/holders"

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
export MDADM_LOG="$SANDBOX/mdadm.log"

# mdadm double. FAKE_PLATFORM=0 makes --detail-platform fail, as it does on a
# machine without Intel RAID enabled. FAKE_SCAN picks the --examine output.
cat > "$STUBBIN/mdadm" <<'STUB'
#!/bin/bash
echo "$*" >> "$MDADM_LOG"
case "$*" in
    *--detail-platform*)
        [[ $FAKE_PLATFORM == 1 ]] && exit 0
        exit 2
        ;;
    *--examine*)
        case $FAKE_SCAN in
            mixed)
                echo 'ARRAY /dev/md/0  metadata=1.2 UUID=11111111:11111111:11111111:11111111 name=srv:0'
                echo 'ARRAY metadata=imsm UUID=aaaaaaaa:aaaaaaaa:aaaaaaaa:aaaaaaaa'
                echo 'ARRAY /dev/md/Volume0 container=aaaaaaaa:aaaaaaaa:aaaaaaaa:aaaaaaaa member=0 UUID=bbbbbbbb:bbbbbbbb:bbbbbbbb:bbbbbbbb'
                echo 'ARRAY metadata=ddf UUID=cccccccc:cccccccc:cccccccc:cccccccc'
                echo 'ARRAY /dev/md/ddf0 container=cccccccc:cccccccc:cccccccc:cccccccc member=0 UUID=dddddddd:dddddddd:dddddddd:dddddddd'
                ;;
            native)
                echo 'ARRAY /dev/md/0  metadata=1.2 UUID=11111111:11111111:11111111:11111111 name=srv:0'
                ;;
        esac
        ;;
esac
exit 0
STUB

# lsblk and blockdev double: two NVMe members, the IMSM container (0B), and
# the RAID 1 volume. FAKE_NO_VOLUME drops the volume and the container, the
# shape of a degraded array that --no-degraded left stopped. The md devices
# list last, as on a real boot: S99fog assembles them after udev settles.
# FAKE_EXTRA_DISK adds an internal SATA disk and FAKE_USB a USB stick, both
# listed first, so neither can win by enumeration order alone.
cat > "$STUBBIN/lsblk" <<'STUB'
#!/bin/bash
case "$*" in
    *KNAME,SIZE*)
        # FAKE_NO_DISK: the 3640 in "RAID On". Only the empty SD card reader
        # (0B) shows; the NVMe is hidden behind the controller.
        [[ -n $FAKE_NO_DISK ]] && { printf '/dev/sda 0B\n'; exit 0; }
        [[ -n $FAKE_EXTRA_DISK ]] && printf '/dev/sda 500G\n'
        [[ -n $FAKE_USB ]] && printf '/dev/sdb 32G\n'
        printf '/dev/nvme0n1 1T\n/dev/nvme1n1 1T\n'
        [[ -z $FAKE_NO_VOLUME ]] && printf '/dev/md127 0B\n/dev/md126 1T\n'
        ;;
    *TRAN,RM*)
        case "${@: -1}" in
            /dev/nvme*) printf 'TRAN="nvme" RM="0"\n' ;;
            /dev/sda)   printf 'TRAN="sata" RM="0"\n' ;;
            /dev/sdb)   printf 'TRAN="usb" RM="1"\n' ;;
            *)          printf 'TRAN="" RM="0"\n' ;;
        esac
        ;;
    *SERIAL,WWN*)
        printf 'SERIAL="" WWN=""\n'
        ;;
esac
STUB
cat > "$STUBBIN/blockdev" <<'STUB'
#!/bin/bash
echo 1000204886016
STUB
cat > "$STUBBIN/blkid" <<'STUB'
#!/bin/bash
exit 2
STUB
chmod +x "$STUBBIN"/*
export PATH="$STUBBIN:$PATH"

# shellcheck disable=SC1090
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
handleError() { echo "ABORT: $*"; return 1; }

fail=0
ok()  { echo "ok    $1"; }
bad() { echo "FAIL  $1"; [[ -n $2 ]] && echo "      $2"; fail=1; }

# ---------------------------------------------------------------------------
# 0. The real mdHolders() against the fake sysfs, before the double below
#    replaces it for the getHardDisk() cases.
# ---------------------------------------------------------------------------
got=$(mdHolders /dev/nvme0n1 | xargs)
[[ $got == "md126 md127" ]] &&
    ok "mdHolders: a member disk lists its md holders" ||
    bad "mdHolders: a member disk lists its md holders" "got: '$got'"
got=$(mdHolders /dev/sda)
[[ -z $got ]] &&
    ok "mdHolders: a whole-disk LVM PV (dm holder) is not a member" ||
    bad "mdHolders: a whole-disk LVM PV (dm holder) is not a member" "got: '$got'"
got=$(mdHolders /dev/sdb)
[[ -z $got ]] &&
    ok "mdHolders: a disk with no holders is not a member" ||
    bad "mdHolders: a disk with no holders is not a member" "got: '$got'"

# The two NVMe disks are members held by the container and the volume.
# FAKE_NO_HOLDERS: nothing is held, the shape of a partition-level native
# array under mdraid=true.
mdHolders() {
    [[ -n $FAKE_NO_HOLDERS ]] && return
    case $1 in
        /dev/nvme0n1|/dev/nvme1n1)
            if [[ -n $FAKE_NO_VOLUME ]]; then echo md127; else printf 'md126\nmd127\n'; fi
            ;;
    esac
}

# ---------------------------------------------------------------------------
# 1. assembleFirmwareRaid
# ---------------------------------------------------------------------------
afr() { # afr <platform> <scan>: run it, leave the log and the config behind
    : > "$MDADM_LOG"
    rm -f "$SANDBOX/mdadm.imsm.conf"
    FAKE_PLATFORM=$1 FAKE_SCAN=$2 assembleFirmwareRaid >/dev/null 2>&1
}

afr 0 mixed
if grep -q -- '--assemble' "$MDADM_LOG"; then
    bad "no Intel RAID platform: nothing assembles" "$(cat "$MDADM_LOG")"
else
    ok "no Intel RAID platform: nothing assembles"
fi
grep -q -- '--examine' "$MDADM_LOG" &&
    bad "no Intel RAID platform: the disks are not even scanned" ||
    ok "no Intel RAID platform: the disks are not even scanned"

afr 1 native
grep -q -- '--assemble' "$MDADM_LOG" &&
    bad "platform, native md only: nothing assembles (forums 18202 stays gated)" ||
    ok "platform, native md only: nothing assembles (forums 18202 stays gated)"

afr 1 ""
grep -q -- '--assemble' "$MDADM_LOG" &&
    bad "platform, no RAID metadata (one SSD behind VMD): nothing assembles" ||
    ok "platform, no RAID metadata (one SSD behind VMD): nothing assembles"

afr 1 mixed
conf="$SANDBOX/mdadm.imsm.conf"
want="ARRAY metadata=imsm UUID=aaaaaaaa:aaaaaaaa:aaaaaaaa:aaaaaaaa
ARRAY /dev/md/Volume0 container=aaaaaaaa:aaaaaaaa:aaaaaaaa:aaaaaaaa member=0 UUID=bbbbbbbb:bbbbbbbb:bbbbbbbb:bbbbbbbb"
if [[ "$(cat "$conf" 2>/dev/null)" == "$want" ]]; then
    ok "mixed scan: the config holds the IMSM container and its volume only"
else
    bad "mixed scan: the config holds the IMSM container and its volume only" "got: $(cat "$conf" 2>/dev/null)"
fi
asm=$(grep -- '--assemble' "$MDADM_LOG")
if [[ $asm == *--scan* && $asm == *--no-degraded* && $asm == *"--config=$conf"* ]]; then
    ok "assembly reads only that config, with --no-degraded"
else
    bad "assembly reads only that config, with --no-degraded" "got: '$asm'"
fi

# ---------------------------------------------------------------------------
# 2. getHardDisk with held members
# ---------------------------------------------------------------------------
ghd() { # ghd <type> -> prints "hd|disks" or the ABORT line
    fdrive=""; imgType="n"; type="$1"; largesize=""; smallsize=""
    hd=""; disks=""
    local out
    out=$(getHardDisk 2>&1; echo "hd=$hd|disks=$disks")
    echo "$out" | grep -m1 '^ABORT' || echo "$out" | tail -1
}

got=$(ghd down)
[[ $got == "hd=/dev/md126|disks=/dev/md126" ]] &&
    ok "array running: deploy chooses the md volume, not a member" ||
    bad "array running: deploy chooses the md volume, not a member" "got: $got"

got=$(FAKE_EXTRA_DISK=1 ghd up)
[[ $got == "hd=/dev/md126|disks=/dev/md126" ]] &&
    ok "array running plus a plain disk: members still skipped, volume first" ||
    bad "array running plus a plain disk: members still skipped, volume first" "got: $got"

got=$(FAKE_USB=1 ghd down)
[[ $got == "hd=/dev/md126|disks=/dev/md126" ]] &&
    ok "array running plus a USB stick: deploy chooses the md volume" ||
    bad "array running plus a USB stick: deploy chooses the md volume" "got: $got"

got=$(FAKE_NO_VOLUME=1 FAKE_EXTRA_DISK=1 ghd down)
[[ $got == ABORT:* ]] &&
    ok "volume stopped plus a plain disk: deploy refuses, no other disk" ||
    bad "volume stopped plus a plain disk: deploy refuses, no other disk" "got: $got"

got=$(FAKE_NO_VOLUME=1 FAKE_USB=1 ghd up)
[[ $got == ABORT:* ]] &&
    ok "volume stopped plus a USB stick: capture refuses (fogproject #778 class)" ||
    bad "volume stopped plus a USB stick: capture refuses (fogproject #778 class)" "got: $got"

got=$(FAKE_NO_VOLUME=1 FAKE_EXTRA_DISK=1 ghd "")
[[ $got == "hd=/dev/sda|disks=/dev/sda" ]] &&
    ok "volume stopped plus a plain disk: inventory gets the plain disk" ||
    bad "volume stopped plus a plain disk: inventory gets the plain disk" "got: $got"

got=$(FAKE_NO_VOLUME=1 FAKE_USB=1 ghd "")
[[ $got == "hd=/dev/nvme0n1|disks=/dev/nvme0n1" ]] &&
    ok "volume stopped plus a USB stick: a wipe gets a member, never the stick" ||
    bad "volume stopped plus a USB stick: a wipe gets a member, never the stick" "got: $got"

got=$(FAKE_NO_HOLDERS=1 ghd down)
[[ $got == "hd=/dev/nvme0n1|disks=/dev/nvme0n1" ]] &&
    ok "no held members: md devices are not moved first (old order kept)" ||
    bad "no held members: md devices are not moved first (old order kept)" "got: $got"

got=$(FAKE_NO_VOLUME=1 ghd down)
[[ $got == ABORT:*"not running: /dev/nvme0n1 /dev/nvme1n1"*mdraid=false* ]] &&
    ok "volume stopped: deploy refuses, names the members and mdraid=false" ||
    bad "volume stopped: deploy refuses, names the members and mdraid=false" "got: $got"

got=$(FAKE_NO_VOLUME=1 ghd up)
[[ $got == ABORT:* ]] &&
    ok "volume stopped: capture refuses" ||
    bad "volume stopped: capture refuses" "got: $got"

got=$(FAKE_NO_VOLUME=1 ghd "")
[[ $got == "hd=/dev/nvme0n1|disks=/dev/nvme0n1" ]] &&
    ok "volume stopped: inventory and registration still get a disk" ||
    bad "volume stopped: inventory and registration still get a disk" "got: $got"

# Volume stopped, a non-imaging task, Host Primary Disk names a member: it
# still matches, because the members went back into the pool.
fdrive="/dev/nvme1n1"; imgType="n"; type=""; hd=""; disks=""
FAKE_NO_VOLUME=1 getHardDisk >/dev/null 2>&1
[[ $hd == /dev/nvme1n1 ]] &&
    ok "volume stopped: a non-imaging task still matches Host Primary Disk" ||
    bad "volume stopped: a non-imaging task still matches Host Primary Disk" "hd=$hd disks=$disks"

# Host Primary Disk naming the volume still matches it.
fdrive="/dev/md126"; imgType="n"; type="down"; hd=""; disks=""
getHardDisk >/dev/null 2>&1
[[ $hd == /dev/md126 && $disks != *nvme* ]] &&
    ok "Host Primary Disk /dev/md126 matches, members stay out of the pool" ||
    bad "Host Primary Disk /dev/md126 matches, members stay out of the pool" "hd=$hd disks=$disks"

# ---------------------------------------------------------------------------
# 3. No disk at all, behind an Intel controller in RAID mode (fogproject#2269)
# ---------------------------------------------------------------------------
got=$(intelRaidControllers | xargs)
[[ $got == "0000:00:17.0" ]] &&
    ok "intelRaidControllers: the Intel RAID-mode controller only, not USB or a non-Intel card" ||
    bad "intelRaidControllers: the Intel RAID-mode controller only, not USB or a non-Intel card" "got: '$got'"

for t in down up ""; do
    got=$(FAKE_NO_DISK=1 FAKE_NO_HOLDERS=1 ghd "$t")
    [[ $got == ABORT:*"suitable disk"*"0000:00:17.0"*"RAID mode"*AHCI* ]] &&
        ok "no disk, RAID mode, type='$t': the error names the controller and AHCI" ||
        bad "no disk, RAID mode, type='$t': the error names the controller and AHCI" "got: $got"
done

# Host Primary Disk set to a disk that RAID mode hides.
fdrive="/dev/nvme0n1"; imgType="n"; type="down"; hd=""; disks=""
got=$(FAKE_NO_DISK=1 FAKE_NO_HOLDERS=1 getHardDisk 2>&1 | grep -m1 '^ABORT')
[[ $got == ABORT:*"Host Primary Disk"*"0000:00:17.0"*AHCI* ]] &&
    ok "no disk, RAID mode, Host Primary Disk set: the error names the controller and AHCI" ||
    bad "no disk, RAID mode, Host Primary Disk set: the error names the controller and AHCI" "got: $got"
fdrive=""

# Multiple partitions, all disks (mpa): getHardDisk returns no disks, and
# findHDDInfo stops.
imgType="mpa"; type="down"; hd=""; disks=""
got=$(FAKE_NO_DISK=1 FAKE_NO_HOLDERS=1 findHDDInfo 2>&1 | grep -m1 '^ABORT')
[[ $got == ABORT:*"Could not find hard disk"*"0000:00:17.0"*AHCI* ]] &&
    ok "no disk, RAID mode, all-disks image: the error names the controller and AHCI" ||
    bad "no disk, RAID mode, all-disks image: the error names the controller and AHCI" "got: $got"
imgType="n"

# The same machine in AHCI mode: the controller's class is 0x010601. The
# error stays the plain one, with no RAID hint.
echo 0x010601 > "$SANDBOX/sys/bus/pci/devices/0000:00:17.0/class"
got=$(FAKE_NO_DISK=1 FAKE_NO_HOLDERS=1 ghd down)
[[ $got == "ABORT: Could not determine a suitable disk automatically." ]] &&
    ok "no disk, AHCI mode: the plain error, no RAID hint" ||
    bad "no disk, AHCI mode: the plain error, no RAID hint" "got: $got"
echo 0x010400 > "$SANDBOX/sys/bus/pci/devices/0000:00:17.0/class"

echo
[[ $fail -eq 0 ]] && echo "PASS" || echo "FAIL"
exit $fail
