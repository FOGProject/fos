#!/bin/bash
#
# Assertion harness for the boot report, mode=bootdiag (fos#402).
#
#   tests/checks/boot-report.sh
#
# bin/fog.bootdiag runs with its /proc, /sys, /dev and /tmp moved into a
# sandbox. PATH holds only doubles and links to the few real text tools, so a
# tool the sandbox does not have is missing for real, and no case can reach a
# disk or the network of this computer. The "drive" a mount gives is a folder.
#
# BOOTDIAG=, S40NETWORK=, S99FOG= and FOGBIN= read another copy of a script. They are how
# this harness was made to fail with a deliberately broken script.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
SCRIPT="${BOOTDIAG:-$OVERLAY/bin/fog.bootdiag}"
NET="${S40NETWORK:-$OVERLAY/etc/init.d/S40network}"
S99="${S99FOG:-$OVERLAY/etc/init.d/S99fog}"
FOGBIN="${FOGBIN:-$OVERLAY/bin/fog}"
[[ -f $SCRIPT && -f $NET && -f $S99 ]] || { echo "ERROR: cannot find fog.bootdiag, S40network or S99fog" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
BIN="$SANDBOX/bin"
TMP="$SANDBOX/tmp"
DRIVE="$SANDBOX/drive"
SYS="$SANDBOX/sys"
mkdir -p "$BIN" "$TMP" "$DRIVE" "$SYS" "$SANDBOX/proc/sys/kernel" "$SANDBOX/dev"

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"
        FAIL=$((FAIL + 1))
    fi
}

# --- the computer -----------------------------------------------------------

TOKEN="tOkEnValue0123456789"
PASSWORD="Hunter2Secret"
SHORTPW="pw9"
UNKNOWN="zzUnknownValue77"
SPACED="two words secret"
ODD="q7q7"
PARTQUOTE="c d"
SPACESERIAL="WD 57 5831 ABC"
SERIAL="PF2ABCDE"
USBSERIAL="4C530001230101117392"
UUID="4c4c4544-0042-3510-8052-b4c04f333233"
CMDLINE="BOOT_IMAGE=/bzImage mode=bootdiag loglevel=4 irqpoll acpi=off root=/dev/ram0 web=https://10.9.8.7/fog/ fogtoken=$TOKEN password=$PASSWORD winpass=$SHORTPW newthing=$UNKNOWN note=\"$SPACED\" odd/name=$ODD pw=ab\"$PARTQUOTE\" hostname=ACCOUNTS-PC7 storage=nas7.acme.example:/images/ web=https://fogsrv.corp.example/fog/ mac=52:54:00:ab:cd:ef keymap=us"
echo "$CMDLINE" > "$SANDBOX/proc/cmdline"
echo "ACCOUNTS-PC7" > "$SANDBOX/proc/sys/kernel/hostname"
printf '           CPU0\n  9:       4242   IO-APIC   9-fasteoi   acpi\n' > "$SANDBOX/proc/interrupts"
echo 'export initversion=20261231' > "$SANDBOX/funcs.sh"

mkdir -p "$SYS/firmware/acpi/interrupts" "$SYS/class/dmi/id" "$SYS/drivers/r8152" "$SYS/drivers/usbhid"
echo "  100000     EN     enabled      unmasked" > "$SYS/firmware/acpi/interrupts/gpe6F"
echo "       0     EN     enabled      unmasked" > "$SYS/firmware/acpi/interrupts/gpe02"
mkdir -p "$SYS/bus/usb/devices/2-1/2-1:1.0" "$SYS/bus/usb/devices/usb1"
usb="$SYS/bus/usb/devices/2-1"
echo 0bda > "$usb/idVendor"; echo 8153 > "$usb/idProduct"; echo Realtek > "$usb/manufacturer"
echo "USB LAN" > "$usb/product"; echo 5000 > "$usb/speed"; echo "$USBSERIAL" > "$usb/serial"
ln -s "$SYS/drivers/r8152" "$usb/2-1:1.0/driver"
# A root hub: its "serial" is a PCI address, which the report must keep.
echo 1d6b > "$SYS/bus/usb/devices/usb1/idVendor"; echo 0002 > "$SYS/bus/usb/devices/usb1/idProduct"
echo "0000:00:14.0" > "$SYS/bus/usb/devices/usb1/serial"
# Serial numbers: one with spaces, and short ones that are also in other text
for value in "$SPACESERIAL" 0001 100000 00000001; do
    mkdir -p "$SYS/bus/usb/devices/4-${value//[^0-9]/}"
    echo "$value" > "$SYS/bus/usb/devices/4-${value//[^0-9]/}/serial"
