#!/bin/bash
#
# Assertion harness for the HTTPS image deploy (fos#126, fogproject ADR 0046 step 1):
# writeHostInfoOverride()/splitHostInfoReply(), readContentVars(),
# stageContentImage(), writeImage() and contentCleanup() in funcs.sh.
#
#   tests/checks/https-deploy.sh   # run all cases, non-zero on failure
#
# What has to hold:
#
#   * the four fogcontent* values go to /tmp/fogcontent.vars and never to
#     /tmp/hinfo.continue, so no script and no child process sees the token;
#   * FOS never reads the four from the environment. readContentVars() parses
#     the file as text, so no kernel-line eval trick reaches ctUrl, ctPin,
#     ctToken or ctManifest;
#   * the manifest must hash to the digest the server named; a mismatch is fatal;
#   * metadata is staged in /tmp from HTTPS and hash-checked, and partition
#     streams are streamed and hash-checked;
#   * fail closed: once the four values are set, every node failure fails the
#     task with a line that names the node. Only the server sending the four
#     empty, or a metadata file over 16 MiB, moves the deploy to NFS;
#   * a failed stream erases its target (wipefs -a) before the task fails;
#   * the token is in no argument list, no output and no file after the deploy;
#   * funcs.sh unsets the four fogcontent* names the kernel line exports, and a
#     readonly one never ends the shell;
#   * a first 401 on a staged file shares the one re-fetch with the manifest;
#   * a 503 fails the task everywhere, with no NFS read;
#   * one hostinfo.php call per boot, plus the one re-fetch: every call ends the
#     task's content token on the server.
#
# Mechanism mirrors tests/checks/debug-ssh-keys.sh: a sandbox copy of funcs.sh
# with /proc/cmdline and /tmp/ rewritten, so the real kernel argument import and
# the real functions run. fog.curl is a PATH double that plays the storage node:
# it checks the bearer token in the header file, serves the manifest and the
# files from a directory, and logs every request.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }
command -v jq >/dev/null || { echo "ERROR: jq is required" >&2; exit 2; }

export SANDBOX
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
export NODE="$SANDBOX/node"
mkdir -p "$SANDBOX/bin" "$NODE/files"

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
has() { # has <haystack> <needle> <message>
    [[ $1 == *"$2"* ]] && return 0
    echo "FAIL: $3"
    echo "      wanted to see: $2"
    echo "      in: $1"
    fails=$((fails + 1))
}
hasnt() {
    [[ $1 != *"$2"* ]] && return 0
    echo "FAIL: $3"
    echo "      did not want:  $2"
    echo "      in: $1"
    fails=$((fails + 1))
}

URL='https://10.0.0.5/fog/service/content.php'
PIN="$(printf 'A%.0s' {1..43})="
TOKEN="$(printf 'ab%.0s' {1..32})"
TOKEN2="$(printf 'cd%.0s' {1..32})"

# ---- the sandbox library ----------------------------------------------------
cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
[[ -f $REPO_LIB/ipv6-funcs.sh ]] && cp "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/ipv6-funcs.sh"
# The /tmp/ rewrite goes first: the sandbox itself lives under /tmp/, and a later
# rewrite would otherwise hit the paths the earlier ones wrote.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    -e "s#/imagesinit#$SANDBOX/imagesinit#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

# ---- fog.curl as a storage node ---------------------------------------------
cat > "$SANDBOX/bin/fog.curl" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/argv.log"
pin=""
if [[ $1 == --node-pin ]]; then
    pin="$2"
    shift 2
fi
[[ -z $pin ]] && exit 2
[[ -n $NODE_CURL_RC ]] && exit "$NODE_CURL_RC"
hdr=""; out=""; wfmt=""; fail=0; url=""; max=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -H) hdr="${2#@}"; shift ;;
        -o) out="$2"; shift ;;
        -w) wfmt="$2"; shift ;;
        --max-filesize) max="$2"; shift ;;
        -sf) fail=1 ;;
        -s) ;;
        *) url="$1" ;;
    esac
    shift
done
echo "$url" >> "$SANDBOX/requests.log"
tok=$(sed -n 's/^Authorization: Bearer //p' "$hdr" 2>/dev/null)
code=200
src=""
query="${url#*\?}"
op="${query#op=}"; op="${op%%&*}"
path="${query##*&path=}"
path=$(printf '%b' "${path//%/\\x}")
if [[ -n $NODE_FORCE_CODE ]]; then
    code="$NODE_FORCE_CODE"
elif [[ -n $NODE_FORCE_PATH && $op == file && $path == "$NODE_FORCE_PATH" && ! -e $SANDBOX/forced.mark ]]; then
    # $NODE_FORCE_PATH_CODE once, for the first request of that path only.
    : > "$SANDBOX/forced.mark"
    code="$NODE_FORCE_PATH_CODE"
elif [[ " $NODE_TOKENS " != *" $tok "* ]]; then
    code=401
else
    case $op in
        manifest) src="$NODE/manifest.json" ;;
        file) src="$NODE/files/$path" ;;
    esac
    [[ -n $src && -f $src ]] || code=404
fi
if [[ $code == 200 ]]; then
    if [[ -n $out ]]; then
        # curl --max-filesize: stop at the cap and exit 63. Like curl, 0 means
        # no limit.
        if [[ -n $max && $max -gt 0 && $(wc -c < "$src") -gt $max ]]; then
            head -c "$max" "$src" > "$out"
            echo "WROTE $(wc -c < "$out") of $(wc -c < "$src") for $url" >> "$SANDBOX/wrote.log"
            [[ -n $wfmt ]] && printf '%s' "$code"
            exit 63
        fi
        cp "$src" "$out"
        echo "WROTE $(wc -c < "$out") of $(wc -c < "$src") for $url" >> "$SANDBOX/wrote.log"
    else
        cat "$src"
    fi
elif [[ -n $out ]]; then
    # An error body of $NODE_ERROR_BODY_BYTES (default empty). Larger than
    # --max-filesize: curl writes the cap, still reports the code, and exits 63.
    if [[ -n $max && $max -gt 0 && ${NODE_ERROR_BODY_BYTES:-0} -gt $max ]]; then
        head -c "$max" /dev/zero > "$out"
        [[ -n $wfmt ]] && printf '%s' "$code"
        exit 63
    fi
    head -c "${NODE_ERROR_BODY_BYTES:-0}" /dev/zero > "$out"
fi
[[ -n $wfmt ]] && printf '%s' "$code"
[[ $fail -eq 1 && $code -ge 400 ]] && exit 22
exit 0
EOF
chmod +x "$SANDBOX/bin/fog.curl"
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/usleep"
# partclone.restore double: takes the stream on stdin, keeps what it got.
# $PARTCLONE_RC makes it fail after it read the stream (a short stream).
printf '#!/bin/bash\ncat > "$SANDBOX/restored"\nexit "${PARTCLONE_RC:-0}"\n' > "$SANDBOX/bin/partclone.restore"
# wipefs double: logs its arguments; $WIPEFS_RC makes it fail.
printf '#!/bin/bash\necho "$*" >> "$SANDBOX/wipefs.log"\nexit "${WIPEFS_RC:-0}"\n' > "$SANDBOX/bin/wipefs"
chmod +x "$SANDBOX/bin/usleep" "$SANDBOX/bin/partclone.restore" "$SANDBOX/bin/wipefs"

# ---- the node's image folder and manifest ------------------------------------
buildNode() {
    rm -rf "$NODE/files"
    mkdir -p "$NODE/files"
    printf 'partitions text\n' > "$NODE/files/d1.partitions"
    printf 'mbr bytes\n' > "$NODE/files/d1.mbr"
    printf 'a note\n' > "$NODE/files/d1.note 1.txt"
    printf 'stream part zero\n' > "$NODE/files/d1p2.img.000"
    printf 'stream part one\n' > "$NODE/files/d1p2.img.001"
    printf 'whole d1 disk\n' > "$NODE/files/d1"
    buildManifest
}
buildManifest() {
    (
        cd "$NODE/files" || exit 1
        find . -type f | sed 's#^\./##' | LC_ALL=C sort | while IFS= read -r f; do
            jq -n --arg p "$f" --arg s "$(sha256sum "$f" | cut -d' ' -f1)" --argjson z "$(wc -c < "$f")" \
                '{path: $p, size: $z, sha256: $s}'
        done | jq -s '{generation: 1, files: .}' > "$NODE/manifest.json"
    )
    MSHA=$(sha256sum "$NODE/manifest.json" | cut -d' ' -f1)
}

# One hostinfo reply, in the shape hostinfo.php prints: a statement per field,
# the value through escapeshellarg(). $1 = file. $2..$5 = url pin token digest
# (default: the good ones). A value of "-" leaves the statement out.
mkreply() {
    local out="$1" u="${2-$URL}" p="${3-$PIN}" t="${4-$TOKEN}" m="${5-$MSHA}"
    {
        printf '[[ -z $mac ]] && export mac=%s\n' "'02:00:00:00:0e:11'"
        printf '[[ -z $hostdesc ]] && export hostdesc=%s\n' "'plain'"
        [[ $u != - ]] && printf '[[ -z $fogcontenturl ]] && export fogcontenturl=%s\n' "'$u'"
        [[ $p != - ]] && printf '[[ -z $fogcontentpin ]] && export fogcontentpin=%s\n' "'$p'"
        [[ $t != - ]] && printf '[[ -z $fogcontenttoken ]] && export fogcontenttoken=%s\n' "'$t'"
        [[ $m != - ]] && printf '[[ -z $fogcontentmanifest ]] && export fogcontentmanifest=%s\n' "'$m'"
    } > "$out"
}

# The prelude every case child runs. handleError is replaced by one that records
# and exits 99, except where a case runs the real one. fetchHostInfo is a double
# that counts its calls and installs $FAKE_REFETCH as the new reply.
PRE='
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
# What bin/fog.download sets before anything else.
imagePath="/images/$img"
handleError() { echo "HANDLEERROR: $1"; exit 99; }
fetchHostInfo() {
    echo "$*" >> "$SANDBOX/fetch.calls"
    [[ -n $FAKE_REFETCH && -f $FAKE_REFETCH ]] || return 1
    cp "$FAKE_REFETCH" "$SANDBOX/tmp/hinfo.txt"
}
# What bin/fog would have run before: install the reply as loadTaskInfo does.
install_reply() {
    cp "$1" "$SANDBOX/tmp/hinfo.txt"
    writeHostInfoOverride
    rm -f "$SANDBOX/tmp/hinfo.txt"
}
'
BASECMD='loglevel=3 web=https://fog.example/fog/ mac=02:00:00:00:0e:11 img=win imgid=7 imgType=n'

# case_run <kernel command line>   (script on stdin) -> OUT, RC
case_run() {
    rm -rf "$SANDBOX/tmp"
    mkdir -p "$SANDBOX/tmp"
    rm -f "$SANDBOX/argv.log" "$SANDBOX/requests.log" "$SANDBOX/fetch.calls" "$SANDBOX/restored" "$SANDBOX/wrote.log" "$SANDBOX/wipefs.log" "$SANDBOX/forced.mark"
    printf '%s\n' "$1" > "$SANDBOX/cmdline"
    local script
    script="$(cat)"
    OUT=$(cd "$SANDBOX" && PATH="$SANDBOX/bin:$PATH" timeout 60 bash -c "$PRE"$'\n'"$script" _ 2>&1)
    RC=$?
}
reqcount() {
    [[ -f $SANDBOX/requests.log ]] || { echo 0; return; }
    grep -c "$1" "$SANDBOX/requests.log" || true
}
fetchcount() { { wc -l < "$SANDBOX/fetch.calls"; } 2>/dev/null || echo 0; }

buildNode
mkreply "$SANDBOX/reply.txt"
export NODE_TOKENS="$TOKEN"

# ---- 1. the four go to fogcontent.vars and never to hinfo.continue ------------
export TOKEN_UNDER_TEST="$TOKEN"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
echo "continue=[$(cat "$SANDBOX/tmp/hinfo.continue")]"
echo "vars_mode=$(stat -c %a "$SANDBOX/tmp/fogcontent.vars")"
echo "vars_lines=$(wc -l < "$SANDBOX/tmp/fogcontent.vars")"
echo "vars_has_token=$(grep -c "$TOKEN_UNDER_TEST" "$SANDBOX/tmp/fogcontent.vars")"
EOF
has "$OUT" "vars_mode=600" 'fogcontent.vars is 0600'
has "$OUT" "vars_lines=4" 'fogcontent.vars holds the four statements'
has "$OUT" "vars_has_token=1" 'the token is in fogcontent.vars'
hasnt "$OUT" "fogcontent" 'no fogcontent name is in hinfo.continue'
hasnt "$OUT" "$TOKEN" 'the token is not in hinfo.continue'
has "$OUT" "export hostdesc='plain'" 'the other statements still reach hinfo.continue'

