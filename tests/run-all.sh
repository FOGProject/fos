#!/usr/bin/env sh
#
# Runs every FOS dev test and reports one line each.
#
# The convention these tests already follow -- standalone scripts, exit 0 for
# pass and non-zero for fail, no framework and no hardware -- was documented in
# tests/README.md but had no runner, so "the FOS tests pass" meant a human
# remembering sixteen commands and reading sixteen summaries. It also meant
# there was nothing for CI to call: fos has four workflows and all of them are
# release or dispatch, so until now not one of these assertions had ever run
# anywhere but on a maintainer's laptop.
#
# Modeled on fogproject's tests/run-all.sh, deliberately: the two projects are
# maintained by the same people and a suite that reports differently in each is
# a suite people read less carefully.
#
# PARALLEL, REPORTED IN NAME ORDER (fos#267)
#
# Each check is its own bash process, and most of a check's time is that
# process and its sandbox starting up. Run one at a time, the CI job took 3 to
# 3.6 minutes; the longest single check takes about 24 s. So the checks run
# $(nproc) at a time, through the same self-call as fogproject's runner:
# xargs -P starts `sh run-all.sh --one <results> <check>` per check.
#
# Unlike fogproject's workers, these print nothing. Each writes the check's exit
# status and output to the results directory, and the parent prints every line
# afterward, in name order. So the output is identical from run to run and
# identical to the serial runner's, and the CI summary step in fog-workflows'
# fos-tests.yml, which reads the last 20 lines, sees what it always saw.
#
# FOG_TEST_JOBS=1 runs the checks one at a time, for when a failure looks like
# two checks interfering with each other.
#
# NO CHECK REACHES THIS COMPUTER
#
# handleError() and other FOS code run umount, mount, reboot and poweroff. A
# check needs a double for each one that it reaches. So each check runs with a
# folder first on PATH in which these four write the call to a file and return
# 1. The double of a check comes before that folder. A call that got there is a
# failure at the end, with the name of the check.
#
# Usage: sh tests/run-all.sh
# Exit status 0 = every test passed, 1 = at least one failed or reached one of
# the four commands, 2 = awk is not gawk, or FOG_TEST_JOBS is not a positive
# integer.

# Runs a command with the four commands guarded.
# $1 is the results directory, $2 the name of the check, the rest is the command.
guarded() {
    guard="$1/$2.guard"
    shift 2
    mkdir "$guard" || return 1
    for c in umount mount reboot poweroff; do
        # $0 is the full path here, so a check cannot lose the folder
        printf '#!/bin/sh\necho "%s $*" >>"${0%%/*}/calls"\nexit 1\n' "$c" >"$guard/$c"
        chmod +x "$guard/$c"
    done
    PATH="$guard:$PATH" "$@"
}

# Internal: one check, run by a worker. Writes the check's exit status to
# <results>/<name>.rc and its output to <results>/<name>.out, and prints
# nothing. The check path comes LAST because xargs appends it.
if [ "$1" = '--one' ]; then
    results=$2
    t=$3
    # GNU xargs runs the command once with no path when its input is empty.
    [ -n "$t" ] || exit 0
    name=$(basename "$t")

    # bash, not sh. Every check carries a #!/bin/bash shebang and uses
    # bash-only constructs -- [[ ]], arrays, ${BASH_SOURCE[0]},
    # ${var//pat/rep} -- because the code they exercise (funcs.sh,
    # partition-funcs.sh) is itself bash and cannot be sourced by anything
    # else. Running them with `sh` works only where /bin/sh happens to BE
    # bash; on Debian and Ubuntu it is dash, and there they die on "Bad
    # substitution" before running a single assertion, which reads as a
    # failing suite rather than a mis-invoked one.
    #
    # Output is captured rather than streamed so a passing check contributes
    # one line instead of its own hundred; a failing one gets its output
    # replayed in full by the parent, which is when it is actually wanted.
    # </dev/null: a check that reads stdin gets end of file, not the input of
    # another worker.
    guarded "$results" "$name" bash "$t" >"$results/$name.out" 2>&1 </dev/null
    echo "$?" >"$results/$name.rc"
    exit 0
fi

testdir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
self="$testdir/run-all.sh"