done
mkdir -p "$SYS/class/net/enp1s0/device"
ln -s "$SYS/drivers/r8152" "$SYS/class/net/enp1s0/device/driver"
echo "52:54:00:ab:cd:ef" > "$SYS/class/net/enp1s0/address"
echo up > "$SYS/class/net/enp1s0/operstate"; echo 1 > "$SYS/class/net/enp1s0/carrier"

cat > "$SANDBOX/dmesg.txt" <<EOF
[    0.000000] Command line: $CMDLINE
[    0.000000] Kernel command line: $CMDLINE
[    0.010000] Unknown kernel command line parameters "BOOT_IMAGE=/bzImage fogtoken=$TOKEN password=$PASSWORD winpass=$SHORTPW newthing=$UNKNOWN note=$SPACED odd/name=$ODD pw=ab$PARTQUOTE", will be passed to user space.
[    1.000000] Run /init as init process
[    1.000001]   with environment:
[    1.000002]     HOME=/
[    1.000003]     fogtoken=$TOKEN
[    1.000004]     winpass=$SHORTPW
[    1.000005]     note=$SPACED
[    1.000006]     newthing=$UNKNOWN
[    1.500000] DMI: LENOVO 20XW/20XW, BIOS 1.2.3.4 01/02/2026
[    2.000000] usb usb1: SerialNumber: 0000:00:14.0
[    2.100000] usb 2-1: SerialNumber: 000001000000
[    0.020000] Kernel command line: newthing=$UNKNOWN note="two words
[    0.020001] Kernel command line: secret" irqpoll other="plum tree
[    2.200000] usb 3-1: SerialNumber: ZZTOPSERIAL9
[    2.205000] name LAPTOP-7ABCDZ2, memory 0x0000000100000000, seen fogsrv.corp.example and mail.corp.example
[    2.210000] usb 3-2: SerialNumber: $SPACESERIAL
[    2.220000] usb 3-3: SerialNumber: Gone Stick, 998877
[    2.230000] ata1: disk ${SPACESERIAL,,} on nas7.acme.example, mail.acme.example
[    2.240000] pci: [8086:0001] at 100000, address:2001:db8::77
[    2.300000] r8152 2-1:1.0 enx525400abcdef: renamed from eth0, address 52-54-00-AB-CD-EF
[    2.400000] eth: hwaddr 525400ABCDEF ready, system $SERIAL uuid ${UUID^^}
[    2.500000] dhcp: 10.9.8.7 offered 192.168.77.5, again 10.9.8.7, mask 255.255.255.0, lo 127.0.0.1
[    2.600000] IPv6: fe80::5054:ff:feab:cdef and 2001:db8:1:2:3:4:5:6 and ::1
[    2.350000] r8152 3-1:1.0 wlx00e04c112233: a card that has gone again
[    2.650000] scsi: disk id S4EWNX0DISKSERIAL ready
[    2.660000] nvme nvme0: namespace eui 0025385b21404321
[    2.700000] pci 0000:00:14.0: [8086:a0ed] type 00 at 12:34:56
[   13.000000] irq 9: nobody cared (try booting with the "irqpoll" option)
EOF
# The console: 40 columns, no newlines, and the token wraps over two rows.
printf '%-40s%-80s%-40s' "Booting on ACCOUNTS-PC7" "login with the given key fogtoken=$TOKEN" \
    "Secret text on screen: $PASSWORD" > "$SANDBOX/dev/vcs1"
printf '\031\050\000\000' > "$SANDBOX/dev/vcsa1"

# --- the doubles ------------------------------------------------------------

for tool in awk sed cat head tr date timeout readlink od fold mktemp rmdir rm sync cmp; do
    real=$(command -v "$tool") || { echo "ERROR: $tool is not on this computer" >&2; exit 2; }
    ln -s "$real" "$BIN/$tool"
