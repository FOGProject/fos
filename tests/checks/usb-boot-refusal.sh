#!/bin/bash
#
# A USB boot whose hostinfo.php request is refused (fogproject#4547), and the end
# of a USB boot (fos#388).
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
# A USB boot gets its task in a child process of S99fog. Parts 7 to 14 check that
# S99fog powers off, restarts or opens the debug shell as that task says.
#
# The shipped bin/fog runs whole, up to the script of the task. In parts 7 to 14
# the shipped S99fog starts it, with the real handleError. fog.curl is a double
# that plays the two pages.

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
finishPostInitScripts() { echo "[post-init]"; }
resultPause() { echo "[pause]"; }
assembleFirmwareRaid() { :; }
[[ -n $REALERROR ]] || handleError() { echo "[handleError] $1"; exit 1; }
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

# ---- the end of a USB boot (fos#388) --------------------------------------------------
END="$SANDBOX/tmp/hinfo.end"
sed -e '/^\[\[ ! -h \/dev\//d' \
    -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs.sh#" \
    "$OVERLAY/etc/init.d/S99fog" > "$SANDBOX/S99fog"
mkdir "$SANDBOX/bin99"
ln -s "$SANDBOX/bin/dmidecode" "$SANDBOX/bin/usleep" "$SANDBOX/bin/fog.curl" "$SANDBOX/bin99/"
printf '#!/bin/bash\nexec bash "$SANDBOX/fog"\n' > "$SANDBOX/bin99/fog"
for command in poweroff reboot; do
    printf '#!/bin/bash\necho "[%s]"\n' "$command" > "$SANDBOX/bin99/$command"
done
for command in mdadm loadkeys umount mount; do
    printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin99/$command"
