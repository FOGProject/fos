#!/bin/bash
#
# Assertion harness for .github/scripts/check-overlay-list.sh:
#
#   tests/checks/check-overlay-list.sh
#
# Why this exists. The release workflows restore a Buildroot tree cache by a
# key prefix, so a tree built from an older rootfs overlay file list can come
# back. build.sh copies the overlay into the tree with rsync, which never
# deletes. An added file is safe. A removed file would stay in the tree and
# ship, and deleting it alone could drop a file a package installs. So the
# script removes the whole tree on a removal or a missing manifest. This check
# builds a fake fssource tree in a scratch git repo and runs the script on it.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../.github/scripts/check-overlay-list.sh"

fails=0
ok() { echo "  ok: $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT
cd "$work" || exit 1
git init -q .
ovl=Buildroot/board/FOG/FOS/rootfs_overlay
mkdir -p "$ovl/usr/share/fog/lib" "$ovl/bin"
echo a > "$ovl/usr/share/fog/lib/keep.sh"
echo b > "$ovl/bin/new.sh"
git add . >/dev/null 2>&1

# Make a cached tree whose manifest is $1 (a printf format), or none if empty.
make_tree() {
    rm -rf fssourcex64
    mkdir -p fssourcex64/output/target/etc
    echo u > fssourcex64/output/target/etc/unrelated
    [[ -n $1 ]] && printf "$1" > fssourcex64/.fog-overlay-files
    return 0
}

make_tree 'usr/share/fog/lib/keep.sh\n'
"$SCRIPT" x64 check >/dev/null 2>&1
if [[ -e fssourcex64/output/target/etc/unrelated ]]; then
    ok "additions only keep the tree and its target files"
else
    bad "additions only removed the tree"
fi

make_tree 'usr/share/fog/lib/keep.sh\nusr/share/fog/lib/gone.sh\n'
"$SCRIPT" x64 check >/dev/null 2>&1
[[ ! -e fssourcex64 ]] && ok "a removed overlay file removes the tree" \
    || bad "a removed overlay file kept the tree"

make_tree ''
"$SCRIPT" x64 check >/dev/null 2>&1
[[ ! -e fssourcex64 ]] && ok "a tree with no manifest is removed" \
    || bad "a tree with no manifest was kept"

make_tree '/etc/abs\n../up\nbin/new.sh\nusr/share/fog/lib/keep.sh\n'
"$SCRIPT" x64 check >/dev/null 2>&1
[[ -e fssourcex64 ]] && ok "absolute and .. manifest lines are ignored" \
    || bad "an unsafe manifest line removed the tree"

rm -rf fssourcex64
"$SCRIPT" x64 check >/dev/null 2>&1 && ok "check on a missing tree succeeds" \
    || bad "check on a missing tree failed"

# An exact hit never runs the script, so "keep" is the workflow's own job. The
# record mode must still write the list a later prefix hit compares against.
mkdir fssourcex64
"$SCRIPT" x64 record >/dev/null 2>&1
if [[ $(cat fssourcex64/.fog-overlay-files 2>/dev/null) == $'bin/new.sh\nusr/share/fog/lib/keep.sh' ]]; then
    ok "record writes the current list"
else
    bad "record wrote the wrong list"
fi

mkdir -p evil
if "$SCRIPT" '../evil' check >/dev/null 2>&1; then
    bad "a bad arch was accepted"
elif [[ -d evil ]]; then
    ok "a bad arch is refused"
else
    bad "a bad arch removed a directory"
fi

echo "$((fails)) failure(s)"
[[ $fails -eq 0 ]]
