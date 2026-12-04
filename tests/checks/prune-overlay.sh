#!/bin/bash
#
# Assertion harness for .github/scripts/prune-overlay.sh:
#
#   tests/checks/prune-overlay.sh
#
# Why this exists. The release workflows keep the Buildroot tree cache when the
# rootfs overlay file list changes. build.sh copies the overlay into the tree
# with rsync, which never deletes. So a file removed from the overlay would stay
# in the cached tree and ship in the init. The script deletes it. This check
# builds a fake fssource tree in a scratch git repo and runs the script on it.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../.github/scripts/prune-overlay.sh"

fails=0
ok() { echo "  ok: $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work" || exit 1
git init -q .
ovl=Buildroot/board/FOG/FOS/rootfs_overlay
mkdir -p "$ovl/usr/share/fog/lib" "$ovl/bin"
echo a > "$ovl/usr/share/fog/lib/keep.sh"
echo b > "$ovl/bin/new.sh"
git add . >/dev/null 2>&1

# Cached tree: the old list had keep.sh and gone.sh. new.sh was added later.
mkdir -p fssourcex64/output/target/usr/share/fog/lib fssourcex64/output/target/etc \
         fssourcex64/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib
t=fssourcex64/output/target
o=fssourcex64/board/FOG/FOS/rootfs_overlay
for d in $t $o; do
    echo a > "$d/usr/share/fog/lib/keep.sh"
    echo g > "$d/usr/share/fog/lib/gone.sh"
done
echo u > $t/etc/unrelated
printf 'usr/share/fog/lib/gone.sh\nusr/share/fog/lib/keep.sh\n' > fssourcex64/.fog-overlay-files

"$SCRIPT" x64 prune >/dev/null 2>&1

[[ ! -e $t/usr/share/fog/lib/gone.sh ]] && ok "removed file deleted from output/target" \
    || bad "removed file still in output/target"
[[ ! -e $o/usr/share/fog/lib/gone.sh ]] && ok "removed file deleted from the copied overlay" \
    || bad "removed file still in the copied overlay"
[[ -e $t/usr/share/fog/lib/keep.sh ]] && ok "kept file untouched" \
    || bad "kept file was deleted"
[[ ! -e $t/bin/new.sh ]] && ok "added file not created or touched" \
    || bad "added file appeared in the tree"
[[ -e $t/etc/unrelated ]] && ok "unrelated target file untouched" \
    || bad "unrelated target file was deleted"

# A tree with no manifest is removed so the build runs in full.
rm -f fssourcex64/.fog-overlay-files
"$SCRIPT" x64 prune >/dev/null 2>&1
[[ ! -e fssourcex64 ]] && ok "tree with no manifest removed" \
    || bad "tree with no manifest was kept"

# A miss has no tree: prune does nothing, record writes the current list.
"$SCRIPT" x64 prune >/dev/null 2>&1 && ok "prune on a missing tree succeeds" \
    || bad "prune on a missing tree failed"
mkdir fssourcex64
"$SCRIPT" x64 record >/dev/null 2>&1
if [[ $(cat fssourcex64/.fog-overlay-files 2>/dev/null) == $'bin/new.sh\nusr/share/fog/lib/keep.sh' ]]; then
    ok "record writes the current list"
else
    bad "record wrote the wrong list"
fi

echo "$((fails)) failure(s)"
[[ $fails -eq 0 ]]