# ---- 2. a statement hidden inside another value does not count ---------------
{
    printf '[[ -z $mac ]] && export mac=%s\n' "'02:00:00:00:0e:11'"
    # hostdesc holds a newline and a fake statement, inside one quoted value
    printf "[[ -z \$hostdesc ]] && export hostdesc='line one\n"
    printf "export fogcontenturl='\\\\''%s'\\\\''\n" "https://evil.example/fog/service/content.php"
    printf "export fogcontentpin='\\\\''%s'\\\\''\n" "$PIN"
    printf "export fogcontenttoken='\\\\''%s'\\\\''\n" "$TOKEN"
    printf "export fogcontentmanifest='\\\\''%s'\\\\''\n" "$MSHA"
    printf "end'\n"
} > "$SANDBOX/hidden.txt"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/hidden.txt"
echo "vars_exists=$([[ -e $SANDBOX/tmp/fogcontent.vars ]] && echo yes || echo no)"
readContentVars
echo "on=$(contentOn && echo yes || echo no) url=[$ctUrl] token=[$ctToken]"
EOF
has "$OUT" "vars_exists=no" 'a statement inside a quoted value is not written to fogcontent.vars'
has "$OUT" "on=no url=[] token=[]" 'a statement inside a quoted value gives four empty values'

# ---- 3. the happy parse, and the values are never exported ------------------
case_run "$BASECMD ctToken=x ctUrl=y" <<'EOF'
install_reply "$SANDBOX/reply.txt"
readContentVars
echo "on=$(contentOn && echo yes || echo no)"
echo "url=[$ctUrl] pin=[$ctPin] token=[$ctToken] man=[$ctManifest]"
echo "env_has=$(env | grep -c -e ctToken -e ctUrl -e ctPin -e ctManifest -e fogcontent)"
for n in ctToken ctUrl ctPin ctManifest fogcontenttoken fogcontenturl fogcontentpin fogcontentmanifest; do
    echo "child_$n=[$(bash -c "echo \"\$$n\"")]"
done
EOF
has "$OUT" "on=yes" 'a good file turns content on'
has "$OUT" "url=[$URL] pin=[$PIN] token=[$TOKEN] man=[$MSHA]" 'the four values are parsed'
has "$OUT" "env_has=0" 'no ct* or fogcontent* name is in the environment, even after ctToken=x was on the kernel line'
for n in ctToken ctUrl ctPin ctManifest fogcontenttoken fogcontenturl fogcontentpin fogcontentmanifest; do
    has "$OUT"$'\n' "child_$n=[]"$'\n' "a child process sees an empty $n"
done

# ---- 4. the shapes: what is accepted, what gives four empty values ----------
shape() { # shape <label> <expect on|off> <url> <pin> <token> <digest>
    mkreply "$SANDBOX/shape.txt" "$3" "$4" "$5" "$6"
    case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/shape.txt"
readContentVars
echo "on=$(contentOn && echo yes || echo no) url=[$ctUrl] pin=[$ctPin] token=[$ctToken] man=[$ctManifest]"
EOF
    if [[ $2 == on ]]; then
        has "$OUT" "on=yes url=[$3]" "$1"
    else
        has "$OUT" "on=no url=[] pin=[] token=[] man=[]" "$1"
    fi
}
shape 'a webroot other than fog is accepted' on 'https://node.example/mysite/service/content.php' "$PIN" "$TOKEN" "$MSHA"
shape 'a bracketed IPv6 host with a port is accepted' on 'https://[2001:db8::1]:8443/fog/service/content.php' "$PIN" "$TOKEN" "$MSHA"
shape 'a bare webroot (no directory) is accepted' on 'https://10.0.0.5/service/content.php' "$PIN" "$TOKEN" "$MSHA"
shape 'an http URL gives four empty values' off 'http://10.0.0.5/fog/service/content.php' "$PIN" "$TOKEN" "$MSHA"
shape 'a URL with another script gives four empty values' off 'https://10.0.0.5/fog/service/other.php' "$PIN" "$TOKEN" "$MSHA"
shape 'a URL with a query gives four empty values' off 'https://10.0.0.5/fog/service/content.php?x=1' "$PIN" "$TOKEN" "$MSHA"
shape 'a URL with a space gives four empty values' off 'https://10.0.0.5/fo g/service/content.php' "$PIN" "$TOKEN" "$MSHA"
shape 'a .. path component gives four empty values' off 'https://10.0.0.5/fog/../service/content.php' "$PIN" "$TOKEN" "$MSHA"
shape 'a . path component gives four empty values' off 'https://10.0.0.5/fog/./service/content.php' "$PIN" "$TOKEN" "$MSHA"
shape 'a dotted name that is not . or .. is accepted' on 'https://10.0.0.5/my.fog/.x/service/content.php' "$PIN" "$TOKEN" "$MSHA"
shape 'a short pin gives four empty values' off "$URL" "${PIN:1}" "$TOKEN" "$MSHA"
shape 'an upper-case token gives four empty values' off "$URL" "$PIN" "${TOKEN^^}" "$MSHA"
shape 'a short manifest digest gives four empty values' off "$URL" "$PIN" "$TOKEN" "${MSHA:1}"
shape 'an empty value (the server offers nothing) gives four empty values' off "$URL" "$PIN" "" "$MSHA"
shape 'a missing name gives four empty values' off "$URL" "$PIN" "$TOKEN" "-"

# a duplicate name, and a stray line in the file
{ cat "$SANDBOX/reply.txt"; printf "[[ -z \$fogcontenttoken ]] && export fogcontenttoken='%s'\n" "$TOKEN2"; } > "$SANDBOX/dup.txt"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/dup.txt"
readContentVars
echo "on=$(contentOn && echo yes || echo no) token=[$ctToken]"
EOF
has "$OUT" "on=no token=[]" 'a duplicate name gives four empty values'
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
echo "export fogcontentextra='x'" >> "$SANDBOX/tmp/fogcontent.vars"
readContentVars
echo "on=$(contentOn && echo yes || echo no) token=[$ctToken]"
EOF
has "$OUT" "on=no token=[]" 'a stray line in fogcontent.vars gives four empty values'

# a USB boot never uses the values, even from a valid file
case_run "$BASECMD boottype=usb" <<'EOF'
install_reply "$SANDBOX/reply.txt"
readContentVars
echo "on=$(contentOn && echo yes || echo no) token=[$ctToken]"
EOF
has "$OUT" "on=no token=[]" 'a USB boot uses NFS'

# ---- 5. kernel-line eval tricks have no effect -------------------------------
FORMS=(
    'fogcontenturl+=x'
    'fogcontent${x}url=x'
    'a;fogcontenturl=x'
    'fog${a:-content}url=x'
    "\$'\\146ogcontenturl'=x"
    '{fogcon,x}tenturl=x'
    'a;readonly${IFS}fogcontenturl=x'
    'a;unset()(:);fogcontenttoken=x'
    'ctToken=x'
    'a;readonly${IFS}ctUrl=x'
    'fogcontentmanifest=x'
    'ctManifest=x'
    'a;readonly${IFS}ctManifest=x'
)
for form in "${FORMS[@]}"; do
    # With the reply present: the reply's values, or NFS for a readonly ct* name.
    case_run "$BASECMD $form" <<'EOF'
install_reply "$SANDBOX/reply.txt"
readContentVars
echo "on=$(contentOn && echo yes || echo no) url=[$ctUrl] pin=[$ctPin] token=[$ctToken] man=[$ctManifest]"
EOF
    if [[ $form == *readonly*ct* ]]; then
        has "$OUT" "on=no" "kernel line '$form' with the reply present: the deploy uses NFS"
    else
        has "$OUT" "on=yes url=[$URL] pin=[$PIN] token=[$TOKEN] man=[$MSHA]" "kernel line '$form' with the reply present: the reply's values stand"
    fi
    # With hostinfo.php failing: nothing was written, so NFS.
    case_run "$BASECMD $form" <<'EOF'
readContentVars
echo "on=$(contentOn && echo yes || echo no) url=[$ctUrl] token=[$ctToken]"
EOF
    if [[ $form == *readonly*ct* ]]; then
        has "$OUT" "on=no" "kernel line '$form' with the reply failing: NFS"
    else
        has "$OUT" "on=no url=[] token=[]" "kernel line '$form' with the reply failing: NFS"
    fi
done

# ---- 6. one hostinfo.php call per boot path, with the right flags ------------
case_run "$BASECMD taskinfo=1" <<'EOF'
web=https://fog.example/fog/
fetchHostInfo() {
    echo "$*" >> "$SANDBOX/fetch.calls"
    cp "$SANDBOX/reply.txt" "$SANDBOX/tmp/hinfo.txt"
}
loadTaskInfo
EOF
check "$(fetchcount)" 1 'loadTaskInfo calls hostinfo.php once'
check "$(cat "$SANDBOX/fetch.calls")" 'strict &taskinfo=1&content=1' 'loadTaskInfo asks for content=1 with taskinfo=1'
check "$([[ -f $SANDBOX/tmp/fogcontent.vars ]] && echo yes || echo no)" yes 'loadTaskInfo leaves the values in fogcontent.vars'
check "$(grep -c fogcontent "$SANDBOX/tmp/hinfo.continue")" 0 'loadTaskInfo keeps the values out of hinfo.continue'
case_run "$BASECMD" <<'EOF'
web=https://fog.example/fog/
fetchHostInfo() {
    echo "$*" >> "$SANDBOX/fetch.calls"
    { cat "$SANDBOX/reply.txt"; printf "[[ -z \$samebootok ]] && export samebootok='1'\n"; } > "$SANDBOX/tmp/hinfo.txt"
}
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/fog.download"
chmod +x "$SANDBOX/bin/fog.download"
continueIntoTask
EOF
check "$(fetchcount)" 1 'continueIntoTask calls hostinfo.php once'
check "$(cat "$SANDBOX/fetch.calls")" 'strict &content=1' 'continueIntoTask asks for content=1'
check "$(grep -c fogcontent "$SANDBOX/tmp/hinfo.continue")" 0 'continueIntoTask keeps the values out of hinfo.continue'
rm -f "$SANDBOX/bin/fog.download"
# The USB path sources the whole reply, so it must never ask for a token.
check "$(grep -c 'content=1' "$OVERLAY/bin/fog")" 0 'the USB path in bin/fog does not send content=1'
check "$(grep -c '^    fetchHostInfo$' "$OVERLAY/bin/fog")" 1 'the USB path calls fetchHostInfo once, with no extra data'

# ---- 7. staging ---------------------------------------------------------------
export NODE_TOKENS="$TOKEN"
STAGE='
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
stageContentImage
echo "rc=$?"
echo "imagePath=[$imagePath]"
echo "on=$(contentOn && echo yes || echo no)"
'
MIR="$SANDBOX/tmp/fogcontent.img"
case_run "$BASECMD" <<<"$STAGE"
check "$RC" 0 'a good stage exits 0'
has "$OUT" "imagePath=[$MIR]" 'the deploy points at the mirror'
has "$OUT" "on=yes" 'a good stage leaves HTTPS on'
check "$(cat "$MIR/d1.partitions")" 'partitions text' 'a metadata file is copied into the mirror'
check "$(cat "$MIR/d1.mbr")" 'mbr bytes' 'd1.mbr is metadata for a non-dd image named d1'
check "$(cat "$MIR/d1.note 1.txt")" 'a note' 'a path with a space is fetched, URL-encoded'
check "$([[ -f $MIR/d1p2.img.000 && ! -s $MIR/d1p2.img.000 ]] && echo placeholder)" placeholder 'a partition stream is an empty placeholder'
check "$([[ -f $MIR/d1p2.img.001 && ! -s $MIR/d1p2.img.001 ]] && echo placeholder)" placeholder 'a second split stream is an empty placeholder'
check "$([[ -f $MIR/d1 && -s $MIR/d1 ]] && echo copy)" copy 'a file named like the image is metadata when the image is not dd'
check "$(reqcount 'op=file&imageid=7&path=d1p2')" 0 'staging never fetches a partition stream'
check "$(reqcount 'op=manifest&imageid=7')" 1 'one manifest request'
check "$(reqcount 'path=d1.note%201.txt')" 1 'the path is percent-encoded'
check "$(grep -c "$TOKEN" "$SANDBOX/argv.log")" 0 'the token is on no command line'
check "$(grep -c -e "$TOKEN" <<<"$OUT")" 0 'the token is in no output'
check "$(grep -c -- '-H @' "$SANDBOX/argv.log")" "$(wc -l < "$SANDBOX/argv.log")" 'every content request reads its header from a file'
check "$(grep -c -- "--node-pin $PIN" "$SANDBOX/argv.log")" "$(wc -l < "$SANDBOX/argv.log")" 'every content request goes through fog.curl --node-pin'
check "$(stat -c %a "$SANDBOX/tmp/fogcontent.hdr")" 600 'the header file is 0600'

# stream-name rule for a dd image: ${img}* is a stream, d1.mbr is too
case_run "$BASECMD img=d1 imgType=dd" <<<"$STAGE"
check "$([[ -f $MIR/d1 && ! -s $MIR/d1 ]] && echo placeholder)" placeholder 'dd image: ${img} is a placeholder'
check "$([[ -f $MIR/d1.mbr && ! -s $MIR/d1.mbr ]] && echo placeholder)" placeholder 'dd image: ${img}* covers d1.mbr'