done
realCat=$(command -v cat)
realDate=$(command -v date)
double() { # <name> -- the body comes from stdin
    rm -f "$BIN/$1"
    { echo '#!/bin/bash'; echo "S='$SANDBOX'"; cat; } > "$BIN/$1"
    chmod +x "$BIN/$1"
}
double date <<EOF
[[ \$1 == +%Y%m%d-%H%M%S ]] && { echo 20261231-120000; exit 0; }
exec $realDate "\$@"
EOF
# cat: a full drive fails the write into it, after a part.
double cat <<EOF
if [[ -e \$S/full && \$($(command -v readlink) /proc/\$\$/fd/1) == \$S/drive/* ]]; then
    echo part; exit 1
fi
exec $realCat "\$@"
EOF
double dmesg <<'EOF'
while IFS= read -r line; do printf '%s\n' "$line"; done < "$S/dmesg.txt"
EOF
double dmidecode <<EOF
case "\$2" in
    system-product-name) echo "20XW 004AUS" ;;
    system-serial-number) echo "$SERIAL" ;;
    system-uuid) echo "$UUID" ;;
    bios-version) echo "1.2.3.4" ;;
    baseboard-serial-number) echo "Default string" ;;
    chassis-serial-number) printf '%s\n' "7ABCDZ2" "Unknown" ;;
    *) echo "value of \$2" ;;
esac
EOF
double lspci <<'EOF'
echo "00:14.0 USB controller [0c03]: Intel [8086:a0ed]"
EOF
double uname <<'EOF'
case $1 in
    -n) echo ACCOUNTS-PC7 ;;
    *) echo "Linux ACCOUNTS-PC7 6.18.0 x86_64" ;;
esac
EOF
double ip <<'EOF'
case "$*" in
    *"addr show"*) echo "2: enp1s0 inet 192.168.77.5/24 brd 192.168.77.255 scope global enp1s0" ;;
    *route*) echo "default via 10.9.8.7 dev enp1s0" ;;
esac
EOF
# lsblk: two internal disks with file systems, one USB stick with partitions,
# one USB disk that is a file system without a partition table.
double lsblk <<'EOF'
case "$*" in
    "-dno SERIAL") echo "S4EWNX0DISKSERIAL" ;;
    "-dno MODEL "*) echo "Cruzer Blade   " ;;
    "-dno WWN") echo "eui.0025385b21404321" ;;
    "-dpno NAME,TRAN")
        printf '%s\n' "/dev/sda sata" "/dev/nvme0n1 nvme" "/dev/sdb usb" "/dev/sdc usb" ;;
    "-pPno NAME,SIZE,FSTYPE,LABEL,TYPE "*)
        case ${@: -1} in
            /dev/sda) echo 'NAME="/dev/sda1" SIZE="500G" FSTYPE="ntfs" LABEL="Windows" TYPE="part"' ;;
            /dev/nvme0n1) echo 'NAME="/dev/nvme0n1p1" SIZE="1G" FSTYPE="vfat" LABEL="ESP" TYPE="part"' ;;
            /dev/sdb)
                echo 'NAME="/dev/sdb" SIZE="16G" FSTYPE="" LABEL="" TYPE="disk"'
                echo 'NAME="/dev/sdb1" SIZE="15G" FSTYPE="vfat" LABEL="MY STICK" TYPE="part"'
                echo 'NAME="/dev/sdb2" SIZE="1G" FSTYPE="swap" LABEL="" TYPE="part"'
                echo 'NAME="/dev/sdb3" SIZE="1G" FSTYPE="ntfs" LABEL="" TYPE="part"' ;;
            /dev/sdc) echo 'NAME="/dev/sdc" SIZE="64G" FSTYPE="exfat" LABEL="BIG" TYPE="disk"' ;;
        esac ;;
    *) printf '%s\n' "NAME SIZE TYPE" "sda 500G disk" ;;
esac
EOF
mkdir -p "$SANDBOX/realbin"
ln -s "$(command -v ln)" "$SANDBOX/realbin/ln"
# mount and ntfs-3g make the folder a link to the drive; umount undoes it. With
# the file "readonly" the link leads nowhere, so nothing can be created.
for tool in mount ntfs-3g; do
    double "$tool" <<'EOF'
echo "${0##*/} $*" >> "$S/calls"
[[ -e $S/nomount ]] && exit 32
target=${@: -1}
dest=$S/drive
[[ -e $S/readonly ]] && dest=$S/nowhere
rmdir "$target" && "$S/realbin/ln" -s "$dest" "$target"
EOF
done
double umount <<'EOF'
echo "umount $*" >> "$S/calls"
rm -f "$1" && "$S/realbin/mkdir" "$1"
EOF
ln -s "$(command -v mkdir)" "$SANDBOX/realbin/mkdir"
for tool in reboot poweroff loadkeys; do
    double "$tool" <<'EOF'
echo "${0##*/} $*" >> "$S/calls"
EOF
done
double bash <<'EOF'
echo "shell" >> "$S/calls"
EOF

sed -e "s#^procDir=.*#procDir=$SANDBOX/proc#" \
    -e "s#^sysDir=.*#sysDir=$SYS#" \
    -e "s#^devDir=.*#devDir=$SANDBOX/dev#" \
    -e "s#^tmpDir=.*#tmpDir=$TMP#" \
    -e "s#^funcsFile=.*#funcsFile=$SANDBOX/funcs.sh#" \
    "$SCRIPT" > "$SANDBOX/fog.bootdiag"
for name in procDir sysDir devDir tmpDir funcsFile; do
    grep -q "^$name=$SANDBOX" "$SANDBOX/fog.bootdiag" || { echo "ERROR: $name was not moved into the sandbox" >&2; exit 2; }
done

BASH_BIN=$(command -v bash)
REPORT="$TMP/fog-report-20XW_004AUS-20261231-120000.txt"
# boot <typed input> -- runs the report. Sets rc, out and text.
boot() {
    rm -f "$SANDBOX/calls" "$TMP"/fog-report-*
    out=$(printf '%b' "$1" | timeout 20 env -i PATH="$BIN" "$BASH_BIN" "$SANDBOX/fog.bootdiag" 2>&1)
    rc=$?
    text=$("$realCat" "$REPORT" 2>/dev/null)
    calls=$("$realCat" "$SANDBOX/calls" 2>/dev/null)
}
has() { [[ $text == *"$1"* ]]; }

# 1. The report: its name, its mode and each part.
boot ''
why=""
[[ -f $REPORT ]] || why="no report: $out"
[[ $(stat -c %a "$REPORT" 2>/dev/null) == 600 ]] || why="mode is $(stat -c %a "$REPORT" 2>/dev/null)"
for part in "FOS build" "Kernel command line" "Firmware and board" "Kernel messages (dmesg)" "Interrupts" \
    "ACPI interrupts with a count" "PCI devices" "USB devices" "Network interfaces" "Routes" "Disks" "Console text"; do
    has "== $part ==" || why="no part: $part"
done
for line in "initversion: 20261231" "Linux (host name) 6.18.0" "system-manufacturer: value of system-manufacturer" \
    "IO-APIC" "gpe6F: 100000" "Intel [8086:a0ed]" "2-1: 0bda:8153 manufacturer=Realtek product=USB LAN speed=5000" \
    "interface 1.0: driver r8152" "enp1s0: driver r8152, state up, carrier 1" "default via" "sda 500G disk" \
    "nobody cared"; do
    has "$line" || why="missing: $line"
done
has "gpe02" && why="an ACPI interrupt with no count is listed"
note "one report with mode 0600 and each part" "$why"

# 2. The allow list: no value of another name, from any source.
why=""
for secret in "$TOKEN" "$PASSWORD" "$SHORTPW" "$UNKNOWN" "$SPACED" "words secret" ACCOUNTS-PC7 "fogtoken=tOk"; do
    has "$secret" && why="$why '$secret' is in the report:$(grep -F -- "$secret" "$REPORT" | head -n 2)"
done
for kept in "fogtoken=(hidden)" "password=(hidden)" "winpass=(hidden)" "newthing=(hidden)" "note=(hidden)" \
    "web=(hidden)" "mode=bootdiag" "loglevel=4" "irqpoll" "acpi=off" "root=/dev/ram0" "keymap=us" "HOME=/" \
    "BOOT_IMAGE=/bzImage"; do
    has "$kept" || why="$why missing: $kept;"
done
note "only allow-listed values of the command line are in the report" "$why"

# 2a. The token on the console wraps over two rows. No part of it stays.
why=""
has "${TOKEN: -8}" && why="the end of the wrapped token is in the report"
has "login with the given key fogtoken=(hidden)" || why="$why; no console line"
note "a value that wrapped on the console is hidden whole" "$why"

# 2b. The name rule alone hides a short value, on each kind of line.
why=""
for pattern in 'Command line:.*winpass=(hidden)' 'Unknown kernel.*winpass=(hidden)' '^\[ *1\.000004\] *winpass=(hidden)$' \
    '^\[ *1\.000005\] *note=(hidden)$'; do
    grep -qE "${pattern//(hidden)/\\(hidden\\)}" "$REPORT" || why="$why no line: $pattern;"
done
note "name=value is filtered in dmesg too" "$why"

# 2c. The kernel cuts a long command line, also inside quotes.
why=""
grep -E '^\[    0\.02000[01]\]' "$REPORT" | grep -qE 'two|words|secret|plum|tree' && why="$(grep -E '^\[    0\.02000' "$REPORT")"
has "0.020001] Kernel command line: (hidden)\" irqpoll other=(hidden)" || why="$why; the second line is not as expected"
note "a value that the kernel cut over two lines is hidden" "$why"

# 3. Each mask.
why=""
has "$SERIAL" && why="$why system serial;"
has "$USBSERIAL" && why="$why USB serial from sysfs;"
has "7ABCDZ2" && why="$why a short serial of the computer in a longer word;"
has "ZZTOPSERIAL9" && why="$why SerialNumber: in dmesg;"
has "SerialNumber: 000001000000" && why="$why numeric SerialNumber:;"
has "S4EWNX0DISKSERIAL" && why="$why disk serial from lsblk;"
has "0025385b21404321" && why="$why unique ID of a disk;"
has "SerialNumber: (serial)" || why="$why no (serial) mark;"
has "SerialNumber: 0000:00:14.0" || why="$why a root hub lost its PCI address;"
for part in 5831 998877 Stick; do
    has "$part" && why="$why a part of a serial with spaces: $part;"
done
grep -qiF "57 5831" "$REPORT" && why="$why a serial in another letter case;"
note "serial numbers are masked, a PCI address is not" "$why"

why=""
has "pci: [8086:0001] at 100000, address:ip-" || why="$why $(grep 'pci: \[' "$REPORT")"
has "gpe6F: 100000" || why="$why; the ACPI count is gone"
has "] Unknown kernel command line parameters" || why="$why; the word Unknown is gone"
has "memory 0x0000000100000000," || why="$why; a memory address is damaged"
note "a short serial number does not damage the rest of the report" "$why"

why=""
for part in nas7 acme.example fogsrv corp.example "words secret" "$ODD" "$PARTQUOTE"; do
    has "$part" && why="$why '$part';"
done
note "the server name and values with spaces or odd names are hidden" "$why"

why=""
grep -qiF -- "$UUID" "$REPORT" && why="the UUID is in the report"
has "uuid (uuid)" || why="$why no (uuid) mark"
note "the system UUID is masked in each letter case" "$why"

why=""
for mac in "ab:cd:ef" "AB-CD-EF" "400abcdef" "400ABCDEF" "4c112233"; do
    has "$mac" && why="$why '$mac';"
done
for masked in "52:54:00:xx:xx:xx" "52-54-00-xx-xx-xx" "enx525400xxxxxx:" "wlx00e04cxxxxxx:" "525400xxxxxx"; do
    has "$masked" || why="$why missing $masked;"
done
note "the last three bytes of each MAC address are masked" "$why"

why=""
for address in 10.9.8.7 192.168.77.5 192.168.77.255 fe80::5054 2001:db8; do
    has "$address" && why="$why $address;"
done
first=$(grep -oE 'dhcp: ip-[0-9]+' "$REPORT" | awk '{print $2}')
[[ -n $first ]] || why="$why no label;"
grep -qE "dhcp: $first offered ip-[0-9]+, again $first, " "$REPORT" || why="$why the label is not stable;"
grep -qF "default via $first " "$REPORT" || why="$why another section has another label;"
for kept in "255.255.255.0" "127.0.0.1" "and ::1" "BIOS 1.2.3.4" "at 12:34:56" "pci 0000:00:14.0"; do
    has "$kept" || why="$why lost $kept;"
done
note "each IP address has one label, other numbers stay" "$why"

why=""
has "Masked in this file:" || why="no notice"
[[ $(head -n 2 "$REPORT") == *Masked* ]] || why="the notice is not at the top"
note "the report says at the top what is masked" "$why"

# 4. A tool that is missing or fails.
mv "$BIN/lspci" "$SANDBOX/lspci.off"
mv "$BIN/dmesg" "$SANDBOX/dmesg.off"
double dmesg <<'EOF'
exit 3
EOF
boot ''
why=""
has "(lspci is not in this FOS build)" || why="no line for the missing lspci"
has "(dmesg failed with exit status 3)" || why="$why; no line for the failed dmesg"
has "== Console text ==" || why="$why; the report did not complete"
note "a missing or failed tool gives a line and the report completes" "$why"
mv "$SANDBOX/lspci.off" "$BIN/lspci"
mv -f "$SANDBOX/dmesg.off" "$BIN/dmesg"

# 4b. If the mask cannot run, no unmasked report stays.
mv "$BIN/awk" "$SANDBOX/awk.off"
double awk <<'EOF'
exit 2
EOF
boot ''
why=""
[[ $rc -eq 1 ]] || why="exit $rc"
compgen -G "$TMP/fog-report-*" >/dev/null && why="$why; a report stayed"
note "no report stays when the mask fails" "$why"
mv -f "$SANDBOX/awk.off" "$BIN/awk"

# 5. Only USB drives are offered.
boot '1\n\n'
why=""
for part in "1) /dev/sdb1  15G  vfat  Cruzer Blade  MY STICK" "2) /dev/sdb3  1G  ntfs  Cruzer Blade" "3) /dev/sdc  64G  exfat  Cruzer Blade  BIG"; do
    [[ $out == *"$part"* ]] || why="$why not listed: $part;"
done
[[ $out == *"4) /dev"* || $out == *sda* || $out == *nvme* || $out == *sdb2* ]] && why="$why an internal disk or swap is listed"
[[ $calls == *mount* || $calls == *ntfs-3g* ]] && why="$why Enter did not cancel"
note "only USB file systems are offered, and Enter cancels" "$why"

# 6. A save: a new file, the same bytes, then unmount.
rm -f "$DRIVE"/*
boot '1\n1\n'
why=""
"$BIN/cmp" -s "$REPORT" "$DRIVE/${REPORT##*/}" || why="the copy differs or is absent: $out"
[[ $calls == *"mount -t vfat -o rw /dev/sdb1 $TMP/bootdiag-usb."* ]] || why="$why; mount: $calls"
[[ $calls == *umount* ]] || why="$why; no umount"
[[ $out == *"Saved as ${REPORT##*/} on /dev/sdb1"* ]] || why="$why; no message"
compgen -G "$TMP/bootdiag-usb.*" >/dev/null && why="$why; the mount folder stayed"
note "the report is copied to the chosen drive" "$why"

