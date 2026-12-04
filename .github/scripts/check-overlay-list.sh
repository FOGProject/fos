#!/bin/bash
#
# Usage: .github/scripts/check-overlay-list.sh <arch> check   (after a restore by prefix)
#        .github/scripts/check-overlay-list.sh <arch> record  (after build.sh, before the save)
#
# Run from the repo root. <arch> is x86, x64 or arm64.
#
# The tree cache key holds a hash of the rootfs overlay file list. A restore by
# prefix finds a tree built from an older list. build.sh copies the overlay into
# the tree with rsync, and rsync never deletes. An added file is safe: the build
# copies it in. A removed file is not safe, because it stays in the tree and
# ships. Deleting it alone is not safe either. Some overlay files replace a file
# that a package installs, such as etc/inittab. The package stamps are done, so
# a build would not restore the package file.
#
# So "check" removes the whole tree when the old list has a path that the new
# list lacks, or when the tree has no manifest. The next build then runs in
# full. The manifest is fssource<arch>/.fog-overlay-files. "record" writes the
# current list, so the saved tree carries it.

set -euo pipefail

arch=${1:-}
mode=${2:-}

if [[ ! $arch =~ ^(x86|x64|arm64)$ || ! $mode =~ ^(check|record)$ ]]; then
    echo "usage: $0 x86|x64|arm64 check|record" >&2
    exit 2
fi

tree="fssource$arch"
overlay=Buildroot/board/FOG/FOS/rootfs_overlay
manifest="$tree/.fog-overlay-files"

current=$(git ls-files "$overlay" | sed "s#^$overlay/##" | sort)

if [[ $mode == record ]]; then
    printf '%s\n' "$current" > "$manifest"
    exit 0
fi

# A restore by prefix always gives a tree. Without one there is nothing to do.
[[ -d $tree ]] || exit 0

if [[ ! -f $manifest ]]; then
    echo "No overlay manifest in the cached $tree. Removing it for a full build."
    rm -rf "$tree"
    exit 0
fi

# Skip a manifest line that is absolute or has "..": it is not an overlay path.
removed=$(grep -v -e '^/' -e '\.\.' "$manifest" | sort | comm -23 - <(printf '%s\n' "$current") || true)
if [[ -n $removed ]]; then
    echo "Overlay files removed since the cached tree was built:"
    printf '%s\n' "$removed" | sed 's/^/  /'
    echo "Removing the cached $tree for a full build."
    rm -rf "$tree"
else
    echo "Overlay changes are additions only. Keeping the cached $tree."
fi