# xp/vista single-file layout: the manifest lists the image's own name
case_run "$BASECMD img=d1" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=xp; mc=""
stageContentImage
echo "imagePath=[$imagePath]"
EOF
check "$([[ -f $MIR/d1 && ! -s $MIR/d1 ]] && echo placeholder)" placeholder 'xp single-file layout: ${img} is a placeholder'

# a file on NFS that is not in the manifest is never seen
mkdir -p "$SANDBOX/images/win"
printf 'only on nfs\n' > "$SANDBOX/images/win/extra.txt"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
stageContentImage >/dev/null
echo "extra=$([[ -e $imagePath/extra.txt ]] && echo seen || echo unseen)"
EOF
has "$OUT" "extra=unseen" 'a file that is on NFS but not in the manifest is never seen'

# The manifest does not hash to fogcontentmanifest. One re-fetch, shared with a
# 401, then one retry. A matching retry continues over HTTPS; a mismatch that
# survives it is fatal before any disk write.
cp "$NODE/manifest.json" "$SANDBOX/manifest.good"
mkreply "$SANDBOX/badman.txt" "$URL" "$PIN" "$TOKEN" "${MSHA:0:63}0"
export FAKE_REFETCH="$SANDBOX/reply.txt"
case_run "$BASECMD" <<'EOF2'
install_reply "$SANDBOX/badman.txt"
osClass=win7; mc=""
stageContentImage
echo "on=$(contentOn && echo yes || echo no)"
EOF2
check "$RC" 0 'a stale digest then a matching re-fetch is not an error'
check "$(fetchcount)" 1 'a manifest mismatch leads to exactly one hostinfo.php re-fetch'
check "$(cat "$SANDBOX/fetch.calls")" 'strict &taskinfo=1&content=1' 'the mismatch re-fetch keeps the node (taskinfo=1) and asks for content=1'
check "$(reqcount 'op=manifest')" 2 'a manifest mismatch leads to exactly one retry'
has "$OUT" "on=yes" 'a retry that matches the new digest continues over HTTPS'
export FAKE_REFETCH="$SANDBOX/badman.txt"
case_run "$BASECMD" <<'EOF2'
install_reply "$SANDBOX/badman.txt"
osClass=win7; mc=""
stageContentImage
echo "NOT REACHED"
EOF2
check "$RC" 99 'a mismatch that survives the re-fetch is fatal'
has "$OUT" "HANDLEERROR: The storage node 10.0.0.5 served a manifest" 'the surviving mismatch says so and names the node'
hasnt "$OUT" "NOT REACHED" 'a surviving mismatch stops before the disk'
check "$(fetchcount)" 1 'a surviving mismatch ran the re-fetch once, not twice'
check "$(reqcount 'op=manifest')" 2 'a surviving mismatch made exactly one retry'
unset FAKE_REFETCH
case_run "$BASECMD" <<'EOF2'
install_reply "$SANDBOX/badman.txt"
osClass=win7; mc=""
stageContentImage
echo "on=$(contentOn && echo yes || echo no)"
EOF2
check "$RC" 99 'a mismatch with a failed re-fetch fails the task'
has "$OUT" "HTTPS image read from storage node 10.0.0.5 failed (" 'a mismatch with a failed re-fetch says which node failed'
hasnt "$OUT" "over NFS:" 'a mismatch with a failed re-fetch does not move to NFS'
# a body one byte off the digest the server sent, and the re-fetch repeats that digest
printf ' ' >> "$NODE/manifest.json"
export FAKE_REFETCH="$SANDBOX/reply.txt"
case_run "$BASECMD" <<<"$STAGE"
check "$RC" 99 'a manifest body one byte off, still off after the re-fetch, is fatal'
# the node's manifest moved on (recapture): the re-fetch names the new digest
mkreply "$SANDBOX/reply.recaptured" "$URL" "$PIN" "$TOKEN" "$(sha256sum "$NODE/manifest.json" | cut -d' ' -f1)"
export FAKE_REFETCH="$SANDBOX/reply.recaptured"
case_run "$BASECMD" <<<"$STAGE"
has "$OUT" "on=yes" 'a recaptured manifest, named by the re-fetch, continues over HTTPS'
unset FAKE_REFETCH
cp "$SANDBOX/manifest.good" "$NODE/manifest.json"

# bad manifest paths are fatal
for bad in '../x' '/x' 'a//b' 'a/./b' ''; do
    jq --arg p "$bad" '.files += [{path: $p, size: 1, sha256: ("0" * 64)}]' "$SANDBOX/manifest.good" > "$NODE/manifest.json"
    MSHA_BAD=$(sha256sum "$NODE/manifest.json" | cut -d' ' -f1)
    mkreply "$SANDBOX/badpath.txt" "$URL" "$PIN" "$TOKEN" "$MSHA_BAD"
    case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/badpath.txt"
osClass=win7; mc=""
stageContentImage
echo "NOT REACHED"
EOF
    check "$RC" 99 "the manifest path '$bad' is fatal"
    has "$OUT" "The manifest from storage node 10.0.0.5 lists a path" "the manifest path '$bad' failure names the node"
    check "$([[ -e $SANDBOX/tmp/x || -e $SANDBOX/x ]] && echo written || echo clean)" clean "the path '$bad' wrote nothing outside the mirror"
done
cp "$SANDBOX/manifest.good" "$NODE/manifest.json"

# a control character in a path is fatal
jq '.files += [{path: "a\u0001b", size: 1, sha256: ("0" * 64)}]' "$SANDBOX/manifest.good" > "$NODE/manifest.json"
mkreply "$SANDBOX/badpath.txt" "$URL" "$PIN" "$TOKEN" "$(sha256sum "$NODE/manifest.json" | cut -d' ' -f1)"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/badpath.txt"
osClass=win7; mc=""
stageContentImage
echo "NOT REACHED"
EOF
check "$RC" 99 'a control character in a manifest path is fatal'
cp "$SANDBOX/manifest.good" "$NODE/manifest.json"

# a metadata file over 16 MiB: NFS for the whole deploy
jq '(.files[] | select(.path == "d1.mbr") | .size) = 16777217' "$SANDBOX/manifest.good" > "$NODE/manifest.json"
mkreply "$SANDBOX/big.txt" "$URL" "$PIN" "$TOKEN" "$(sha256sum "$NODE/manifest.json" | cut -d' ' -f1)"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/big.txt"
osClass=win7; mc=""
stageContentImage
echo "rc=$?"
echo "imagePath=[${imagePath-unset}]"
echo "on=$(contentOn && echo yes || echo no) mirror=$([[ -e $SANDBOX/tmp/fogcontent.img ]] && echo there || echo gone)"
EOF
has "$OUT" "over NFS" 'a metadata file over 16 MiB prints one line and falls back to NFS'
has "$OUT" "on=no mirror=gone" 'the fallback removes the mirror and empties the values'
check "$RC" 0 'the fallback is not an error'
cp "$SANDBOX/manifest.good" "$NODE/manifest.json"

# a failed staged fetch fails the task (fail closed); a staged hash mismatch is fatal
mv "$NODE/files/d1.mbr" "$SANDBOX/d1.mbr.keep"
case_run "$BASECMD" <<<"$STAGE"
check "$RC" 99 'a failed staged fetch fails the task'
has "$OUT" "HTTPS image read from storage node 10.0.0.5 failed (" 'a failed staged fetch names the node and the reason'
has "$OUT" "uncheck \"Serve images over HTTPS\"" 'a failed staged fetch says how to get back to NFS'
hasnt "$OUT" "over NFS:" 'a failed staged fetch does not move to NFS'
mv "$SANDBOX/d1.mbr.keep" "$NODE/files/d1.mbr"
printf 'tampered!\n' > "$NODE/files/d1.mbr"
case_run "$BASECMD" <<<"$STAGE"
check "$RC" 99 'a staged file whose hash differs from the manifest is fatal'
has "$OUT" "The storage node 10.0.0.5 holds d1.mbr with different content from its own manifest" 'the staged mismatch says so and names the node'
printf 'mbr bytes\n' > "$NODE/files/d1.mbr"

# a zero-size metadata file is not fetched: curl reads --max-filesize 0 as no
# limit. The node serves a large body for it, which must never be read.
printf '' > "$NODE/files/empty.cfg"
buildManifest
head -c 100000 /dev/zero > "$NODE/files/empty.cfg"
cp "$NODE/manifest.json" "$SANDBOX/manifest.zero"
mkreply "$SANDBOX/zero.txt"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/zero.txt"
osClass=win7; mc=""
stageContentImage
echo "rc=$?"
echo "on=$(contentOn && echo yes || echo no)"
EOF
check "$RC" 0 'a zero-size metadata file stages'
has "$OUT" "on=yes" 'a zero-size metadata file keeps HTTPS on'
check "$(reqcount 'path=empty.cfg')" 0 'a zero-size metadata file is not fetched'
check "$([[ -f $MIR/empty.cfg && ! -s $MIR/empty.cfg ]] && echo empty)" empty 'a zero-size metadata file is created empty in the mirror'
hasnt "$(cat "$SANDBOX/argv.log")" "--max-filesize 0 " 'no request passes --max-filesize 0'
# size 0 in the manifest, but a hash that is not the empty hash: fatal
jq '(.files[] | select(.path == "empty.cfg") | .sha256) = ("0" * 64)' "$SANDBOX/manifest.zero" > "$NODE/manifest.json"
mkreply "$SANDBOX/zero.txt" "$URL" "$PIN" "$TOKEN" "$(sha256sum "$NODE/manifest.json" | cut -d' ' -f1)"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/zero.txt"
osClass=win7; mc=""
stageContentImage
echo "NOT REACHED"
EOF
check "$RC" 99 'a zero-size file whose manifest hash is not the empty hash is fatal'
has "$OUT" "holds empty.cfg with different content" 'the zero-size hash mismatch says so'
rm -f "$NODE/files/empty.cfg"
buildManifest
cp "$NODE/manifest.json" "$SANDBOX/manifest.good"

# the manifest request failing, in each way: the task fails, one line, no NFS
fatal_case() { # <label> <reason fragment> <env assignment...>
    local label="$1" reason="$2"
    shift 2
    case_run "$BASECMD" <<<"$(printf 'export %s\n' "$@")$STAGE"
    check "$RC" 99 "$label: the task fails"
    has "$OUT" "HANDLEERROR: * HTTPS image read from storage node 10.0.0.5 failed ($reason" "$label: the line names the node and the reason"
    has "$OUT" "uncheck \"Serve images over HTTPS\" on it to deploy over NFS." "$label: the line says how to get back to NFS"
    hasnt "$OUT" "over NFS:" "$label: nothing moves to NFS"
    hasnt "$OUT" "rc=0" "$label: the stage does not return"
}
fatal_case 'HTTP 403' 'the manifest request answered HTTP 403' NODE_FORCE_CODE=403
fatal_case 'HTTP 404' 'the manifest request answered HTTP 404' NODE_FORCE_CODE=404
fatal_case 'HTTP 503' 'the manifest request answered HTTP 503' NODE_FORCE_CODE=503
fatal_case 'HTTP 500' 'the manifest request answered HTTP 500' NODE_FORCE_CODE=500
fatal_case 'a curl error' 'the manifest request failed (curl exit 7)' NODE_CURL_RC=7
fatal_case 'a pin mismatch (curl 90)' "the node's TLS key does not match the pin the server sent (curl exit 90)" NODE_CURL_RC=90
# a body that hashes right but does not parse
printf 'not json at all' > "$NODE/manifest.json"
mkreply "$SANDBOX/junk.txt" "$URL" "$PIN" "$TOKEN" "$(sha256sum "$NODE/manifest.json" | cut -d' ' -f1)"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/junk.txt"
osClass=win7; mc=""
stageContentImage
echo "on=$(contentOn && echo yes || echo no)"
EOF
check "$RC" 99 'a manifest that does not parse fails the task'
has "$OUT" "the manifest did not parse" 'an unparseable manifest says so'
cp "$SANDBOX/manifest.good" "$NODE/manifest.json"
# the manifest fetch is capped at 16 MiB: a node cannot fill /tmp with it
head -c 17000000 /dev/zero | tr '\0' ' ' > "$NODE/manifest.json"
mkreply "$SANDBOX/hugeman.txt" "$URL" "$PIN" "$TOKEN" "$MSHA"
case_run "$BASECMD" <<<"$(printf 'install_reply "$SANDBOX/hugeman.txt"\nosClass=win7; mc=""\nstageContentImage\n')"
check "$RC" 99 'a manifest over 16 MiB fails the task'
has "$OUT" "curl exit 63" 'the oversize manifest is a failed fetch'
has "$(cat "$SANDBOX/argv.log")" "--max-filesize 16777216" 'the manifest fetch passes --max-filesize 16 MiB'
check "$(sed -n 's/^WROTE \([0-9]*\) of.*/\1/p' "$SANDBOX/wrote.log" | head -1)" 16777216 'the oversize manifest wrote no more than the cap'
cp "$SANDBOX/manifest.good" "$NODE/manifest.json"
# any of the four empty, or multicast
for i in 2 3 4 5; do
    args=("$URL" "$PIN" "$TOKEN" "$MSHA")
    args[$((i - 2))]=""
    mkreply "$SANDBOX/empty.txt" "${args[@]}"
    case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/empty.txt"