# 6b. The other file systems use their own mount.
boot '1\n2\n1\n3\n'
why=""
[[ $calls == *"ntfs-3g -o rw,norecover /dev/sdb3 "* ]] || why="ntfs: $calls"
[[ $calls == *"mount -t exfat -o rw /dev/sdc "* ]] || why="$why; exfat: $calls"
[[ $calls == *hiberfile* || $calls == *mkfs* ]] && why="$why; a destructive option"
note "ntfs and exfat are mounted without repair options" "$why"

# 7. A file with the name exists: it stays, and the report gets a number.
rm -f "$DRIVE"/*
echo "my own file" > "$DRIVE/${REPORT##*/}"
boot '1\n1\n'
why=""
[[ $("$realCat" "$DRIVE/${REPORT##*/}") == "my own file" ]] || why="the existing file was overwritten"
"$BIN/cmp" -s "$REPORT" "$DRIVE/$(basename "$REPORT" .txt)-2.txt" || why="$why; no numbered copy: $out"
note "an existing file is not overwritten" "$why"

# 8. A full, a read-only and a broken drive.
rm -f "$DRIVE"/*
touch "$SANDBOX/full"
boot '1\n1\n2\n'
rm -f "$SANDBOX/full"
why=""
[[ $out == *"could not write the whole report. The drive can be full."* ]] || why="no message: $out"
[[ $out == *"Saved as"* ]] && why="$why; says saved"
compgen -G "$DRIVE/*" >/dev/null && why="$why; a part of a file stayed"
[[ $calls == *umount* ]] || why="$why; no umount"
[[ $out == *"== Console text =="* ]] || why="$why; the menu did not come back"
note "a full drive gives a message and the menu" "$why"

touch "$SANDBOX/readonly"
boot '1\n1\n'
rm -f "$SANDBOX/readonly"
why=""
[[ $out == *"cannot create a file on this drive"* && $out != *"Saved as"* ]] || why="no message: $out"
note "a read-only drive gives a message" "$why"

touch "$SANDBOX/nomount"
boot '1\n1\n'
rm -f "$SANDBOX/nomount"
why=""
[[ $out == *"FOS cannot open the drive /dev/sdb1"* && $out != *"Saved as"* ]] || why="no message: $out"
note "a drive that does not mount gives a message" "$why"

# 9. The end of the input ends each loop.
for typed in '' '1\n' '9\n' '1\n9\n' '1\nr\n'; do
    boot "$typed"
    why=""
    [[ $rc -eq 0 ]] || why="exit $rc"
    [[ $(grep -c 'Type a number' <<<"$out") -le 4 ]] || why="$why; the menu repeats"
    [[ $out == *"no keyboard input"* ]] || why="$why; no last line"
    [[ $calls == *reboot* || $calls == *poweroff* ]] && why="$why; restarted or powered off"
    note "end of input ends the menu (typed '$typed')" "$why"
done

# 10. The other choices.
boot '2\n3\n'
why=""
[[ $out == *"== Console text =="* ]] || why="the report was not shown"
[[ $calls == *"reboot -f"* ]] || why="$why; no restart"
note "show and restart" "$why"
# Anyone at the computer can start the report, so nothing in it opens a shell,
# and no viewer can open another file.
boot '3x\nshell\nbash\n!sh\n5\n4\n'
why=""
[[ $calls == *shell* || ${out,,} == *shell* ]] && why="a shell"
grep -vE '^[[:space:]]*#' "$SCRIPT" | grep -qE '(^|[[:space:];&|])(less|more|vi|bash|sh)([[:space:]]|$)' && why="$why; the script starts a shell or a viewer"
note "the report has no shell" "$why"
boot '4\n'
note "power off" "$([[ $calls == *"poweroff -f"* && $calls != *reboot* ]] || echo "$calls")"

# --- S40network -------------------------------------------------------------

NETBOX="$SANDBOX/net"
mkdir -p "$NETBOX/bin" "$NETBOX/etc/network" "$NETBOX/net/eth0"
echo 1 > "$NETBOX/net/eth0/carrier"
: > "$NETBOX/ipv6-funcs.sh"
echo 'stopUdhcpc6() { :; }; getIPv6Address() { return 1; }; ipv6Conf=/nonexistent' > "$NETBOX/ipv6-funcs.sh"
sed -e "s#/usr/share/fog/lib/ipv6-funcs.sh#$NETBOX/ipv6-funcs.sh#g" \
    -e "s#/usr/share/fog/lib/funcs.sh#$SANDBOX/funcs.sh#g" \
    -e "s#/proc/cmdline#$NETBOX/cmdline#g" \
    -e "s#/etc/network/interfaces#$NETBOX/etc/network/interfaces#g" \
    -e "s#/etc/resolv.conf#$NETBOX/etc/resolv.conf#g" \
    -e "s#/sys/class/net/#$NETBOX/net/#g" \
    -e "s#/bin/cat #cat #g" \
    -e "s#/sbin/ip #ip #g" -e "s#/sbin/udhcpc #udhcpc #g" \
    "$NET" > "$NETBOX/S40network"
if grep -vE '^[[:space:]]*#' "$NETBOX/S40network" | grep -qE '/sbin/|/proc/cmdline|/sys/class/net'; then
    echo "ERROR: a real path survived the S40network rewrite" >&2
    exit 2
fi
for name in udhcpc lspci lshw reboot sleep loadkeys; do
    printf '#!/bin/bash\necho "%s $*" >> "%s"\n[[ ${0##*/} != udhcpc ]]\n' "$name" "$NETBOX/calls" > "$NETBOX/bin/$name"
