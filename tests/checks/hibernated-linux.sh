#!/bin/bash
#
# Assertion harness for checkHibernatedLinux() in funcs.sh and its place in the
# real beginUpload() of bin/fog.upload.
#
#   tests/checks/hibernated-linux.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/hibernated-linux.sh   # another tree
#
# A hibernated Linux keeps its memory in a swap area. That memory describes the
# file systems as they were. A resizable capture that shrinks them, or a journal
# that is replayed, damages the computer when it resumes. FOS saw such a swap area
# as an unknown partition and said nothing.
#
# What this harness locks:
#
#   1. Each signature that Linux writes (swsusp, uswsusp, the kernel's own, and
#      TuxOnIce) stops n, mps and mpa. The error names the partition and says
#      what to do. No byte of the source changes and nothing is stored.
#   2. Ordinary swap goes on in all three.
#   3. mpa: a resume image on the second disk, or on a disk with no partitions,
#      stops before the first disk is stored.
#   4. Swap in LVM: found, and the group is deactivated before the error. Also
#      when FOS would copy the volume group raw. Only linear volumes are activated.
#   5. A raw capture is not checked: it copies everything.
#
# Mechanism: see tests/lib/capture-source.sh. mkswap makes the swap areas, and
# blkid reads them. lvs and vgchange are doubles.

. "$(dirname "${BASH_SOURCE[0]}")/../lib/capture-source.sh"
capture_source mkswap mke2fs python3

truncate -s 8M "$SANDBOX/ext4"
mke2fs -q -t ext4 "$SANDBOX/ext4"
truncate -s 1M "$SANDBOX/swap"
mkswap -q "$SANDBOX/swap" 2>/dev/null
# hibernated <file> <signature>: what the kernel writes over SWAPSPACE2
hibernated() {
    cp "$SANDBOX/swap" "$1"
    if [[ $2 == tuxonice ]]; then
        printf '\xed\xc3\x02\xe9\x98\x56\xe5\x0c' | dd of="$1" bs=1 conv=notrunc 2>/dev/null
    else
        printf '%s\0' "$2" | dd of="$1" bs=1 seek=4086 conv=notrunc 2>/dev/null
    fi
}
sums() { (cd "$SANDBOX" && find dev lv -type f -exec sha256sum {} + | sort); }
# stops <device>: the error names it, nothing is stored, nothing changed
stops() {
    [[ $RC -eq 1 ]] || add "exit $RC"
    [[ $OUT == *"Linux on this computer is hibernated (its memory is saved on $SANDBOX/dev/$1)"*"systemctl poweroff"*"sudo swapon DEVICE"* ]] || add "no error for $1: $(tail -3 <<< "$OUT" | tr '\n' '|')"
    grep -qE '^(TABLE|CLONE|SHRINK)' <<< "$CALLS" && add "went on: $(grep -m1 -E '^(TABLE|CLONE|SHRINK)' <<< "$CALLS")"
    [[ -z $(ls "$SANDBOX/images") ]] || add "stored: $(ls "$SANDBOX/images" | tr '\n' ' ')"
    [[ $(sums) == "$before" ]] || add "the source changed"
}

# 1. Each signature, in each type that reads partitions
for sig in S1SUSPEND S2SUSPEND ULSUSPEND LINHIB0001 tuxonice; do
    for t in n mps mpa; do
        fresh; IMGTYPE=$t
        cp "$SANDBOX/ext4" "$SANDBOX/dev/sda1"
        hibernated "$SANDBOX/dev/sda2" $sig
        before=$(sums)
        run_upload
        stops sda2
        note "$t: $sig stops the capture" "$why"
    done
done
fresh; PARTNR=1
cp "$SANDBOX/ext4" "$SANDBOX/dev/sda1"
hibernated "$SANDBOX/dev/sda2" S1SUSPEND
before=$(sums)
run_upload
stops sda2
note "only partition 1 is captured: the swap area next to it counts too" "$why"

# 2. Ordinary swap
for t in n mps mpa; do
    fresh; IMGTYPE=$t
    cp "$SANDBOX/ext4" "$SANDBOX/dev/sda1"
    cp "$SANDBOX/swap" "$SANDBOX/dev/sda2"
    run_upload
    [[ $RC -eq 0 ]] || add "exit $RC: $(tail -3 <<< "$OUT" | tr '\n' '|')"
    grep -qE '^(CLONE extfs sda1|SHRINK)$' <<< "$CALLS" || add "did not go on"
    note "$t: ordinary swap goes on" "$why"
done

# 3. All disks are checked before the first one is stored
for where in sdb1 sdb; do
    fresh; IMGTYPE=mpa DISKS="sda sdb"
    cp "$SANDBOX/ext4" "$SANDBOX/dev/sda1"
    hibernated "$SANDBOX/dev/$where" S1SUSPEND
    before=$(sums)
    run_upload
    stops $where
    note "mpa: a resume image on $where stops before sda is stored" "$why"
done

# 4. LVM
for t in n mps mpa; do
    for case in "one PV" "two PVs" "a thin pool" "skiplvm=1"; do
        fresh; IMGTYPE=$t LVM_PART="$SANDBOX/dev/sda1"
        pv "$SANDBOX/dev/sda1"
        LVS=$'  root linear    \n  swap linear    '
        cp "$SANDBOX/ext4" "$SANDBOX/lv/root"
        hibernated "$SANDBOX/lv/swap" S1SUSPEND
        [[ $case == two* ]] && PVCOUNT=2
        [[ $case == "a thin"* ]] && LVS+=$'\n  pool thin,pool \n  data thin,sparse'
        before=$(sums)
        run_upload "$([[ $case == skiplvm* ]] && echo skiplvm=1)"
        stops vg0/swap
        [[ $(tail -1 <<< "$CALLS") == "LV- vg0" ]] || add "the group is still active"
        grep -qE '^LV\+ vg0/(pool|data)' <<< "$CALLS" && add "a thin volume was activated"
        note "$t, swap in LVM, $case: stops, and the group is not active any more" "$why"
    done
done
fresh; LVM_PART="$SANDBOX/dev/sda1" LV_FAIL=vg0/old
pv "$SANDBOX/dev/sda1"
LVS=$'  old linear    \n  swap linear    '
cp "$SANDBOX/ext4" "$SANDBOX/lv/old"
hibernated "$SANDBOX/lv/swap" S1SUSPEND
before=$(sums)
run_upload
stops vg0/swap
note "a volume that cannot be activated does not hide the next one" "$why"

# 5. Raw
fresh; IMGTYPE=dd
cp "$SANDBOX/ext4" "$SANDBOX/dev/sda1"
hibernated "$SANDBOX/dev/sda2" S1SUSPEND
: > "$SANDBOX/dev/sda"
run_upload 'mkfifo() { :; }; clearScreen() { :; }; uploadFormat() { :; }'
[[ $RC -eq 0 && $OUT != *hibernated* ]] || add "exit $RC: $(tail -3 <<< "$OUT" | tr '\n' '|')"
note "a raw capture goes on" "$why"

finish
