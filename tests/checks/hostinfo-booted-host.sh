#!/bin/bash
#
# Which host FOS asks the server about (fos#377).
#
#   tests/checks/hostinfo-booted-host.sh   # run all cases, non-zero on failure
#
# The boot menu can find a host by its hardware. A shared network adapter then
# belongs to another host, the owner. FOS asked status/hostgetkey.php and
# service/hostinfo.php with the MACs of its network cards, so it got the task of
# the owner: its settings, its image and its token. What has to hold here:
#
#   * after a boot through the menu, each caller of fetchHostInfo() sends the
#     mac= of the kernel line, to both requests, also after a reply changed $mac;
#   * a mac= of an administrator on that line, before the one of the server or
#     after it, never selects the host;
#   * a USB boot and a registration send the MACs of the network cards;
#   * a task boot whose line has no valid MAC of the server asks with the MACs of
#     the network cards, and goes on only when the reply is for the host and the
#     task of the line. Else the task does not run. It asks for the name of the
#     host first, so the other host keeps its tokens;
#   * each post of a task boot names the host that the token belongs to, also with
#     a mac= of an administrator on the line and in the reply;
#   * when the server refuses the MAC of the kernel line, FOS does not ask with
#     the MACs of the cards: the kernel line stands.
#
# The folders 1.7.0, 1.8.1 and 1.9 in the fixtures hold the lines and the replies
# of those servers for a host with no primary MAC. "shared": the hardware found
# the host, and the adapter is the one of the owner. "additional": the adapter is
# an additional MAC of the host. Both have an empty mac= on the line.
#
# fixtures/hostinfo-booted-host holds the kernel line and the two replies of a
# real server (boot.php, hostgetkey.php and hostinfo.php of working-1.9, with
# FOG_HOST_IDENTIFY_SMBIOS=register). The adapter is the primary MAC of the owner,
# and both hosts have a deploy task. fog.curl is a double that plays the two
# pages.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
FIX="$HERE/fixtures/hostinfo-booted-host"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

export SANDBOX FIX
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/tmp" "$SANDBOX/bin"

export OWNER="02:45:22:00:00:01" SELECTED="02:45:22:00:00:03"
LINE="$(cat "$FIX/cmdline")"
OWNERTOKEN=$(sed -n "s/.*export fogreporttoken='\(.*\)'/\1/p" "$FIX/owner.txt")
TOKEN=$(sed -n "s/.*export fogreporttoken='\(.*\)'/\1/p" "$FIX/selected.txt")

cp "$REPO_LIB/partition-funcs.sh" "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/"
# The /tmp rule goes first: the sandbox itself can be under /tmp.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

printf '#!/bin/bash\necho 45220000-0000-4000-8000-0000000000C3\n' > "$SANDBOX/bin/dmidecode"
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/usleep"
printf '#!/bin/bash\n: > "$SANDBOX/ran.fwupdate"\n' > "$SANDBOX/bin/fog.fwupdate"
printf '#!/bin/bash\n: > "$SANDBOX/ran.download"\n' > "$SANDBOX/bin/fog.download"
# The pages. Each logs the MAC of the request. A key is good only for the host
# that got it. $REFUSE is a MAC that finds no host (a pending one, for example).
#
# hostgetkey.php and hostinfo.php look at all MACs, and the host that has one as
# its primary MAC wins: the owner. man.hostexists.php looks at the first MAC, and
# at the others only when no host has it.
cat > "$SANDBOX/bin/fog.curl" <<'EOF2'
#!/bin/bash
out="" data="" url=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out="$2"; shift ;;
        --data-binary) data="$(cat)"; shift ;;
        -w|-A|--max-time) shift ;;
        http*) url="$1" ;;
    esac
    shift