osClass=win7; mc=""
stageContentImage
echo "on=$(contentOn && echo yes || echo no)"
EOF
    has "$OUT" "over NFS" "with value $i of the four empty: NFS, with one line"
    check "$(reqcount .)" 0 "with value $i of the four empty: no request is made"
done
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=yes
stageContentImage
echo "on=$(contentOn && echo yes || echo no)"
EOF
has "$OUT" "on=no" 'multicast keeps NFS'

# ---- 8. a 401 on the manifest: one re-fetch, one retry ------------------------
export NODE_TOKENS="$TOKEN2"
mkreply "$SANDBOX/reply2.txt" "$URL" "$PIN" "$TOKEN2" "$MSHA"
export FAKE_REFETCH="$SANDBOX/reply2.txt"
export TOKEN2_UNDER_TEST="$TOKEN2"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
printf 'export mode=\n' >> "$SANDBOX/tmp/hinfo.continue"
before=$(sha256sum "$SANDBOX/tmp/hinfo.continue")
osClass=win7; mc=""
stageContentImage
echo "on=$(contentOn && echo yes || echo no) token_is_new=$([[ $ctToken == "$TOKEN2_UNDER_TEST" ]] && echo yes || echo no)"
echo "continue_same=$([[ $before == "$(sha256sum "$SANDBOX/tmp/hinfo.continue")" ]] && echo yes || echo no)"
echo "hinfo_txt=$([[ -e $SANDBOX/tmp/hinfo.txt ]] && echo left || echo gone)"
EOF
check "$(fetchcount)" 1 'a 401 leads to exactly one more hostinfo.php call'
check "$(cat "$SANDBOX/fetch.calls")" 'strict &taskinfo=1&content=1' 'the re-fetch keeps the node (taskinfo=1) and asks for content=1'
check "$(reqcount 'op=manifest')" 2 'a 401 leads to exactly one retry'
has "$OUT" "on=yes token_is_new=yes" 'the retry uses the new token and succeeds'
has "$OUT" "continue_same=yes" 'hinfo.continue is unchanged by the re-fetch'
has "$OUT" "hinfo_txt=gone" 'hinfo.txt (it holds hostadpass) is removed after the re-fetch'
# a second 401 fails the task (fail closed)
export NODE_TOKENS="nobody"
case_run "$BASECMD" <<<"$STAGE"
check "$(fetchcount)" 1 'a second 401: still one re-fetch'
check "$(reqcount 'op=manifest')" 2 'a second 401: one retry'
check "$RC" 99 'a second 401 fails the task'
has "$OUT" "the node refused the new token (HTTP 401)" 'a second 401 says so'
hasnt "$OUT" "over NFS:" 'a second 401 does not move to NFS'
# the re-fetch fails or sends nothing
unset FAKE_REFETCH
case_run "$BASECMD" <<<"$STAGE"
check "$RC" 99 'a failed re-fetch fails the task'
has "$OUT" "HTTPS image read from storage node 10.0.0.5 failed (" 'a failed re-fetch names the node'
hasnt "$OUT" "over NFS:" 'a failed re-fetch does not move to NFS'
check "$(reqcount 'op=manifest')" 1 'a failed re-fetch makes no retry'
mkreply "$SANDBOX/reply3.txt" "" "" "" ""
export FAKE_REFETCH="$SANDBOX/reply3.txt"
case_run "$BASECMD" <<<"$STAGE"
check "$RC" 0 'a re-fetch with the four values empty is not an error'
has "$OUT" "Reading the image over NFS: the server now offers no HTTPS content" 'a re-fetch that offers nothing (four empty values) deploys over NFS'
check "$(reqcount 'op=manifest')" 1 'a re-fetch with four empty values makes no retry'
# Fail closed: only four empty values mean NFS. Values that are set but do not
# match the grammar, or only some of them empty, fail the task.
for refetch in "bad url|http://10.0.0.5/fog/service/content.php|$PIN|$TOKEN2|$MSHA" \
               "bad token|$URL|$PIN|${TOKEN2^^}|$MSHA" \
               "token empty|$URL|$PIN||$MSHA"; do
    IFS='|' read -r label ru rp rt rd <<<"$refetch"
    mkreply "$SANDBOX/reply4.txt" "$ru" "$rp" "$rt" "$rd"
    export FAKE_REFETCH="$SANDBOX/reply4.txt"
    case_run "$BASECMD" <<<"$STAGE"
    check "$RC" 99 "a re-fetch with $label fails the task"
    has "$OUT" "HTTPS image read from storage node 10.0.0.5 failed (the node refused the token, and the server's new values are not valid)" "a re-fetch with $label names the node and the reason"
    hasnt "$OUT" "Reading the image over NFS" "a re-fetch with $label does not move to NFS"
    check "$(reqcount 'op=manifest')" 1 "a re-fetch with $label makes no retry"
done
unset FAKE_REFETCH
export NODE_TOKENS="$TOKEN"

# ---- 9. streaming through writeImage ------------------------------------------
WRITE='
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
stageContentImage >/dev/null
imgFormat=3; imgLegacy=""
writeImage "$imagePath/d1p2.img*" /dev/fogtest2 ""
echo "written rc=$?"
'
case_run "$BASECMD" <<<"$WRITE"
check "$RC" 0 'writeImage over HTTPS completes'
check "$([[ -e $SANDBOX/wipefs.log ]] && echo called || echo never)" never 'a good stream never runs wipefs'
check "$(cat "$SANDBOX/restored" 2>/dev/null)" "$(printf 'stream part zero\nstream part one')" 'the split files reach partclone as one stream, in glob order'
check "$(reqcount 'op=file&imageid=7&path=d1p2.img.00')" 2 'one op=file request per partition file'
check "$(grep -c -e "$TOKEN" "$SANDBOX/argv.log")" 0 'the token is on no command line during the stream'
check "$(grep -c -- '-sf' "$SANDBOX/argv.log")" 2 'a stream request fails on any non-200 (-f)'
check "$(ls "$SANDBOX/tmp"/fogcontent.sum.* 2>/dev/null | wc -l)" 0 'the hash files are removed after a good stream'

# one wrong byte in the stream
mkdir -p "$SANDBOX/orig"
cp "$NODE/files/d1p2.img.001" "$SANDBOX/orig/"
printf 'stream part onE\n' > "$NODE/files/d1p2.img.001"
case_run "$BASECMD" <<<"$WRITE"
check "$RC" 99 'a stream with one wrong byte fails the task'
has "$OUT" "The image data for d1p2.img.001 from storage node 10.0.0.5 differs from the manifest" 'the wrong byte is named a manifest mismatch, with the node'
check "$(cat "$SANDBOX/wipefs.log" 2>/dev/null)" '-a /dev/fogtest2' 'a hash mismatch runs wipefs -a on the target, once'
has "$OUT" "/dev/fogtest2 was erased (wipefs -a)" 'the mismatch line says the target was erased'
# the erase itself fails: the line says so
case_run "$BASECMD" <<<"export WIPEFS_RC=1$WRITE"
check "$RC" 99 'a mismatch with a failed erase fails the task'
has "$OUT" "erasing /dev/fogtest2 (wipefs -a) failed" 'a failed erase is named in the line'
cp "$SANDBOX/orig/d1p2.img.001" "$NODE/files/d1p2.img.001"
# a stream the node cannot serve (404 after staging)
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
stageContentImage >/dev/null
rm -f "$NODE/files/d1p2.img.001"
imgFormat=3; imgLegacy=""
writeImage "$imagePath/d1p2.img*" /dev/fogtest2 ""
echo "NOT REACHED"
EOF
printf 'stream part one\n' > "$NODE/files/d1p2.img.001"
check "$RC" 99 'a stream that fails mid-way fails the task'
hasnt "$OUT" "NOT REACHED" 'a failed stream does not fall back to NFS'
has "$OUT" "The image transfer over HTTPS from storage node 10.0.0.5 failed (exit 1)" 'a transfer failure names the node'
check "$(cat "$SANDBOX/wipefs.log" 2>/dev/null)" '-a /dev/fogtest2' 'a transfer failure runs wipefs -a on the target, once'
has "$OUT" "/dev/fogtest2 was erased (wipefs -a)" 'the transfer failure line says the target was erased'
# a short stream that ends the restore: partclone fails after part of it
case_run "$BASECMD" <<<"export PARTCLONE_RC=1$WRITE"
check "$RC" 99 'a restore that fails over HTTPS fails the task'
check "$(cat "$SANDBOX/wipefs.log" 2>/dev/null)" '-a /dev/fogtest2' 'a restore that fails over HTTPS runs wipefs -a on the target'
has "$OUT" "Image failed to restore over HTTPS from storage node 10.0.0.5" 'the restore failure names the node'
# a glob that matches no placeholder
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
stageContentImage >/dev/null
imgFormat=3; imgLegacy=""
writeImage "$imagePath/d9p9.img*" /dev/null ""
EOF
check "$RC" 99 'a glob with no staged match fails the task'

# NFS mode is unchanged: cat of the real file
mkdir -p "$SANDBOX/images/win"
printf 'nfs bytes\n' > "$SANDBOX/images/win/d1p2.img"
case_run "$BASECMD" <<'EOF'
imgFormat=3; imgLegacy=""
writeImage "$SANDBOX/images/win/d1p2.img" /dev/null ""
echo "rc=$?"
EOF
check "$(cat "$SANDBOX/restored" 2>/dev/null)" 'nfs bytes' 'with HTTPS off, writeImage still reads the file over NFS'
check "$(reqcount .)" 0 'with HTTPS off, no content request is made'
# an NFS restore that fails is unchanged: no erase
case_run "$BASECMD" <<'EOF'
export PARTCLONE_RC=1
imgFormat=3; imgLegacy=""
writeImage "$SANDBOX/images/win/d1p2.img" /dev/fogtest2 ""
EOF
check "$RC" 99 'an NFS restore that fails still fails the task'
check "$([[ -e $SANDBOX/wipefs.log ]] && echo called || echo never)" never 'an NFS restore that fails never runs wipefs'

# ---- 10. clean-up before the post-download scripts ----------------------------
cat > "$SANDBOX/postdownload.sh" <<'EOF'
echo "POST imagePath=[$imagePath]"
echo "POST env=[$(env | grep -c -e ctToken -e ctUrl -e ctPin -e ctManifest -e fogcontent)]"
echo "POST vars=[$(declare -p | grep -c -e ctToken -e ctUrl -e ctPin -e ctManifest)]"
echo "POST files=[$(ls "$SANDBOX/tmp"/fogcontent.* 2>/dev/null | wc -l)]"
EOF
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
stageContentImage >/dev/null
imgFormat=3; imgLegacy=""
writeImage "$imagePath/d1p2.img*" /dev/null "" >/dev/null
echo "before imagePath=[$imagePath]"
contentCleanup
. "$SANDBOX/postdownload.sh"
EOF
has "$OUT" "before imagePath=[$MIR]" 'the deploy ran against the mirror'
has "$OUT" "POST imagePath=[/images/win]" 'imagePath is back to its NFS form for the post-download scripts'
has "$OUT" "POST env=[0]" 'a post-download script sees no ct* and no fogcontent* name in env'
has "$OUT" "POST vars=[0]" 'a post-download script sees no ct* variable in set'
has "$OUT" "POST files=[0]" '/tmp/fogcontent.* is gone before the post-download scripts'
# the cleanup holds when a kernel argument defined a function named unset
case_run "$BASECMD a;unset()(:);fogcontenttoken=x" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
stageContentImage >/dev/null
contentCleanup
. "$SANDBOX/postdownload.sh"
EOF
has "$OUT" "POST vars=[0]" 'a kernel-defined unset() does not keep the token alive'
# the real handleError cleans up too
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
stageContentImage >/dev/null
unset -f handleError
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
reportToServer() { :; }
handleError "boom"
EOF
check "$RC" 1 'the real handleError exits 1'
has "$OUT" "boom" 'the real handleError reports'
hasnt "$OUT" "$TOKEN" 'the handleError report does not carry the token'
check "$(ls "$SANDBOX/tmp"/fogcontent.* 2>/dev/null | wc -l)" 0 'handleError removes /tmp/fogcontent.* before it reports'

