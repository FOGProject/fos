#!/bin/bash
#
# Assertion harness for a dots() line that is still open when handleError() or
# handleWarning() prints its banner.
#
#   tests/checks/dots-line-closed-on-error.sh   # run all cases, exit non-zero on any failure
#
# dots() prints " * Shrinking /dev/nvme0n1p1 partition......" with no newline. A
# caller closes the line with Done or Failed. When the failure happens inside a
# function (applySfdiskPartitions) that calls handleError before any caller closed
# the line, the first row of "#" of the banner landed on the same line as the dots.
#
# dots() now sets dotsOpen=1, and FOS wraps echo so that an echo without -n clears
# it: that echo ends the console line, whatever it prints. handleError and
# handleWarning close an open line before they print anything: "Failed" for
# handleError, "Warning" for handleWarning, whose task goes on. A caller that has
# already closed the line with echo gets no second status word.
#
# Mechanism mirrors tests/checks/error-report.sh: a sandbox copy of funcs.sh, and a
# PATH-shadowed usleep. No $web is set, so nothing is reported to a server.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# A red-proof run points FOS_TEST_ROOT at an older overlay.
ROOT="${FOS_TEST_ROOT:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
REPO_LIB="$ROOT/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/usleep"
chmod +x "$STUBBIN/usleep"

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; [[ -n $2 ]] && echo "      $2"; FAIL=$((FAIL + 1)); }

# run_case <function> <body...> -- runs the body in a subshell with funcs.sh
# sourced. handleError exits the subshell, as the real one exits init.
run_case() {
    OUT="$(
        set +u
        export PATH="$STUBBIN:$PATH"
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        web=""
        isdebug=""
        debugPause() { :; }
        eval "$1"
    )" 2>&1
}

BANNER='^##############################################################################$'
firstbanner() { printf '%s\n' "$OUT" | grep -n -m1 -- "$BANNER" | cut -d: -f1; }

# 1. An open dots line, then handleError: the line ends in Failed and the banner
#    starts on the next line.
run_case 'dots "Shrinking /dev/nvme0n1p1 partition"; handleError "sfdisk failed"'
first="$(printf '%s\n' "$OUT" | sed -n 1p)"
if [[ $first == " * Shrinking /dev/nvme0n1p1 partition"*"Failed" && $first != *"#"* ]]; then
    pass "handleError closes an open dots line with Failed"
else
    fail "handleError closes an open dots line with Failed" "first line: '$first'"
fi
if [[ "$(firstbanner)" == 2 ]]; then
    pass "the banner starts on the line after the dots line"
else
    fail "the banner starts on the line after the dots line" "first banner row on line '$(firstbanner)'"
fi

# 2. The same for handleWarning.
run_case 'dots "Setting partition type"; handleWarning "could not set it"'
first="$(printf '%s\n' "$OUT" | sed -n 1p)"
if [[ $first == " * Setting partition type"*"Warning" && "$(firstbanner)" == 2 ]]; then
    pass "handleWarning closes an open dots line with Warning"
else
    fail "handleWarning closes an open dots line with Warning" "first line: '$first', banner on '$(firstbanner)'"
fi

# 3. A caller that closed the line already: one Failed, no second one.
run_case 'dots "Mounting"; echo "Failed"; handleError "could not mount"'
n="$(printf '%s\n' "$OUT" | grep -c 'Failed$')"
if [[ $n -eq 1 && "$(firstbanner)" == 2 ]]; then
    pass "a closed dots line gets no second Failed"
else
    fail "a closed dots line gets no second Failed" "Failed lines: $n, banner on '$(firstbanner)'"
fi

# 4. A line closed with Done is not touched by a later error.
run_case 'dots "Reading"; echo "Done"; handleError "later failure"'
if [[ "$(printf '%s\n' "$OUT" | sed -n 1p)" == " * Reading"*"Done" && "$(printf '%s\n' "$OUT" | grep -c 'Failed$')" -eq 0 ]]; then
    pass "a line closed with Done stays Done"