done
host() {
    [[ $1 == "$REFUSE" ]] && return
    case "|$1|" in
        *"|$OWNER|"*) echo owner ;;
        *"|$SELECTED|"*) echo selected ;;
    esac
}
case $url in
    */status/hostgetkey.php)
        mac=${data#mac=}; mac=$(base64 -d <<< "${mac%%&*}")
        echo "key $mac" >> "$SANDBOX/asked"
        # A key is in use for the first $BUSY requests, or always. The text is in
        # the language of the server.
        if [[ $(grep -c '^key' "$SANDBOX/asked") -le ${BUSY:-0} ]]; then
            printf 'ホストトークンは現在使用中です\n\n\n\n\n200'
            exit 0
        fi
        case $(host "$mac") in
            owner) printf 'aa%.0s' {1..64} ;;
            selected) printf 'bb%.0s' {1..64} ;;
            *) printf 'Invalid Host' ;;
        esac
        # What callServer() reads after the body: four headers and the status
        printf '\n\n\n\n\n200'
        ;;
    */service/hostinfo.php)
        mac=${data#*&mac=}
        mac=${mac%%&*}
        host=$(host "$mac")
        echo "hostinfo $mac" >> "$SANDBOX/asked"
        if [[ -f $NOANSWER ]]; then rm -f "$NOANSWER"; exit 28; fi
        # callServer() reads the reply from the output, with headers and a status
        body=$out
        out=${out:-$SANDBOX/body}
        case $host:$data in
            owner:*"&hosttoken=aa"*|selected:*"&hosttoken=bb"*) cat "${COMPARE:-$FIX/$host.txt}" > "$out" ;;
            *) printf 'Invalid token passed for host' > "$out" ;;
        esac
        # The comparing request (no -o), and those with the confirmed cards
        # A USB boot sends the identity as the inventory does (fogproject#4645)
        uuid=45220000-0000-4000-8000-0000000000c3
        if [[ ( $data != sysuuid=$uuid\&* && $data != sysuuid=$(echo $uuid | base64 | tr -d '\n')\&* ) || ( ( -z $body || -f $SANDBOX/tmp/foghost.mac ) && $data != *"&taskinfo=1"* ) ]]; then
            echo "BAD-REQUEST" >> "$SANDBOX/asked"
            printf 'Invalid request' > "$out"
        fi
        [[ -z $REPLYDEBUG ]] || printf "%s export isdebug='yes'\n" '[[ -z $isdebug ]] &&' >> "$out"
        # The server puts the arguments of the administrator in the reply too
        [[ -z $REPLYMAC ]] || printf "%s export mac='%s'\n" '[[ -z $mac ]] &&' "$REPLYMAC" >> "$out"
        [[ -n $body ]] || { cat "$out"; printf '\n\n\n\n\n200'; }
        ;;
    */service/man.hostexists.php)
        # $NOREG: registration is off. $SAYS: the sentence of 1.7.0, 1.8.1 and
        # 1.9 in the language of the server
        mac=${data#mac=}; mac=$(base64 -d <<< "${mac%%&*}")
        echo "name $mac" >> "$SANDBOX/asked"
        [[ -z $SERVERDOWN ]] || exit 7
        first=$(host "${mac%%|*}")
        SAYS="${SAYS:-This machine already registered as %s}"
        case ${NOREG:-${first:-$(host "$mac")}} in
            owner) printf "$SAYS" "${OWNERNAME:-zz-nic}" ;;
            selected) printf "$SAYS" "${SELECTEDNAME:-zz-other}" ;;
            1) ;;
            *) printf '#!ok' ;;
        esac
        printf '\n\n\n\n\n200'
        ;;
    */service/*)
        mac=${data#*mac=}
        echo "${url##*/} ${mac%%&*}" >> "$SANDBOX/asked"
        printf '##@GO\n\n\n\n\n200'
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

# run <kernel line> <cards> <script>: the script in a new shell that read the
# library. ASKED is every request with its MAC, OUT what the script printed.
run() {
    rm -rf "$SANDBOX"/ran.* "$SANDBOX/asked" "$SANDBOX/tmp"
    mkdir -p "$SANDBOX/tmp"
    printf '%s\n' "$1" > "$SANDBOX/cmdline"
    OUT=$(
        cd "$SANDBOX" || exit 1
        export CARDS="$2" PATH="$SANDBOX/bin:$PATH"
        bash -c '
            . "$SANDBOX/funcs.sh" >/dev/null 2>&1
            getMACAddresses() { echo "$CARDS"; }
            '"$3" 2>&1
    )
    ASKED=$(paste -sd ' ' "$SANDBOX/asked" 2>/dev/null)
}
# One pair of requests for one MAC (or list of MACs)
pair() { echo "key $1 hostinfo $1"; }
# What the next script of the boot reads
setting() { (set +u; . "$SANDBOX/tmp/hinfo.continue" 2>/dev/null; echo "${!1-}"); }

