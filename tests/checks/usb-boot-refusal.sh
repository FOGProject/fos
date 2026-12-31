#!/bin/bash
#
# A USB boot whose hostinfo.php request is refused (fogproject#4547).
#
#   tests/checks/usb-boot-refusal.sh   # run all cases, non-zero on failure
#
# A USB boot asks for its task with the MACs of all network cards. The server can
# answer with a sentence and no settings: the MACs fit two hosts, the computer is
# not registered, or it has no task. bin/fog sourced that sentence as shell, and
# then stopped with "Unknown request type :: Null". What has to hold here:
#
#   * only a reply with the settings line is sourced, also the one of an older
#     server. Any other reply is removed, because funcs.sh sources the file again
#     in every script;
#   * with no mode and no type, the task does not run, and the screen shows the
#     text of the server, or that it did not answer;
#   * with a mode (the registration entries of the USB menu), the script of the
#     mode runs as before, also on a computer that the server does not know.
#
# The shipped bin/fog runs whole, up to the script of the task. fog.curl is a
# double that plays the two pages.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
[[ -f $REPO_LIB/funcs.sh && -f $OVERLAY/bin/fog ]] || { echo "ERROR: cannot find funcs.sh or bin/fog under $OVERLAY" >&2; exit 2; }

export SANDBOX
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/tmp" "$SANDBOX/bin" "$SANDBOX/cwd"

cp "$REPO_LIB/partition-funcs.sh" "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/"
# The /tmp rule goes first: the sandbox itself can be under /tmp.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
# These need the server or the hardware, and are not under test
cat >> "$SANDBOX/funcs.sh" <<'EOF2'
getMACAddresses() { echo "02:45:47:00:00:01|02:45:47:00:00:02"; }
fetchFosSecrets() { :; }
removeFosSecrets() { :; }
preparePostInitScripts() { return 1; }
finishPostInitScripts() { :; }
resultPause() { echo "[pause]"; }
handleError() { echo "[handleError] $1"; exit 1; }
EOF2
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs.sh#" \
    "$OVERLAY/bin/fog" > "$SANDBOX/fog"

printf '#!/bin/bash\necho 45470000-0000-4000-8000-0000000000C3\n' > "$SANDBOX/bin/dmidecode"
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/usleep"
# Each script of a task sources funcs.sh again, as the real ones do
for script in fog.download fog.upload fog.man.reg fog.auto.reg fog.sysinfo; do
    printf '#!/bin/bash\n. "$SANDBOX/funcs.sh"\necho "[%s img=$img]"\n' "$script" > "$SANDBOX/bin/$script"
done
# $KEY and $REPLY_ are the bodies. $KEYRC and $RC are the exit codes of curl.
cat > "$SANDBOX/bin/fog.curl" <<'EOF2'
#!/bin/bash
out="" url=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out="$2"; shift ;;
        --data-binary) cat > /dev/null; shift ;;
        -w|-A|--max-time) shift ;;
        http*) url="$1" ;;
    esac
    shift
done
case $url in
    */status/hostgetkey.php)
        [[ ${KEYRC:-0} -eq 0 ]] || exit "$KEYRC"
        printf '%s\n\n\n\n\n200' "$KEY"
        ;;
    */service/hostinfo.php)
        [[ ${RC:-0} -eq 0 ]] || exit "$RC"
        printf '%s' "$REPLY_" > "$out"
        ;;