else
    fail "a line closed with Done stays Done" "$(printf '%s\n' "$OUT" | sed -n 1,3p | tr '\n' '|')"
fi

# 5. No dots line at all: the first output line is the banner, as before.
run_case 'handleError "no dots"'
if [[ "$(firstbanner)" == 1 ]]; then
    pass "with no open dots line the banner is the first output"
else
    fail "with no open dots line the banner is the first output" "first banner row on line '$(firstbanner)'"
fi

# 6. A line closed by a value, not a status word: no stray Failed.
run_case 'dots "Checking Operating System"; osname="Windows 10"; echo "$osname"; handleError "later failure"'
if [[ "$(printf '%s\n' "$OUT" | sed -n 1p)" == " * Checking Operating System"*"Windows 10" && "$(printf '%s\n' "$OUT" | grep -c 'Failed$')" -eq 0 && "$(firstbanner)" == 2 ]]; then
    pass "a line closed by echo of a value gets no stray Failed"
else
    fail "a line closed by echo of a value gets no stray Failed" "$(printf '%s\n' "$OUT" | sed -n 1,3p | tr '\n' '|')"
fi

# 7. echo -n does not end the line, so the line is still open at the error.
run_case 'dots "Waiting"; echo -n "x"; handleError "failed while waiting"'
if [[ "$(printf '%s\n' "$OUT" | sed -n 1p)" == " * Waiting"*"xFailed" && "$(firstbanner)" == 2 ]]; then
    pass "echo -n keeps the line open, and the error closes it"
else
    fail "echo -n keeps the line open, and the error closes it" "$(printf '%s\n' "$OUT" | sed -n 1,3p | tr '\n' '|')"
fi

# 8. A closer inside a case branch, as diskHealthCheck writes it.
run_case 'dots "Checking disk health"; v=failing; case $v in failing) echo "Failing" ;; *) echo "Passed" ;; esac; handleError "disk is failing"'
if [[ "$(printf '%s\n' "$OUT" | grep -c 'Failed$')" -eq 0 && "$(firstbanner)" == 2 ]]; then
    pass "a closer in a case branch clears the open line"
else
    fail "a closer in a case branch clears the open line" "$(printf '%s\n' "$OUT" | sed -n 1,3p | tr '\n' '|')"
fi

# 9. An echo redirected to a file does not end the open line: it does not write to
#    the line's stream. echo -n keeps it open too; an echo to the console ends it.
run_case 'dots "Saving"; echo "y" > "$SANDBOX/redirected.txt"; builtin echo " a=$dotsOpen"; echo -n z; builtin echo " b=$dotsOpen"; echo "Done"; builtin echo " c=$dotsOpen"'
if [[ "$OUT" == *a=1* && "$OUT" == *b=1* && "$OUT" == *c=0* ]]; then
    pass "a redirected echo and echo -n keep the line open; an echo to the console ends it"
else
    fail "redirected echo keeps the line open" "$(printf '%s\n' "$OUT" | tr '\n' '|')"
fi
# ... and handleWarning after a redirected echo still closes the line.
run_case 'dots "Saving"; echo "y" > "$SANDBOX/redirected.txt"; handleWarning "w"'
if [[ "$(printf '%s\n' "$OUT" | sed -n 1p)" == *"Warning" ]]; then
    pass "handleWarning closes a line that a redirected echo left open"
else
    fail "handleWarning after a redirected echo" "$(printf '%s\n' "$OUT" | sed -n 1,3p | tr '\n' '|')"
fi

