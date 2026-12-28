#!/bin/bash
#
# Assertion harness for bin/fog.replacehost (fogproject#3049, Replace Existing
# Host from PXE).
#
#   tests/checks/replace-host.sh [path/to/fog.replacehost]
#
# The screen moves an existing host onto this computer, so what it sends and
# when it sends it matters:
#
#   - a preview is asked before any commit, and the commit carries expectmacs
#     equal to the preview's macs= value, base64 encoded;
#   - a No at the confirm prompt sends no commit;
#   - a refusal on commit runs no inventory and no deploy;
#   - a hostile reply line is printed and never executed;
#   - the deploy question is asked only when the preview says deploy=1;
#   - a failed or empty call is retried (three tries), a '#!no' never is;
#   - a failed login exits with no preview.
#
# The script is a top-level script, so a copy runs in a subshell with its
# sourced libraries replaced by stubs. callServer answers from a queue and logs
# each POST body; the script's own output is captured and checked.
#
# Pass an older tree's script to watch this fail on unfixed code.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${1:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.replacehost}"
if [[ ! -f $SCRIPT ]]; then
    echo "FAIL: cannot find $SCRIPT"
    exit 1
fi

W=$(mktemp -d) || exit 1
trap 'rm -rf "$W"' EXIT

# The sourced libraries become stubs; the inventory source becomes a logger.
sed -e '/^\. \/usr\/share\/fog\/lib\//d' \
    -e 's#^\. /bin/fog\.inventory#inventoryStub#' "$SCRIPT" > "$W/script.sh"

fails=0
check() {
    if [[ $1 == "$2" ]]; then
        return 0
    fi
    echo "FAIL: $3"
    echo "      expected: $2"
    echo "      got:      $1"
    fails=$((fails + 1))
}
contains() {
    if [[ $1 == *"$2"* ]]; then
        return 0
    fi
    echo "FAIL: $3"
    echo "      missing: $2"
    fails=$((fails + 1))
}
lacks() {
    if [[ $1 != *"$2"* ]]; then
        return 0
    fi
    echo "FAIL: $3"
    echo "      found: $2"
    fails=$((fails + 1))
}

cat > "$W/prelude.sh" <<'EOF'
web="http://fog.example/fog/"
idx=0
callServer() {
    local f="$W/q.$((++idx))"
    printf 'CALL %s\n' "$2" >> "$W/log"
    if [[ ! -f $f ]]; then
        serverBody=""
        serverReason="no queued answer"
        return 9
    fi
    local rc
    rc=$(head -1 "$f")
    serverBody=$(tail -n +2 "$f")
    serverReason=""
    [[ $rc -ne 0 ]] && serverReason="stub failure $rc"
    return "$rc"
}
fogLogin() {
    printf 'LOGIN\n' >> "$W/log"
    [[ ${LOGIN_RC:-0} -ne 0 ]] && return 1
    user64="dXNlcg=="
    pass64="cHc="
    return 0
}
clearScreen() { :; }
displayBanner() { :; }
usleep() { :; }
getMACAddresses() { echo "aa:bb:cc:dd:ee:ff"; }
getMemSerials64() { echo "bXM="; }
dmidecode() { echo "STUB"; }
inventoryStub() { printf 'INVENTORY\n' >> "$W/log"; }
sbEnrollAtRegistration() { printf 'SBENROLL\n' >> "$W/log"; }
continueIntoTask() { printf 'CONTINUE\n' >> "$W/log"; }
EOF

# ans <rc> <body>: queue the next callServer answer.
n=0
ans() {
    n=$((n + 1))
    printf '%s\n%s\n' "$1" "$2" > "$W/q.$n"
}
# run <stdin text>: run the script in a subshell; output in $out, log in $log.
run() {
    : > "$W/log"
    out=$(cd "$W" && W="$W" LOGIN_RC="${LOGIN_RC:-0}" bash -c '. "$W/prelude.sh"; . "$W/script.sh"' <<<"$1" 2>&1)
    rc=$?
    log=$(cat "$W/log")
}
reset() {
    rm -f "$W"/q.*
    n=0
    LOGIN_RC=0
}