# ---- 1. the boot of the task (S99fog) ----------------------------------------
run "$LINE" "$OWNER" 'loadTaskInfo'
check "$ASKED" "$(pair "$SELECTED")" '1. loadTaskInfo asks for the host that the boot menu selected'
check "$(setting hostname) $(setting img) $(setting imgid) $(setting fogtaskid) $(setting mac)" \
    "zz-other rightimage 3 83 $SELECTED" '1b. the host, the image and the task are the ones of the boot menu'
check "$(grep -o '[0-9a-f]\{64\}' "$SANDBOX/tmp/fogreport.vars")" "$TOKEN" '1c. the report token is the one of that task'
[[ -n $TOKEN && $TOKEN != "$OWNERTOKEN" ]] || check same different '1d. the fixtures have two tokens'

run "${LINE/mac=$SELECTED/mac=$OWNER}" "$OWNER" 'loadTaskInfo'
check "$ASKED $(setting img)" "$(pair "$OWNER") ownerimage" '1e. the owner itself still gets its own task'

run "$LINE" "02:45:22:00:00:09|$SELECTED|$OWNER" 'loadTaskInfo'
check "$ASKED" "$(pair "$SELECTED")" '1f. more than one network card changes nothing'

# ---- 2. the other callers, after a reply that changed $mac ---------------------
CHANGED='mac="$OWNER"; '
run "$LINE" "$OWNER" "$CHANGED"'contentRefetch'
check "$OUT$ASKED" "$(pair "$SELECTED")" '2. contentRefetch'
run "$LINE" "$OWNER" "$CHANGED"'fwContentAdmission=1; contentRefetch'
check "$OUT$ASKED" "$(pair "$SELECTED")" '2b. contentRefetch after a firmware admission'
run "$LINE" "$OWNER" "$CHANGED"'echo x > "$SANDBOX/tmp/fogcontentup.ended"; contentUpAskAgain >/dev/null'
check "$OUT$ASKED" "$(pair "$SELECTED")" '2c. contentUpAskAgain'
run "$LINE" "$OWNER" "$CHANGED"'goIsForThisTask; echo "rc=$? "'
check "$OUT$ASKED" "rc=0 $(pair "$SELECTED")" '2d. goIsForThisTask'
run "$LINE" "$OWNER" "$CHANGED"': > "$SANDBOX/next"; continueIntoFirmware "$SANDBOX/next"'
check "$OUT$ASKED" "$(pair "$SELECTED")" '2e. continueIntoFirmware'
check "$([[ -e $SANDBOX/ran.fwupdate ]] && setting hostname)" zz-other '2f. the firmware update runs with the settings of that host'

# ---- 3. a USB boot, and a kernel line that names no host ------------------------
run "boottype=usb $LINE" "$OWNER|02:45:22:00:00:09" 'fetchHostInfo; echo "$hostInfoMac "'
check "$OUT$ASKED" "$OWNER|02:45:22:00:00:09 $(pair "$OWNER|02:45:22:00:00:09")" '3. a USB boot sends the MACs of the cards'
run "web=http://192.0.2.1/fog/ mode=manreg" "$SELECTED" 'continueIntoTask'
check "$ASKED $([[ -e $SANDBOX/ran.download ]] && echo ran)" "$(pair "$SELECTED") ran" '3b. a deploy after a registration has no mac= and sends the MACs of the cards'
run "web=http://192.0.2.1/fog/ mac=$OWNER setmacto=$OWNER mode=manreg mac=$OWNER" "$SELECTED" 'continueIntoTask'
check "$ASKED" "$(pair "$SELECTED")" "3c. the mac= of an administrator names no host on a registration line"

