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
            [[ -n $drop ]] && sed -i "/^$drop=/d; /^# $drop is not set\$/d" .config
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
    check "$option dropped: the message names it" 1 "$(grep -cE "did not take this option: (# )?$option(=| is not set)" "$WORK/out")"
done < <(sed -nE 's/^(# )?(CONFIG_[A-Z0-9_]+)(=.*| is not set)$/\2/p' "$FRAGMENT")

# buildKernel must call it, after the config is in place and before the compile,
# and must stop when it fails.
sed -n '/^function buildKernel()/,/^}/p' "$REPO/build.sh" > "$WORK/kernel.sh"
order=$(grep -oE 'kernel\$arch\.config|applyDiagConfig \.\./configs/kernel-diag\.fragment \|\| exit 1|make \$kflags -j' "$WORK/kernel.sh" | awk '{print $1}' | uniq | tr '\n' ' ')
check "buildKernel applies the fragment and stops on a failure" 'kernel$arch.config applyDiagConfig make ' "$order"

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
check "the official release does not build it" 0 "$(grep -cE 'bzImage-diag|--diag' "$REPO/.github/workflows/create_release.yml")"
check "a promotion to Latest refuses it" 1 "$(grep -c "grep -q '^bzImage-diag' .*bad+=" "$REPO/.github/workflows/promote_experimental_release.yml")"

# Only x64. It runs in a copy with no downloads: if the refusal breaks, this
# goes red and does not start a build in the checkout.
mkdir -p "$WORK/repo" "$WORK/stubs"
cp "$REPO/build.sh" "$REPO/dependencies.sh" "$REPO/package-funcs.sh" "$WORK/repo/"
for tool in wget git tar make sudo; do
    printf '#!/bin/sh\nexit 1\n' > "$WORK/stubs/$tool"
    chmod +x "$WORK/stubs/$tool"
done
out=$(cd "$WORK/repo" && PATH="$WORK/stubs:$PATH" bash ./build.sh -n --diag -a arm64 2>&1 < /dev/null)
check "--diag -a arm64 is refused" "1 1" "$? $(grep -c 'builds only the x64 kernel' <<< "$out")"

exit $fail
