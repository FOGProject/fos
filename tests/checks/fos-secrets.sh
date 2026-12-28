#!/bin/bash
#
# Assertion harness for the secrets of the post-init and post-download scripts
# (fogproject#2607): fetchFosSecrets(), setFosSecrets(), unsetFosSecrets(),
# removeFosSecrets() in funcs.sh, the post-init source in bin/fog and the
# post-download source in completeTasking().
#
#   tests/checks/fos-secrets.sh   # run all cases, non-zero on failure
#
# What has to hold:
#
#   * a script sees $FOGSECRET_<NAME> while it runs, in post-init and in
#     post-download; a command after the source does not, and neither does a
#     child process; `env` inside the script does not list it (a plain
#     variable, never exported);
#   * the secrets file is mode 0600, and gone after handleError and at task end;
#   * a refusal (200, empty body) and a 404 set nothing and the task goes on;
#   * an http:// web= sends no request at all; curl runs with --proto =https;
#   * the token and the MAC travel only in the POST body: the query string is
#     empty and the argument list holds neither;
#   * a value with spaces, =, quotes, a newline and a trailing newline comes
#     back byte for byte.
#
# Mechanism mirrors tests/checks/fos-scripts.sh: sandbox copies of funcs.sh and
# bin/fog with /tmp/ and /proc/cmdline rewritten, fog.curl is a PATH double that
# plays service/fossecrets.php. preparePostInitScripts() is replaced, because
# the script fetch is not under test here (fos-scripts.sh covers it).

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

# A mutation test points these at a copy of the tree it broke.
FUNCS_SRC="${FOS_TEST_FUNCS:-$REPO_LIB/funcs.sh}"
FOG_SRC="${FOS_TEST_FOG:-$OVERLAY/bin/fog}"

export SANDBOX
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "${SANDBOX:?}"' EXIT
mkdir -p "$SANDBOX/bin" "$SANDBOX/pi"
T="$SANDBOX/tmp"

fails=0
fail() {
    echo "FAIL: $1"
    fails=$((fails + 1))
}
check() {
    [[ $1 == "$2" ]] && return 0
    echo "FAIL: $3"
    echo "      expected: $2"
    echo "      got:      $1"
    fails=$((fails + 1))
}
has() {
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

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
[[ -f $REPO_LIB/ipv6-funcs.sh ]] && cp "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/ipv6-funcs.sh"
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    -e "s#/imagesinit#$SANDBOX/imagesinit#g" \
    -e "s#\. /bin/fog\.imgcomplete#. $SANDBOX/bin/fog.imgcomplete#g" \
    "$FUNCS_SRC" > "$SANDBOX/funcs.sh"
# bin/fog gets a funcs.sh whose post-init step stages $SANDBOX/pi instead of
# fetching it.
cp "$SANDBOX/funcs.sh" "$SANDBOX/funcs.pi.sh"
cat >> "$SANDBOX/funcs.pi.sh" <<'EOF'
preparePostInitScripts() { postinitpath="$SANDBOX/pi/"; postinitFrom="${PIFROM:-server}"; [[ -f ${postinitpath}fog.postinit ]]; }
EOF
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#/imagesinit#$SANDBOX/imagesinit#g" \
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs.pi.sh#" \
    "$FOG_SRC" > "$SANDBOX/fogmain"
# The same copy, with one line printed right after the post-init source.
sed -e 's#^    unsetFosSecrets$#&\n    echo "AFTER_X=[${FOGSECRET_X-unset}] AFTER_Y=[${FOGSECRET_Y-unset}]"#' "$SANDBOX/fogmain" > "$SANDBOX/fogmain.after"

# fog.curl as the FOG server. Only service/fossecrets.php is answered.
# $FS_MODE: ok (serve $SANDBOX/secrets.body), empty (200, no body), 404.
# Every call logs its argument list, the URL, and the POST body from stdin.
cat > "$SANDBOX/bin/fog.curl" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/argv.log"
out=""; wfmt=""; url=""; data=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out="$2"; shift ;;
        -w) wfmt="$2"; shift ;;
        --max-time) shift ;;
        --data) data="$2"; shift ;;
        -*) ;;
        *) url="$1" ;;
    esac
    shift
