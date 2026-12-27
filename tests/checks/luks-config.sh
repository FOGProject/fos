#!/bin/bash
#
# Assertion harness for what a capture and a deploy of a LUKS partition need (ADR-0032),
# in configs/fs*.config and configs/kernel*.config.
#
#   tests/checks/luks-config.sh                  # check the committed configs
#   tests/checks/luks-config.sh -b               # also check the .config of a build, in
#                                                # kernelsource<arch>/ and fssource<arch>/
#   tests/checks/luks-config.sh --configs <dir>  # check the configs in <dir>
#
# Without one of these options nothing fails at the build. The deploy then stops at each
# computer, or a capture cannot read /etc/crypttab and only warns. FOS has no kernel
# modules, so =y is the only value that works. -b reads what Kconfig made: it drops an
# option whose dependencies are not met, with no message (the trap in ADR-0010).
#
# argon2id comes from OpenSSL here, and its threads need the thread pool.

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

KERNEL=(
    CONFIG_MD=y
    CONFIG_BLK_DEV_DM=y
    CONFIG_DM_CRYPT=y
    CONFIG_CRYPTO_AES=y
    CONFIG_CRYPTO_XTS=y
    CONFIG_CRYPTO_ECB=y
    CONFIG_CRYPTO_SHA256=y
    CONFIG_EXT4_FS=y
    CONFIG_XFS_FS=y
    CONFIG_BTRFS_FS=y
)
ROOTFS=(
    BR2_PACKAGE_CRYPTSETUP=y
    BR2_PACKAGE_LIBOPENSSL_ENABLE_ARGON2=y
    BR2_PACKAGE_LIBOPENSSL_ENABLE_THREAD_POOL=y
    BR2_PACKAGE_JQ=y
    BR2_PACKAGE_LVM2_STANDARD_INSTALL=y
)

fails=0
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

# checkConfig <file> <option>...
checkConfig() {
    local file="$1" sym
    shift
    [[ -f $file ]] || { bad "[$file] file not found"; return; }
    for sym in "$@"; do
        grep -qxF "$sym" "$file" || bad "[$file] missing: $sym"
    done
    echo "  checked $file"
}

for arch in x64 x86 arm64; do
    checkConfig "$dir/kernel$arch.config" "${KERNEL[@]}"
    checkConfig "$dir/fs$arch.config" "${ROOTFS[@]}"
    [[ $checkBuilt -eq 1 ]] || continue
    if [[ -f $REPO/kernelsource$arch/.config ]]; then
        checkConfig "$REPO/kernelsource$arch/.config" "${KERNEL[@]}"
    else
        echo "NOTE: no kernelsource$arch/.config, build first"
    fi
    if [[ -f $REPO/fssource$arch/.config ]]; then
        checkConfig "$REPO/fssource$arch/.config" "${ROOTFS[@]}"
    else
        echo "NOTE: no fssource$arch/.config, build first"
    fi
done

echo
if [[ $fails -eq 0 ]]; then
    echo "PASS: FOS has what LUKS needs"
    exit 0
fi
echo "FAILED: $fails problem(s)"
exit 1