# ---- 10b. a name with an attribute from outside turns HTTPS off ----------------
export T_URL="$URL" T_PIN="$PIN" T_MAN="$MSHA"
printf 'nfs bytes\n' > "$SANDBOX/images/win/d1p2.img"
# all four readonly, with plausible values: NFS, no request, writeImage reads NFS
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
readonly ctUrl="$T_URL" ctPin="$T_PIN" ctToken="$TOKEN_UNDER_TEST" ctManifest="$T_MAN"
osClass=win7; mc=""
stageContentImage
echo "on=$(contentOn && echo yes || echo no)"
imgFormat=3; imgLegacy=""
writeImage "$SANDBOX/images/win/d1p2.img" /dev/null ""
echo "restored=[$(cat "$SANDBOX/restored")]"
EOF
has "$OUT" "over NFS" 'four readonly ct* names with plausible values: the deploy uses NFS'
has "$OUT" "on=no" 'four readonly ct* names: contentOn is false'
has "$OUT" "restored=[nfs bytes]" 'four readonly ct* names: writeImage reads the file over NFS'
check "$(reqcount .)" 0 'four readonly ct* names: no content request is made'
# a readonly BASH_REMATCH must not make every name look plain: the attribute
# check reads no regex capture
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
readonly -a BASH_REMATCH=(x --)
readonly ctUrl="$T_URL" ctPin="$T_PIN" ctToken="$TOKEN_UNDER_TEST" ctManifest="$T_MAN"
osClass=win7; mc=""
stageContentImage
echo "on=$(contentOn && echo yes || echo no)"
EOF
has "$OUT" "over NFS" 'readonly BASH_REMATCH and four readonly ct* names: the deploy uses NFS'
has "$OUT" "on=no" 'readonly BASH_REMATCH and four readonly ct* names: contentOn is false'
check "$(reqcount .)" 0 'readonly BASH_REMATCH and four readonly ct* names: no content request is made'
# a nameref must not send an assignment to another variable
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
declare -n ctToken=img
osClass=win7; mc=""
readContentVars
echo "read_rc=$?"
echo "on=$(contentOn && echo yes || echo no) img=[$img]"
stageContentImage
echo "img_after=[$img]"
EOF
has "$OUT" "read_rc=1" 'a nameref ctToken makes readContentVars fail'
has "$OUT" "on=no img=[win]" 'a nameref ctToken is refused and img is not overwritten'
has "$OUT" "img_after=[win]" 'a nameref ctToken: the stage leaves img alone'
check "$(reqcount .)" 0 'a nameref ctToken: no content request is made'
# an integer attribute
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
declare -i ctPin
osClass=win7; mc=""
readContentVars
echo "read_rc=$?"
echo "on=$(contentOn && echo yes || echo no)"
stageContentImage
EOF
has "$OUT" "read_rc=1" 'an integer ctPin makes readContentVars fail'
has "$OUT" "on=no" 'an integer ctPin turns HTTPS off'
check "$(reqcount .)" 0 'an integer ctPin: no content request is made'
# an exported name left over after the values are set turns contentOn off
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
readContentVars
export ctToken
echo "on=$(contentOn && echo yes || echo no)"
EOF
has "$OUT" "on=no" 'an exported ctToken turns contentOn off'
# a nameref is unset, not its target
case_run "$BASECMD" <<'EOF'
declare -n ctToken=img
contentCleanup
echo "img=[$img]"
EOF
has "$OUT" "img=[win]" 'contentCleanup unsets a nameref, not the variable it points at'
# A kernel argument can define a function named for a builtin (declare,
# builtin), export it to child processes, or alias a builtin. Any of them would
# turn the assignments and the attribute checks into no-ops and keep the ct*
# values the kernel line set. funcs.sh removes them right after the kernel-line
# eval. With the reply failing, the four kernel values must not turn HTTPS on.
KCT="ctUrl=https://evil.example/x/service/content.php ctPin=$PIN ctToken=$TOKEN ctManifest=$MSHA"
SHADOWS=(
    'a;declare()(:);b=1'
    'a;builtin()(:);b=1'
    # a builtin() that calls every name plain, with four readonly ct* names
    'a;builtin()(echo${IFS}declare${IFS}--);readonly${IFS}ctUrl${IFS}ctPin${IFS}ctToken${IFS}ctManifest;b=1'
    # a shadow that answers -p as a plain global, so the attribute check passes
    'a;declare()(echo${IFS}declare${IFS}--);b=1'
    'a;declare()(:);export${IFS}-f${IFS}declare;b=1'
    'a;shopt${IFS}-s${IFS}expand_aliases;alias${IFS}declare=:;b=1'
    # an alias to a function that answers -p as a plain global
    'a;shopt${IFS}-s${IFS}expand_aliases;f()(echo${IFS}declare${IFS}--);alias${IFS}declare=f;b=1'
)
for form in "${SHADOWS[@]}"; do
    case_run "$BASECMD $KCT $form" <<'EOF'
osClass=win7; mc=""
stageContentImage
echo "on=$(contentOn && echo yes || echo no)"
imgFormat=3; imgLegacy=""
writeImage "$SANDBOX/images/win/d1p2.img" /dev/null ""
echo "restored=[$(cat "$SANDBOX/restored")]"
echo "child=[$(bash -c 'type -t declare')]"
EOF
    has "$OUT" "over NFS" "kernel line '$form' with four ct* values and the reply failing: the deploy uses NFS"
    has "$OUT" "on=no" "kernel line '$form': contentOn is false"
    has "$OUT" "restored=[nfs bytes]" "kernel line '$form': writeImage reads the file over NFS"
    check "$(reqcount .)" 0 "kernel line '$form': no content request is made"
    has "$OUT" "child=[builtin]" "kernel line '$form': a child process runs the declare builtin"
done
# When the guard cannot enter POSIX mode (a readonly POSIXLY_CORRECT), or cannot
# leave it, HTTPS stays off even with a good reply, and sourcing funcs.sh does
# not end the shell.
for form in 'a;readonly${IFS}POSIXLY_CORRECT;b=1' 'a;readonly${IFS}POSIXLY_CORRECT=y;b=1'; do
    case_run "$BASECMD $form" <<'EOF'
install_reply "$SANDBOX/reply.txt"
readContentVars
echo "on=$(contentOn && echo yes || echo no)"
EOF
    has "$OUT" "on=no" "kernel line '$form' with the reply present: the deploy uses NFS"
done
# The guard removes every alias, so an alias on the kernel line does not turn
# a good reply off.
case_run "$BASECMD a;alias\${IFS}x=y;b=1" <<'EOF'
install_reply "$SANDBOX/reply.txt"
readContentVars
echo "on=$(contentOn && echo yes || echo no)"
EOF
has "$OUT" "on=yes" 'an alias on the kernel line is removed: the reply turns HTTPS on'
# The guard turns every builtin back on, so a builtin turned off on the kernel
# line does not stop a good reply either.
case_run "$BASECMD a;enable\${IFS}-n\${IFS}declare;b=1" <<'EOF'
install_reply "$SANDBOX/reply.txt"
readContentVars
echo "on=$(contentOn && echo yes || echo no)"
EOF
has "$OUT" "on=yes" 'a builtin turned off on the kernel line is turned back on: the reply turns HTTPS on'
# The guard's builtin list names every builtin of the bash that runs the tests.
case_run "$BASECMD" <<'EOF'
missing=""
for b in $(enable -a | awk '{print $NF}'); do
    [[ " $(declare -f fogBuiltinNames | tr -s ' \\\n' ' ') " == *" $b "* ]] || missing+=" $b"
done
echo "missing=[$missing]"
EOF
has "$OUT" "missing=[]" 'fogBuiltinNames names every bash builtin'
# contentShellSafe() fails closed: with a good reply, a shadow the guard cannot
# remove keeps HTTPS off and makes no content request.
FAILARMS=(
    # a readonly function cannot be unset. It answers -p as a plain global, so
    # only the unset -f check stops the four ct* values on the kernel line.
    "$KCT"' a;declare()(echo${IFS}declare${IFS}--);readonly${IFS}-f${IFS}declare;b=1'
    # enable turned off cannot turn itself back on
    'a;enable${IFS}-n${IFS}enable;b=1'
)
for form in "${FAILARMS[@]}"; do
    case_run "$BASECMD $form" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
stageContentImage
echo "on=$(contentOn && echo yes || echo no)"
EOF
    has "$OUT" "on=no" "kernel line '$form' with the reply present: contentOn is false"
    check "$(reqcount .)" 0 "kernel line '$form' with the reply present: no content request is made"
done
# unalias runs before fogBuiltinNames is defined, so an alias on it cannot
# rewrite the guard's calls: the alias is gone, the declare() shadow is removed,
# and a good reply turns HTTPS on.
case_run "$BASECMD a;alias\${IFS}fogBuiltinNames=:;declare()(:);b=1" <<'EOF'
install_reply "$SANDBOX/reply.txt"
readContentVars
echo "alias=[$(alias)] declare=[$(type -t declare)]"
echo "on=$(contentOn && echo yes || echo no)"
EOF
has "$OUT" "alias=[] declare=[builtin]" 'an alias on fogBuiltinNames is removed before the guard calls it'
has "$OUT" "on=yes" 'an alias on fogBuiltinNames: the reply turns HTTPS on'
# Entering and leaving POSIX mode changes shopt options (inherit_errexit stays
# on in bash 5.2 and later). The guard puts each one back, so sourcing funcs.sh
# leaves every shopt option but expand_aliases as it found it. Run from the
# default options, and from the other value of the three options the second
# setup flips (shift_verbose, sourcepath, interactive_comments).
printf '%s\n' "$BASECMD" > "$SANDBOX/cmdline"
for setup in ':' 'shopt -s shift_verbose; shopt -u sourcepath interactive_comments'; do
    OUT=$(cd "$SANDBOX" && bash -c "$setup"'
before=$(shopt -p | grep -v expand_aliases)
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
after=$(shopt -p | grep -v expand_aliases)
diff <(echo "$before") <(echo "$after") && echo same' 2>&1)
    check "$OUT" same "sourcing funcs.sh after '$setup' leaves the shopt options as they were"
done

# ---- 10c. fail closed: local staging failures fail the task --------------------
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
mkdir() { return 1; }
stageContentImage
echo "NOT REACHED"
EOF
check "$RC" 99 'a mirror that cannot be created fails the task'
has "$OUT" "HTTPS image read from storage node 10.0.0.5 failed (could not create" 'the mirror failure names the node'
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
n=0
mkdir() { n=$((n + 1)); [[ $n -eq 1 ]] && { command mkdir "$@"; return; }; return 1; }
stageContentImage
echo "NOT REACHED"
EOF
check "$RC" 99 'a path that cannot be staged fails the task'
has "$OUT" "HTTPS image read from storage node 10.0.0.5 failed (could not stage" 'the stage failure names the node'
# the node name is the URL host, with the port, and a bracketed IPv6 host keeps its brackets
mkreply "$SANDBOX/v6.txt" 'https://[2001:db8::1]:8443/fog/service/content.php' "$PIN" "$TOKEN" "$MSHA"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/v6.txt"
osClass=win7; mc=""
export NODE_CURL_RC=7
stageContentImage
EOF
has "$OUT" "storage node [2001:db8::1]:8443 failed" 'the failure line names the URL host and port'

# ---- 10d. the staged fetch is bounded by the manifest size --------------------
size_mbr=$(wc -c < "$NODE/files/d1.mbr")
head -c $((size_mbr + 5000)) /dev/zero > "$NODE/files/d1.mbr"
case_run "$BASECMD" <<<"$STAGE"
check "$RC" 99 'a node that sends more bytes than the manifest size fails the task'
has "$OUT" "curl exit 63" 'the oversize staged file is a failed fetch'
has "$(cat "$SANDBOX/argv.log")" "--max-filesize $size_mbr " 'the staged fetch passes --max-filesize <manifest size>'
check "$(grep 'd1.mbr' "$SANDBOX/wrote.log" | sed -n 's/^WROTE \([0-9]*\) of.*/\1/p')" "$size_mbr" 'the oversize file is cut at the manifest size'
printf 'mbr bytes\n' > "$NODE/files/d1.mbr"

# ---- 10e. a writer that no reader opens cannot hang the task ------------------
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
stageContentImage >/dev/null
imgFormat=9; imgLegacy=""
writeImage "$imagePath/d1p2.img*" /dev/null ""
echo "NOT REACHED"
EOF
check "$RC" 99 'an image format no reader handles fails the task, it does not hang'
has "$OUT" "Unknown image format 9" 'the unknown format is named'

# ---- 11. where the calls sit in fog.download ----------------------------------
DL="$OVERLAY/bin/fog.download"
stage=$(grep -n '^stageContentImage$' "$DL" | cut -d: -f1)
hdd=$(grep -n '^findHDDInfo$' "$DL" | cut -d: -f1)
clean=$(grep -n '^contentCleanup$' "$DL" | cut -d: -f1)
done_=$(grep -n '^completeTasking$' "$DL" | cut -d: -f1)
check "$([[ -n $stage && -n $hdd && $stage -lt $hdd ]] && echo before)" before 'the manifest request comes before findHDDInfo'
check "$([[ -n $clean && -n $done_ && $clean -lt $done_ ]] && echo before)" before 'the clean-up comes before completeTasking'
# FOS never reads the four from the environment: no other reference to the names
refs=$(grep -n 'fogcontent\(url\|pin\|token\|manifest\)' "$REPO_LIB/funcs.sh" | grep -v '^[0-9]*:[[:space:]]*#' | grep -v -e 'fogcontent\.' )
check "$(grep -c '\$fogcontent\(url\|pin\|token\|manifest\)\|\${fogcontent' <<<"$refs")" 0 'no code reads a fogcontent* shell variable'

# ---- 12. fog.download mounts NFS only for what still needs it (fogproject#2498) --
# The real bin/fog.download runs from a sandbox copy. The fog.curl double above
# is the node. The NFS mount, the restore and the post-download script are
# doubles that write one line each to events.log, so the order is visible.
DLS="$SANDBOX/dl"
mkdir -p "$DLS"
# funcs.sh is the section 1 sandbox copy with /images/ rewritten too, so
# completeTasking() finds the sandbox postdownloadscripts. fog.imgcomplete is
# rewritten so completeTasking() sources its double.
sed -e "s#/images/#$SANDBOX/images/#g" \
    -e "s#\. /bin/fog\.imgcomplete#. $SANDBOX/bin/fog.imgcomplete#g" \
    "$SANDBOX/funcs.sh" > "$DLS/funcs.sh"
# fog.download: /tmp/ first (the sandbox lives under /tmp/), then /images/ and
# a bare /images (the HTTPS share mount), funcs.sh and every
# ". /bin/fog.<name>". The stubs go in right before findHDDInfo, after
# preparePartitions() and putDataBack() are defined.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#/images\([/ ]\)#$SANDBOX/images\1#g" \
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $DLS/funcs.sh#" \
    -e "s#\. /bin/fog\.#. $SANDBOX/bin/fog.#g" \
    -e "s#^findHDDInfo\$#. $SANDBOX/stubs.sh\n&#" \
    "$OVERLAY/bin/fog.download" > "$DLS/fog.download"
cp "$OVERLAY/bin/fog.checkimgvar" "$SANDBOX/bin/fog.checkimgvar"
# fog.mount: MOUNT, then the share's .mntcheck and a fog.postdownload that
# records imagePath and whether ctToken is set. $MOUNT_FAIL fails it the way
# fog.mount fails; $MOUNT_NO_MNTCHECK mounts but writes no .mntcheck.
cat > "$SANDBOX/bin/fog.mount" <<'EOF'
echo "MOUNT" >> "$SANDBOX/events.log"
[[ -n $MOUNT_FAIL ]] && handleError "Could not mount images folder ($0)\n   Args Passed: $*\n    Reason: double"
mkdir -p "$SANDBOX/images/postdownloadscripts"
[[ -z $MOUNT_NO_MNTCHECK ]] && : > "$SANDBOX/images/.mntcheck"
printf '%s\n' 'echo "POSTDOWNLOAD imagePath=[$imagePath] token=[${ctToken+set}]" >> "$SANDBOX/events.log"' > "$SANDBOX/images/postdownloadscripts/fog.postdownload"
EOF
printf 'echo "CHECKMOUNT" >> "$SANDBOX/events.log"\n' > "$SANDBOX/bin/fog.checkmount"
# mount and umount doubles (fogproject#2545). Each call goes to mount.log and
# writes one event. An NFS mount copies $SANDBOX/share (the node's export) into
# the target; $NFS_MOUNT_FAIL fails it, and with $NFS_RO_STRICT a ro mount
# leaves the target read-only, as a read-only NFS mount is. A bind mount
# writes a BIND event, so an exact sequence shows any bind; it resolves a
# symlink target as the kernel does and replaces what the target shows with
# the source.
cat > "$SANDBOX/bin/mount" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/mount.log"
t=""; o=""; args=()
while [[ $# -gt 0 ]]; do
    case $1 in
        -t) t="$2"; shift ;;
        -o) o="$2"; shift ;;
        *) args+=("$1") ;;
    esac
    shift