# 10. dots() holds no fd for a child to inherit. A child started after dots() (a
#    background job here; partclone or a FIFO stage in a task) must not keep the
#    write end of a $( ) capture open: the capture returns while the child lives.
#    The child's own stdout is /dev/null, so only a held fd can keep it waiting.
OUT="$(
    . "$SANDBOX/funcs.sh" >/dev/null 2>&1
    dots "y"; echo "Done"; sleep 30 >/dev/null 2>&1 &
    echo $! > "$SANDBOX/child.pid"
)"
child=$(cat "$SANDBOX/child.pid")
if kill -0 "$child" 2>/dev/null; then
    pass "a child started after dots() does not hold the capture open"
    kill "$child" 2>/dev/null
else
    fail "child holds the capture open" "the capture only returned after the child ended; output: $OUT"
fi

# 11. partclone turns off onlcr, icanon and echo, and leaves them off when a
#     broken pipe ends it (exit 141, seen in a VM). Then a
#     newline does not return to the first column, and the lines of the banner
#     are scattered. A real terminal: python3 opens a pty and turns the three
#     off, handleError or handleWarning runs on it, and python3 reads them back.
cat > "$SANDBOX/modes.py" <<'PY'
import os, pty, subprocess, sys, termios, threading
master, slave = pty.openpty()
seen = []
def drain():
    try:
        while True:
            data = os.read(master, 4096)
            if not data:
                return
            seen.append(data)
    except OSError:
        pass
threading.Thread(target=drain, daemon=True).start()
mode = termios.tcgetattr(slave)
mode[1] &= ~termios.ONLCR
mode[3] &= ~(termios.ICANON | termios.ECHO)
termios.tcsetattr(slave, termios.TCSANOW, mode)
# CONSOLE_ONLY: the terminal is the console, and not the standard input
console = "CONSOLE_ONLY" in os.environ
os.environ["CONSOLE"] = os.ttyname(slave)
subprocess.run(sys.argv[1:], stdin=subprocess.DEVNULL if console else slave, stdout=slave, stderr=slave)
mode = termios.tcgetattr(slave)
print("onlcr=%d icanon=%d echo=%d" % (bool(mode[1] & termios.ONLCR), bool(mode[3] & termios.ICANON), bool(mode[3] & termios.ECHO)))
PY
for f in handleError handleWarning; do
    got="$(PATH="$STUBBIN:$PATH" python3 -I "$SANDBOX/modes.py" bash -c ". '$SANDBOX/funcs.sh' >/dev/null 2>&1; web=''; isdebug=''; $f stop")"
    if [[ $got == "onlcr=1 icanon=1 echo=1" ]]; then
        pass "$f puts the terminal back in its normal modes"
    else
        fail "$f puts the terminal back in its normal modes" "$got"
    fi
    # In a loop that reads a file, only the console leads to the terminal. Only
    # root can open /dev/console, so the pty stands for it.
    sed 's#/dev/console#$CONSOLE#' "$SANDBOX/funcs.sh" > "$SANDBOX/console.sh"
    got="$(PATH="$STUBBIN:$PATH" CONSOLE_ONLY=1 python3 -I "$SANDBOX/modes.py" bash -c ". '$SANDBOX/console.sh' >/dev/null 2>&1; web=''; isdebug=''; $f stop")"
    if [[ $got == "onlcr=1 icanon=1 echo=1" ]]; then
        pass "$f puts the console back when its input is not a terminal"
    else
        fail "$f puts the console back when its input is not a terminal" "$got"
    fi
    # With no terminal it prints nothing about it, and set -e does not end it.
    got="$(PATH="$STUBBIN:$PATH" bash -c ". '$SANDBOX/funcs.sh' >/dev/null 2>&1; web=''; isdebug=''; reportToServer() { echo REACHED; }; set -e; $f stop" </dev/null 2>&1)"
    if [[ $got == *REACHED* && $got != *stty* && $got != *"/dev/console"* && $(head -1 <<< "$got") == "####"* ]]; then
        pass "$f without a terminal prints nothing about it"
    else
        fail "$f without a terminal prints nothing about it" "$(head -3 <<< "$got" | tr '\n' '|')"
    fi
done

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