# ---- 3d. a task boot whose line has no valid MAC: compare the host and the task ---
# The lines of bin/fog that stop the task
sed -n '/^if hostNotConfirmed; then$/,/^fi$/p' "$OVERLAY/bin/fog" > "$SANDBOX/gate"
GATE='resultPause() { :; }; (. "$SANDBOX/gate"; echo runs)'
NOTOURS="No network card of this computer has a MAC address of the host zz-other."
# none <kernel line> <text> [next step]: with the cards of the owner, then its own
none() {
    run "$1" "$OWNER" 'loadTaskInfo; setTaskMac; echo "mac=[$mac]"; '"$GATE"
    check "$ASKED$(setting img)" "name $OWNER" "$2: nothing asks for the task of the owner, so its tokens stay"
    [[ $OUT == *"mac=[]"*"This task does not run"*"$NOTOURS"*"${3:-Give the host a primary MAC address}"* && $OUT != *runs* && -e $SANDBOX/tmp/fog.unfinished ]]
    check $? 0 "$2: the task does not run, and the screen says why"
    check "$(grep -c 'This task does not run' <<< "$OUT")" 1 "$2: once"
    run "$1" "$SELECTED" 'loadTaskInfo; setTaskMac; echo "mac=[$mac]"; '"$GATE"
    check "$ASKED $(setting img)" "name $SELECTED $(pair "$SELECTED") $(pair "$SELECTED") rightimage" "$2: with an additional MAC of the host the task runs"
    [[ $OUT == *"mac=[$SELECTED]"*runs ]]
    check $? 0 "$2: and its posts name that MAC"
}
refused() { # refused <kernel line> <screen> <text>: the line names no host, no request
    run "$1" "$SELECTED" "loadTaskInfo; $GATE"
    check "$ASKED$([[ $OUT == *$2* && $OUT != *runs* ]] && echo stopped)" stopped "$3"
}
for bad in 'mac=' 'mac=foo' 'mac=02:45:22:00:00' "mac=$SELECTED:04" 'xmac=02:45:22:00:00:03' 'mac=${net0/mac}' "mac=$SELECTED|$OWNER" "mac=${SELECTED//:/-}"; do
    none "${LINE/mac=$SELECTED/$bad}" "3d. $bad"
    none "${LINE/mac=$SELECTED/$bad} mac=$OWNER" "3d. $bad, and a mac= of an administrator"
done
NOMAC="${LINE/mac=$SELECTED/mac=}"
run "$NOMAC" "$OWNER" 'echo "[$mac]"'
check "$OUT" '[]' '3e. a host with no MAC: no post goes out with the MACs of the cards before the server confirms them'
run "$NOMAC" "$OWNER" 'loadTaskInfo >/dev/null; : > "$SANDBOX/asked"; contentRefetch; contentUpAskAgain; goIsForThisTask; . "$SANDBOX/funcs.sh"; echo "[$mac]"'
check "$ASKED$OUT" '[]' '3e. after that answer, no other caller asks'
refused "${NOMAC/hostname=zz-other/}" "no hostname= of the FOG server" '3e. a line with no hostname= names no host'
refused "$NOMAC hostname=zz-other" "more than one hostname=*Remove hostname= from" '3e. a hostname= of an administrator hides the name of the host'
for other in type=up mode=wipe imgid=9 osid=1 img=another winuser=x; do
    run "$NOMAC $other" "$SELECTED" "loadTaskInfo; $GATE"
    [[ $OUT == *"FOG has another task for the host zz-other now."*"starts the new task."* && $OUT != *"primary MAC"* && $OUT != *runs* ]]
    check $? 0 "3e. another task of the same host does not run: $other"
    check "$(ls "$SANDBOX/tmp" | paste -sd ' ')" 'fog.nohost fog.unfinished' "3e. and leaves no token and no MAC: $other"
done
# mode=debug in the arguments of the host or in FOG_KERNEL_ARGS: the reply has
# isdebug=yes in its place
export REPLYDEBUG=1
for debug in mode=debug mode=onlydebug MODE=x; do
    run "${NOMAC/ mac= / $debug mac= } $debug" "$SELECTED" "loadTaskInfo; $GATE"
    [[ $OUT == *runs ]]
    check $? 0 "3e. $debug in the kernel arguments: the task runs"
done
unset REPLYDEBUG

# A password reset. The server codes an account name with other characters in the
# kernel line (kernelWord()), and its reply has the plain name.
# reset <word on the line> <name in the reply> <runs|stops> <text>
reset() {
    { cat "$FIX/selected.txt"
      printf "[[ -z \$mode ]] && export mode='winpassreset'\n"
      printf "[[ -z \$winuser ]] && export winuser='%s'\n" "${2//\'/\'\\\'\'}"
    } > "$SANDBOX/reset.reply"
    COMPARE="$SANDBOX/reset.reply" run "$NOMAC mode=winpassreset winuser=$1" "$SELECTED" "loadTaskInfo; $GATE"
    if [[ $3 == runs ]]; then
        [[ $OUT == *runs ]]
    else
        [[ $OUT == *"FOG has another task for the host zz-other now."* && $OUT != *runs* ]]
    fi
    check $? 0 "3n. password reset, $4: $3"
}
reset "\$'Jon\x20Doe'" 'Jon Doe' runs 'an account with a space'
reset "\$'Jöel\x20Doe'" 'Jöel Doe' runs 'a letter that is not ASCII'
reset "\$'Jon\x20O\x27Neil'" "Jon O'Neil" runs 'a quote'
reset "\$'\x22Jon\x22'" '"Jon"' runs 'double quotes'
reset "\$'DOM\x5cjon'" 'DOM\jon' runs 'a backslash'
reset "\$'Jon\x20Doe'" 'Jane Doe' stops 'another account'
rm -f "$SANDBOX/ran.sub"
reset "\$'\x24\x28touch\x20ran.sub\x29'" '$(touch ran.sub)' runs 'a name that is a command substitution'
check "$([[ -e $SANDBOX/ran.sub ]] && echo ran)" '' '3n. and the command does not run'

