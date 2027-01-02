#!/bin/bash
#
# Assertion harness for the report token (fogproject#2549): fetchHostInfo(),
# moveReportToken() and reportTokenField() in funcs.sh, and the six report posts.
#
#   tests/checks/report-token.sh   # run all cases, non-zero on failure
#
# The six report endpoints (firmware, diskhealth, inventory, perftest,
# netdiscovery, secureboot.report) write only when the post carries the token
# that hostinfo.php minted for the host's active task. What has to hold here:
#
#   * every hostinfo.php request carries report=1, whichever caller makes it
#     (loadTaskInfo, continueIntoTask, contentRefetch, the USB path), because
#     every call replaces the token on the server;
#   * the fogreporttoken statement leaves /tmp/hinfo.txt before fetchHostInfo()
#     returns and lands in /tmp/fogreport.vars (0600). A line inside another
#     value's quotes is not a statement, so it is not moved;
#   * the token never reaches hinfo.continue or the environment, on the PXE
#     path or the USB path;
#   * reportTokenField() reads the file as text: exactly one line with 64
#     lowercase hex digits, not a symlink, else nothing. A kernel-line
#     fogreporttoken= is never read. A re-fetch's new token is picked up;
#   * each of the six posts adds the field when there is a token, and leaves it
#     out when there is none (an older server sends none);
#   * the file is gone before the post-download scripts run, and when
#     handleError ends the task. contentCleanup() keeps it: it runs on every
#     NFS deploy before the inventory and disk health posts.
#
# The per-script harnesses check the field in each post's body:
# firmware-inventory.sh, firmware-update.sh, firmware-dbx.sh,
# network-discovery.sh, disk-diagnostics.sh, disk-health.sh,
# secureboot-enrollment-report.sh and perftest.sh. This one drives
# fog.inventory, which has no harness of its own.
#
# Mechanism mirrors tests/checks/register-continue.sh: a sandbox copy of
# funcs.sh with /tmp/ and /proc/cmdline rewritten, a PATH-shadowed fog.curl that
# writes the reply a case chose and records the post data, and callServer
# stubbed for the key.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
REPO_BIN="$OVERLAY/bin"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

export SANDBOX
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/tmp" "$SANDBOX/bin"

MAC="02:00:00:00:0E:11"
KEY="$(printf 'ab%.0s' {1..64})"
TOK="$(printf '9f%.0s' {1..32})"
TOK2="$(printf '0e%.0s' {1..32})"
printf 'loglevel=3 web=http://fog.example/fog/ mac=%s\n' "$MAC" > "$SANDBOX/cmdline"

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
cp "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/ipv6-funcs.sh"
# The /tmp rule goes first: the sandbox itself lives under /tmp.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    -e "s#/images/postdownloadscripts/#$SANDBOX/images/postdownloadscripts/#g" \
    -e "s#\. /bin/fog\.imgcomplete#. $SANDBOX/imgcomplete.sh#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

printf '#!/bin/bash\nprintf "%%s" "44454C4C-4C00-1034-8044-C4C04F435431"\n' > "$SANDBOX/bin/dmidecode"
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/usleep"
# fog.curl double: writes $FAKE_HINFO to the -o file and records the post data.
cat > "$SANDBOX/bin/fog.curl" <<'EOF'
#!/bin/bash
out="" data=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out="$2"; shift ;;
        --data) data="$2"; shift ;;
        --data-binary) [[ $2 == @- ]] && data=$(cat); shift ;;
    esac
    shift
