#!/bin/bash
#
# Assertion harness for the kernel symbols that the temporary layer of a capture
# needs (ADR-0029), in configs/kernel*.config.
#
#   tests/checks/capture-layer-config.sh                  # check the committed configs
#   tests/checks/capture-layer-config.sh -b               # also check the post-oldconfig
#                                                         # .config in kernelsource<arch>/
#   tests/checks/capture-layer-config.sh --configs <dir>  # check <dir>/kernel<arch>.config
#
# The changes of the layer go through a loop device to a dm-snapshot. Without one
# of the two, no capture fails: a BitLocker partition with a clear key silently
# keeps its size again, and its image does not fit a smaller disk. FOS has no
# modules, so =y is the only value that works.
#
# -b reads the config that Kconfig made. `make oldconfig` drops a symbol whose
# dependencies are not met, with no message (the trap in ADR-0010). CONFIG_MD and
# CONFIG_BLK_DEV_DM are those dependencies of CONFIG_DM_SNAPSHOT.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."

checkBuilt=0
dir="$REPO/configs"
while [[ $# -gt 0 ]]; do
    case $1 in
        -b) checkBuilt=1; shift ;;
        --configs) [[ -n $2 ]] || exit 2; dir="$2"; shift 2 ;;
        *) echo "usage: $0 [-b] [--configs <dir>]" >&2; exit 2 ;;
    esac
done

REQUIRED=(
    CONFIG_BLK_DEV_LOOP=y
    CONFIG_MD=y
    CONFIG_BLK_DEV_DM=y
    CONFIG_DM_SNAPSHOT=y
)

fails=0
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

checkConfig() {
    local file="$1" sym
    [[ -f $file ]] || { bad "[$file] file not found"; return; }
    for sym in "${REQUIRED[@]}"; do
        grep -qxF "$sym" "$file" || bad "[$file] missing: $sym"
    done
    echo "  checked $file"
}

for arch in x64 x86 arm64; do
    checkConfig "$dir/kernel$arch.config"
    built="$REPO/kernelsource$arch/.config"
    if [[ $checkBuilt -eq 1 ]]; then
        if [[ -f $built ]]; then
            checkConfig "$built"
        else
            echo "NOTE: no $built, build first"
        fi
    fi
done

echo
if [[ $fails -eq 0 ]]; then
    echo "PASS: loop devices and the snapshot target are built in"
    exit 0
fi
echo "FAILED: $fails problem(s)"
exit 1