done
printf '#!/bin/bash\n[[ -e %s/nocard ]] && exit 0\n[[ $* == "-0 addr show" ]] && printf "%%s\\n" "2: eth0: <UP>" "    link/ether 52:54:00:00:00:01 brd ff"\nexit 0\n' "$NETBOX" > "$NETBOX/bin/ip"
printf '#!/bin/bash\nexit 7\n' > "$NETBOX/bin/fog.curl"
chmod +x "$NETBOX/bin/"*

# net <typed> <kernel words>
net() {
    local typed=$1
    shift
    rm -f "$NETBOX/calls"
    echo "web=http://192.168.1.2/fog/ $*" > "$NETBOX/cmdline"
    out=$(printf '%b' "$typed" | timeout 20 env -i PATH="$NETBOX/bin:$PATH" "$BASH_BIN" "$NETBOX/S40network" 2>&1)
    rc=$?
    calls=$("$realCat" "$NETBOX/calls" 2>/dev/null)
}
for card in card nocard; do
    [[ $card == nocard ]] && touch "$NETBOX/nocard"
    net '' mode=bootdiag
    why=""
    [[ $rc -eq 0 ]] || why="exit $rc: $out"
    [[ $(grep -c 'The boot goes on' <<<"$out") -eq 1 ]] || why="$why; no single line"
    [[ $calls == *reboot* || $calls == *"sleep 60"* || $out == *"Press enter"* ]] && why="$why; it waits or reboots"
    # One attempt for each family, and no wait for a spanning tree
    tries=$(grep -c 'Address setup exit code' <<<"$out")
    [[ $card == card && $tries -ne 2 ]] && why="$why; $tries attempts"
    [[ $calls == *"sleep 27"* ]] && why="$why; the spanning tree wait"
    note "mode=bootdiag does not wait or reboot ($card)" "$why"
    net '' mode=down
    why=""
    [[ $calls == *"sleep 60"* && $calls == *reboot* && $out == *"Press enter to continue"* ]] || why="$calls"
    [[ $out == *"The boot goes on"* ]] && why="$why; the bootdiag line"
    note "another mode waits and reboots as before ($card)" "$why"