previewOk=$'#!ok\nhost=pc1\nimage=Win11\ngroups=Lab\nmacs=11:22:33:44:55:66,77:88:99:aa:bb:cc\nmodel=OptiPlex\nfirmware=present\ndeploy=1\ndeploynote='
previewNoDeploy=$'#!ok\nhost=pc1\nimage=Win11\ngroups=Lab\nmacs=11:22:33:44:55:66\nmodel=none\nfirmware=none\ndeploy=0\ndeploynote=That account may not deploy.'
macs='11:22:33:44:55:66,77:88:99:aa:bb:cc'
expect=$(printf '%s' "$macs" | base64 | tr -d '\n')

# ---- 1. preview, confirm, commit, inventory ----------------------------------
reset
ans 0 "$previewOk"
ans 0 $'#!ok\nDone, with imaging'
run $'pc1\ny\ny'
check "$(grep -c '^CALL' <<<"$log")" 2 'a replace makes a preview call and a commit call'
check "$(grep '^CALL' <<<"$log" | sed -n 1p | grep -c 'action=preview')" 1 'the first call is the preview'
check "$(grep '^CALL' <<<"$log" | sed -n 2p | grep -c 'action=commit')" 1 'the second call is the commit'
contains "$(grep '^CALL' <<<"$log" | sed -n 2p)" "expectmacs=$expect&" 'the commit carries the preview macs= value, base64 encoded, as sent'
contains "$(grep '^CALL' <<<"$log" | sed -n 2p)" 'doimage=MQ==' 'a Yes to the deploy question sends doimage=1'
contains "$(grep '^CALL' <<<"$log" | sed -n 1p)" 'username=dXNlcg==&password=cHc=&host=cGMx&' 'the preview carries the login and the hostname, base64 encoded'
contains "$log" 'INVENTORY' 'an accepted commit runs the inventory'
contains "$log" 'CONTINUE' 'a deploy answer continues into the task'
contains "$out" 'Done, with imaging' 'the commit result line is printed'
check "$rc" 0 'a replace exits 0'

# ---- 2. No at the confirm prompt ---------------------------------------------
reset
ans 0 "$previewOk"
ans 0 $'#!ok\nDone, with imaging'
run $'pc1\n\n'
check "$(grep -c '^CALL' <<<"$log")" 1 'a default (No) at the confirm prompt sends no commit'
lacks "$log" 'INVENTORY' 'a declined confirm runs no inventory'
check "$rc" 0 'a declined confirm exits 0'

# ---- 3. refusal on commit ----------------------------------------------------
reset
ans 0 "$previewOk"
ans 0 $'#!no pc1 changed since you confirmed it. Start again.'
run $'pc1\ny\ny'
lacks "$log" 'INVENTORY' 'a refused commit runs no inventory'
lacks "$log" 'CONTINUE' 'a refused commit continues into no task'
contains "$out" 'pc1 changed since you confirmed it' 'a refused commit prints the reason'
check "$(grep -c '^CALL' <<<"$log")" 2 'a refused commit is not retried'

# ---- 4. a hostile reply is printed, never run --------------------------------
reset
rm -f "$W/MARK"
ans 0 $'#!ok\nhost=$(touch MARK)\nimage=`touch MARK`\ngroups=;touch MARK\nmacs=;rm -rf x $(touch MARK)\nmodel=$(reboot)\nfirmware=present\ndeploy=0\ndeploynote=$(touch MARK)'
ans 0 $'#!ok\n$(touch MARK)'
run $'pc1\ny\n'
check "$([[ -e $W/MARK ]] && echo ran || echo clean)" clean 'a hostile reply line is never executed'
contains "$out" '$(touch MARK)' 'a hostile reply line is printed as text'
contains "$(grep '^CALL' <<<"$log" | sed -n 2p)" "expectmacs=$(printf '%s' ';rm -rf x $(touch MARK)' | base64 | tr -d '\n')&" 'a hostile macs= value is echoed back as data, base64 encoded'