# gawk, not any awk. procsfdisk.awk uses asort() and PROCINFO and funcs.sh uses
# gensub(), all of which are gawk extensions -- so this is a requirement of the
# CODE, not of the harness. Measured with `gawk --traditional`, three checks
# (fill-engine, mbr-extended, resize-engine) fail without them, and they fail as
# wrong ARITHMETIC rather than as a syntax error: asort() is simply an unknown
# function whose absence reorders a partition table. That reads as a broken
# partition engine rather than as a missing package, which is why this refuses
# up front instead of letting the suite report it.
#
# Debian and Ubuntu ship mawk as the default awk, so this fires on a stock
# runner and on plenty of developer machines.
# gensub() is the probe rather than asort() or PROCINFO because it is the only
# one of the three whose absence is a hard error: a missing asort() is an
# unknown function call, and PROCINFO in a non-gawk awk is just an empty array.
if ! awk 'BEGIN { exit (gensub(/a/, "b", "g", "aa") == "bb") ? 0 : 1 }' </dev/null 2>/dev/null; then
    printf 'ERROR: awk on this system is not gawk.\n' >&2
    printf '       FOS uses asort(), PROCINFO and gensub(), which are gawk\n' >&2
    printf '       extensions. Install gawk (Debian/Ubuntu: apt install gawk).\n' >&2
    exit 2
fi

jobs=${FOG_TEST_JOBS:-$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)}
# xargs -P 0 means "no limit", and a non-number makes xargs refuse to start, so
# every check would report as never finished. Refuse it here instead.
case $jobs in
    '' | *[!0-9]*) jobs_ok=no ;;
    *) [ "$jobs" -gt 0 ] && jobs_ok=yes || jobs_ok=no ;;
esac
if [ "$jobs_ok" = no ]; then
    printf 'ERROR: FOG_TEST_JOBS must be a positive integer, not "%s".\n' "$jobs" >&2
    exit 2
fi

results=$(mktemp -d) || exit 1
trap 'rm -rf "$results"' EXIT
trap 'exit 1' INT TERM

pass=0
fail=0
failed=''

# Prints one check's line, and its output when it failed. The output goes
# through $(...) and printf, as the serial runner did, so trailing blank lines
# are dropped and an empty output still prints one indented empty line.
report() {
    name=$1
    status=$2
    out=$3
    if [ "$status" = 0 ]; then
        pass=$((pass + 1))
        printf 'ok    %s\n' "$name"
        # A part that did not run must not read as a pass.
        printf '%s\n' "$out" | sed -n 's/^ *\(SKIP: \)/      \1/p'
    else
        fail=$((fail + 1))
        failed="$failed $name"
        printf 'FAIL  %s (exit %s)\n' "$name" "$status"
        printf '%s\n' "$out" | sed 's/^/      /'
    fi
}

# Every check, NUL-separated so a checkout under a path with a blank or a quote
# in it still works (xargs otherwise splits on blanks and reads quotes).
for t in "$testdir"/checks/*.sh; do
    [ -f "$t" ] || continue
    printf '%s\000' "$t"
done | xargs -0 -n 1 -P "$jobs" sh "$self" --one "$results"

# Report in name order, the glob's order, whatever order the checks finished
# in. A check with no recorded status never finished -- a worker that died, or
# a runner that was interrupted -- and counts as a failure rather than
# vanishing from the totals.
for t in "$testdir"/checks/*.sh; do
    [ -f "$t" ] || continue
    name=$(basename "$t")
    status=$(cat "$results/$name.rc" 2>/dev/null)
    report "$name" "${status:-none}" "$(cat "$results/$name.out" 2>/dev/null)"
done

# The golden harness is a different shape -- one command with a subcommand, and
# `check` is the only one that asserts anything. `capture` overwrites the
# fixture, which would make the suite unconditionally green, so it is never what
# a runner calls. It takes a fraction of a second, so it runs after the pool,
# on its own.
if [ -x "$testdir/golden/run.sh" ]; then
    out=$(guarded "$results" golden "$testdir/golden/run.sh" check 2>&1)
    report 'golden/run.sh check' "$?" "$out"
fi

# One line for each call that no double caught
calls=$(for f in "$results"/*.guard/calls; do
    [ -f "$f" ] || continue
    name=$(basename "$(dirname "$f")" .guard)
    sed "s/^/$name: /" "$f" | sort | uniq -c | sed 's/^ *\([0-9]*\) \(.*\)/\2 (\1 times)/'
done)
if [ -n "$calls" ]; then
    report 'host-commands' 1 "These checks called a command of this computer. The runner stopped the call.
Put a double of the command on PATH in each check (tests/README.md):
$calls"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"

if [ $fail -gt 0 ]; then
    printf 'failed:%s\n' "$failed" >&2
    exit 1
fi

exit 0