done
for m in bootdiag down; do
    printf 'x\n' | timeout 20 env -i PATH="$NETBOX/bin:$PATH" mode=$m has_usb_nic=1 "$BASH_BIN" "$NETBOX/S40network" > "$NETBOX/out" 2>&1
    asks=$(grep -c 'Please unplug' "$NETBOX/out")
    note "has_usb_nic with mode=$m" "$([[ $m == bootdiag && $asks -eq 0 || $m == down && $asks -eq 1 ]] || echo "asks: $asks")"
done
rm -f "$NETBOX/nocard"
net '1\n192.168.1.50/24\n\n\n' mode=bootdiag staticip=ask
why=""
[[ $rc -eq 0 && $out != *"Enter the settings again"* ]] || why="exit $rc: $out"
note "mode=bootdiag does not ask again for a static address that failed" "$why"

# --- S99fog and bin/fog -----------------------------------------------------

S99BOX="$SANDBOX/s99"
mkdir -p "$S99BOX/bin"
for name in fog fog.bootdiag fog.debug mdadm reboot poweroff loadkeys; do
    printf '#!/bin/bash\necho "%s" >> "%s"\n' "$name" "$S99BOX/log" > "$S99BOX/bin/$name"
done
# The script waits after its restart for ever. This ends it in the test.
printf '#!/bin/bash\necho "sleep" >> "%s"\ngrep -q reboot "%s" && kill -9 $PPID\n' "$S99BOX/log" "$S99BOX/log" > "$S99BOX/bin/sleep"
chmod +x "$S99BOX/bin/"*
for name in loadTaskInfo setTaskMac assembleFirmwareRaid usbDebugTask readEndSettings continueIntoFirmware resolveShutdown; do
    echo "$name() { echo $name >> '$S99BOX/log'; return 1; }"
