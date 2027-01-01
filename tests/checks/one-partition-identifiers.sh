#!/bin/bash
#
# A deploy of one partition must not change the disk identifier, or the types
# and identifiers of the partitions (fogproject#4683).
#
#   tests/checks/one-partition-identifiers.sh   # exits non-zero on any failure
#
# performRestore() and restoreUUIDInformation() are the real functions. What
# reads or writes a disk is a double, and sgdisk writes down its arguments.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"
S="$(mktemp -d)" || exit 1
trap 'rm -rf "$S"' EXIT
fail=0

assert() {
    if [[ $2 == "$3" ]]; then
        echo "ok   - $1"
    else
        echo "FAIL - $1"
        printf '  got:  %s\n  want: %s\n' "$2" "$3"
        fail=1
    fi
}

# The image: partition 2 has the type of a Recovery partition.
cat > "$S/d1.partitions" <<'T'
label: gpt
label-id: AAAAAAAA-0000-0000-0000-000000000000
device: /dev/sda
unit: sectors

/dev/sda1 : start=2048, size=2048, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, uuid=AAAAAAAA-0000-0000-0000-000000000001
/dev/sda2 : start=4096, size=2048, type=DE94BBA4-06D1-4D40-A16A-BFD50179D6AC, uuid=AAAAAAAA-0000-0000-0000-000000000002
T

for fn in performRestore restoreUUIDInformation; do
    awk -v f="$fn" '$0 ~ "^"f"\\(\\)"{p=1} p{print} p&&/^}/{exit}' \
        "$REPO_LIB/funcs.sh" "$REPO_LIB/partition-funcs.sh"
done > "$S/real.sh"
assert "both functions were found" "$(grep -cE '^(performRestore|restoreUUIDInformation)\(\)' "$S/real.sh")" "2"

# $1: the value of nombr, $2: the value of imgPartitionType
restore() {
    : > "$S/sgdisk"
    : > "$S/restored"
    (
        . "$S/real.sh"
        handleError() { echo "handleError: $*" >> "$S/sgdisk"; exit 1; }
        handleWarning() { echo "handleWarning: $*" >> "$S/sgdisk"; }
        dots() { :; }
        debugPause() { :; }
        sfdiskOriginalPartitionFileName() { sfdiskoriginalpartitionfilename="$S/d1.partitions"; }
        getPartitions() { parts="/dev/sda1 /dev/sda2"; }
        getPartitionNumber() { part_number="${1##*sda}"; }
        getValidRestorePartitions() {
            [[ $imgPartitionType == all ]] && restoreparts="/dev/sda1 /dev/sda2" || restoreparts="/dev/sda$imgPartitionType"
        }
        partitionIsSwap() { is_swap=0; }
        hasGPT() { hasgpt=1; }
        restorePartition() { echo "$1" >> "$S/restored"; }
        makeAllSwapSystems() { :; }
        restoreHybridMBR() { :; }
        sgdisk() { echo "$*" >> "$S/sgdisk"; }
        imgType=mps osClass=winmodern luksParts="" nombr="$1" imgPartitionType="$2"
        performRestore /dev/sda "$S" "$2" no
    ) > "$S/screen" 2>&1
}

restore 1 1
assert "one partition: it is restored" "$(cat "$S/restored")" "/dev/sda1"
assert "one partition: no identifier or type is written" "$(cat "$S/sgdisk")" ""
assert "one partition: the screen does not say so" "$(grep -c 'Resetting UUIDs' "$S/screen")" "0"

restore "" all
assert "whole disk: both partitions are restored" "$(tr '\n' ' ' < "$S/restored")" "/dev/sda1 /dev/sda2 "
assert "whole disk: the values of the image are written" "$(tr '\n' '|' < "$S/sgdisk")" \
    "-U aaaaaaaa-0000-0000-0000-000000000000 /dev/sda|-t 1:ebd0a0a2-b9e5-4433-87c0-68b6b72699c7 /dev/sda|-u 1:aaaaaaaa-0000-0000-0000-000000000001 /dev/sda|-t 2:de94bba4-06d1-4d40-a16a-bfd50179d6ac /dev/sda|-u 2:aaaaaaaa-0000-0000-0000-000000000002 /dev/sda|"

exit $fail