done
# $FAILS is the script that calls handleError. $ANSWER is what the server says at
# the end of the task. $NEXT queues a firmware update behind the deploy. $REPLY2 is
# the reply for a registration that goes on into a deploy.
cat > "$SANDBOX/task" <<'EOF2'
#!/bin/bash
. "$SANDBOX/funcs.sh"
echo "[${0##*/} isdebug=$isdebug]"
[[ ${0##*/} != "$FAILS" ]] || handleError "It failed"
[[ -z $ANSWER ]] || echo "$ANSWER" > "$SANDBOX/tmp/shutdown.fog"
[[ -z $NEXT || ${0##*/} != fog.download ]] || echo firmware > "$SANDBOX/tmp/next.fog"
if [[ -n $REPLY2 && ${0##*/} == fog.man.reg ]]; then
    REPLY_="$REPLY2"
    continueIntoTask
fi
exit 0
EOF2
for script in fog.download fog.upload fog.debug fog.testdisk fog.fwupdate fog.man.reg fog.auto.reg fog.sysinfo; do
    cp "$SANDBOX/task" "$SANDBOX/bin99/$script"
done
chmod +x "$SANDBOX"/bin99/*
# run99 <script> <kernel line> <reply> [name=value ...]: OUT is the screen, RAN the
# scripts and commands in their order, BOX what the box of handleError announces.
# The environment is clean, as in a shell of init.
run99() {
    printf '%s\n' "$2" > "$SANDBOX/cmdline"
    OUT=$(
        cd "$SANDBOX/cwd" || exit 1
        env -i SANDBOX="$SANDBOX" PATH="$SANDBOX/bin99:$PATH" REALERROR=1 KEY="$GOODKEY" REPLY_="$3" "${@:4}" \
            bash "$SANDBOX/$1" </dev/null 2>&1
    )
    RAN=$(sed -n 's/^\[\(fog\.[^]]*\|post-init\|poweroff\|reboot\)\]$/\1/p' <<< "$OUT" | paste -sd ,)
    BOX=$(sed -n 's/^# *Computer will \(.*\) in 1 minute *#$/\1/p' <<< "$OUT")
}
# usbBoot <kernel line> <reply> [name=value ...]: a boot from its start
usbBoot() {
    rm -rf "${SANDBOX:?}/tmp" "${SANDBOX:?}/cwd"
    mkdir -p "$SANDBOX/tmp" "$SANDBOX/cwd"
    [[ -z $OLD ]] || printf '%s\n' "$OLD" > "$END"
    run99 S99fog "$@"
}
# typedFog <kernel line> <reply> [name=value ...]: a person types "fog" after it
typedFog() { run99 fog "$@"; }
# endFile: the lines of hinfo.end
endFile() { paste -sd , "$END" 2>/dev/null; }
OFF="[[ -z \$shutdown ]] && export shutdown='1'"
FORCED="[[ -z \$shutdownforced ]] && export shutdownforced='1'"
DEBUG="[[ -z \$isdebug ]] && export isdebug='yes'"
SAME="[[ -z \$samebootok ]] && export samebootok='1'"

# ---- 7. the shutdown setting -------------------------------------------------------------
usbBoot "$USB" "$(settings down "$OFF")" FAILS=fog.download
check "$RAN" 'post-init,fog.download isdebug=,poweroff' '7. shutdown=1, and the deploy fails: the computer powers off'
check "$BOX" 'power off' '7. and the box says so'
check "$(endFile) $(stat -c %a "$END" 2>/dev/null)" 'shutdown=1 600' '7. hinfo.end has only that line, with mode 0600'
usbBoot "$USB" "$(settings '' "$OFF"$'\n'"[[ -z \$mode ]] && export mode='checkdisk'")"
check "$RAN" 'post-init,fog.testdisk isdebug=,poweroff' '7b. shutdown=1 with mode=checkdisk in the reply'
usbBoot "$USB" "$(settings down "$OFF"$'\n'"$FORCED")" ANSWER=0
check "$RAN $(endFile)" 'post-init,fog.download isdebug=,poweroff shutdown=1,shutdownforced=1' '7c. a forced shutdown stands against a 0 at the end'
usbBoot "$USB" "$(settings down "$OFF")" ANSWER=0
check "$RAN" 'post-init,fog.download isdebug=,reboot' '7d. without shutdownforced the 0 counts'
usbBoot "$USB" "$(settings down)" ANSWER=1
check "$RAN" 'post-init,fog.download isdebug=,poweroff' '7e. a 1 at the end counts, as before'
usbBoot "$USB" "$(settings down)" FAILS=fog.download
check "$RAN $BOX $(endFile)" 'post-init,fog.download isdebug=,reboot reboot ' '7f. none of the three names: a restart, the box says so, and no hinfo.end'
usbBoot "$USB shutdown=0" "$(settings down "$OFF")" FAILS=fog.download
check "$RAN $BOX" 'post-init,fog.download isdebug=,reboot reboot' '7g. shutdown=0 on the kernel line wins'
OLD=$'shutdown=1\nisdebug=1' usbBoot "$USB" "$(settings down)"
check "$RAN" 'post-init,fog.download isdebug=,reboot' '7h. a hinfo.end from before the boot does not count'

# ---- 8. a refused reply --------------------------------------------------------------------
usbBoot "$USB" 'Invalid tasking!'
check "$RAN $(endFile)" 'reboot ' '8. no task, no hinfo.end, and a restart'
[[ $OUT == *"$STOP"*'Invalid tasking!'* ]]
check $? 0 '8. the screen shows the text of the server'

# ---- 9. a debug task -----------------------------------------------------------------------
TASK="$(settings down "$DEBUG"$'\n'"$OFF")"
usbBoot "$USB" "$TASK"
check "$RAN" 'fog.debug isdebug=yes' '9. the debug screen: no post-init script, no task, no poweroff and no reboot'
check "$(LC_ALL=C sort "$END" | paste -sd ,)" 'isdebug=1,shutdown=1' '9. hinfo.end stays'
typedFog "$USB" "$TASK"
check "$RAN" 'post-init,fog.download isdebug=yes' '9b. "fog" in the debug shell starts the task'
typedFog "$USB" 'Invalid tasking!'
check "$RAN" '' '9c. a refused reply to a typed "fog": no task, although the last reply had a type'
[[ $OUT == *"$STOP"*'Invalid tasking!'* ]]
check $? 0 '9c. the screen shows the text of the server'
for again in once twice; do
    typedFog "$USB" "$TASK"
    check "$RAN" 'post-init,fog.download isdebug=yes' "9d. a good reply then starts the task ($again)"
done
check "$(LC_ALL=C sort "$END" | paste -sd ,)" 'isdebug=1,shutdown=1' '9e. a typed "fog" does not change hinfo.end'
usbBoot "$USB" "$(settings '' "$DEBUG")"
check "$RAN" 'fog.debug isdebug=yes' '9f. a plain Debug task opens the debug shell'
[[ $OUT != *'error has been detected'* ]]
check $? 0 '9f. with no error'
# The arguments of a host can have mode=manreg
TASK="$(settings '' "$DEBUG"$'\n'"[[ -z \$mode ]] && export mode='manreg'")"
usbBoot "$USB" "$TASK"
typedFog "$USB" "$TASK" REPLY2="$(settings down "$SAME")"
check "$RAN $(endFile)" 'post-init,fog.man.reg isdebug=yes,fog.download isdebug=yes isdebug=1' '9g. a registration in the debug shell keeps the isdebug line'
usbBoot "$USB isdebug=yes" "$(settings down "$OFF")"
check "$RAN" 'fog.debug isdebug=yes' '9h. isdebug=yes on the kernel line opens the shell at once'
typedFog "$USB isdebug=yes" "$(settings down "$OFF")"
check "$RAN $(endFile)" 'post-init,fog.download isdebug=yes ' '9h. and a typed "fog" writes no hinfo.end'

# ---- 10. a menu entry of the USB stick --------------------------------------------------------
for entry in manreg:fog.man.reg autoreg:fog.auto.reg sysinfo:fog.sysinfo; do
    usbBoot "$USB mode=${entry%%:*}" "$(settings '' "$OFF"$'\n'"$FORCED"$'\n'"$DEBUG")"
    check "$RAN $(endFile)" "post-init,${entry#*:} isdebug=yes,reboot " "10. mode=${entry%%:*}: its script runs, no hinfo.end, and a restart"
done

# ---- 11. a registration that goes on into a deploy ----------------------------------------------
usbBoot "$USB mode=manreg" "$(settings '')" FAILS=fog.download REPLY2="$(settings down "$OFF"$'\n'"$SAME")"
check "$RAN $BOX" 'post-init,fog.man.reg isdebug=,fog.download isdebug=,poweroff power off' '11. shutdown=1 of the deploy counts'

# ---- 12. a firmware update behind the deploy ------------------------------------------------------
usbBoot "$USB" "$(settings down "$OFF")" NEXT=1 ANSWER=0 FAILS=fog.fwupdate
check "$RAN $BOX" 'post-init,fog.download isdebug=,fog.fwupdate isdebug=,poweroff power off' '12. it fails, with shutdown=1'
usbBoot "$USB" "$(settings down)" NEXT=1 ANSWER=0 FAILS=fog.fwupdate
check "$RAN $BOX" 'post-init,fog.download isdebug=,fog.fwupdate isdebug=,reboot reboot' '12b. it fails, with no shutdown setting'

# ---- 13. the host description, and values that are not a setting -------------------------------------
# A quote in a value is '\'' there, as escapeshellarg() writes it
for line in "export shutdown='\\''1'\\''" "[[ -z \$isdebug ]] && export isdebug='\\''yes'\\''"; do
    usbBoot "$USB" "$(settings down "[[ -z \$hostdesc ]] && export hostdesc='one"$'\n'"$line'")"
    check "$RAN $(endFile)" 'post-init,fog.download isdebug=,reboot ' "13. in the host description: $line"
done
for value in "shutdown='1; touch x'" "shutdown='\$(touch x)'" "shutdown='2'" "shutdown='0'" "shutdownforced='yes'" "isdebug='maybe'" "isdebug='yess'"; do
    usbBoot "$USB" "$(settings down "[[ -z \$${value%%=*} ]] && export $value")"
    check "$(endFile),${RAN##*,},$(ls "$SANDBOX/cwd")" ',reboot,' "13b. $value is not written, and nothing of it runs"
done
for value in y Y YES Yes; do
    usbBoot "$USB" "$(settings down "[[ -z \$isdebug ]] && export isdebug='$value'")"
    check "$RAN" 'fog.debug isdebug=yes' "13c. isdebug='$value' is a debug task"
done

# ---- 14. S99fog accepts only the lines that FOS writes -----------------------------------------------
printf '#!/bin/bash\nprintf "%%s\\n" "$LINES_" > "$SANDBOX/tmp/hinfo.end"\n' > "$SANDBOX/bin99/fog"
for line in 'shutdown=1; touch x' 'shutdown=$(touch x)' 'export shutdown=1' ' shutdown=1' 'shutdown=2' 'isdebug=maybe' 'isdebug=yes' 'touch x'; do
    usbBoot "$USB" '' LINES_="$line"
    check "$RAN,$(ls "$SANDBOX/cwd")" 'reboot,' "14. the line '$line' does nothing"
done
usbBoot "$USB shutdown=1 shutdownforced=1" '' LINES_=$'shutdown=0\nshutdownforced=0'
check "$RAN" 'reboot' '14b. shutdown=0 replaces the 1 of the kernel line'
usbBoot "$USB shutdown=1" '' LINES_='shutdownforced=0'
check "$RAN" 'poweroff' '14c. a name with no line keeps its value'

echo
if [[ $fails -eq 0 ]]; then
    echo "All cases passed"
    exit 0
fi
echo "$fails case(s) failed"
exit 1