done > "$S99BOX/funcs.sh"
sed -n '/^prepareFogRaid() {$/,/^}$/p' "$OVERLAY/usr/share/fog/lib/funcs.sh" >> "$S99BOX/funcs.sh"
# /tmp/ first: the sandbox itself is under /tmp
sed -e '/^\[\[ ! -h \/dev\//d' -e "s#/tmp/#$S99BOX/#g" \
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $S99BOX/funcs.sh#" "$S99" > "$S99BOX/S99fog"
s99() {
    rm -f "$S99BOX/log"
    env -i PATH="$S99BOX/bin:$PATH" "$@" "$BASH_BIN" "$S99BOX/S99fog" </dev/null >/dev/null 2>&1
    tr '\n' ' ' < "$S99BOX/log"
}
for extra in mdraid=true isdebug=yes; do
    got=$(s99 mode=bootdiag "$extra")
    note "mode=bootdiag runs only the report, before loadTaskInfo and mdadm ($extra)" "$([[ $got == "fog.bootdiag "* && $got != *loadTaskInfo* && $got != *mdadm* && $got != *fog.debug* ]] || echo "$got")"
    # init opens a root shell when S99fog ends
    note "S99fog restarts and does not end after the report ($extra)" "$([[ $got == "fog.bootdiag sleep reboot sleep " ]] || echo "$got")"