done
if [[ $url != *service/fossecrets.php* ]]; then
    [[ -n $out ]] && : > "$out"
    [[ -n $wfmt ]] && printf '200'
    exit 0
fi
body=""
[[ $data == @- ]] && body="$(cat)"
echo "$url" >> "$SANDBOX/url.log"
echo "$body" >> "$SANDBOX/body.log"
code=200
case $FS_MODE in
    ok) cp "$SANDBOX/secrets.body" "$out" ;;
    empty) : > "$out" ;;
    404) code=404; : > "$out" ;;
esac
[[ -n $wfmt ]] && printf '%s' "$code"
exit 0
EOF
chmod +x "$SANDBOX/bin/fog.curl"
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/usleep"
cp "$SANDBOX/bin/usleep" "$SANDBOX/bin/umount"
# The wipe double says what its parent leaked to it.
printf '#!/bin/bash\necho "CHILD_X=[${FOGSECRET_X-unset}]"\n' > "$SANDBOX/bin/fog.wipe"
chmod +x "$SANDBOX/bin/usleep" "$SANDBOX/bin/umount" "$SANDBOX/bin/fog.wipe"
: > "$SANDBOX/bin/fog.imgcomplete"

export REPORT_TOKEN=$(printf 'ab%.0s' {1..32})
BOOT_TOKEN=bootbootbootboot
BASECMD='loglevel=3 web=https://fog.example/fog/ mac=02:00:00:00:0e:11 mode=wipe'

# Secret X: spaces, =, quotes, a dollar sign, a backtick, a newline and a
# trailing newline. Secret Y: plain. The lines after them must be refused.
X_VALUE=$'pa ss=w"o\'rd $HOME `x`\nline2\n'
Y_VALUE='plain'
{
    printf 'X=%s\n' "$(printf '%s' "$X_VALUE" | base64 -w0)"
    printf 'Y=%s\n' "$(printf '%s' "$Y_VALUE" | base64 -w0)"
    printf 'not a line\nlower=QQ==\nBAD-NAME=QQ==\n'
} > "$SANDBOX/secrets.body"

# fresh [report]: an empty /tmp, the kernel line, and the report token file.
fresh() {
    rm -rf "${T:?}"
    mkdir -p "$T"
    rm -f "$SANDBOX/argv.log" "$SANDBOX/url.log" "$SANDBOX/body.log"
    printf '%s\n' "$BASECMD $2" > "$SANDBOX/cmdline"
    [[ $1 == report ]] && printf "export fogreporttoken='%s'\n" "$REPORT_TOKEN" > "$T/fogreport.vars"
}
# run <FS_MODE> <report|noreport> <kernel extras> <fogmain file>; the post-init
# script is in $SANDBOX/pi/fog.postinit.
run() {
    fresh "$2" "$3"
    OUT=$(cd "$SANDBOX" && PIFROM="${PIFROM:-server}" FS_MODE="$1" PATH="$SANDBOX/bin:$PATH" timeout 60 bash -c '
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        bash "$SANDBOX/'"${4:-fogmain}"'"
        echo "RC=$?"
    ' 2>&1)
    BODY=$(cat "$SANDBOX/body.log" 2>/dev/null)
    URL=$(cat "$SANDBOX/url.log" 2>/dev/null)
    ARGV=$(cat "$SANDBOX/argv.log" 2>/dev/null)
}
cat > "$SANDBOX/post.sh" <<EOF
echo "SEEN_X=[\$FOGSECRET_X]"
echo "SEEN_Y=[\$FOGSECRET_Y]"
echo "SEEN_LOWER=[\${FOGSECRET_lower-unset}] SEEN_BAD=[\${FOGSECRET_BAD-unset}]"
echo "ENVHAS=\$(env | grep -c '^FOGSECRET_')"
echo "FILEMODE=\$(stat -c %a $T/fogsecrets.vars)"
EOF

# ---- registered task: the report token, the values, then nothing ----
cp "$SANDBOX/post.sh" "$SANDBOX/pi/fog.postinit"
run ok report ""
has "$OUT" "SEEN_Y=[plain]" "post-init sees FOGSECRET_Y"
has "$OUT" "SEEN_X=[$X_VALUE]" "post-init sees FOGSECRET_X byte for byte (spaces, =, quotes, newlines, trailing newline)"
has "$OUT" "SEEN_LOWER=[unset] SEEN_BAD=[unset]" "a lowercase or malformed NAME sets nothing"
has "$OUT" "ENVHAS=0" "env inside the script lists no FOGSECRET_ (not exported)"
has "$OUT" "FILEMODE=600" "the secrets file is mode 0600 while the scripts run"
has "$OUT" "RC=0" "the task goes on to the dispatch"
check "$URL" "https://fog.example/fog/service/fossecrets.php" "the URL has no query string"
has "$BODY" "mac=02%3A00%3A00%3A00%3A0e%3A11&fogreporttoken=$REPORT_TOKEN" "a registered task posts mac and fogreporttoken in the body"
hasnt "$ARGV" "$REPORT_TOKEN" "the report token is not on the command line"
hasnt "$ARGV" "02%3A00" "the MAC is not on the command line"
[[ -e $T/fogsecrets.vars ]] && fail "bin/fog removes the secrets file at its end"

# ---- the fetch goes through --strict, with no -L ----
case " $ARGV " in *" --strict "*) ;; *) fail "the fetch goes through fog.curl --strict" ;; esac
case " $ARGV " in *" --proto =https "*) ;; *) fail "curl itself refuses any scheme but https" ;; esac
case "$ARGV" in *-L*) fail "the fetch does not follow redirects (no -L)" ;; esac

