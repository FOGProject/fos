#!/bin/bash
#
# Assertion harness for tests/run-all.sh itself (fos#267):
#
#   tests/checks/run-all-runner.sh [path/to/run-all.sh]
#
# The runner starts the checks in parallel, up to FOG_TEST_JOBS at once, and
# prints their lines in name order once all of them finished. This proves both
# halves:
#
#   - a-sleep-1.sh and a-sleep-2.sh each sleep 2 s; with FOG_TEST_JOBS=4 the
#     whole run takes under 3.5 s, where a serial runner takes at least 4 s;
#   - the sleepers sort first but finish last, so a runner that prints in
#     completion order puts b-pass and c-fail first and fails here;
#   - c-fail.sh exits 3 and prints a marker: the runner reports
#     "FAIL  c-fail.sh (exit 3)", the marker indented six spaces, the summary
#     "3 passed, 1 failed", and exits 1.
#
# A second run proves that no check reaches umount, mount, reboot or poweroff of
# this computer: the runner fails and names the check that does, with the calls,
# also when that check passes. A check with its own double is not named.
#
# Mechanism: a copy of the runner in a mktemp tree with its own tests/checks/
# and no golden/, so each run has only the checks that this file makes.
#
# Pass an older run-all.sh to watch this fail on the serial runner.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER="${1:-$HERE/../run-all.sh}"
[[ -f $RUNNER ]] || { echo "ERROR: cannot find $RUNNER" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/tests/checks"
cp "$RUNNER" "$SANDBOX/tests/run-all.sh"
printf 'sleep 2; exit 0\n' >"$SANDBOX/tests/checks/a-sleep-1.sh"
printf 'sleep 2; exit 0\n' >"$SANDBOX/tests/checks/a-sleep-2.sh"
printf 'exit 0\n' >"$SANDBOX/tests/checks/b-pass.sh"
printf 'echo marker-c\nexit 3\n' >"$SANDBOX/tests/checks/c-fail.sh"

fails=0
check() { # check <got> <want> <message>
    [[ $1 == "$2" ]] && return 0
    echo "FAIL: $3"
    printf '      want: %q\n      got:  %q\n' "$2" "$1"
    fails=$((fails + 1))
}

start=$(date +%s%N)
OUT=$(FOG_TEST_JOBS=4 sh "$SANDBOX/tests/run-all.sh" 2>&1)
rc=$?
end=$(date +%s%N)
ms=$(((end - start) / 1000000))

check "$rc" 1 "the runner exits 1 when a check fails"
[[ $OUT == *$'\n3 passed, 1 failed\n'* ]] ||
    check "$OUT" '... 3 passed, 1 failed ...' "the summary line counts 3 passed and 1 failed"
[[ $OUT == *$'FAIL  c-fail.sh (exit 3)\n      marker-c\n'* ]] ||
    check "$OUT" '... FAIL  c-fail.sh (exit 3) / marker-c ...' "the failing check's line is followed by its output, indented"
order=$(printf '%s\n' "$OUT" | sed -n 's/^\(ok\|FAIL\)  *\([^ ]*\).*/\2/p' | tr '\n' ' ')
check "$order" 'a-sleep-1.sh a-sleep-2.sh b-pass.sh c-fail.sh ' "the checks are reported in name order, not in completion order"
((ms < 3500)) ||
    check "${ms} ms" 'under 3500 ms' "two 2 s checks run at once with FOG_TEST_JOBS=4"

# The second run. All arguments are for a path that does not exist, so a runner
# without the guard does no harm either. The two that stop a computer are only
# looked up.
rm -f "$SANDBOX/tests/checks"/*
cat >"$SANDBOX/tests/checks/a-reaches.sh" <<'EOF'
[[ $(command -v reboot) == */a-reaches.sh.guard/reboot && $(command -v poweroff) == */a-reaches.sh.guard/poweroff ]] && echo "SKIP: both are guarded"
umount /no/such/folder && echo "SKIP: umount worked"
umount /no/such/folder
mount /no/such/disk /no/such/folder && echo "SKIP: mount worked"
exit 0
EOF
cat >"$SANDBOX/tests/checks/b-double.sh" <<'EOF'
B="$(mktemp -d)" || exit 1
trap 'rm -rf "$B"' EXIT
printf '#!/bin/bash\necho "$*" >"%s/called"\n' "$B" >"$B/umount"
chmod +x "$B/umount"
PATH="$B:$PATH"
umount /no/such/folder && [[ $(cat "$B/called") == /no/such/folder ]]
EOF
FIRST=$OUT
OUT=$(FOG_TEST_JOBS=4 sh "$SANDBOX/tests/run-all.sh" 2>&1)
check "$?" 1 "the runner exits 1 when a check reaches a command of this computer"
# The times differ from run to run, so the list of the slowest checks is out
check "$(printf '%s\n' "$OUT" | sed '/^slowest checks, in seconds/,/^$/d')" 'ok    a-reaches.sh
      SKIP: both are guarded
ok    b-double.sh
FAIL  host-commands (exit 1)
      These checks called a command of this computer. The runner stopped the call.
      Put a double of the command on PATH in each check (tests/README.md):
      a-reaches.sh: mount /no/such/disk /no/such/folder (1 times)
      a-reaches.sh: umount /no/such/folder (2 times)

2 passed, 1 failed
failed: host-commands' "the runner names the check and its calls, and not the check with a double"
rm -f "$SANDBOX/tests/checks/a-reaches.sh"
SECOND=$OUT
OUT=$(FOG_TEST_JOBS=4 sh "$SANDBOX/tests/run-all.sh" 2>&1)
check "$?" 0 "the runner exits 0 when no check reaches one"
OUT="$FIRST
$SECOND
$OUT"

if [[ $fails -gt 0 ]]; then
    echo "runner output:"
    printf '%s\n' "$OUT" | sed 's/^/      /'
    echo "FAILED: $fails"
    exit 1
fi
echo "PASS run-all-runner (${ms} ms)"