# Two network cards: an additional MAC of the host, and the primary one of the
# owner. hostgetkey.php finds the owner by both, man.hostexists.php the host.
for cards in "$SELECTED|$OWNER" "$OWNER|$SELECTED" "02:45:22:00:00:09|$SELECTED|$OWNER"; do
    run "$NOMAC" "$cards" 'loadTaskInfo; . "$SANDBOX/funcs.sh"; echo "[$mac]"; '"$GATE"
    names=$(sed 's/^/name /; s/|/ name /g' <<< "$cards")
    check "$ASKED $(setting img)" "$names $(pair "$SELECTED") $(pair "$SELECTED") rightimage" "3e. cards $cards: only the MAC of the host asks for the task"
    [[ $OUT == *"[$SELECTED]"*runs ]]
    check $? 0 "3e. cards $cards: the task runs, and the posts name that MAC"
done

# The lines and the replies of three servers
for v in 1.7.0 1.8.1 1.9; do
    for f in "$FIX/$v"/*.line; do
        name="${f##*/}"; name="${name%.line}"
        export COMPARE="${f%-*}.reply"
        cards="$SELECTED"
        [[ $name == *-shared-* ]] && cards="$OWNER"
        run "$(cat "$f")" "$cards" "loadTaskInfo; $GATE"
        if [[ $name == *-shared-* ]]; then
            [[ $ASKED == "name $OWNER" && $OUT == *"$NOTOURS"* && $OUT != *runs* ]]
            check $? 0 "3e. $v $name: stopped"
            # With registration off, the reply of hostinfo.php decides
            export NOREG=1
            run "$(cat "$f")" "$cards" "loadTaskInfo; $GATE"
            unset NOREG
            [[ $ASKED == "name $OWNER $(pair "$OWNER")" && $OUT == *"$NOTOURS"* && $OUT != *runs* ]]
            check $? 0 "3e. $v $name, registration off: stopped"
        else
            [[ $ASKED == "name $SELECTED $(pair "$SELECTED") $(pair "$SELECTED")" && $OUT == *runs ]]
            check $? 0 "3e. $v $name: runs"
        fi
    done
done
unset COMPARE
# The full name, in each sentence that a translation of the server has. A name can
# hold . ! @ # $ % ^ ( ) - ' { } ~ and can be a word of the sentence.
for SAYS in 'This machine already registered as %s' 'Cette machine est déjà enregistrée sous le nom de %s' 'Ta maszyna jest już zarejestrowana jako %s' 'このマシンは既に %s として登録されています'; do
    export SAYS OWNERNAME
    for OWNERNAME in zz-other-2 zz-other.2 'zz-other!' "zz-other'" 'x@zz-other' ZZ-OTHER; do
        run "$NOMAC" "$OWNER" "loadTaskInfo; $GATE"
        check "$ASKED" "name $OWNER" "3e. $OWNERNAME is not zz-other (${SAYS:0:12})"
    done
    unset OWNERNAME
    for name in This Ta de zz.2 'a!@#%^()~{}'; do
        run "${NOMAC/hostname=zz-other/hostname=$name}" "$OWNER" "loadTaskInfo; $GATE"
        check "$ASKED" "name $OWNER" "3e. the owner is not a host with the name $name (${SAYS:0:12})"
        SELECTEDNAME="$name" run "${NOMAC/hostname=zz-other/hostname=$name}" "$SELECTED" "loadTaskInfo"
        check "${ASKED%% hostinfo*}" "name $SELECTED key $SELECTED" "3e. the host with the name $name is found (${SAYS:0:12})"
    done
