#!/bin/bash
#
# The fwupd patches in Buildroot/package/fwupd apply to the fwupd that
# Buildroot builds, with the options that Buildroot uses.
#
#   tests/checks/fwupd-patch-applies.sh
#
# Why this exists. build.sh lays these patches over Buildroot's own fwupd
# package. Nothing reads them before that build, which takes hours. Buildroot
# allows no fuzz, so one changed context line stops the build.
#
# The check downloads the source and compares its SHA-256. With no network it
# prints SKIP and exits 0. A source with another hash is a failure.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."

# These three belong together. Buildroot names the fwupd version and the hash in
# package/fwupd/fwupd.mk and package/fwupd/fwupd.hash.
BUILDROOT=2026.02.3
FWUPD=2.0.4
SHA256=06a621a9276eca70d8613b114af0c861890ac369d064a28377878e09617e36ce

fail=0
ok()  { echo "ok    $1"; }
bad() { echo "FAIL  $1"; fail=1; }
finish() { echo; [[ $fail -eq 0 ]] && echo "PASS" || echo "FAIL"; exit "$fail"; }

pinned=$(sed -n "s/^.*BUILDROOT_VERSION='\([^']*\)'.*/\1/p" "$REPO/build.sh")
if [[ $pinned == "$BUILDROOT" ]]; then
    ok "build.sh pins Buildroot $BUILDROOT, which builds fwupd $FWUPD"
else
    bad "build.sh pins Buildroot '$pinned', not $BUILDROOT: read the fwupd version and hash of that Buildroot, then update this check"
    finish
fi

shopt -s nullglob
patches=("$REPO"/Buildroot/package/fwupd/*.patch)
if [[ ${#patches[@]} -eq 0 ]]; then
    bad "there is no patch in Buildroot/package/fwupd"
    finish
fi

scratch=$(mktemp -d) || exit 2
trap 'rm -rf -- "$scratch"' EXIT
if ! curl -qfsSL --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 15 --max-time 120 \
    "https://github.com/fwupd/fwupd/releases/download/$FWUPD/fwupd-$FWUPD.tar.xz" -o "$scratch/fwupd.tar.xz"; then
    [[ $fail -eq 0 ]] && echo "SKIP: could not download fwupd $FWUPD, so the patches were not applied"
    exit "$fail"
fi
if ! echo "$SHA256  $scratch/fwupd.tar.xz" | sha256sum --strict -c - > /dev/null 2>&1; then
    bad "the fwupd $FWUPD source does not have the hash that Buildroot pins"
    finish
fi
mkdir "$scratch/src"
tar -xf "$scratch/fwupd.tar.xz" -C "$scratch/src" --strip-components=1 || { bad "the fwupd source does not unpack"; finish; }

# The options are the ones in Buildroot's support/scripts/apply-patches.sh.
for patch in "${patches[@]}"; do
    if patch -F0 -g0 -p1 --no-backup-if-mismatch -d "$scratch/src" -t -N < "$patch" > "$scratch/log" 2>&1; then
        ok "${patch##*/} applies to fwupd $FWUPD"
    else
        bad "${patch##*/} does not apply to fwupd $FWUPD"
        cat "$scratch/log"
    fi
done
finish
