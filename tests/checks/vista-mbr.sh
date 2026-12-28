#!/bin/bash
#
# Assertion harness for correctVistaMBR(), the boot sector correction of a
# Windows Vista capture.
#
#   tests/checks/vista-mbr.sh   # run all cases, exit non-zero on any failure
#
# fogmbrfix changes characters at fixed places in the text of xxd. When xxd
# went from 7 to 8 digits before the colon, every change hit the wrong byte: the
# boot flag was cleared. So the real fogmbrfix and the real xxd run here, on a
# file in place of the disk.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# A red-proof run points FOS_TEST_ROOT at an older overlay.
ROOT="${FOS_TEST_ROOT:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
FUNCS="$ROOT/usr/share/fog/lib/funcs.sh"
SOURCE="$HERE/../../Buildroot/package/fog/src/fogmbrfix.cpp"

[[ -f $FUNCS && -f $SOURCE ]] || { echo "ERROR: cannot find funcs.sh or fogmbrfix.cpp" >&2; exit 2; }
for t in g++ xxd; do
    command -v "$t" >/dev/null || { echo "ERROR: $t is needed" >&2; exit 2; }
done

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
g++ -w -fpermissive -o "$SANDBOX/fogmbrfix" "$SOURCE" || { echo "ERROR: fogmbrfix does not build" >&2; exit 2; }
PATH="$SANDBOX:$PATH"

# The function works on fixed names in /, which a test cannot write.
awk '/^correctVistaMBR\(\) \{/,/^\}/' "$FUNCS" | sed "s#/tmp\.mbr#$SANDBOX/tmp.mbr#g; s#/mbr\.mbr#$SANDBOX/mbr.mbr#g" > "$SANDBOX/function.sh"
grep -q fogmbrfix "$SANDBOX/function.sh" || { echo "ERROR: cannot read correctVistaMBR()" >&2; exit 2; }
handleError() { echo "handleError: $1"; exit 1; }
checkStatus() { [[ $1 -eq 0 ]] || handleError "$3"; }
dots() { :; }
debugPause() { :; }
. "$SANDBOX/function.sh"

PASS=0 FAIL=0
note() {
    if [[ -z $2 ]]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $1"; echo "      $2"; fi
}
# $1 is the first partition entry as hex. Boot code, signature 11223344.
disk() {
    head -c 440 /dev/zero | tr '\0' '\220' > "$SANDBOX/disk"
    printf '112233440000%s%s55aa' "$1" "$(printf '00%.0s' {1..48})" | xxd -r -p >> "$SANDBOX/disk"
    head -c 4096 /dev/zero >> "$SANDBOX/disk"
    cp "$SANDBOX/disk" "$SANDBOX/before"
}
changed() { cmp -n 512 -l "$SANDBOX/before" "$SANDBOX/disk" | awk '{printf "%s%d", s, $1 - 1; s = " "}'; }

# Active NTFS partition at sector 2048.
ENTRY=8020210007feffff0008000000200300
disk "$ENTRY"
out=$(correctVistaMBR "$SANDBOX/disk") || true
[[ $(changed) == "440 441 442 443" ]] && why="" || why="changed bytes: $(changed) $out"
note "MBR: only the disk signature is cleared" "$why"
[[ $(xxd -s 446 -l 16 -p "$SANDBOX/disk") == "$ENTRY" ]] && why="" || why="entry: $(xxd -s 446 -l 16 -p "$SANDBOX/disk")"
note "MBR: the boot flag and the partition stay" "$why"

# The protective entry of a GPT disk.
disk 00000200eeffffff01000000ffffff07
out=$(correctVistaMBR "$SANDBOX/disk") || true
[[ -z $(changed) ]] && why="" || why="changed bytes: $(changed) $out"
note "GPT: nothing is written" "$why"

echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