done
# fossecrets.php (--data @-, fogproject#2607) is not a hostinfo.php request.
[[ $data == @- ]] && exit 0
printf '%s\n' "$data" >> "$SANDBOX/hostinfo.calls"
[[ -n $out ]] && printf '%s\n' "$FAKE_HINFO" > "$out"
exit 0
EOF
# fog.download double for continueIntoTask: a new process that sources the
# library, as every FOS script does, and records what it can see.
cat > "$SANDBOX/bin/fog.download" <<'EOF'
#!/bin/bash
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
{
    echo "var=$(declare -p fogreporttoken 2>/dev/null)"
    echo "env=$(env | grep -c '^fogreporttoken=')"
} > "$SANDBOX/download.saw"
EOF
chmod +x "$SANDBOX"/bin/*

fails=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"
    else
        echo "FAIL: $1 ($2)"
        fails=$((fails + 1))
    fi
}

# The reply hostinfo.php prints: one statement per field, escapeshellarg values.
# $1 = the token ("-" leaves the statement out).
reply() {
    printf '[[ -z $mac ]] && export mac=%s\n' "'$MAC'"
    printf '[[ -z $storage ]] && export storage=%s\n' "'10.0.0.5:/images/'"
    printf '[[ -z $hostdesc ]] && export hostdesc=%s\n' "'a b'\\''c'"
    [[ $1 != - ]] && printf '[[ -z $fogreporttoken ]] && export fogreporttoken=%s\n' "'$1'"
    printf '[[ -z $samebootok ]] && export samebootok=%s\n' "'1'"
}

# sh_run <reply> <script> : runs the script in a fresh shell that sourced the
# sandbox library, with the key stubbed. Output in OUT.
sh_run() {
    OUT=$(
        cd "$SANDBOX" || exit 1
        export FAKE_HINFO="$1" PATH="$SANDBOX/bin:$PATH"
        bash -c '
            set +u
            . "$SANDBOX/funcs.sh" >/dev/null 2>&1
            getMACAddresses() { echo "'"$MAC"'"; }
            callServer() { serverBody="'"$KEY"'"; serverReason=stubbed; return 0; }
            web="http://fog.example/fog/"
            '"$2" 2>&1
    )
}
clean() { rm -rf "$SANDBOX/tmp" "$SANDBOX/hostinfo.calls" "$SANDBOX/download.saw"; mkdir -p "$SANDBOX/tmp"; }
vars() { cat "$SANDBOX/tmp/fogreport.vars" 2>/dev/null; }
modeof() { stat -c %a "$1" 2>/dev/null; }

# ---- 1. every hostinfo.php request carries report=1 --------------------------
why=""
identity='sysuuid=44454c4c-4c00-1034-8044-c4c04f435431&waiting_uuid=44454C4C-4C00-1034-8044-C4C04F435431&waiting_serial=44454C4C-4C00-1034-8044-C4C04F435431'
for extra in "" "&content=1" "&taskinfo=1&content=1"; do
    clean
    export EXTRA="$extra"
    # The USB path passes nothing; the others pass strict and their data.
    sh_run "$(reply "$TOK")" 'if [[ -z $EXTRA ]]; then fetchHostInfo; else fetchHostInfo strict "$EXTRA"; fi'
    [[ $(cat "$SANDBOX/hostinfo.calls" 2>/dev/null) == "$identity&mac=$MAC&hosttoken=$KEY$extra&report=1" ]] \
        || why="${why:+$why; }fetchHostInfo '$extra' sent '$(cat "$SANDBOX/hostinfo.calls" 2>/dev/null)'"
done
unset EXTRA
note "1. fetchHostInfo adds report=1 after the caller's data, on every request" "$why"

why=""
for caller in "taskinfo=1; loadTaskInfo" continueIntoTask contentRefetch; do
    clean
    sh_run "$(reply "$TOK")" "$caller"
    n=$(grep -c . "$SANDBOX/hostinfo.calls" 2>/dev/null)
    r=$(grep -c '&report=1$' "$SANDBOX/hostinfo.calls" 2>/dev/null)
    [[ $n -eq 1 && $r -eq 1 ]] || why="${why:+$why; }$caller: $r of $n requests carry report=1"
done
note "1b. loadTaskInfo, continueIntoTask and contentRefetch each send report=1" "$why"

# ---- 2. the token moves out of hinfo.txt into fogreport.vars -----------------
clean
sh_run "$(reply "$TOK")" 'umask 022; fetchHostInfo strict "&content=1"'
why=""
grep -q fogreporttoken "$SANDBOX/tmp/hinfo.txt" && why="hinfo.txt still holds the token"
[[ $(cat "$SANDBOX/tmp/hinfo.txt") == "$(reply -)" ]] || why="${why:+$why; }the other statements changed: $(cat "$SANDBOX/tmp/hinfo.txt")"
[[ $(vars) == "export fogreporttoken='$TOK'" ]] || why="${why:+$why; }fogreport.vars is '$(vars)'"
[[ $(modeof "$SANDBOX/tmp/fogreport.vars") == 600 ]] || why="${why:+$why; }fogreport.vars mode $(modeof "$SANDBOX/tmp/fogreport.vars")"
[[ $(modeof "$SANDBOX/tmp/hinfo.txt") == 600 ]] || why="${why:+$why; }hinfo.txt mode $(modeof "$SANDBOX/tmp/hinfo.txt")"
note "2. the token statement leaves hinfo.txt for fogreport.vars (0600); the rest is unchanged" "$why"

# A token line inside another value's quotes is part of that value.
HIDDEN="$(printf '[[ -z $mac ]] && export mac=%s\n' "'$MAC'")
[[ -z \$hostdesc ]] && export hostdesc='line one
[[ -z \$fogreporttoken ]] && export fogreporttoken='\\''$TOK'\\''
line three'
[[ -z \$samebootok ]] && export samebootok='1'"
clean
sh_run "$HIDDEN" 'fetchHostInfo'
why=""
[[ -e $SANDBOX/tmp/fogreport.vars ]] && why="a quoted line was moved: '$(vars)'"
[[ $(cat "$SANDBOX/tmp/hinfo.txt") == "$HIDDEN" ]] || why="${why:+$why; }hinfo.txt changed"
note "2b. a token line inside another value's quotes is not moved" "$why"

# A reply with no token (an older server) leaves no file, and an earlier
# boot's file does not survive the call.
clean
printf "export fogreporttoken='%s'\n" "$TOK2" > "$SANDBOX/tmp/fogreport.vars"
sh_run "$(reply -)" 'fetchHostInfo'
why=""
[[ -e $SANDBOX/tmp/fogreport.vars ]] && why="fogreport.vars is '$(vars)'"
[[ $(cat "$SANDBOX/tmp/hinfo.txt") == "$(reply -)" ]] || why="${why:+$why; }hinfo.txt changed"
note "2c. no token in the reply: no fogreport.vars, and the old one is gone" "$why"

# The rewrite fails (an awk that wrote part of its output and then failed):
# fail closed. The reply and the token file are both gone, so the token cannot
# stay in hinfo.txt, and a strict caller sees a failed request.
REAL_AWK=$(command -v awk)
mkdir -p "$SANDBOX/awkfail"
cat > "$SANDBOX/awkfail/awk" <<EOF
#!/bin/bash
if [[ " \$* " == *" mode=token "* ]]; then cat "\${@: -1}"; exit 2; fi
exec "$REAL_AWK" "\$@"
EOF
chmod +x "$SANDBOX/awkfail/awk"
clean
sh_run "$(reply "$TOK")" 'PATH="$SANDBOX/awkfail:$PATH"; fetchHostInfo strict "&content=1"; echo "rc=$?"'
why=""
[[ $OUT == *"rc=1"* ]] || why="fetchHostInfo strict did not fail: $OUT"
[[ -e $SANDBOX/tmp/hinfo.txt ]] && why="${why:+$why; }hinfo.txt is left: $(grep -c fogreporttoken "$SANDBOX/tmp/hinfo.txt") token line(s)"
[[ -e $SANDBOX/tmp/fogreport.vars || -e $SANDBOX/tmp/hinfo.txt.new ]] && why="${why:+$why; }a token file is left"
note "2d. a failed rewrite removes the reply and the token file" "$why"

# ---- 3. never in hinfo.continue or the environment ---------------------------
clean
sh_run "$(reply "$TOK")" 'taskinfo=1; loadTaskInfo >/dev/null'
why=""
grep -q fogreporttoken "$SANDBOX/tmp/hinfo.continue" && why="hinfo.continue holds the token"
grep -q "export storage='10.0.0.5:/images/'" "$SANDBOX/tmp/hinfo.continue" || why="${why:+$why; }loadTaskInfo wrote no settings"
# A later script: sources funcs.sh, which sources hinfo.continue.
sh_run "" 'declare -p fogreporttoken 2>/dev/null; env | grep "^fogreporttoken="; echo "field=[$(reportTokenField)]"'
[[ $OUT == "field=[&fogreporttoken=$TOK]" ]] || why="${why:+$why; }a later script saw: $OUT"
note "3. PXE (loadTaskInfo): not in hinfo.continue or a later script's shell; reportTokenField reads it" "$why"

clean
sh_run "$(reply "$TOK")" 'continueIntoTask'
why=""
grep -q fogreporttoken "$SANDBOX/tmp/hinfo.continue" && why="hinfo.continue holds the token"
[[ $(cat "$SANDBOX/download.saw" 2>/dev/null) == $'var=\nenv=0' ]] || why="${why:+$why; }fog.download saw: $(cat "$SANDBOX/download.saw" 2>/dev/null)"
[[ $(vars) == "export fogreporttoken='$TOK'" ]] || why="${why:+$why; }fogreport.vars is '$(vars)'"
note "3b. continueIntoTask: the deploy's shell has no token; it is in fogreport.vars" "$why"

# The USB path: the block in bin/fog sources the whole reply.
USBBLOCK=$(awk '/^if \[\[ \$boottype == usb/ {on=1} on {print} on && /^fi$/ {exit}' "$REPO_BIN/fog" \
    | sed "s#/tmp/#$SANDBOX/tmp/#g")
[[ -n $USBBLOCK ]] || { echo "FAIL: no USB block in bin/fog"; exit 1; }
clean
sh_run "$(reply "$TOK")" 'boottype=usb
'"$USBBLOCK"'
echo "storage=[$storage]"
declare -p fogreporttoken 2>/dev/null
env | grep "^fogreporttoken="
echo "field=[$(reportTokenField)]"'
why=""
[[ $OUT == *"storage=[10.0.0.5:/images/]"* ]] || why="the reply was not sourced"
# Only the field line names the token: no declare line, no env line.
[[ $(grep -c fogreporttoken <<< "$OUT") -eq 1 && $OUT == *"field=[&fogreporttoken=$TOK]"* ]] || why="${why:+$why; }the shell holds the token: $(tr '\n' '|' <<< "$OUT")"
note "3c. USB: the sourced reply sets no fogreporttoken; reportTokenField reads the file" "$why"

# ---- 4. a re-fetch rotates the token -----------------------------------------
clean
printf "export fogreporttoken='%s'\n" "$TOK" > "$SANDBOX/tmp/fogreport.vars"
sh_run "$(reply "$TOK2")" 'contentRefetch; echo "field=[$(reportTokenField)]"'
note "4. contentRefetch: the next post uses the new token" "$([[ $OUT == *"field=[&fogreporttoken=$TOK2]"* ]] || echo "saw: $OUT")"

# ---- 5. reportTokenField reads only a well-formed file -----------------------
field() {
    sh_run "" 'echo "field=[$(reportTokenField)]"'
    printf '%s' "${OUT#field=}"
}
why=""
clean
printf "export fogreporttoken='%s'\n" "$TOK" > "$SANDBOX/tmp/fogreport.vars"
[[ $(field) == "[&fogreporttoken=$TOK]" ]] || why="a good file gave $(field)"
printf "export fogreporttoken='%s'" "$TOK" > "$SANDBOX/tmp/fogreport.vars"
[[ $(field) == "[&fogreporttoken=$TOK]" ]] || why="${why:+$why; }no final newline gave $(field)"
while IFS= read -r bad; do
    printf '%b' "$bad" > "$SANDBOX/tmp/fogreport.vars"
    [[ $(field) == "[]" ]] || why="${why:+$why; }'$bad' gave $(field)"
done <<EOF
export fogreporttoken='${TOK^^}'\n
export fogreporttoken='${TOK:1}'\n
export fogreporttoken='${TOK}0'\n
export fogreporttoken=''\n
export fogreporttoken='$TOK'\nexport fogreporttoken='$TOK'\n
export fogreporttoken='$TOK'\n\n
export fogreporttoken='$TOK';x\n
[[ -z \$fogreporttoken ]] && export fogreporttoken='$TOK'\n
export fogreporttoken=$TOK\n
EOF
rm -f "$SANDBOX/tmp/fogreport.vars"
printf "export fogreporttoken='%s'\n" "$TOK" > "$SANDBOX/good.vars"
ln -s "$SANDBOX/good.vars" "$SANDBOX/tmp/fogreport.vars"
[[ $(field) == "[]" ]] || why="${why:+$why; }a symlink gave $(field)"
rm -f "$SANDBOX/tmp/fogreport.vars"
[[ $(field) == "[]" ]] || why="${why:+$why; }no file gave $(field)"
# A kernel-line value is never read.
printf 'loglevel=3 web=http://fog.example/fog/ mac=%s fogreporttoken=%s\n' "$MAC" "$TOK" > "$SANDBOX/cmdline"
[[ $(field) == "[]" ]] || why="${why:+$why; }the kernel line gave $(field)"
printf 'loglevel=3 web=http://fog.example/fog/ mac=%s\n' "$MAC" > "$SANDBOX/cmdline"
note "5. reportTokenField: one line, 64 lowercase hex, no symlink, never the kernel line" "$why"

# ---- 6. fog.inventory posts the token ------------------------------------------
# The machine reads are stubbed after the library; the post goes to a callServer
# double that records it.
cp "$SANDBOX/funcs.sh" "$SANDBOX/funcs-inv.sh"
cat >> "$SANDBOX/funcs-inv.sh" <<'EOF'
getHardDisk() { :; }
doInventory() { :; }
dots() { :; }
debugPause() { :; }
resultPause() { :; }
callServer() { printf '%s %s\n' "$1" "$2" >> "$SANDBOX/inventory.calls"; serverBody="##"; return 0; }
EOF
sed -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs-inv.sh#" "$REPO_BIN/fog.inventory" > "$SANDBOX/fog.inventory"
inv() {
    rm -f "$SANDBOX/inventory.calls"
    (cd "$SANDBOX" && PATH="$SANDBOX/bin:$PATH" web="http://fog.example/fog/" mac="$MAC" bash "$SANDBOX/fog.inventory" true </dev/null >/dev/null 2>&1)
    cat "$SANDBOX/inventory.calls" 2>/dev/null
}
clean
printf "export fogreporttoken='%s'\n" "$TOK" > "$SANDBOX/tmp/fogreport.vars"
got=$(inv)
why=""
[[ $got == "http://fog.example/fog/service/inventory.php mac=$MAC&"*"&fogreporttoken=$TOK" ]] || why="with a token: '$got'"
rm -f "$SANDBOX/tmp/fogreport.vars"
got=$(inv)
[[ $got == "http://fog.example/fog/service/inventory.php mac=$MAC&"* && $got != *fogreporttoken* ]] || why="${why:+$why; }with no token: '$got'"
note "6. fog.inventory adds the token when there is one, and no field when there is none" "$why"

# ---- 7. the other five posts: driven by firmware-inventory.sh, firmware-update.sh, firmware-dbx.sh, disk-diagnostics.sh, disk-health.sh, perftest.sh, network-discovery.sh and secureboot-enrollment-report.sh.

# ---- 8. the token ends before the post-download scripts and in handleError -----
# A post-download script runs in the deploy's shell (completeTasking sources
# it), after the last report post. It must not be able to read the token.
mkdir -p "$SANDBOX/images/postdownloadscripts"
cat > "$SANDBOX/images/postdownloadscripts/fog.postdownload" <<EOF
echo "script field=[\$(reportTokenField)] file=[\$(cat "$SANDBOX/tmp/fogreport.vars" 2>/dev/null)]"
EOF
echo 'echo "imgcomplete ran"' > "$SANDBOX/imgcomplete.sh"
clean
printf "export fogreporttoken='%s'\n" "$TOK" > "$SANDBOX/tmp/fogreport.vars"
sh_run "" 'killStatusReporter() { :; }; type=down; osClass=""; completeTasking'
why=""
[[ $OUT == *"script field=[] file=[]"* ]] || why="the post-download script saw: $(grep 'script field' <<< "$OUT")"
[[ $OUT == *"imgcomplete ran"* ]] || why="${why:+$why; }the task did not complete"
note "8. a post-download script cannot read the report token" "$why"

clean
printf "export fogreporttoken='%s'\n" "$TOK" > "$SANDBOX/tmp/fogreport.vars"
sh_run "" 'reportToServer() { :; }; isdebug=""; handleError "test" >/dev/null'
note "8b. handleError removes the report token" "$([[ -e $SANDBOX/tmp/fogreport.vars ]] && echo "fogreport.vars is still there")"

# contentCleanup runs on every NFS deploy (contentFallback, from
# stageContentImage) before fog.download posts inventory and disk health. So it
# must keep the token.
clean
printf "export fogreporttoken='%s'\n" "$TOK" > "$SANDBOX/tmp/fogreport.vars"
sh_run "" 'contentFallback "test" >/dev/null; echo "field=[$(reportTokenField)]"'
note "8c. the NFS fallback (contentCleanup) keeps the token for the later posts" "$([[ $OUT == *"field=[&fogreporttoken=$TOK]"* ]] || echo "saw: $OUT")"

# ---- 9. the re-fetch after a firmware verification (fogproject#3148) -----------
# Only the token of this boot opens it, so a request that got no reply is made
# again with it. This fog.curl double takes its exit code from $ADMITRC, one
# word per call. The server gives a key once, and refuses the next ask while it
# is locked.
mkdir -p "$SANDBOX/admit"
cat > "$SANDBOX/admit/fog.curl" <<'EOF'
#!/bin/bash
env >> "$SANDBOX/admit.env"
printf '%s\n' "$*" >> "$SANDBOX/admit.argv"
out=""
while [[ $# -gt 0 ]]; do [[ $1 == -o ]] && out="$2"; shift; done
body=$(cat)
printf '%s\n' "$body" >> "$SANDBOX/hostinfo.calls"
n=$(grep -c . "$SANDBOX/hostinfo.calls")
rc=$(cut -d' ' -f"$n" <<< "$ADMITRC")
[[ $rc -eq 0 ]] && printf '%s\n' "$FAKE_HINFO" > "$out"
[[ $rc -eq 18 ]] && printf '%s\n' "$FAKE_HINFO" | head -n 1 > "$out"
exit "$rc"
EOF
chmod +x "$SANDBOX/admit/fog.curl"
admit() { # $1 = the exit codes
    clean
    rm -f "$SANDBOX"/admit.*
    printf "export fogreporttoken='%s'\n" "$TOK" > "$SANDBOX/tmp/fogreport.vars"
    export ADMITRC="$1"
    sh_run "$(reply "$TOK2")" 'PATH="$SANDBOX/admit:$PATH"
        export post=kernel firmwareContent=kernel
        asked=0
        callServer() {
            asked=$((asked + 1)); serverReason=""; serverBody="'"$KEY"'"
            [[ $asked -gt 1 ]] && serverBody="Host token is currently in use"
            return 0
        }
        fwContentAdmission=1
        contentRefetch; echo "rc=$? file=[$(cat "$SANDBOX/tmp/fogreport.vars" 2>/dev/null)]"'
    CALLS=$(grep -c . "$SANDBOX/hostinfo.calls" 2>/dev/null)
}
want="$identity&mac=$MAC&hosttoken=$KEY&taskinfo=1&content=1&firmwarecontent=1&fogreporttoken=$TOK&report=1"
admit "7 18 0"
why=""
[[ $CALLS -eq 3 && $(sort -u "$SANDBOX/hostinfo.calls") == "$want" ]] || why="$CALLS request(s): $(sort -u "$SANDBOX/hostinfo.calls")"
[[ $OUT == *"file=[export fogreporttoken='$TOK2']"* ]] || why="${why:+$why; }after the reply: $OUT"
note "9. a transport error asks again with the same token and key, and the reply replaces the token" "$why"
note "9b. the token is in no argument list and no environment" "$(grep -qs "$TOK" "$SANDBOX/admit.argv" "$SANDBOX/admit.env" && echo "it is there")"
admit "22 0"
note "9c. an HTTP error (409) is final, and the token is gone" \
    "$([[ $CALLS -eq 1 && $OUT == *"rc=1 file=[]"* ]] || echo "$CALLS request(s), $OUT")"
admit "7 7 7 7 0"
note "9d. it gives up after four tries" "$([[ $CALLS -eq 4 && $OUT == *"rc=1 "* ]] || echo "$CALLS request(s), $OUT")"

# The key request before it: the exit code of curl decides, not the wording.
keyRetry() { # $1 = curl's exit code for the first key request, $2 = its reason
    clean
    rm -f "$SANDBOX"/admit.*
    printf "export fogreporttoken='%s'\n" "$TOK" > "$SANDBOX/tmp/fogreport.vars"
    export ADMITRC="0" KEYRC="$1" KEYWHY="$2"
    sh_run "$(reply "$TOK2")" 'PATH="$SANDBOX/admit:$PATH"
        asked=0
        callServer() {
            asked=$((asked + 1)); serverReason=""; serverCurlRc=0; serverBody="'"$KEY"'"
            [[ $asked -gt 1 ]] && return 0
            serverBody=""; serverReason="$KEYWHY"; serverCurlRc="$KEYRC"
            return 1
        }
        fwContentAdmission=1
        contentRefetch; echo "asked=$asked file=[$(cat "$SANDBOX/tmp/fogreport.vars" 2>/dev/null)]"'
}
keyRetry 7 "another wording"
note "9e. a key request that curl could not finish is made again" \
    "$([[ $OUT == *"asked=2 file=[export fogreporttoken='$TOK2']"* ]] || echo "$OUT")"
keyRetry 90 "could not reach the right key"
note "9f. a key request that met the wrong TLS key is not" "$([[ $OUT == *"asked=1 "* ]] || echo "$OUT")"

# ---- 10. no token and no password in the environment of a program ---------------
# funcs.sh exports every word of the kernel line, and a local or an assignment of
# that name keeps the export. So each name that holds a credential is exported
# here first. The doubles record the environment of every program that runs.
mkdir -p "$SANDBOX/envbin"
cp "$HERE/../lib/curl-writeout.sh" "$SANDBOX/envbin/curl-writeout.sh"
cat > "$SANDBOX/envbin/fog.curl" <<'EOF'
#!/bin/bash
env >> "$SANDBOX/env.seen"
echo curl >> "$SANDBOX/env.ran"
[[ " $* " == *" @- "* ]] && cat > /dev/null
printf '%s' "$ENVREPLY"
. "$SANDBOX/envbin/curl-writeout.sh"
curl_writeout 200 "" "$@"
EOF
for prog in jq base64; do
    printf '#!/bin/bash\nenv >> "$SANDBOX/env.seen"\necho %s >> "$SANDBOX/env.ran"\nexec %q "$@"\n' "$prog" "$(command -v $prog)" > "$SANDBOX/envbin/$prog"
done
printf '#!/bin/bash\nenv >> "$SANDBOX/env.seen"\necho mokutil >> "$SANDBOX/env.ran"\nexit 1\n' > "$SANDBOX/envbin/mokutil"
chmod +x "$SANDBOX"/envbin/*
fn() { awk -v n="$1" 'index($0, n "() {") == 1 {on=1} on {print} on && /^}$/ {exit}' "$2"; }
{
    fn replaceHostCall "$REPO_BIN/fog.replacehost"
    fn sbStageMok "$REPO_LIB/secureboot-funcs.sh" | sed "s#/tmp/#$SANDBOX/tmp/#g"
} > "$SANDBOX/env-fns.sh"
for f in reportToken apiBody postApi postStatus; do fn "$f" "$REPO_BIN/fog.statusreporter"; done > "$SANDBOX/env-status.sh"
sed -e "s#/tmp/#$SANDBOX/tmp/#g" "$REPO_LIB/fwupd-funcs.sh" > "$SANDBOX/env-fwupd.sh"
cp "$SANDBOX/funcs.sh" "$SANDBOX/env-funcs.sh"
printf '%s() { :; }\n' clearScreen displayBanner dots debugPause verifyNetworkConnection determineOS sbStateField >> "$SANDBOX/env-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/env-funcs.sh#" -e "s#/proc/cmdline#$SANDBOX/cmdline#" "$REPO_BIN/fog.checkin" > "$SANDBOX/env-checkin.sh"
PW='a pass*word'
PW64=$(printf '%s' "$PW" | base64)
SEC=postinit-secret
SEC64=$(printf '%s' "$SEC" | base64)
# leak <name> <program that must run> <reply> <script>
leak() {
    clean
    rm -f "$SANDBOX"/env.*
    printf "export fogreporttoken='%s'\n" "$TOK" > "$SANDBOX/tmp/fogreport.vars"
    OUT=$(
        cd "$SANDBOX" || exit 1
        for n in data raw serverBody verification poststring body tok line val token reporttoken \
            key lastkey username password user64 pass64; do
            export "$n=kernel"
        done
        export ENVREPLY="$3" PATH="$SANDBOX/envbin:$SANDBOX/bin:$PATH"
        bash -c '
            set +u
            . "$SANDBOX/env-funcs.sh" >/dev/null 2>&1
            getMACAddresses() { echo "'"$MAC"'"; }
            web="https://fog.example/fog/"
            mac="'"$MAC"'"
            '"$4" 2>&1 < <(printf 'admin\n%s\n' "$PW")
    )
    local why="" what=""
    grep -qx "$2" "$SANDBOX/env.ran" 2>/dev/null || why="$2 did not run: $OUT"
    # ENVREPLY is the double's own, and holds the key.
    for what in "$TOK" "$KEY" "$PW" "$PW64" "$SEC" "$SEC64"; do
        grep -v '^ENVREPLY=' "$SANDBOX/env.seen" 2>/dev/null | grep -qF -- "$what" \
            && why="${why:+$why; }in $(grep -v '^ENVREPLY=' "$SANDBOX/env.seen" | grep -F -- "$what" | cut -d= -f1 | sort -u | tr '\n' ' ')"
    done
    note "10. $1: no credential in the environment" "$why"
}
leak "callServer data" curl "##" 'callServer "${web}x" "a=1$(reportTokenField)"'
leak "callServer reply" base64 "$KEY" 'callServer "${web}x" "a=1"; [[ $serverBody == "'"$KEY"'" ]] && base64 < /dev/null'
leak "fetchHostInfo" curl "$KEY" 'fetchHostInfo strict'
leak "fwStageCheckIn" curl "##@GO nofirmware" '. "$SANDBOX/env-fwupd.sh"; fwVerifyPhase=prepare; fwStageCheckIn'
leak "fog.checkin" curl "##@GO" 'export fwVerifyPhase=admit type=down web mac; bash "$SANDBOX/env-checkin.sh"'
leak "reportDiskHealth" curl "##" 'reportDiskHealth /dev/sda deploy passed'
leak "fetchFosSecrets" curl "" 'fetchFosSecrets'
leak "setFosSecrets" base64 "" 'printf "A=%s\nB=%s\n" "'"$SEC64"'" "'"$SEC64"'" > "$SANDBOX/tmp/fogsecrets.vars"; setFosSecrets'
leak "readContentUpVars, on its way to handleError" curl "" 'printf "export fogcontentuptoken='\''%s'\''\nexport fogcontentupurl='\'''\''\nexport fogcontentuppin='\'''\''\n" "'"$TOK"'" > "$SANDBOX/tmp/fogcontentup.vars"; readContentUpVars'
leak "fogLogin" base64 "#!ok" '. "'"$REPO_LIB/reg-funcs.sh"'"; fogLogin'
leak "replaceHostCall" curl "#!ok" '. "$SANDBOX/env-fns.sh"; replaceHostCall "username=x&password='"$PW64"'"'
leak "sbStageMok" mokutil "" '. "$SANDBOX/env-fns.sh"; sbStageMok /tmp/none "'"$PW"'"'
leak "fog.statusreporter" curl "" '. "$SANDBOX/env-status.sh"; reportfile="$SANDBOX/tmp/fogreport.vars"; numbers="\"percent\":1"; useapi=1; partbytes=0; postStatus "a@b"'

echo
if [[ $fails -ne 0 ]]; then
    echo "$fails check(s) failed"
    exit 1
fi
echo "all checks passed"
exit 0
