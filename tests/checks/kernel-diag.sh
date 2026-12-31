#!/bin/bash
#
# The diagnostic kernel (fos#402): build.sh --diag and its config fragment.
#
#   tests/checks/kernel-diag.sh
#
# The kernel drops an option that it cannot build and says nothing. A kernel
# with no QR code then looks like a good build. applyDiagConfig must stop.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
FRAGMENT="$REPO/configs/kernel-diag.fragment"
WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT

fail=0
check() {
    if [[ $2 == "$3" ]]; then
        echo "ok    $1"
    else
        echo "FAIL  $1: expected '$2', got '$3'"
        fail=1
    fi
}

# The function under test, taken from build.sh itself.
sed -n '/^function applyDiagConfig()/,/^}/p' "$REPO/build.sh" > "$WORK/fn.sh"
check "build.sh has applyDiagConfig" 1 "$(grep -c '^function applyDiagConfig()' "$WORK/fn.sh")"

# run <rust status> <option that make drops, or ''>: prints the exit status.
# The make double does what the kernel does: the last value of an option wins.
run() {
    mkdir -p "$WORK/src"
    echo 'CONFIG_FB_EFI=y' > "$WORK/src/.config"
    (
        cd "$WORK/src" || exit 9
        make() {
            [[ $1 == rustavailable ]] && return "$rust"
            [[ -n $drop ]] && sed -i "/^$drop=/d" .config
            return 0
        }
        rust=$1 drop=$2
        . "$WORK/fn.sh"
        applyDiagConfig "$FRAGMENT"
    ) > "$WORK/out" 2>&1
    echo $?
}

check "all options taken: the build goes on" 0 "$(run 0 '')"
check "no Rust: the build stops" 1 "$(run 1 '')"
while IFS= read -r option; do
    check "$option dropped: the build stops" 1 "$(run 0 "$option")"
    check "$option dropped: the message names it" 1 "$(grep -c "did not take this option: $option=" "$WORK/out")"
done < <(sed -n 's/^\(CONFIG_[A-Z0-9_]*\)=.*/\1/p' "$FRAGMENT")

# What the diagnostic kernel is for.
for line in CONFIG_DRM_EFIDRM=y CONFIG_DRM_VESADRM=y CONFIG_DRM_PANIC=y \
    CONFIG_DRM_PANIC_SCREEN_QR_CODE=y 'CONFIG_DRM_PANIC_SCREEN="qr_code"' \
    '# CONFIG_FB_EFI is not set' '# CONFIG_FB_VESA is not set'; do
    check "fragment has: $line" 1 "$(grep -cxF -- "$line" "$FRAGMENT")"
done
# With a URL, a phone would send the kernel log to that address.
check "the QR code has no URL" 1 "$(grep -cxF 'CONFIG_DRM_PANIC_SCREEN_QR_CODE_URL=""' "$FRAGMENT")"

# The normal kernel stays as it is, and the diagnostic one has its own name.
check "kernelx64.config keeps the EFI framebuffer" 1 "$(grep -cx 'CONFIG_FB_EFI=y' "$REPO/configs/kernelx64.config")"
check "kernelx64.config has no Rust" 0 "$(grep -cx 'CONFIG_RUST=y' "$REPO/configs/kernelx64.config")"
check "the diagnostic kernel is bzImage-diag" 1 "$(grep -c "diag == y .*kernelfile='bzImage-diag'" "$REPO/build.sh")"
check "the official release does not ship it" 0 "$(grep -c 'bzImage-diag' "$REPO/.github/workflows/create_release.yml")"

# Only x64. checkDependencies comes later, so this needs no packages.
out=$(cd "$REPO" && ./build.sh --diag -a arm64 2>&1)
check "--diag -a arm64 is refused" "1 1" "$? $(grep -c 'builds only the x64 kernel' <<< "$out")"

exit $fail