done
unset SAYS
export NOREG=1
run "$NOMAC" "$SELECTED" "loadTaskInfo; $GATE"
[[ $OUT == *runs ]]
check $? 0 '3e. registration off: an additional MAC of the host runs the task'
unset NOREG

# No answer, and a key that is in use for a time
export NOANSWER="$SANDBOX/noanswer"
: > "$NOANSWER"
run "$NOMAC" "$SELECTED" "loadTaskInfo; $GATE"
[[ $ASKED == "name $SELECTED $(pair "$SELECTED") $(pair "$SELECTED") $(pair "$SELECTED")" && $OUT == *runs ]]
check $? 0 '3e. an answer that is lost once: FOS asks again'
unset NOANSWER
BUSY=25 run "$NOMAC" "$SELECTED" "loadTaskInfo; $GATE"
[[ $OUT == *runs ]]
check "$? $(grep -c '^key' "$SANDBOX/asked")" '0 27' '3e. a key that is in use for a time: FOS asks until it gets one'
BUSY=99 run "$NOMAC" "$SELECTED" "loadTaskInfo; $GATE"
[[ $OUT == *"gave no task settings for the host zz-other: "*"Check the task and the MAC addresses"* && $OUT != *"primary MAC"* && $OUT != *runs* ]]
check "$? $(grep -c '^key' "$SANDBOX/asked")" '0 26' '3e. a key that stays in use: FOS stops after 26 requests'
SERVERDOWN=1 run "$NOMAC" "$SELECTED|$OWNER" "loadTaskInfo; $GATE"
[[ $OUT == *"The FOG server did not answer."*"Check the network and the FOG server"* && $OUT != *"primary MAC"* && $OUT != *runs* ]]
check "$? $(grep -c '^name' "$SANDBOX/asked")" '0 26' '3e. no answer at all: FOS stops after 26 requests, and says what to check'
run "$NOMAC" 02:45:22:00:00:0a "loadTaskInfo; $GATE"
[[ $ASKED == "name 02:45:22:00:00:0a" && $OUT == *"$NOTOURS"* && $OUT != *runs* ]]
check $? 0 '3e. the server does not know the cards: the task does not run'
NOREG=1 run "$NOMAC" 02:45:22:00:00:0a "loadTaskInfo; $GATE"
[[ $OUT == *"Invalid Host"* && $OUT != *runs* ]]
check $? 0 '3e. the same with registration off, and the screen shows the answer'

# $mac of a task boot (fos#377): an administrator's mac= on the line and in the
# reply changes no post
export REPLYMAC="$OWNER"
run "$LINE mac=$OWNER" "$OWNER" 'loadTaskInfo >/dev/null; . "$SANDBOX/tmp/hinfo.continue"; echo "$mac"; setTaskMac; echo "$mac"; . "$SANDBOX/funcs.sh"; echo "$mac"; callServer "${web}service/Post_Stage2.php" "mac=$mac&x=1"'
check "$OUT" "$OWNER"$'\n'"$SELECTED"$'\n'"$SELECTED" "3e. \$mac is the MAC of the boot menu, in S99fog and in the next script"
check "${ASKED##* hostinfo }" "$SELECTED Post_Stage2.php $SELECTED" '3e. and a post names the host of the token'
unset REPLYMAC
run "web=http://192.0.2.1/fog/ mode=manreg mac=$OWNER" "$SELECTED" 'echo "$mac"'
check "$OUT" "$OWNER" '3e. on any other boot the mac= of an administrator stays as it is'
run "web=http://192.0.2.1/fog/ mode=manreg taskinfo=0" "$SELECTED" 'printf "export mac=%s\nexport taskinfo=1\n" "$OWNER" > "$SANDBOX/tmp/hinfo.continue"; . "$SANDBOX/funcs.sh"; echo "$mac"'
check "$OUT" "$OWNER" '3e. a deploy after a registration keeps the MAC of its reply'

