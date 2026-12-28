#!/bin/bash
#
# Assertion harness for the kernel-line loop in funcs.sh and in S40network:
#
#   tests/checks/kernel-line.sh
#
# Each loop runs every name=value word of /proc/cmdline through eval "export".
# A word that fails there must not end a set -e shell (fos#254). Two words fail:
# a=x;b=1 runs b as a command (exit 127), and a dotted module option such as
# i915.modeset=0 is not a valid name (exit 1). A normal word after them must
# still be set.
#
# Mechanism: funcs.sh is a sandbox copy with /proc/cmdline and /tmp/ rewritten,
# sourced whole by a child bash with set -e, as a post-download script does.
# S40network runs a whole boot, so only its loop is cut out and sourced.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
S40="$OVERLAY/etc/init.d/S40network"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }
[[ -f $S40 ]] || { echo "ERROR: cannot find S40network at $S40" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/tmp"

fails=0
has() { # has <haystack> <needle> <message>
    [[ $1 == *"$2"* ]] && return 0
    echo "FAIL: $3"
    echo "      wanted to see: $2"
    echo "      in: $1"
    fails=$((fails + 1))
}

# The /tmp/ rewrite goes first: the sandbox itself lives under /tmp/.
cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
cp "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/ipv6-funcs.sh"
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
# The S40network loop: from its for line to the first done.
awk '/^for var in \$\(cat \/proc\/cmdline\)/ {on=1} on {print} on && /^done/ {exit}' "$S40" \
    | sed -e "s#/proc/cmdline#$SANDBOX/cmdline#g" > "$SANDBOX/s40loop.sh"
grep -q 'eval "export' "$SANDBOX/s40loop.sh" || { echo "ERROR: the kernel-line loop was not found in S40network" >&2; exit 2; }

# run <file to source> <kernel command line> -> OUT
run() {
    printf '%s\n' "$2" > "$SANDBOX/cmdline"
    OUT=$(cd "$SANDBOX" && env -u mode -u a bash -c 'set -e
. "$1" >/dev/null 2>&1
echo "past=yes mode=[${mode-unset}] a=[${a-unset}]"' _ "$1" 2>&1)
}

for lib in funcs.sh s40loop.sh; do
    # a trailing command in the value: b runs as a command and exits 127
    run "$SANDBOX/$lib" 'loglevel=3 a=x;b=1 mode=onlydebug'
    has "$OUT" "past=yes" "$lib: a=x;b=1 under set -e: the shell goes on"
    has "$OUT" "mode=[onlydebug]" "$lib: a=x;b=1 under set -e: the next word still sets"
    # a dotted module option is not a valid name: export exits 1
    run "$SANDBOX/$lib" 'loglevel=3 i915.modeset=0 mode=onlydebug'
    has "$OUT" "past=yes" "$lib: i915.modeset=0 under set -e: the shell goes on"
    has "$OUT" "mode=[onlydebug]" "$lib: i915.modeset=0 under set -e: the next word still sets"
    # a plain word sets as before
    run "$SANDBOX/$lib" 'loglevel=3 a=x mode=onlydebug'
    has "$OUT" "past=yes mode=[onlydebug] a=[x]" "$lib: a=x and mode=onlydebug set as before"
done

if [[ $fails -gt 0 ]]; then
    echo "FAILED: $fails"
    exit 1
fi
echo "PASS kernel-line"