# ---- a command after the source, and a child, see no value ----
echo 'echo "IN_Y=[$FOGSECRET_Y]"' > "$SANDBOX/pi/fog.postinit"
run ok report "" fogmain.after
has "$OUT" "IN_Y=[plain]" "the script sees the value"
has "$OUT" "AFTER_X=[unset] AFTER_Y=[unset]" "a command after the post-init source sees no value"
has "$OUT" "CHILD_X=[unset]" "a child process of bin/fog sees no value"

# ---- a kernel-line word FOGSECRET_X=k exports the name; the value must not travel ----
cp "$SANDBOX/post.sh" "$SANDBOX/pi/fog.postinit"
run ok report "FOGSECRET_X=k"
has "$OUT" "SEEN_Y=[plain]" "with FOGSECRET_X on the kernel line the other values still arrive"
has "$OUT" "ENVHAS=0" "a kernel-line FOGSECRET_X does not export the real value"
has "$OUT" "SEEN_X=[$X_VALUE]" "the real value replaces the kernel-line value"

# ---- a post-init script that calls exit still removes the file ----
echo 'echo EXITING; exit 3' > "$SANDBOX/pi/fog.postinit"
run ok report ""
has "$OUT" "EXITING" "the exiting script ran"
[[ -e $T/fogsecrets.vars ]] && fail "bin/fog removes the secrets file when a post-init script exits"

# ---- a share (NFS) post-init script gets no secrets and no file ----
echo 'echo "SH_X=[${FOGSECRET_X-unset}] FILE=$([[ -e '"$T"'/fogsecrets.vars ]] && echo yes || echo no)"' > "$SANDBOX/pi/fog.postinit"
PIFROM=nfs run ok report ""
has "$OUT" "SH_X=[unset] FILE=no" "a share post-init script sees no FOGSECRET_ and no file"

# ---- hostless boot: the boot token ----
cp "$SANDBOX/post.sh" "$SANDBOX/pi/fog.postinit"
run ok noreport "fogtoken=$BOOT_TOKEN"
has "$OUT" "SEEN_Y=[plain]" "a hostless boot gets the values"
has "$BODY" "&fogtoken=$BOOT_TOKEN" "a hostless boot posts fogtoken in the body"
hasnt "$BODY" "fogreporttoken" "a hostless boot sends no report token"
check "$URL" "https://fog.example/fog/service/fossecrets.php" "the hostless URL has no query string"
hasnt "$ARGV" "$BOOT_TOKEN" "the boot token is not on the command line"