done
src="${args[0]}"; dst="${args[1]}"
if [[ $o == bind ]]; then
    echo "BIND ${dst#"$SANDBOX"/}" >> "$SANDBOX/events.log"
    real=$(readlink -f "$dst")
    [[ -d $real && -d $src ]] || { echo "mount: $dst: mount point does not exist." >&2; exit 32; }
    rm -rf "$real"
    cp -a "$src" "$real"
    exit 0
fi
echo "NFSMOUNT -t $t $o ${dst#"$SANDBOX"/}" >> "$SANDBOX/events.log"
[[ -n $NFS_MOUNT_FAIL ]] && { echo "mount: mounting $src on $dst failed: Connection refused" >&2; exit 32; }
[[ -d $SANDBOX/share ]] && cp -a "$SANDBOX/share/." "$dst/"
[[ -n $NFS_RO_STRICT && ,$o, == *,ro,* ]] && chmod a-w "$dst"
exit 0
EOF
printf '#!/bin/bash\necho "$*" >> "$SANDBOX/mount.log"\necho "UMOUNT ${1#"$SANDBOX"/}" >> "$SANDBOX/events.log"\nexit 0\n' > "$SANDBOX/bin/umount"
chmod +x "$SANDBOX/bin/mount" "$SANDBOX/bin/umount"
for f in fog.checkin fog.inventory fog.imgcomplete; do
    printf ':\n' > "$SANDBOX/bin/$f"
done
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/fog.statusreporter"
chmod +x "$SANDBOX/bin/fog.statusreporter"
cat > "$SANDBOX/stubs.sh" <<'EOF'
findHDDInfo() { hd=/dev/fogtest; disks="$hd"; }
diskHealthCheck() { :; }
verifySelectedDisk() { :; }
preparePartitions() { :; }
putDataBack() { echo "RESTORE $(contentOn && echo yes || echo no)" >> "$SANDBOX/events.log"; restoredParts=/dev/sda1; }
EOF
# The EXIT trap shows a variable's value after fog.download ends, error or not.
printf '%s\n' 'trap '\''echo "EXIT victim=[$victim]" >> "$SANDBOX/events.log"'\'' EXIT' '. "$SANDBOX/dl/fog.download"' > "$DLS/run.sh"
mkreply "$SANDBOX/reply12.txt"
mkreply "$SANDBOX/empty12.txt" "" "" "" ""
DLCMD="$BASECMD type=down osClass=linux storage=10.0.0.5:/images/"
# dl_run <reply file or -> <extra kernel args> [env assignment...] -> OUT, RC, EV
dl_run() {
    local reply="$1" extra="$2"
    shift 2
    rm -rf "$SANDBOX/images/.mntcheck" "$SANDBOX/images/postdownloadscripts" "$SANDBOX/images/other" "$SANDBOX/images/drivers" "$SANDBOX/events.log" "$SANDBOX/mount.log"
    case_run "$DLCMD $extra" <<<"$([[ $# -gt 0 ]] && printf 'export %s\n' "$@")
[[ $reply != - ]] && install_reply \"$reply\"
bash \"\${DLRUN:-\$SANDBOX/dl/fog.download}\""
    EV=$(cat "$SANDBOX/events.log" 2>/dev/null)
}
IMG12="$SANDBOX/images/win"
# HTTPS: the restore, then the share read-only for data. The scripts are not
# part of this harness: tests/checks/fos-scripts.sh covers them.
HTTPS_EV="$(printf 'RESTORE yes\nUMOUNT images\nNFSMOUNT -t nfs ro,nolock,rsize=32768,noatime images')"
dl_run "$SANDBOX/reply12.txt" "" NODE_TOKENS="$TOKEN"
check "$RC" 0 'HTTPS deploy through fog.download: completes'
check "$EV" "$HTTPS_EV" 'HTTPS deploy: the restore, then the share is mounted read-only'
hasnt "$EV" "CHECKMOUNT" 'HTTPS deploy: fog.checkmount never runs'
hasnt "$OUT" "Checking Mounted File System" 'HTTPS deploy: no .mntcheck test'
check "$(grep -c -e '-t nfs' "$SANDBOX/mount.log")" 1 'HTTPS deploy: one NFS mount, after the restore'
# NFS: the server sends the four values empty, or no values file at all
for reply in "$SANDBOX/empty12.txt" -; do
    dl_run "$reply" ""
    check "$RC" 0 "NFS deploy ($reply): completes"
    check "$EV" "$(printf 'MOUNT\nCHECKMOUNT\nRESTORE no\nPOSTDOWNLOAD imagePath=[%s] token=[]' "$IMG12")" "NFS deploy ($reply): one mount and its check before the restore, then the post-download scripts"
    has "$OUT" "Reading the image over NFS" "NFS deploy ($reply): the NFS line is printed"
done
# HTTPS, and the node answers 404: the task fails and nothing is mounted
dl_run "$SANDBOX/reply12.txt" "" NODE_FORCE_CODE=404
check "$RC" 1 'HTTPS deploy with a 404 from the node: the task fails'
has "$OUT" "HTTPS image read from storage node 10.0.0.5 failed (the manifest request answered HTTP 404)" 'HTTPS deploy with a 404: the contentFail() line'
hasnt "$EV" "MOUNT" 'HTTPS deploy with a 404: no NFS mount'
# HTTPS, and the share mount fails: one line, and the deploy completes
# (the fos#253 late mount failed the task here)
dl_run "$SANDBOX/reply12.txt" "" NFS_MOUNT_FAIL=1
check "$RC" 0 'HTTPS deploy with a failed share mount: the task completes'
has "$OUT" " * No NFS share for the post-download scripts' data: mount: mounting" 'HTTPS deploy with a failed share mount: the one line, with the reason'
# HTTPS, and the share has no .mntcheck: no test, the deploy completes, no
# blame.php. Nothing is bound over its real postdownloadscripts folder.
mkdir -p "$SANDBOX/share/postdownloadscripts"
dl_run "$SANDBOX/reply12.txt" ""
rm -rf "$SANDBOX/share"
check "$RC" 0 'HTTPS deploy with no .mntcheck on the share: the task completes'
check "$EV" "$HTTPS_EV" 'HTTPS deploy with no .mntcheck on the share: no bind'
hasnt "$(cat "$SANDBOX/argv.log" 2>/dev/null)" "blame.php" 'HTTPS deploy with no .mntcheck: no blame.php request'
# HTTPS, and the read-only share has no postdownloadscripts folder: nothing is
# made on the share (no EROFS failure after the disk is written)
mkdir -p "$SANDBOX/share/drivers"
dl_run "$SANDBOX/reply12.txt" "" NFS_RO_STRICT=1
chmod u+w "$SANDBOX/images"
rm -rf "$SANDBOX/share"
check "$RC" 0 'HTTPS deploy, read-only share with no postdownloadscripts folder: the deploy completes'
check "$EV" "$HTTPS_EV" 'HTTPS deploy, read-only share with no postdownloadscripts folder: no bind'
check "$([[ -e $SANDBOX/images/postdownloadscripts ]] && echo made || echo absent)" absent 'HTTPS deploy, read-only share with no postdownloadscripts folder: nothing is made on the share'
# HTTPS, and a post-download script reads data outside its folder: the share
# is still mounted for it. The scripts themselves are covered by
# tests/checks/fos-scripts.sh.
mkdir -p "$SANDBOX/share/drivers"
printf 'drv\n' > "$SANDBOX/share/drivers/x"
dl_run "$SANDBOX/reply12.txt" ""
check "$RC" 0 'HTTPS deploy with data on the share: the deploy completes'
check "$EV" "$HTTPS_EV" 'HTTPS deploy with data on the share: the share is mounted read-only after the restore'
check "$(cat "$SANDBOX/images/drivers/x" 2>/dev/null)" drv 'HTTPS deploy with data on the share: /images/drivers is readable over NFS'
rm -rf "$SANDBOX/share"
# contentDeploy readonly on the kernel line: the task fails before the restore
dl_run "$SANDBOX/reply12.txt" 'a;readonly${IFS}contentDeploy=0;b=1'
check "$RC" 1 'a readonly contentDeploy: the task fails'
has "$OUT" "the variable contentDeploy" 'a readonly contentDeploy: the line names the variable'
hasnt "$EV" "RESTORE" 'a readonly contentDeploy: no restore'
hasnt "$EV" "MOUNT" 'a readonly contentDeploy: no mount'
# contentDeploy a nameref on the kernel line: the same, and the target keeps its value
dl_run "$SANDBOX/reply12.txt" 'victim=keep a;declare${IFS}-n${IFS}contentDeploy=victim;b=1' DLRUN="$DLS/run.sh"
check "$RC" 1 'a nameref contentDeploy: the task fails'
has "$OUT" "the variable contentDeploy" 'a nameref contentDeploy: the line names the variable'
hasnt "$EV" "RESTORE" 'a nameref contentDeploy: no restore'
hasnt "$EV" "MOUNT" 'a nameref contentDeploy: no mount'
has "$EV" "EXIT victim=[keep]" 'a nameref contentDeploy: the variable it points at keeps its value'