# ---- 5. the deploy question ---------------------------------------------------
reset
ans 0 "$previewNoDeploy"
ans 0 $'#!ok\nDone, without imaging'
run $'pc1\ny\n'
lacks "$out" 'Deploy Win11 to this computer now?' 'deploy=0 asks no deploy question'
contains "$out" 'That account may not deploy.' 'deploy=0 prints the deploynote'
check "$(grep '^CALL' <<<"$log" | sed -n 2p | sed 's/.*doimage=//')" '' 'deploy=0 sends an empty doimage'
lacks "$log" 'CONTINUE' 'deploy=0 continues into no task'
reset
ans 0 "$previewOk"
ans 0 $'#!ok\nDone, without imaging'
run $'pc1\ny\nn'
contains "$out" 'Deploy Win11 to this computer now?' 'deploy=1 asks the deploy question'
check "$(grep '^CALL' <<<"$log" | sed -n 2p | sed 's/.*doimage=//')" '' 'a No to the deploy question sends an empty doimage'
lacks "$log" 'CONTINUE' 'a No to the deploy question continues into no task'

# ---- 6. retry only on return 1 or 2 ------------------------------------------
reset
ans 1 ''
ans 2 ''
ans 0 "$previewOk"
ans 0 $'#!ok\nDone, with imaging'
run $'pc1\ny\ny'
check "$(grep -c '^CALL' <<<"$log")" 4 'return 1 and 2 on the preview are retried'
reset
ans 1 ''
ans 1 ''
ans 1 ''
ans 0 "$previewOk"
run $'pc1\ny\ny'
check "$(grep -c '^CALL' <<<"$log")" 3 'a preview that fails three times stops after three tries'
lacks "$log" 'action=commit' 'a preview that never answers sends no commit'
reset
ans 0 "$previewOk"
ans 1 ''
ans 2 ''
ans 0 $'#!ok\nThis computer is already pc1.'
run $'pc1\ny\ny'
check "$(grep -c 'action=commit' <<<"$log")" 3 'return 1 and 2 on the commit are retried'
contains "$log" 'INVENTORY' 'a commit that answers on the third try runs the inventory'
reset
ans 9 ''
ans 0 "$previewOk"
run $'pc1\ny\ny'
check "$(grep -c '^CALL' <<<"$log")" 1 'a return other than 1 or 2 is not retried'
lacks "$log" 'action=commit' 'a preview that fails with another return sends no commit'
reset
ans 0 $'#!no No host named pc1 in your sites.'
ans 0 "$previewOk"
run $'pc1\nn\n'
check "$(grep -c '^CALL' <<<"$log")" 1 'a #!no on the preview is not retried'
reset
ans 0 "$previewOk"
ans 1 ''
ans 1 ''
ans 1 ''
run $'pc1\ny\ny'
lacks "$log" 'INVENTORY' 'a commit that never answers runs no inventory'

# ---- 6b. a refused preview offers another hostname ---------------------------
reset
ans 0 $'#!no No host named pc1 in your sites.'
ans 0 "$previewOk"
ans 0 $'#!ok\nDone, with imaging'
run $'pc1\ny\npc2\ny\ny'
check "$(grep -c 'action=preview' <<<"$log")" 2 'Yes to "Try another hostname" asks the server again'
contains "$(grep '^CALL' <<<"$log" | sed -n 2p)" 'host=cGMy&' 'the second preview carries the new hostname'

# ---- 6c. bad login on the preview --------------------------------------------
reset
ans 0 '#!il'
run $'pc1\n'
check "$(grep -c '^CALL' <<<"$log")" 1 '#!il on the preview stops the screen'
check "$rc" 0 '#!il exits 0'

# ---- 7. login failure --------------------------------------------------------
reset
LOGIN_RC=1
ans 0 "$previewOk"
run $'pc1\ny\ny'
check "$(grep -c '^CALL' <<<"$log")" 0 'a failed login makes no preview call'
check "$rc" 0 'a failed login exits 0'
contains "$out" 'Replace needs a FOG login that may edit hosts.' 'a failed login says why'

if [[ $fails -gt 0 ]]; then
    exit 1
fi
echo "PASS replace-host"
exit 0