done
got=$(s99 mode=down)
note "another mode goes on as before" "$([[ $got == *loadTaskInfo*mdadm*fog* && $got != *bootdiag* ]] || echo "$got")"

# A typed "fog" in this mode asks the server nothing.
for name in fetchHostInfo usbDebugTask hostNotConfirmed fetchFosSecrets preparePostInitScripts finishPostInitScripts removeFosSecrets; do
    echo "$name() { echo $name >> '$S99BOX/log'; return 1; }"
done >> "$S99BOX/funcs.sh"
sed -e "s#/tmp/#$S99BOX/#g" -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $S99BOX/funcs.sh#" "$FOGBIN" > "$S99BOX/fog-under-test"
rm -f "$S99BOX/log"
env -i PATH="$S99BOX/bin:$PATH" mode=bootdiag boottype=usb web=http://192.168.1.2/fog/ \
    "$BASH_BIN" "$S99BOX/fog-under-test" </dev/null >/dev/null 2>&1
got=$(tr '\n' ' ' < "$S99BOX/log")
why=""
[[ $got == "fog.bootdiag " ]] || why="$got"
[[ -x $OVERLAY/bin/fog.bootdiag ]] || why="$why; fog.bootdiag is not executable"
note "a typed fog runs only the report" "$why"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
