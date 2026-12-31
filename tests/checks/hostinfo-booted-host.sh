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
#   * a task boot whose line does not name one host asks for no host;
#   * the inventory of a deploy names the same host as its token;
#   * when the server refuses the MAC of the kernel line, FOS does not ask with
#     the MACs of the cards: the kernel line stands.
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
# The two pages. Each logs the MAC of the request. A key is good only for the host
# that got it. $REFUSE is a MAC that finds no host (a pending one, for example).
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
        mac=$(base64 -d <<< "${data#mac=}")
        echo "key $mac" >> "$SANDBOX/asked"
        case $(host "$mac") in
            owner) printf 'aa%.0s' {1..64} ;;
            selected) printf 'bb%.0s' {1..64} ;;
            *) printf 'Invalid Host' ;;
        esac
        # What callServer() reads after the body: three headers and the status
        printf '\n\n\n\n200'
        ;;
    */service/hostinfo.php)
        mac=${data#*&mac=}
        mac=${mac%%&*}
        echo "hostinfo $mac" >> "$SANDBOX/asked"
        host=$(host "$mac")
        case $host:$data in
            owner:*"&hosttoken=aa"*|selected:*"&hosttoken=bb"*) cat "$FIX/$host.txt" > "$out" ;;
            *) printf 'Invalid token passed for host' > "$out" ;;
        esac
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
CHANGED='printf "%s\n" "export mac='"$OWNER"'" > "$SANDBOX/tmp/hinfo.continue"; . "$SANDBOX/funcs.sh" >/dev/null 2>&1; getMACAddresses() { echo "$CARDS"; }; [[ $mac == "$OWNER" ]] || echo "mac not changed"; '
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

# ---- 3d. a task boot whose line does not name one host: no request at all --------
none() { # none <kernel line> <text>
    run "$1" "$OWNER" 'loadTaskInfo; echo "mac=[$mac]"; hostMacs'
    check "$ASKED$(setting img)" '' "$2: no request"
    [[ $OUT == *"did not name one MAC address"*"using the boot settings"*$'\nnone' ]]
    check $? 0 "$2: the screen says so"
}
for bad in 'mac=' 'mac=foo' 'mac=02:45:22:00:00' "mac=$SELECTED:04" 'xmac=02:45:22:00:00:03' 'mac=${net0/mac}' "mac=$SELECTED|$OWNER" "mac=${SELECTED//:/-}"; do
    none "${LINE/mac=$SELECTED/$bad}" "3d. $bad"
    none "${LINE/mac=$SELECTED/$bad} mac=$OWNER" "3d. $bad, and a mac= of an administrator"
done
run "${LINE/mac=$SELECTED/mac=}" "$OWNER" 'echo "[$mac]"'
check "$OUT" '[]' '3e. a host with no MAC: the reports do not go out with the MACs of the cards'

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
    echo "$head mac=${3-$SELECTED} $tail taskinfo=1 type=down$args"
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
none "$(bootline uboot "$copied")" '3i. U-Boot: nothing on the line tells the two apart'
none "$(bootline ipxe "setmacto=$OWNER $copied")" '3j. iPXE, with the setmacto= copied too'

# ---- 3k. the inventory of a deploy goes to the host of the token ------------------
# The lines of fog.download around the inventory, with a double of it.
sed -n '/^origmac=\$mac$/,/^mac="\$origmac"$/p' "$OVERLAY/bin/fog.download" |
    sed 's#^\. /bin/fog.inventory.*#base64 -d <<< "$mac"#' > "$SANDBOX/inventory"
inventory='. "$SANDBOX/inventory"; echo "$mac"'
run "$LINE" "$OWNER" "$inventory"
check "$OUT" "$SELECTED"$'\n'"$SELECTED" '3k. the inventory names the host of the boot menu, and $mac comes back'
run "web=http://192.0.2.1/fog/ mode=manreg" "$OWNER|$SELECTED" "mac=x; $inventory"
check "$OUT" "$OWNER|$SELECTED"$'\nx' '3l. with no host of the menu it names the cards, as before'
run "${LINE/mac=$SELECTED/mac=}" "$OWNER" "$inventory"
check "$OUT" none '3m. it names no host when the line names none'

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