# ---- 3f. the mac= of an administrator, on each line that a server writes ----------
# FOG_KERNEL_ARGS and the arguments of the host stand before the arguments of the
# server and again after them (BootMenuBase.php). bootline <loader> <arguments>
bootline() {
    local args="${2:+ $2}" head tail="ftp=192.0.2.1 storage=192.0.2.1:/images/ fosscripts=1 storageip=192.0.2.1 osid=9"
    case $1 in
        ipxe) head="initrd=init.xz root=/dev/ram0 rw web=http://192.0.2.1/fog/ rootfstype=ext4$args  nvme_core.default_ps_max_latency_us=0 setmacto=$OWNER" ;;
        ipxe6) head="initrd=init.xz root=/dev/ram0 rw web=http://192.0.2.1/fog/ rootfstype=ext4$args  nvme_core.default_ps_max_latency_us=0 setmacto=$OWNER ipv6boot=1" ;;
        archive) head="initrd=init.xz web=http://192.0.2.1/fog/$args setmacto=$OWNER"; tail="fosscripts=1 osid=9" ;;
        uboot) head="loglevel=4 root=/dev/ram0 rw web=http://192.0.2.1/fog/ consoleblank=0 rootfstype=ext4$args" ;;
    esac
    echo "$head mac=${3-$SELECTED} $tail irqpoll hostname=zz-other img=rightimage imgid=3 taskinfo=1 type=down$args"
}
for loader in ipxe ipxe6 archive uboot; do
    for args in '' "mac=$OWNER" 'mac=' 'mac=foo' 'mac="02:45:22:00:00:01"' "foo=\"a mac=$OWNER\"" "setmacto=$OWNER mac=$OWNER" "mac=$OWNER setmacto=$OWNER"; do
        run "$(bootline $loader "$args")" "$OWNER" 'loadTaskInfo'
        check "$ASKED $(setting img)" "$(pair "$SELECTED") rightimage" "3f. $loader, administrator: $args"
    done
    none "$(bootline $loader "mac=$OWNER" '')" "3g. $loader, a host with no MAC and an administrator's mac="
done
# An administrator who copied a part of the server's line
copied="mac=$OWNER ftp=192.0.2.1"
run "$(bootline ipxe "$copied")" "$OWNER" 'loadTaskInfo'
check "$ASKED" "$(pair "$SELECTED")" '3h. iPXE: the mac= after setmacto= is the one of the server'
none "$(bootline uboot "$copied")" '3i. U-Boot: nothing on the line tells the two apart' 'Remove mac= from'
none "$(bootline ipxe "setmacto=$OWNER $copied")" '3j. iPXE, with the setmacto= copied too' 'Remove mac= from'

# ---- 3k. the inventory of a deploy goes to the host of the token ------------------
# The lines of fog.download around the inventory, with a double of it.
sed -n '/^origmac=\$mac$/,/^mac="\$origmac"$/p' "$OVERLAY/bin/fog.download" |
    sed 's#^\. /bin/fog.inventory.*#. "$SANDBOX/funcs.sh"; getMACAddresses() { echo "$CARDS"; }; [[ $mac == *:* ]] \&\& echo "$mac" || base64 -d <<< "$mac"#' > "$SANDBOX/inventory"
# fog.inventory reads the library first, so that is a part of the double
grep -q '^\. /usr/share/fog/lib/funcs\.sh$' "$OVERLAY/bin/fog.inventory"
check $? 0 '3k. fog.inventory reads the library'
inventory='. "$SANDBOX/inventory"; echo "$mac"'
run "$LINE" "$OWNER" "$inventory"
check "$OUT" "$SELECTED"$'\n'"$SELECTED" '3k. the inventory names the host of the boot menu, and $mac comes back'
run "web=http://192.0.2.1/fog/ mode=manreg" "$OWNER|$SELECTED" "mac=x; $inventory"
check "$OUT" "$OWNER|$SELECTED"$'\nx' '3l. with no host of the menu it names the cards, as before'
run "$NOMAC" "$SELECTED" "loadTaskInfo >/dev/null; setTaskMac; $inventory"
check "$OUT" "$SELECTED"$'\n'"$SELECTED" '3m. it names the additional MAC that the server confirmed'

# ---- 4. the server refuses the MAC of the kernel line ---------------------------
export REFUSE="$SELECTED"
run "$LINE" "$OWNER" 'loadTaskInfo'
check "$ASKED" "key $SELECTED" '4. a refused MAC: no request with the MACs of the cards'
check "$([[ -e $SANDBOX/tmp/hinfo.continue || -e $SANDBOX/tmp/fogreport.vars ]] && echo left)" '' '4b. the settings of the kernel line stand, with no token'
[[ $OUT == *"using the boot settings"* ]]
check $? 0 '4c. the screen says so'
unset REFUSE

echo
if [[ $fails -eq 0 ]]; then
    echo "All cases passed"
    exit 0
fi
echo "$fails case(s) failed"
exit 1