# ---- 13. kernel-line names are unset -----------------------------------------
# funcs.sh unsets the four fogcontent* names that the kernel-line loop exports,
# so no child of a shell that sources it sees one. A readonly name stays set and
# is never read (section 5), and the unset never ends the shell.
# kl_run <kernel command line> <shell setup> [commands after the source] -> OUT, RC
kl_run() {
    printf '%s\n' "$1" > "$SANDBOX/cmdline"
    OUT=$(cd "$SANDBOX" && bash -c "$2"'
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
'"${3-}"'
echo "past=yes"
for n in fogcontenturl fogcontentpin fogcontenttoken fogcontentmanifest; do
    echo "declare_$n=[$(declare -p "$n" 2>/dev/null)]"
done
echo "env=[$(env | grep -c "^fogcontent")]"
echo "child=[$(bash -c "env" | grep -c "^fogcontent")]"
echo "victim=[${victim-unset}]"
' 2>&1)
    RC=$?
}
for n in fogcontenturl fogcontentpin fogcontenttoken fogcontentmanifest; do
    kl_run "$BASECMD $n=x" ''
    has "$OUT" "declare_$n=[]" "kernel line $n=x: the name is unset after funcs.sh"
    has "$OUT" "env=[0]" "kernel line $n=x: env shows no fogcontent* name"
    has "$OUT" "child=[0]" "kernel line $n=x: a child process sees no fogcontent* name"
done
# a nameref loses only its name; the variable it points at keeps its value
kl_run "$BASECMD victim=keep a;declare\${IFS}-n\${IFS}fogcontenturl=victim;b=1" ''
has "$OUT" "declare_fogcontenturl=[]" 'a kernel-line nameref fogcontenturl is unset'
has "$OUT" "victim=[keep]" 'a kernel-line nameref fogcontenturl: the variable it points at keeps its value'
# A readonly nameref cannot lose its name. unset -v would then unset the
# variable it points at, so that step is skipped.
kl_run "$BASECMD victim=keep a;declare\${IFS}-rn\${IFS}fogcontenturl=victim" ''
check "$RC" 0 'a kernel-line readonly nameref fogcontenturl: sourcing funcs.sh does not end the shell'
has "$OUT" "victim=[keep]" 'a kernel-line readonly nameref fogcontenturl: the variable it points at keeps its value'
case_run "$BASECMD victim=keep a;declare\${IFS}-rn\${IFS}fogcontenturl=victim" <<'EOF'
install_reply "$SANDBOX/reply.txt"
osClass=win7; mc=""
stageContentImage
echo "on=$(contentOn && echo yes || echo no) url_is_reply=$([[ $ctUrl == "$T_URL" ]] && echo yes || echo no) victim=[${victim-unset}]"
EOF
has "$OUT" "on=yes url_is_reply=yes victim=[keep]" 'a kernel-line readonly nameref fogcontenturl: HTTPS with the reply values, and the variable it points at keeps its value'
# contentCleanup() unsets the ct* names the same way: per name, probed in a
# subshell, and no -v on a readonly nameref.
kl_run "$BASECMD a;readonly\${IFS}ctToken=x" 'set -e;' 'contentCleanup >/dev/null 2>&1'
check "$RC" 0 'contentCleanup with a readonly ctToken under set -e does not end the shell'
has "$OUT" "past=yes" 'contentCleanup with a readonly ctToken under set -e: the shell goes on'
kl_run "$BASECMD a;readonly\${IFS}POSIXLY_CORRECT=1 a;readonly\${IFS}ctToken=x" '' 'contentCleanup >/dev/null 2>&1'
check "$RC" 0 'contentCleanup with a readonly ctToken in POSIX mode does not end the shell'
has "$OUT" "past=yes" 'contentCleanup with a readonly ctToken in POSIX mode: the shell goes on'
kl_run "$BASECMD victim=keep a;declare\${IFS}-rn\${IFS}ctToken=victim" '' 'contentCleanup >/dev/null 2>&1'
has "$OUT" "victim=[keep]" 'contentCleanup with a readonly nameref ctToken: the variable it points at keeps its value'
# A kernel-line "readonly n" must not stop the unset of the ct* and cu* names:
# the unset lines are unrolled. contentClearValues() still loops over n, so
# only the unset removes the values here.
kl_run "$BASECMD a;readonly\${IFS}n=x" '' '
    ctUrl=x ctPin=x ctToken=x ctManifest=x
    cuUrl=x cuPin=x cuToken=x
    contentCleanup >/dev/null 2>&1
    for name in ctUrl ctPin ctToken ctManifest cuUrl cuPin cuToken; do
        if ! declare -p "$name" >/dev/null 2>&1; then
            echo "$name=unset"
        fi
    done
'
check "$RC" 0 'contentCleanup with a kernel-line readonly n: the shell goes on'
for name in ctUrl ctPin ctToken ctManifest cuUrl cuPin cuToken; do
    has "$OUT" "$name=unset" "contentCleanup with a kernel-line readonly n: $name is unset"
done
# A readonly name cannot be unset. Under set -e, or in POSIX mode (a readonly
# POSIXLY_CORRECT), a failed unset would end the shell: the shell goes on, and
# the readonly name stays set.
kl_run "$BASECMD a;readonly\${IFS}fogcontenttoken=x" 'set -e;'
check "$RC" 0 'a readonly fogcontenttoken under set -e: sourcing funcs.sh does not end the shell'
has "$OUT" "past=yes" 'a readonly fogcontenttoken under set -e: the shell goes on past the call'
has "$OUT" 'declare_fogcontenttoken=[declare -r fogcontenttoken="x"]' 'a readonly fogcontenttoken under set -e stays set'
has "$OUT" "declare_fogcontenturl=[]" 'a readonly fogcontenttoken under set -e: the other names are still unset'
kl_run "$BASECMD a;readonly\${IFS}POSIXLY_CORRECT=1 a;readonly\${IFS}fogcontenttoken=x" ''
check "$RC" 0 'a readonly fogcontenttoken in POSIX mode: sourcing funcs.sh does not end the shell'
has "$OUT" "past=yes" 'a readonly fogcontenttoken in POSIX mode: the shell goes on past the call'
has "$OUT" 'declare_fogcontenttoken=[declare -r fogcontenttoken="x"]' 'a readonly fogcontenttoken in POSIX mode stays set'
# a kernel-line token and a good reply: the deploy uses the reply's token over
# HTTPS, and a post-download script sees no fogcontent* name in env or set
mkreply "$SANDBOX/reply13.txt"
export NODE_TOKENS="$TOKEN"
case_run "$BASECMD fogcontenttoken=deadbeef" <<'EOF'
install_reply "$SANDBOX/reply13.txt"
osClass=win7; mc=""
stageContentImage
echo "on=$(contentOn && echo yes || echo no) token_is_reply=$([[ $ctToken == "$TOKEN_UNDER_TEST" ]] && echo yes || echo no)"
contentCleanup
. "$SANDBOX/postdownload.sh"
echo "POST set=[$(set | grep -c '^fogcontent')]"
EOF
has "$OUT" "on=yes token_is_reply=yes" 'kernel-line fogcontenttoken and a good reply: HTTPS with the reply token'
check "$(reqcount 'op=manifest')" 1 'kernel-line fogcontenttoken and a good reply: the node is asked for the manifest'
has "$OUT" "POST env=[0]" 'kernel-line fogcontenttoken: a post-download script sees no fogcontent* name in env'
has "$OUT" "POST set=[0]" 'kernel-line fogcontenttoken: a post-download script sees no fogcontent* name in set'

# ---- 14. 401 on a staged file ------------------------------------------------
# A first 401 on a staged metadata file shares the one re-fetch with the
# manifest. The same digest: that file is fetched once more. A new digest:
# everything is staged again from the new manifest. The re-fetch is spent after
# that, so a second 401 fails the task.
mkreply "$SANDBOX/reply14.txt"
mkreply "$SANDBOX/reply14b.txt" "$URL" "$PIN" "$TOKEN2" "$MSHA"
export NODE_TOKENS="$TOKEN"
F401='export NODE_FORCE_PATH=d1.partitions NODE_FORCE_PATH_CODE=401'
STAGE14='
install_reply "$SANDBOX/reply14.txt"
osClass=win7; mc=""
stageContentImage
echo "rc=$?"
echo "imagePath=[$imagePath]"
echo "on=$(contentOn && echo yes || echo no)"
'
export FAKE_REFETCH="$SANDBOX/reply14.txt"
for body in 0 1000; do
    label="a 401 on d1.partitions"
    [[ $body -gt 0 ]] && label="$label with a body larger than its manifest size (curl exit 63)"
    case_run "$BASECMD" <<<"$F401 NODE_ERROR_BODY_BYTES=$body$STAGE14"
    check "$RC" 0 "$label: the stage completes"
    check "$(fetchcount)" 1 "$label: exactly one hostinfo.php re-fetch"
    check "$(cat "$SANDBOX/fetch.calls")" 'strict &taskinfo=1&content=1' "$label: the re-fetch keeps the node (taskinfo=1) and asks for content=1"
    check "$(reqcount 'path=d1\.partitions')" 2 "$label: two requests for that file"
    check "$(reqcount 'op=manifest')" 1 "$label: the manifest is not fetched again"
    has "$OUT" "on=yes" "$label: HTTPS continues"
    has "$OUT" "imagePath=[$MIR]" "$label: the deploy points at the mirror"
    check "$(cat "$MIR/d1.partitions")" 'partitions text' "$label: the retried file is in the mirror"
done
# a second 401 on the same file after the re-fetch: the task fails, no more re-fetch
export FAKE_REFETCH="$SANDBOX/reply14b.txt"
case_run "$BASECMD" <<<"$F401$STAGE14"
check "$RC" 99 'a second 401 on a staged file fails the task'
has "$OUT" "could not fetch d1.partitions (curl exit 0, HTTP 401)" 'a second 401 on a staged file says so'
check "$(fetchcount)" 1 'a second 401 on a staged file: no further re-fetch'
check "$(reqcount 'path=d1\.partitions')" 2 'a second 401 on a staged file: one retry'
hasnt "$OUT" "over NFS:" 'a second 401 on a staged file does not move to NFS'
# a 401 on a staged file after the manifest's 401 spent the re-fetch
export NODE_TOKENS="$TOKEN2"
case_run "$BASECMD" <<<"$F401$STAGE14"
check "$RC" 99 'a staged 401 after the manifest re-fetch fails the task'
has "$OUT" "could not fetch d1.partitions (curl exit 0, HTTP 401)" 'a staged 401 after the manifest re-fetch says so'
check "$(fetchcount)" 1 'a staged 401 after the manifest re-fetch: no further hostinfo.php call'
check "$(reqcount 'op=manifest')" 2 'a staged 401 after the manifest re-fetch: the manifest was fetched twice'
check "$(reqcount 'path=d1\.partitions')" 1 'a staged 401 after the manifest re-fetch: no retry'
export NODE_TOKENS="$TOKEN"
# the re-fetch names a new digest (the image was recaptured during the deploy):
# the node's manifest moves on when the server is asked again
jq '.generation = 2' "$SANDBOX/manifest.good" > "$SANDBOX/manifest.recaptured"
mkreply "$SANDBOX/reply14r.txt" "$URL" "$PIN" "$TOKEN" "$(sha256sum "$SANDBOX/manifest.recaptured" | cut -d' ' -f1)"
case_run "$BASECMD" <<<"$F401"$'\n''fetchHostInfo() {
    echo "$*" >> "$SANDBOX/fetch.calls"
    cp "$SANDBOX/manifest.recaptured" "$NODE/manifest.json"
    cp "$SANDBOX/reply14r.txt" "$SANDBOX/tmp/hinfo.txt"
}'"$STAGE14"
cp "$SANDBOX/manifest.good" "$NODE/manifest.json"
check "$RC" 0 'a re-fetch with a new digest: the stage completes'
check "$(fetchcount)" 1 'a re-fetch with a new digest: exactly one hostinfo.php re-fetch'
check "$(reqcount 'op=manifest')" 2 'a re-fetch with a new digest: the manifest is fetched again'
for f in 'd1$' 'd1\.mbr' 'd1\.note%201\.txt' 'd1\.partitions'; do
    check "$(reqcount "path=$f")" 2 "a re-fetch with a new digest: $f is staged again"
