#!/bin/bash
#
# Assertion harness for the prompt for a LUKS passphrase (ADR-0032): askLuksPass(),
# startLuksPass() and forgetLuksPass() in funcs.sh. Every case runs on a real pseudo
# terminal (python3, tests/lib/pty-type.py), never on a pipe: the faults it looks for
# come from the terminal.
#
#   tests/checks/luks-prompt.sh   # run all cases, exit non-zero on any failure
#   OVERLAY=<rootfs_overlay> tests/checks/luks-prompt.sh   # another tree
#
# What this harness locks:
#
#   1. The status: 0 for a passphrase, 1 for Enter alone, 2 for nobody and for no
#      console, 3 when somebody started and did not finish.
#   2. The limit for the first key ends with the first key.
#   3. Backspace takes one character away, also one of two bytes. Ctrl-U takes all.
#   4. No key shows on the screen, also one typed before the prompt or after Enter, and
#      none of those reaches the next reader.
#   5. The modes of the terminal come back after a return, Ctrl-C and handleError, and
#      the INT trap of before too.
#   6. No passphrase is in the trace of set -x, or in the environment of a child, also
#      when a kernel argument has the name. A name that is locked stops the task.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
[[ -f $OVERLAY/usr/share/fog/lib/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $OVERLAY" >&2; exit 2; }
command -v python3 >/dev/null || { echo "FAIL: python3 is not installed"; exit 1; }

S="$(mktemp -d)" || exit 1
trap 'rm -rf "$S"' EXIT
export S
mkdir -p "$S/lib" "$S/tmp"
for lib in "$OVERLAY"/usr/share/fog/lib/*.sh; do
    sed -e "s#\([ \">]\)/tmp/#\1$S/tmp/#g" -e "s#/usr/share/fog/lib#$S/lib#g" -e "s#/proc/cmdline#$S/cmdline#g" "$lib" > "$S/lib/${lib##*/}"
done

PASS=0
FAIL=0
check() {
    if [[ $2 == "$3" ]]; then
        PASS=$((PASS + 1))
        echo "PASS: $1"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n   got:  %s\n   want: %s\n' "$1" "$2" "$3"
    fi
}
# What each case runs. It notes the result in a file, so the screen has only what an
# admin sees.
cat > "$S/start.sh" <<'EOF'
. "$S/lib/funcs.sh"
usleep() { :; }
fog.curl() { echo "$*" >> "$S/reports"; }
closeLayer() { :; }
web=http://fog/ isdebug=""
hex() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'; }
ask() {
    askLuksPass "ASK: " "$@"
    echo "status=$? typed=$(hex "$luksTyped")" >> "$S/result"
}
# The next reader, as debugPause or a shell
next() { local key=""; endLuksPrompt; IFS= read -r -t 0.4 key; echo "next=$(hex "$key")" >> "$S/result"; }
EOF
# run <kernel line> <code> [<wait for> <keys>]... Sets RESULT, SCREEN and MODES
run() {
    local line="$1" code="$2"
    shift 2
    echo "$line" > "$S/cmdline"
    echo "$code" > "$S/case.sh"
    rm -f "$S/result" "$S/reports" "$S/modes" "$S/trace"
    # The outer shell looks at the terminal after the end of FOS, also after Ctrl-C
    python3 "$HERE/../lib/pty-type.py" "$S/screen" 'trap : INT; b=$(stty -g)
        bash -c ". \$S/start.sh; . \$S/case.sh"; echo "exit=$?" >> $S/result
        [[ $(stty -g) == "$b" ]] && echo same > $S/modes || stty -a > $S/modes' "$@"
    SCREEN="$(tr -d '\r' < "$S/screen")"
    RESULT="$(tr '\n' ' ' < "$S/result")"
    MODES="$(cat "$S/modes")"
}
hexof() { printf "$1" | od -An -v -tx1 | tr -d ' \n'; }

# 1. The status
run "" 'startLuksPass; ask 5 5; next' "ASK: " 'mark er"\\$x\n'
check "a passphrase, with a space and quotes" "$RESULT" "status=0 typed=$(hexof 'mark er"\\$x') next= exit=0 "
check "   the screen shows only the prompt" "$SCREEN" "ASK: "
check "   the modes of the terminal are back" "$MODES" same
run "" 'startLuksPass; ask 5 5; next' "ASK: " '\n'
check "Enter alone" "$RESULT" "status=1 typed= next= exit=0 "
check "   the modes of the terminal are back" "$MODES" same
run "" 'startLuksPass; ask 0.5 5; next'
check "nobody types" "$RESULT" "status=2 typed= next= exit=0 "
check "   the modes of the terminal are back" "$MODES" same
run "" 'startLuksPass; ask 5 0.5; next' "ASK: " 'marker'
check "somebody starts and goes away" "$RESULT" "status=3 typed= next= exit=0 "
check "   the modes of the terminal are back" "$MODES" same
run "" 'startLuksPass; ask 5 5 < /dev/null; ask 5 5 < <(echo marker)'
check "no console" "$RESULT" "status=2 typed= status=2 typed= exit=0 "

# 2. The limit of the first key ends with it
run "" 'startLuksPass; ask 0.6 5' "ASK: " 'a' 1.2 'b\n'
check "a pause longer than the first limit" "$RESULT" "status=0 typed=6162 exit=0 "

# 3. The keys that change the text
for locale in C C.UTF-8; do
    run "" "export LC_ALL=$locale; startLuksPass; ask 5 5" "ASK: " 'a\xc3\xb6\x7fb\xe2\x82\xac\x08c\n'
    check "Backspace takes one character ($locale)" "$RESULT" "status=0 typed=616263 exit=0 "
done
run "" 'startLuksPass; ask 5 5' "ASK: " '\x7fwrong\x15right\n'
check "Ctrl-U takes all, Backspace on nothing does nothing" "$RESULT" "status=0 typed=$(hexof right) exit=0 "
run "" 'startLuksPass; ask 5 5' "ASK: " 'x\x7f\n'
check "Enter after the last Backspace is Enter alone" "$RESULT" "status=1 typed= exit=0 "

# 4. Keys at the wrong time
run "" 'startLuksPass; echo READY; stty -echo; sleep 0.5; ask 5 5' "READY" 'early\n' "ASK: " 'x\n'
check "keys before the prompt do not count" "$RESULT" "status=0 typed=78 exit=0 "
run "" 'startLuksPass; ask 5 5; next' "ASK: " 'x\nlate\n'
check "keys after Enter do not reach the next reader" "$RESULT" "status=0 typed=78 next= exit=0 "
check "   and not the screen" "$SCREEN" "ASK: "

run "" 'startLuksPass; startLuksPrompt; echo READY; sleep 0.5; ask 5 5; echo READY; sleep 0.5; ask 5 5; echo READY; sleep 0.5; next' \
    "READY" 'marker\n' "ASK: " 'x\n' "READY" 'marker' "ASK: " 'y\n' "READY" 'marker\n'
check "from startLuksPrompt to endLuksPrompt no key shows, between two prompts too" "$RESULT|$(tr '\n' ' ' <<< "$SCREEN")|$MODES" "status=0 typed=78 status=0 typed=79 next= exit=0 |READY ASK:  READY ASK:  READY |same"

# A word typed key by key, too early. Half of it must not count, and its Enter alone would
# be a raw copy. typed <seconds between keys> <word>: sets KEYS, with Enter at the end
typed() {
    local i
    KEYS=()
    for ((i = 0; i < ${#2}; i++)); do
        KEYS+=("$1" "${2:i:1}")
    done
    KEYS+=("$1" '\n')
}
for speed in 0.09 0.3; do
    typed $speed earlymarker
    run "" 'startLuksPass; startLuksPrompt; echo READY; sleep 0.5; ask 5 5' "READY" "" "${KEYS[@]}" "ASK: " 'x\n'
    check "a word before the first prompt, $speed s for each key" "$RESULT" "status=0 typed=78 exit=0 "
    run "" 'startLuksPass; ask 5 5; echo READY; sleep 0.5; ask 5 5' "ASK: " 'wrong\n' "READY" "" "${KEYS[@]}" "ASK: " 'x\n'
    check "   while FOS checks a wrong passphrase" "$RESULT" "status=0 typed=$(hexof wrong) status=0 typed=78 exit=0 "
    run "" 'startLuksPass; ask 5 5; ask 5 5' "ASK: " 'x\ne' "${KEYS[@]:2}" "ASK: " 'x\n'
    check "   between the two prompts of a deploy" "$RESULT" "status=0 typed=78 status=0 typed=78 exit=0 "
done
# After 1 second without a key the prompt is on the screen, so what comes then counts
run "" 'startLuksPass; startLuksPrompt; echo READY; sleep 0.3; ask 5 5' "READY" 'ear' "ASK: " 'ly\n'
check "a pause in the early word: the rest is a passphrase, and a wrong one" "$RESULT" "status=0 typed=$(hexof ly) exit=0 "
run "" 'startLuksPass; startLuksPrompt; echo READY; sleep 0.3; ask 5 5' "READY" 'early' "ASK: " '\n'
check "   and only its Enter is Enter alone, as after each prompt" "$RESULT" "status=1 typed= exit=0 "
run "" 'startLuksPass; startLuksPrompt; echo READY; sleep 0.3; ask 0.6 5' "READY" 'early\n' "ASK: " "" 0.3 'x\n'
check "the limit of the first key starts at the prompt, not at the early word" "$RESULT" "status=0 typed=78 exit=0 "
run "" 'startLuksPass; now=${EPOCHREALTIME/[.,]/}; startLuksPrompt; for i in {1..5}; do drainLuksKeys; done; endLuksPrompt; [[ $((${EPOCHREALTIME/[.,]/} - now)) -lt 900000 ]] || echo slow >> "$S/result"'
check "nothing typed: no wait" "$RESULT" "exit=0 "

# A stuck key. The sleep lets the first keys come before the prompt
slow='stty() { command stty "$@"; [[ $1 != -echo ]] || { echo READY; sleep 0.3; }; }; SECONDS=0'
run "" "$slow; startLuksPass; ask 5 5; [[ \$SECONDS -ge 19 && \$SECONDS -lt 26 ]] || echo \"seconds=\$SECONDS\" >> \"\$S/result\"" "" 'hold:a'
check "a key that is stuck before the prompt, for 20 seconds" "$RESULT" "status=4 typed= exit=0 "
run "" 'startLuksPass; ask 5 5' "ASK: " "$(printf 'a%.0s' {1..512})\n"
check "512 characters" "$RESULT" "status=0 typed=$(printf '61%.0s' {1..512}) exit=0 "
run "" 'startLuksPass; ask 5 5' "ASK: " "$(printf 'a%.0s' {1..513})\n"
check "513 characters" "$RESULT" "status=3 typed= exit=0 "
# 10 minutes, here 2 seconds. Ctrl-U never makes the text longer
run "" 'eval "$(declare -f askLuksPass | sed "s/600/2/")"; startLuksPass; ask 5 5' "ASK: " 'hold:\x15'
check "a key that is stuck later ends too" "$RESULT" "status=3 typed= exit=0 "
run "" 'eval "$(declare -f askLuksPass | sed "s/600/-1/")"; startLuksPass; ask 5 5'
check "   and past the limit, read gives no error" "$RESULT$SCREEN" "status=2 typed= exit=0 ASK: "
run "" 'eval "$(declare -f askLuksPass | sed "s/600/2/")"; startLuksPass; SECONDS=0; ask 9 9; [[ $SECONDS -lt 6 ]] || echo slow >> "$S/result"' "ASK: " 'a'
check "the limit of the prompt cuts the limit of a key" "$RESULT" "status=3 typed= exit=0 "

# 5. Other ways out
run "" 'startLuksPass; ask 5 5; echo "after the prompt" >> "$S/result"' "ASK: " 'marker' 0.3 '\x03'
check "Ctrl-C ends FOS" "$RESULT" "exit=130 "
check "   the modes of the terminal are back" "$MODES" same
run "" 'trap "echo old >> \"\$S/result\"" INT; startLuksPass; ask 5 5; trap -p INT >> "$S/result"' "ASK: " 'marker' 0.3 '\x03' 0.3 '\n'
check "Ctrl-C with a trap runs that trap, and the prompt ends" "$RESULT" "old status=3 typed= trap -- 'echo old >> \"\$S/result\"' SIGINT exit=0 "
# Between two prompts, as while cryptsetup works
run "" 'startLuksPass; ask 5 5; echo READY; sleep 0.5; echo "after the prompt" >> "$S/result"' "ASK: " 'x\n' "READY" 'marker' 0.1 '\x03'
check "Ctrl-C between two prompts ends FOS" "$RESULT|$(grep -c marker <<< "$SCREEN")|$MODES" "status=0 typed=78 exit=130 |0|same"
run "" 'trap "echo old >> \"\$S/result\"" INT; startLuksPass; ask 5 5; echo READY; for i in {1..5}; do sleep 0.1; done; ask 5 5; echo READY; sleep 0.5; next' \
    "ASK: " 'x\n' "READY" '\x03' "ASK: " 'marker\n' "READY" 'marker'
check "   with a trap: the next prompt hides the keys again" "$RESULT|$(grep -c marker <<< "$SCREEN")|$MODES" "status=0 typed=78 old status=0 typed=$(hexof marker) next= exit=0 |0|same"
# It breaks after the prompt has changed the terminal
run "" 'stty() { command stty "$@"; [[ $1 != -echo ]] || { echo READY; sleep 0.5; handleError "it broke"; }; }; startLuksPass; ask 5 5' "READY" 'marker'
check "handleError in the prompt ends FOS" "$RESULT" "exit=1 "
check "   the terminal shows keys again" "$(tr '\n' ' ' <<< " $MODES" | grep -cE 'same|isig icanon iexten echo ')" 1
check "   no key is on the screen or in the report" "$(grep -c marker "$S/screen" "$S/reports" | tr '\n' ' ')" "$S/screen:0 $S/reports:0 "

# 6. What a passphrase must not reach
show='env > "$S/env"; declare -p luksTyped luksPass luksKey 2>/dev/null >> "$S/result"; :'
run "luksTyped=1 luksPass=1 luksKey=1 luksInfo=1" 'exec 2>"$S/trace"; set -x; startLuksPass; ask 5 5; luksPass[/dev/sda3]="$luksTyped"; env > "$S/env"; forgetLuksPass; : traced; '"$show" "ASK: " 'marker\n'
check "a kernel argument exports the names: the prompt works" "${RESULT%% typed*}" "status=0"
check "   no child has the passphrase, no trace of set -x has it" "$(grep -c marker "$S/env" "$S/trace" | tr '\n' ' ')" "$S/env:0 $S/trace:0 "
check "   nothing is left after forgetLuksPass" "${RESULT#* typed=* }" "exit=0 "
check "   and set -x is on again" "$(grep -c '^+* : traced$' "$S/trace")" 1
run "" 'set -a; startLuksPass; ask 5 5; luksPass[/dev/sda3]="$luksTyped"; env > "$S/env"; forgetLuksPass; after=1; env | grep ^after >> "$S/result"' "ASK: " 'marker\n'
check "set -a exports nothing of it, and comes back" "$(grep -c marker "$S/env") ${RESULT#* typed=* }" "0 after=1 exit=0 "
# closeLayer is the first thing that handleError runs after it
run "" 'closeLayer() { declare -p luksPass luksTyped 2>/dev/null | wc -l >> "$S/result"; }; startLuksPass; ask 5 5; luksPass[/dev/sda3]="$luksTyped"; handleError "it broke"' "ASK: " 'marker\n'
check "handleError forgets it first" "${RESULT#* typed=* }" "0 exit=1 "
for how in "readonly luksPass=1" "declare -n luksTyped=web" "declare -i luksKey=1"; do
    run "" "$how; startLuksPass; ask 5 5"
    check "a locked name stops the task ($how)" "$RESULT|$(grep -c 'A kernel argument locks the name' "$S/screen")" "exit=1 |1"
done

echo "----"
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
