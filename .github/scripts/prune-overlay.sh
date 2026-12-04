#!/bin/bash
#
# Usage: .github/scripts/prune-overlay.sh <arch> prune   (after the restore)
#        .github/scripts/prune-overlay.sh <arch> record  (after build.sh, on a miss)
#
# Run from the repo root.
#
# The tree cache key leaves out the rootfs overlay file list, so adding an
# overlay file keeps the cached tree. build.sh copies the overlay into the tree
# with rsync, and rsync never deletes. A file removed from the overlay would
# stay in the cached tree and ship. So this script deletes each path that the
# cached manifest lists and the checkout does not. It deletes the path in the
# copied overlay (board/...) and in output/target.
#
# The manifest is fssource<arch>/.fog-overlay-files. A hit with no manifest is
# a tree from before this script. It cannot be pruned, so it is removed and
# the build runs in full. After a miss, "record" writes the current list so the
# saved tree carries it. A hit never saves, so the cached manifest stays old.
# Each run then prunes against that old list, which is correct.

arch=$1
mode=$2
tree="fssource$arch"
overlay=Buildroot/board/FOG/FOS/rootfs_overlay
manifest="$tree/.fog-overlay-files"

[[ -n $arch && ( $mode == prune || $mode == record ) ]] || {
    echo "usage: $0 <arch> prune|record" >&2
    exit 2
}

current=$(git ls-files "$overlay" | sed "s#^$overlay/##" | sort)

if [[ $mode == record ]]; then
    printf '%s\n' "$current" > "$manifest"
    exit 0
fi

# Nothing was restored on a miss, so there is no tree to prune.
[[ -d $tree ]] || exit 0

if [[ ! -f $manifest ]]; then
    echo "No overlay manifest in the cached $tree. Removing it for a full build."
    rm -rf "$tree"
    exit 0
fi

while IFS= read -r path; do
    [[ -n $path ]] || continue
    echo "Pruning removed overlay file: $path"
    rm -f "$tree/output/target/$path" "$tree/board/FOG/FOS/rootfs_overlay/$path"
done < <(comm -23 <(sort "$manifest") <(printf '%s\n' "$current"))
