#!/bin/bash
#
# The parts of tests/run-all.sh (FOG_TEST_PART): every check is in exactly one.
#
#   tests/checks/run-all-parts.sh [path/to/run-all.sh]
#
# CI runs the suite in parts on several machines. A check that is in no part
# never runs, and nothing else would say so. This pins, for the real checks and
# for a scratch tree:
#   - the parts together are the whole list, with no check twice;
#   - a new check, one that tests/timings.txt does not name, is in a part;
#   - the longest check starts first, and the report stays in name order;
#   - golden/run.sh check runs in part 1 only;
#   - a part that fails makes the run fail, and a wrong part is refused;
#   - a run with no check fails, in parts and in one piece;
#   - a check does not get FOG_TEST_PART, so a copy of the runner in a check
#     runs all its checks.
#
# Modeled on fogproject's tests/run-all-parts.test.sh.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER="${1:-$HERE/../run-all.sh}"
[[ -f $RUNNER ]] || { echo "ERROR: cannot find $RUNNER" >&2; exit 2; }
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
unset FOG_TEST_PART FOG_TEST_LIST

pass=0
fail=0
is() {
    if [[ $1 == "$2" ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL: %s: expected "%s", got "%s"\n' "$3" "$2" "$1"
    fi
}

# --- the real checks ----------------------------------------------------------
# FOG_TEST_LIST runs nothing, so this does not start the suite inside itself.
whole=$(ls "$HERE"/*.sh | LC_ALL=C sort)
for parts in 1 2 3 4 7; do
    all=$(for ((p = 1; p <= parts; p++)); do
        FOG_TEST_LIST=1 FOG_TEST_PART=$p/$parts sh "$RUNNER" | sed "s,.*/,$HERE/,"
    done | LC_ALL=C sort)
    [[ $all == "$whole" ]] && same=yes || same=no
    is "$same" yes "$parts parts are every check once"
done

# --- a scratch tree -----------------------------------------------------------
T="$SANDBOX/tests"
mkdir -p "$T/checks" "$T/golden"
cp "$RUNNER" "$T/run-all.sh"
for n in a b c d e f; do echo '[[ -z ${FOG_TEST_PART+x}${FOG_TEST_LIST+x} ]]' > "$T/checks/$n.sh"; done
printf '#!/bin/sh\nexit 0\n' > "$T/golden/run.sh"
chmod +x "$T/golden/run.sh"
printf '# a comment\n90 a.sh\n30 e.sh\n20 b.sh\n10 c.sh\n5 gone.sh\n' > "$T/timings.txt"
part() { FOG_TEST_LIST=1 FOG_TEST_PART=$1 sh "$T/run-all.sh" | sed 's,.*/,,; s/\.sh$//' | tr '\n' ' '; }
# The names of the report lines of one run
report() { FOG_TEST_PART=$1 sh "$T/run-all.sh" 2>&1 | sed -n 's/^\(ok\|FAIL\)  *\([^ ]*\).*/\2/p' | tr '\n' ' '; }
is "$(part 1/1)" "a e b c d f " "one part: the longest first, then by name"
is "$(part 1/2)" "a " "the longest check has a part"
is "$(part 2/2)" "e b c d f " "the other checks, with those that the timings do not name"
is "$(report 1/1)" "a.sh b.sh c.sh d.sh e.sh f.sh golden/run.sh " "the report is in name order"
is "$(report 1/2)" "a.sh golden/run.sh " "part 1 runs golden/run.sh"
is "$(report 2/2)" "b.sh c.sh d.sh e.sh f.sh " "part 2 does not run golden/run.sh"
out=$(FOG_TEST_PART=2/2 sh "$T/run-all.sh" 2>&1)
is "$?" 0 "a check does not get FOG_TEST_PART or FOG_TEST_LIST"
slow=$(sed -n '/^slowest checks, in seconds/,/^$/p' <<<"$out" | grep -c '^  [0-9]*\.[0-9] [a-z]\.sh$')
is "$slow" 5 "the slowest checks are listed with their seconds"
rm "$T/timings.txt"
is "$(part 1/2)/ $(part 2/2)" "a c e / b d f " "no timings: by the number of checks"

for wrong in 0/2 3/2 2 a/2 1/ /2 1/2/3 1/0; do
    out=$(FOG_TEST_PART=$wrong sh "$T/run-all.sh" 2>&1)
    is "$? ${out%%:*}" "1 run-all" "the part '$wrong' is refused"
done
out=$(FOG_TEST_PART=7/7 sh "$T/run-all.sh" 2>&1)
is "$? $out" "1 run-all: part 7/7 has no checks" "a part with no check is an error"

echo 'echo broken; exit 3' > "$T/checks/f.sh"
codes=
for p in 1 2; do
    out=$(FOG_TEST_PART=$p/2 sh "$T/run-all.sh" 2>&1)
    codes+="$? "
    [[ $out == *"FAIL  f.sh (exit 3)"* ]] && codes+="f "
done
is "$codes" "0 1 f " "only the part that has the failed check fails"

rm "$T/checks"/*.sh
out=$(sh "$T/run-all.sh" 2>&1)
is "$? $out" "1 run-all: part 1/1 has no checks" "a run in one piece with no check is an error"

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