done
has "$OUT" "on=yes" 'a re-fetch with a new digest: HTTPS continues'
has "$OUT" "imagePath=[$MIR]" 'a re-fetch with a new digest: the deploy points at the mirror'
# The re-stage decides contentWide again. An xp image named d1: the first
# manifest lists d1 (the single-file layout), so every d1* name is a stream
# placeholder and x.cfg takes the 401. The new manifest does not list d1, so
# d1.mbr is metadata again and is fetched.
printf 'cfg\n' > "$NODE/files/x.cfg"
buildManifest
cp "$NODE/manifest.json" "$SANDBOX/manifest.wide"
mkreply "$SANDBOX/reply14w.txt"
jq 'del(.files[] | select(.path == "d1"))' "$SANDBOX/manifest.wide" > "$SANDBOX/manifest.narrow"
mkreply "$SANDBOX/reply14n.txt" "$URL" "$PIN" "$TOKEN" "$(sha256sum "$SANDBOX/manifest.narrow" | cut -d' ' -f1)"
case_run "$BASECMD img=d1" <<'EOF'
export NODE_FORCE_PATH=x.cfg NODE_FORCE_PATH_CODE=401
fetchHostInfo() {
    echo "$*" >> "$SANDBOX/fetch.calls"
    cp "$SANDBOX/manifest.narrow" "$NODE/manifest.json"
    cp "$SANDBOX/reply14n.txt" "$SANDBOX/tmp/hinfo.txt"
}
install_reply "$SANDBOX/reply14w.txt"
osClass=xp; mc=""
stageContentImage
echo "rc=$? wide=$contentWide"
EOF
rm -f "$NODE/files/x.cfg"
buildManifest
cp "$NODE/manifest.json" "$SANDBOX/manifest.good"
check "$RC" 0 'a re-stage whose new manifest drops $img: the stage completes'
has "$OUT" "rc=0 wide=0" 'a re-stage whose new manifest drops $img: contentWide is decided again'
check "$(reqcount 'path=d1\.mbr')" 1 'a re-stage whose new manifest drops $img: d1.mbr is fetched as metadata'
check "$(cat "$MIR/d1.mbr" 2>/dev/null)" 'mbr bytes' 'a re-stage whose new manifest drops $img: d1.mbr in the mirror is the real file, not a placeholder'
unset FAKE_REFETCH
# The re-fetch offers nothing (four empty values): NFS, through bin/fog.download.
# The section 12 copy of fog.download sources a funcs.sh that runs its own
# hostinfo.php calls, so that copy gets a fetchHostInfo double: it counts the
# calls and installs $SANDBOX/replies/<n> as the reply to call n (none: it
# fails). putDataBack() now records imagePath.
cat > "$SANDBOX/fetchdouble.sh" <<'EOF'
fetchHostInfo() {
    echo "$*" >> "$SANDBOX/fetch.calls"
    [[ -f $SANDBOX/replies/$(wc -l < "$SANDBOX/fetch.calls") ]] || return 1
    cp "$SANDBOX/replies/$(wc -l < "$SANDBOX/fetch.calls")" "$SANDBOX/tmp/hinfo.txt"
}
EOF
printf '. "$SANDBOX/fetchdouble.sh"\n' >> "$DLS/funcs.sh"
cat > "$SANDBOX/stubs.sh" <<'EOF'
findHDDInfo() { hd=/dev/fogtest; disks="$hd"; }
diskHealthCheck() { :; }
verifySelectedDisk() { :; }
preparePartitions() { :; }
putDataBack() { echo "RESTORE $(contentOn && echo yes || echo no) imagePath=[$imagePath]" >> "$SANDBOX/events.log"; restoredParts=/dev/sda1; }
EOF
# boot_reset <reply file>...: the replies to the hostinfo.php calls, in order
boot_reset() {
    local n=0 f
    rm -rf "$SANDBOX/replies" "$SANDBOX/images/.mntcheck" "$SANDBOX/images/postdownloadscripts" "$SANDBOX/events.log"
    mkdir -p "$SANDBOX/replies"
    for f in "$@"; do
        n=$((n + 1))
        cp "$f" "$SANDBOX/replies/$n"
    done
}
boot_reset "$SANDBOX/empty12.txt"
case_run "$DLCMD" <<EOF
$F401
install_reply "$SANDBOX/reply12.txt"
bash "$DLS/fog.download"
EOF
EV=$(cat "$SANDBOX/events.log" 2>/dev/null)
check "$RC" 0 'a re-fetch with four empty values during staging: the task does not fail'
has "$OUT" "Reading the image over NFS: the server now offers no HTTPS content" 'a re-fetch with four empty values during staging: one NFS line'
check "$(fetchcount)" 1 'a re-fetch with four empty values during staging: one re-fetch'
has "$EV" "RESTORE no imagePath=[$IMG12]" 'a re-fetch with four empty values during staging: putDataBack reads /images/<img>'

# ---- 15. a 503 fails closed everywhere ---------------------------------------
# These pin today's behavior (fos#252 C10): they pass before this change too.
case_run "$BASECMD" <<<"export NODE_FORCE_PATH=d1.partitions NODE_FORCE_PATH_CODE=503$STAGE"
check "$RC" 99 'a 503 on a staged file fails the task'
has "$OUT" "could not fetch d1.partitions (curl exit 0, HTTP 503)" 'a 503 on a staged file: the contentFail line'
check "$(fetchcount)" 0 'a 503 on a staged file: no re-fetch'
hasnt "$OUT" "over NFS:" 'a 503 on a staged file does not move to NFS'
hasnt "$OUT" "rc=0" 'a 503 on a staged file: the stage does not return'
case_run "$BASECMD" <<<"export NODE_FORCE_PATH=d1p2.img.000 NODE_FORCE_PATH_CODE=503$WRITE"
check "$RC" 99 'a 503 on a partition stream fails the task'
check "$([[ $OUT == *"The image transfer over HTTPS from storage node 10.0.0.5 failed (exit 1)"* || $OUT == *"Image failed to restore over HTTPS from storage node 10.0.0.5"* ]] && echo yes || echo no)" yes 'a 503 on a partition stream: the contentWipeFail line'
check "$(cat "$SANDBOX/wipefs.log" 2>/dev/null)" '-a /dev/fogtest2' 'a 503 on a partition stream runs wipefs -a on the target'
hasnt "$OUT" "over NFS:" 'a 503 on a partition stream does not move to NFS'
hasnt "$(cat "$SANDBOX/restored" 2>/dev/null)" "nfs bytes" 'a 503 on a partition stream reads nothing over NFS'

# ---- 16. one hostinfo.php call per boot ----------------------------------------
# ContentToken::forTask() (fogproject) ends the task's content token on every
# hostinfo.php call, with or without content=1. So a second call in one boot
# kills the deploy's token. The re-fetch after a first 401 is the one extra call.
#
# The source rule: every non-comment line under rootfs_overlay that names
# fetchHostInfo, continueIntoTask or service/hostinfo.php, with the file and
# the function it is in ("-" at top level). The definition lines do not count.
# continueIntoFirmware() is allowed: it starts the next task, after the deploy
# completed and its token is of no more use (fogproject#3147).
# callSites <overlay root> <name>
callSites() {
    local f
    grep -rlI -F -e "$2" "$1" | LC_ALL=C sort | while IFS= read -r f; do
        awk -v n="$2" -v f="${f#"$1"/}" '
            BEGIN { gsub(/[.]/, "[.]", n) }
            /^[A-Za-z_][A-Za-z0-9_]*\(\) *\{/ { fn = $1; sub(/\(\).*/, "", fn) }
            /^[[:space:]]*#/ { next }
            $0 ~ ("^" n "\\(\\) *\\{") { next }
            $0 ~ ("(^|[^A-Za-z0-9_])" n "([^A-Za-z0-9_]|$)") { print f " " (fn == "" ? "-" : fn) }
            /^}/ { fn = "" }
        ' "$f"
    done | LC_ALL=C sort
}
SRC_MSG="every hostinfo.php call ends the task's content token (ContentToken::forTask()), so a new call kills the deploy's token"
check "$(callSites "$OVERLAY" service/hostinfo.php)" "$(printf '%s\n' 'usr/share/fog/lib/funcs.sh confirmHostByCards' 'usr/share/fog/lib/funcs.sh fetchHostInfo')" "service/hostinfo.php is requested from fetchHostInfo() and from confirmHostByCards() (once, before the first request of the boot) only: $SRC_MSG"
check "$(callSites "$OVERLAY" confirmHostByCards)" 'usr/share/fog/lib/funcs.sh fetchHostInfo' "confirmHostByCards is called from fetchHostInfo only: $SRC_MSG"
check "$(callSites "$OVERLAY" fetchHostInfo)" "$(printf '%s\n' 'bin/fog -' 'usr/share/fog/lib/funcs.sh contentRefetch' 'usr/share/fog/lib/funcs.sh continueIntoFirmware' 'usr/share/fog/lib/funcs.sh continueIntoTask' 'usr/share/fog/lib/funcs.sh goIsForThisTask' 'usr/share/fog/lib/funcs.sh readTaskInfo')" "fetchHostInfo is called from bin/fog, readTaskInfo, continueIntoTask, contentRefetch, continueIntoFirmware (the deploy is complete by then) and goIsForThisTask (a wipe or a password reset, which has no such token) only: $SRC_MSG"
check "$(callSites "$OVERLAY" readTaskInfo)" "$(printf '%s\n' 'usr/share/fog/lib/capture-os.sh captureOsBeforeCheckin' 'usr/share/fog/lib/funcs.sh contentUpAskAgain' 'usr/share/fog/lib/funcs.sh loadTaskInfo')" "readTaskInfo is called from loadTaskInfo, and from contentUpAskAgain and captureOsBeforeCheckin (captures only) only: $SRC_MSG"
check "$(callSites "$OVERLAY" contentUpAskAgain)" "$(printf '%s\n' 'bin/fog.upload -' 'usr/share/fog/lib/capture-os.sh captureOsBeforeCheckin')" "contentUpAskAgain is called from bin/fog.upload and captureOsBeforeCheckin (captures only) only: $SRC_MSG"
check "$(callSites "$OVERLAY" continueIntoTask)" "$(printf '%s\n' 'bin/fog.auto.reg -' 'bin/fog.man.reg -' 'bin/fog.replacehost -')" "continueIntoTask is called from bin/fog.man.reg, bin/fog.auto.reg and bin/fog.replacehost only: $SRC_MSG"
# The boots, with the real loadTaskInfo(), continueIntoTask(), contentRefetch()
# and the section 12 copy of fog.download. fetchHostInfo, fog.curl, fog.mount
# and fog.checkmount are doubles. continueIntoTask runs fog.download from PATH.
printf '#!/bin/bash\nexec bash "$SANDBOX/dl/fog.download"\n' > "$SANDBOX/bin/fog.download"
chmod +x "$SANDBOX/bin/fog.download"
mkreply "$SANDBOX/reply16.txt"
mkreply "$SANDBOX/reply16b.txt" "$URL" "$PIN" "$TOKEN2" "$MSHA"
{ cat "$SANDBOX/reply16.txt"; printf "[[ -z \$samebootok ]] && export samebootok='1'\n"; } > "$SANDBOX/reg16.txt"
TASKBOOT='
. "$SANDBOX/fetchdouble.sh"
loadTaskInfo
bash "$SANDBOX/dl/fog.download"
'
MANREG='
. "$SANDBOX/fetchdouble.sh"
realdoimage=$(echo -n 1 | base64)
[[ $realdoimage == "$(echo -n 1 | base64)" ]] && continueIntoTask
'
AUTOREG='
. "$SANDBOX/fetchdouble.sh"
continueIntoTask
'
# boot_case <label> <kernel line> <script> <expected calls> <reply file>...
boot_case() {
    local label="$1" cmd="$2" script="$3" want="$4"
    shift 4
    boot_reset "$@"
    case_run "$cmd" <<<"$script"
    EV=$(cat "$SANDBOX/events.log" 2>/dev/null)
    check "$(fetchcount)" "$want" "$label: $want hostinfo.php call(s)"
    has "$EV" "RESTORE yes" "$label: the deploy runs over HTTPS"
    has "$EV" "NFSMOUNT -t nfs ro," "$label: the deploy completes"
}
export NODE_TOKENS="$TOKEN"
boot_case 'a task boot (taskinfo=1)' "$DLCMD taskinfo=1" "$TASKBOOT" 1 "$SANDBOX/reply16.txt"
check "$(cat "$SANDBOX/fetch.calls")" 'strict &taskinfo=1&content=1' 'a task boot: the call is loadTaskInfo with content=1'
boot_case 'a registration into its deploy (fog.man.reg)' "$DLCMD" "$MANREG" 1 "$SANDBOX/reg16.txt"
check "$(cat "$SANDBOX/fetch.calls")" 'strict &content=1' 'a registration (fog.man.reg): the call is continueIntoTask with content=1'
boot_case 'a registration into its deploy (fog.auto.reg)' "$DLCMD" "$AUTOREG" 1 "$SANDBOX/reg16.txt"
# a first 401 on the manifest: the node takes only the new token
export NODE_TOKENS="$TOKEN2"
boot_case 'a task boot with a first 401 on the manifest' "$DLCMD taskinfo=1" "$TASKBOOT" 2 "$SANDBOX/reply16.txt" "$SANDBOX/reply16b.txt"
boot_case 'a registration (fog.man.reg) with a first 401 on the manifest' "$DLCMD" "$MANREG" 2 "$SANDBOX/reg16.txt" "$SANDBOX/reply16b.txt"
boot_case 'a registration (fog.auto.reg) with a first 401 on the manifest' "$DLCMD" "$AUTOREG" 2 "$SANDBOX/reg16.txt" "$SANDBOX/reply16b.txt"
export NODE_TOKENS="$TOKEN"
rm -f "$SANDBOX/bin/fog.download"

# The post-init scripts are covered by tests/checks/fos-scripts.sh.

if [[ $fails -gt 0 ]]; then
    echo "FAILED: $fails"
    exit 1
fi
echo "PASS https-deploy"
exit 0