# ---- no token at all: nothing is asked ----
echo 'echo "SEEN_X=[${FOGSECRET_X-unset}]"' > "$SANDBOX/pi/fog.postinit"
run ok noreport ""
check "$URL" "" "with no token no request is sent"
has "$OUT" "SEEN_X=[unset]" "with no token the scripts see no value"

# ---- refusal and 404 ----
echo 'echo "SEEN_X=[${FOGSECRET_X-unset}]"; echo POSTINIT_RAN' > "$SANDBOX/pi/fog.postinit"
for m in empty 404; do
    run "$m" report ""
    has "$OUT" "SEEN_X=[unset]" "$m: nothing is set"
    has "$OUT" "POSTINIT_RAN" "$m: the post-init script still runs"
    has "$OUT" "RC=0" "$m: the task goes on"
    [[ -e $T/fogsecrets.vars ]] && fail "$m: a secrets file is left"
done

# ---- an http:// server gets no request: the token and values never cross in cleartext ----
fresh report ""
OUT=$(cd "$SANDBOX" && FS_MODE=ok PATH="$SANDBOX/bin:$PATH" timeout 60 bash -c '
    . "$SANDBOX/funcs.sh" >/dev/null 2>&1
    web="http://fog.example/fog/"
    rm -f "$SANDBOX/argv.log"
    fetchFosSecrets
    echo "HTTPFILE=$([[ -f $SANDBOX/tmp/fogsecrets.vars ]] && echo yes || echo no)"
    echo "HTTPCALLS=$(cat "$SANDBOX/argv.log" 2>/dev/null | wc -l)"
    web="HTTPS://fog.example/fog/"
    fetchFosSecrets
    echo "HTTPSFILE=$([[ -f $SANDBOX/tmp/fogsecrets.vars ]] && echo yes || echo no)"
' 2>&1)
has "$OUT" "HTTPFILE=no" "an http:// server: no secrets are fetched"
has "$OUT" "HTTPCALLS=0" "an http:// server: no request is sent"
has "$OUT" "HTTPSFILE=yes" "an https:// server in any case: secrets are fetched"

# ---- handleError removes the file ----
fresh report ""
OUT=$(cd "$SANDBOX" && FS_MODE=ok PATH="$SANDBOX/bin:$PATH" timeout 60 bash -c '
    . "$SANDBOX/funcs.sh" >/dev/null 2>&1
    isdebug=1
    fetchFosSecrets
    echo "BEFORE=$(stat -c %a "$SANDBOX/tmp/fogsecrets.vars" 2>/dev/null || echo none)"
    handleError "test failure" >/dev/null 2>&1
' 2>&1)
has "$OUT" "BEFORE=600" "the secrets file exists with mode 0600 before handleError"
[[ -e $T/fogsecrets.vars ]] && fail "handleError removes the secrets file"

# ---- the task end removes the file: completeTasking, both arms ----
for t in up down; do
    fresh report ""
    OUT=$(cd "$SANDBOX" && FS_MODE=ok PATH="$SANDBOX/bin:$PATH" timeout 60 bash -c '
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        type='"$t"'; imagePath="$SANDBOX/img"; capone=0; osClass=linux; disks=""
        killStatusReporter() { :; }
        fosScriptsFromServer() { return 1; }
        fetchFosSecrets
        echo "BEFORE=$([[ -f $SANDBOX/tmp/fogsecrets.vars ]] && echo yes || echo no)"
        completeTasking
        echo "AFTER=$([[ -f $SANDBOX/tmp/fogsecrets.vars ]] && echo yes || echo no)"
    ' 2>&1)
    has "$OUT" "BEFORE=yes" "$t: the file exists before the task ends"
    has "$OUT" "AFTER=no" "$t: completeTasking removes the secrets file"
done

# ---- post-download sees the values, then none ----
fresh report ""
mkdir -p "$T/fogscripts/postdownloadscripts"
printf '%s\n' 'echo "PD_Y=[$FOGSECRET_Y] ENVHAS=$(env | grep -c ^FOGSECRET_)"' > "$T/fogscripts/postdownloadscripts/fog.postdownload"
OUT=$(cd "$SANDBOX" && FS_MODE=ok PATH="$SANDBOX/bin:$PATH" timeout 60 bash -c '
    . "$SANDBOX/funcs.sh" >/dev/null 2>&1
    type=down; capone=0; osClass=linux; disks=""
    killStatusReporter() { :; }
    fosScriptsFromServer() { return 0; }
    fosScriptsDir="$SANDBOX/tmp/fogscripts/postdownloadscripts"
    fetchFosSecrets
    completeTasking
    echo "AFTER_Y=[${FOGSECRET_Y-unset}]"
    echo "FILE=$([[ -f $SANDBOX/tmp/fogsecrets.vars ]] && echo yes || echo no)"
' 2>&1)
has "$OUT" "PD_Y=[plain] ENVHAS=0" "post-download sees the value, not exported"
has "$OUT" "AFTER_Y=[unset]" "a command after the post-download source sees no value"
has "$OUT" "FILE=no" "the file is gone after the post-download scripts"

# ---- the share post-download arm: the file is gone before the script runs ----
fresh report ""
mkdir -p "$SANDBOX/images/postdownloadscripts"
echo 'echo "SHPD_FILE=$([[ -e '"$T"'/fogsecrets.vars ]] && echo yes || echo no) Y=[${FOGSECRET_Y-unset}]"' > "$SANDBOX/images/postdownloadscripts/fog.postdownload"
sed -e "s#/images/#$SANDBOX/images/#g" "$SANDBOX/funcs.ct.sh" > "$SANDBOX/funcs.share.sh" 2>/dev/null || sed -e "s#/images/#$SANDBOX/images/#g" "$SANDBOX/funcs.sh" > "$SANDBOX/funcs.share.sh"
OUT=$(cd "$SANDBOX" && FS_MODE=ok PATH="$SANDBOX/bin:$PATH" timeout 60 bash -c '
    . "$SANDBOX/funcs.share.sh" >/dev/null 2>&1
    type=down; capone=0; osClass=linux; disks=""
    killStatusReporter() { :; }
    fosScriptsFromServer() { return 1; }
    fetchFosSecrets
    echo "BEFORE=$([[ -f $SANDBOX/tmp/fogsecrets.vars ]] && echo yes || echo no)"
    completeTasking
' 2>&1)
has "$OUT" "BEFORE=yes" "share arm: the file exists before the task ends"
has "$OUT" "SHPD_FILE=no Y=[unset]" "share arm: the file is gone and no value is set when the share script runs"

# ---- a registration that runs on into a deploy fetches the secrets ----
fresh report ""
printf '%s\n' "loglevel=3 web=https://fog.example/fog/ mode=autoreg" > "$SANDBOX/cmdline"
OUT=$(cd "$SANDBOX" && FS_MODE=ok PATH="$SANDBOX/bin:$PATH" timeout 60 bash -c '
    . "$SANDBOX/funcs.sh" >/dev/null 2>&1
    hostInfoMac=02:00:00:00:0e:11
    fetchHostInfo() {
        printf "%s\n" "[[ -z \$samebootok ]] && export samebootok='"'"'1'"'"'" > "$SANDBOX/tmp/hinfo.txt"
        printf "export fogreporttoken='"'"'%s'"'"'\n" "$REPORT_TOKEN" > "$SANDBOX/tmp/fogreport.vars"
    }
    writeHostInfoOverride() { :; }
    fog.download() { echo "DL_FILE=$([[ -f $SANDBOX/tmp/fogsecrets.vars ]] && echo yes || echo no)"; }
    continueIntoTask
' 2>&1)
has "$OUT" "DL_FILE=yes" "continueIntoTask fetches the secrets before the deploy"
has "$(cat "$SANDBOX/body.log" 2>/dev/null)" "mac=02%3A00%3A00%3A00%3A0e%3A11&fogreporttoken=$REPORT_TOKEN" "the registration fetch posts the MAC and the report token"

if [[ $fails -eq 0 ]]; then
    echo "fos-secrets: all checks passed"
    exit 0
fi
echo "fos-secrets: $fails check(s) failed"
exit 1