esac
exit 0
EOF2
chmod +x "$SANDBOX"/bin/*

fails=0
check() { # check <got> <want> <text>
    if [[ $1 == "$2" ]]; then
        echo "PASS: $3"
    else
        echo "FAIL: $3 (got '$1', want '$2')"
        fails=$((fails + 1))
    fi
}

GOODKEY=$(printf 'ab%.0s' {1..64})
TIE="FOG cannot tell which host this computer is. Its MAC addresses belong to more than one host. An administrator must correct the MAC addresses. The error log of the FOG server names the hosts."
STOP="This task does not run, and nothing was changed on this computer."
USB="web=http://192.0.2.1/fog/ boottype=usb consoleblank=0"
# The lines that every server since 1.5.0 prints, in its order
settings() { # settings <type> [more lines]
    printf "[[ -z \$%s ]] && export %s='%s'\n" mac mac 02:45:47:00:00:01 osid osid 9 img img theimage type type "$1"
    [[ -z $2 ]] || printf '%s\n' "$2"
}
# boot <kernel line> <reply of hostgetkey.php> <reply of hostinfo.php>: one run of
# bin/fog. OUT is the screen, RUNS the script of the task that ran.
boot() {
    [[ -n $AGAIN ]] || rm -rf "$SANDBOX/tmp" "$SANDBOX/cwd"
    mkdir -p "$SANDBOX/tmp" "$SANDBOX/cwd"
    printf '%s\n' "$1" > "$SANDBOX/cmdline"
    OUT=$(
        cd "$SANDBOX/cwd" || exit 1
        export KEY="$2" REPLY_="$3" PATH="$SANDBOX/bin:$PATH"
        bash "$SANDBOX/fog" 2>&1
    )
    RC_=$?
    RUNS=$(grep -o '^\[fog\.[^]]*\]' <<< "$OUT" | paste -sd ' ')
}
# stopped <text on the screen> <name of the case>
stopped() {
    check "$RUNS" '' "$2: no task runs"
    [[ $OUT == *"$STOP"*"$1"*"[pause]"* && $RC_ -eq 1 && $OUT != *handleError* && $OUT != *"command not found"* ]]
    check $? 0 "$2: it stops and shows: $1"
    check "$(ls "$SANDBOX/tmp" | paste -sd ' ')" 'fog.nohost fog.unfinished' "$2: the reply is gone, and S99fog knows that the task is open"
    check "$(ls "$SANDBOX/cwd")" '' "$2: the reply made no file"
}

# ---- 1. a reply with settings runs, as before -----------------------------------
boot "$USB" "$GOODKEY" "$(settings down)"
check "$RUNS" '[fog.download img=theimage]' '1. a deploy'
boot "$USB" "$GOODKEY" "$(settings up)"
check "$RUNS" '[fog.upload img=theimage]' '1b. a capture'
boot "$USB" 'Invalid Tasking' "$(settings down)"
check "$RUNS" '[fog.download img=theimage]' '1c. a server that sends settings without a key'
boot "$USB" "$GOODKEY" "$(settings '' "[[ -z \$mode ]] && export mode='sysinfo'")"
check "$RUNS" '[fog.sysinfo img=theimage]' '1d. a task that the server names with mode='
boot "$USB" "$GOODKEY" "$(settings '')"
[[ $OUT == *"Unknown request type :: Null"* && $OUT != *"$STOP"* ]]
check $? 0 '1e. settings with no mode and no type are still an error of the task'

# ---- 2. a refusal, with no mode and no type --------------------------------------
boot "$USB" "$TIE" "$TIE"
stopped "$TIE" '2. the MACs fit two hosts'
check "$(grep -c "FOG cannot tell" <<< "$OUT")" 1 '2. once'
boot "$USB" 'Invalid Host' 'Invalid Host'
stopped 'Invalid Host' '2b. a computer that is not registered'
boot "$USB" 'Host token is currently in use' 'Invalid token passed for host'
stopped 'Host token is currently in use' '2c. no key: the text of the key page, which has the cause'
boot "$USB" "$GOODKEY" 'Invalid tasking!'
stopped 'Invalid tasking!' '2d. a key, and no settings'
boot "$USB" "$GOODKEY" $'touch made\n$(touch made2) `touch made3` \e[2J > made4'
stopped 'touch made $(touch made2) `touch made3`  [2J > made4' '2e. a text that is shell does not run'
[[ $OUT != *$'\e[2J'* ]]
check $? 0 '2e. and its control characters do not reach the screen'
boot "$USB" "$GOODKEY" ''
stopped 'The FOG server gave no task settings for this computer' '2f. an empty reply'
[[ $OUT != *"$GOODKEY"* ]]
check $? 0 '2f. the key is not on the screen'

# ---- 3. a server that does not answer --------------------------------------------
KEYRC=7 RC=7
export KEYRC RC
boot "$USB" '' ''
stopped 'The FOG server did not answer.' '3. no answer at all'
KEYRC=0
boot "$USB" "$GOODKEY" ''
stopped 'The FOG server did not answer.' '3b. no answer to the second request'
unset KEYRC RC

# ---- 4. with a mode, the script of the mode runs -----------------------------------
for entry in manreg:fog.man.reg autoreg:fog.auto.reg sysinfo:fog.sysinfo; do
    boot "$USB mode=${entry%%:*}" 'Invalid Host' 'Invalid Host'
    check "$RUNS" "[${entry#*:} img=]" "4. mode=${entry%%:*} on a computer that is not registered"
    [[ $OUT != *"$STOP"* && $OUT != *"command not found"* && ! -e $SANDBOX/tmp/hinfo.txt ]]
    check $? 0 "4. mode=${entry%%:*}: the refusal is not sourced, not here and not in the script"
    KEYRC=7 RC=7 boot "$USB mode=${entry%%:*}" '' ''
    check "$RUNS" "[${entry#*:} img=]" "4b. mode=${entry%%:*} with no answer of the server"
done
boot "$USB type=down" 'Invalid Host' 'Invalid Host'
check "$RUNS" '[fog.download img=]' '4c. a type on the kernel line runs as before'

# ---- 5. a person types "fog" again in the same boot --------------------------------
boot "$USB" 'Invalid Host' 'Invalid Host'
AGAIN=1 boot "$USB" "$GOODKEY" "$(settings down)"
check "$RUNS" '[fog.download img=theimage]' '5. after a refusal, a good reply runs the task'

# ---- 6. not a USB boot --------------------------------------------------------------
boot "web=http://192.0.2.1/fog/ type=down img=menu" 'Invalid Host' 'Invalid Host'
check "$RUNS" '[fog.download img=menu]' '6. a boot through the menu does not ask here'

echo
if [[ $fails -eq 0 ]]; then
    echo "All cases passed"
    exit 0
fi
echo "$fails case(s) failed"
exit 1
