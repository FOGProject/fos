#!/bin/bash
#
# FOS gives curl no token, key or login as an argument: any program can read
# the arguments of another one in /proc.
#
#   tests/checks/secrets-on-stdin.sh
#
# The shipped callServer(), fogLogin(), fetchHostInfo(), reportDiskHealth(),
# reportToServer() and the two posts of fog.statusreporter run with the shipped
# fog.curl. "curl" is a recorder: it keeps the arguments and stdin apart, then
# runs the real curl against a server on 127.0.0.1 that keeps each body. Each body
# must be byte for byte what the real curl sends when the data is an argument, as
# FOS gave it
# before. No post may read the stdin of its caller, and the exit code must be
# curl's, not printf's.
#
# Needs curl, jq and python3 on the host. All tokens and logins are made up.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }
for t in python3 curl jq; do
    command -v "$t" >/dev/null || { echo "ERROR: $t is required" >&2; exit 2; }
done

export SANDBOX REAL_CURL
SANDBOX="$(mktemp -d)" || exit 1
REAL_CURL="$(command -v curl)"
SERVER_PID=""
cleanup() {
    [[ -n $SERVER_PID ]] && kill "$SERVER_PID" 2>/dev/null
    rm -rf "$SANDBOX"
}
trap cleanup EXIT
mkdir -p "$SANDBOX/tmp" "$SANDBOX/bin" "$SANDBOX/rec" "$SANDBOX/srv"

MAC="02:00:00:00:0E:11"
KEY="$(printf 'ab%.0s' {1..64})"
REPORT="$(printf '9f%.0s' {1..32})"
# Every byte that a form or a shell treats in its own way
BOOT=$'bootSECRET &%+="\'\\ \xc3\xa9@x\n'
LOGINNAME="adminSECRET"
PASSWORD='pass SECRET&%+"\@x'

# The server. A path under /redir/ gets a 307 to the same path without it.
cat > "$SANDBOX/server.py" <<'EOF'
import http.server, os, sys
d, key, mac, report = sys.argv[1:]
n = 0
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        global n
        body = self.rfile.read(int(self.headers.get('Content-Length') or 0))
        if self.path.startswith('/redir/'):
            self.send_response(307)
            self.send_header('Location', self.path[6:])
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        n += 1
        open(f'{d}/body.{n}', 'wb').write(body)
        open(f'{d}/log', 'a').write(f"{self.command} {self.path} {self.headers.get('Content-Type')}\n")
        reply, code = '##\n', 200
        if self.path.endswith('hostgetkey.php'):
            reply = key
        elif self.path.endswith('hostinfo.php'):
            reply = f"[[ -z $mac ]] && export mac='{mac}'\n[[ -z $fogreporttoken ]] && export fogreporttoken='{report}'\n"
        elif self.path.endswith('checkcredentials.php'):
            reply = '#!ok'
        elif self.path.endswith('fos/v1/task/progress'):
            reply, code = ('no', 404) if os.path.exists(f'{d}/old') else ('{"status":"ok"}', 200)
        self.send_response(code)
        self.send_header('X-FOG-Shutdown', '1')
        self.send_header('Content-Length', str(len(reply)))
        self.end_headers()
        self.wfile.write(reply.encode())
    do_POST = do_GET
    def log_message(self, *a): pass
s = http.server.HTTPServer(('127.0.0.1', 0), H)
open(f'{d}/port.new', 'w').write(str(s.server_address[1]))
os.rename(f'{d}/port.new', f'{d}/port')
s.serve_forever()
EOF
python3 "$SANDBOX/server.py" "$SANDBOX/srv" "$KEY" "$MAC" "$REPORT" < /dev/null &
SERVER_PID=$!
for ((i = 0; i < 100; i++)); do [[ -s $SANDBOX/srv/port ]] && break; sleep 0.1; done
[[ -s $SANDBOX/srv/port ]] || { echo "ERROR: the server did not start" >&2; exit 2; }
ROOT="http://127.0.0.1:$(< "$SANDBOX/srv/port")/"

cp "$REPO_LIB/partition-funcs.sh" "$REPO_LIB/ipv6-funcs.sh" "$REPO_LIB/reg-funcs.sh" "$SANDBOX/"
: > "$SANDBOX/cmdline"
# The /tmp rule goes first: the sandbox itself can be under /tmp.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
for f in reportToken apiBody postApi postStatus; do
    awk -v n="$f" 'index($0, n "() {") == 1 {on=1} on {print} on && /^}$/ {exit}' "$OVERLAY/bin/fog.statusreporter"
done > "$SANDBOX/reporter.sh"

sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" "$OVERLAY/bin/fog.curl" > "$SANDBOX/bin/fog.curl"
echo verified > "$SANDBOX/fog.tls"
# The recorder. With CURL_RC, curl fails at once and reads nothing.
cat > "$SANDBOX/bin/curl" <<'EOF'
#!/bin/bash
n=$(ls "$SANDBOX/rec" | grep -c '^args\.')
printf '%s\n' "$@" > "$SANDBOX/rec/args.$n"
[[ -z $CURL_RC ]] || exit "$CURL_RC"
[[ " $* " == *"@- "* ]] || exec "$REAL_CURL" "$@"
cat > "$SANDBOX/rec/stdin.$n"
exec "$REAL_CURL" "$@" < "$SANDBOX/rec/stdin.$n"
EOF
printf '#!/bin/bash\nprintf "%%s" "44454C4C-4C00-1034-8044-C4C04F435431"\n' > "$SANDBOX/bin/dmidecode"
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/usleep"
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
add() { why="${why:+$why; }$1"; }

printf 'the image of the caller\nline two\n' > "$SANDBOX/caller"
# run <script>: runs it in a new shell that has the shipped functions. Its output
# goes to OUT. What it leaves of its stdin goes to $SANDBOX/left.
run() {
    rm -f "$SANDBOX"/rec/*
    printf "export fogreporttoken='%s'\n" "$REPORT" > "$SANDBOX/tmp/fogreport.vars"
    OUT=$(
        cd "$SANDBOX" || exit 1
        export PATH="$SANDBOX/bin:$PATH" WEB MAC BOOT DATA CURL_RC
        bash -c '
            set +u
            . "$SANDBOX/funcs.sh" >/dev/null 2>&1
            . "$SANDBOX/reg-funcs.sh"
            . "$SANDBOX/reporter.sh"
            getMACAddresses() { echo "$MAC"; }
            web="$WEB" mac="$MAC" fogtoken="$BOOT" sysuuid=u
            reportfile="$SANDBOX/tmp/fogreport.vars" linkmbps=1000 partbytes=0 useapi=1
            numbers="\"percent\":1"
            '"$1"'
            cat > "$SANDBOX/left"' < "${STDIN:-$SANDBOX/caller}" 2> "$SANDBOX/stderr"
    )
}
last() { echo "$SANDBOX/srv/body.$(grep -c . "$SANDBOX/srv/log")"; }
# want <curl options>: the body that the real curl sends for the old arguments
want() {
    "$REAL_CURL" -s -o /dev/null "$@" "${ROOT}reference"
    cp "$(last)" "$SANDBOX/want"
}
# The last body is the wanted one, no secret is in an argument, and the stdin of
# the caller is whole.
right() {
    cmp -s "$(last)" "$SANDBOX/want" || add "the body differs: $(head -c 200 "$(last)")"
    clean
    cmp -s "$SANDBOX/caller" "$SANDBOX/left" || add "the stdin of the caller was read"
}
clean() {
    grep -qF -e "$KEY" -e "$REPORT" -e SECRET -e "$(printf '%s' "$PASSWORD" | base64)" \
        -e "$(printf '%s' "$LOGINNAME" | base64)" "$SANDBOX"/rec/args.* && add "a secret is in the arguments of curl"
}

CALL='callServer "${web}service/x.php" "$DATA"; echo "$?|$serverStatus|$serverBody|$serverShutdown|$serverCurlRc"'
LARGE="a=SECRET$(head -c 100000 /dev/zero | tr '\0' x)"
VALUES=('a=1&b=SECRET two words' 'b=SECRET&c=%41%&d=1+1' "b=SECRET\"'\\n\\" $'b=SECRET\n' $'b=SECRET\nc\r\n\n'
    $'b=SECRET \xc3\xa9\xe2\x82\xac' 'b=SECRET@x&c=@/etc/hostname' ' @SECRET' '-SECRET' "$LARGE")
for WEB in "$ROOT" "${ROOT}redir/"; do
    how="direct"; [[ $WEB == "$ROOT" ]] || how="307"

    why=""
    for DATA in "${VALUES[@]}"; do
        want --data "$DATA"
        run "$CALL"
        right
        [[ $OUT == "0|200|##|1|0" ]] || add "the result is $OUT"
    done
    [[ $(tail -1 "$SANDBOX/srv/log") == "POST /service/x.php application/x-www-form-urlencoded" ]] || add "the request is $(tail -1 "$SANDBOX/srv/log")"
    note "callServer ($how): the same bytes and the same result" "$why"

    why=""
    DATA="" STDIN="$SANDBOX/login"
    printf '%s\n%s\n' "$LOGINNAME" "$PASSWORD" > "$STDIN"
    run 'fogLogin; echo "rc=$?"'
    unset STDIN
    want="sysuuid=u&mac=$MAC&username=$(printf '%s' "$LOGINNAME" | base64)&password=$(printf '%s' "$PASSWORD" | base64)"
    [[ $OUT == *"rc=0"* && $(< "$(last)") == "$want" ]] || add "the body is $(< "$(last)")"
    clean
    note "fogLogin ($how): the login is in no argument" "$why"

    for extra in "&content=1" "&content=1&firmwarecontent=1&fogreporttoken=$REPORT"; do
        why=""
        hardware='&waiting_uuid=44454C4C-4C00-1034-8044-C4C04F435431&waiting_serial=44454C4C-4C00-1034-8044-C4C04F435431'
        want --data "sysuuid=44454c4c-4c00-1034-8044-c4c04f435431$hardware&mac=$MAC&hosttoken=$KEY$extra&report=1"
        DATA="$extra"
        run 'fetchHostInfo strict "$DATA"; echo "rc=$?"'
        right
        [[ $OUT == *"rc=0"* ]] || add "fetchHostInfo gave $OUT"
        grep -q "mac='$MAC'" "$SANDBOX/tmp/hinfo.txt" || add "no reply in hinfo.txt"
        note "fetchHostInfo ($how), ${extra%%&fogreporttoken*}: the same body, no key and no token in an argument" "$why"
    done

    why=""
    want --data "mac=$(jq -rn --arg v "$MAC" '$v | @uri')&fogtoken=$(jq -rn --arg v "$BOOT" '$v | @uri')&disk=%2Fdev%2Fsda&source=deploy&result=passed&model=&serial=&firmware=&wwn=&protocol=&sizebytes=&tempc=&wearpct=&mediaerrors=&reallocated=&pending=&poweronhours=&selftest=a%20b&fogreporttoken=$REPORT"
    run 'reportDiskHealth /dev/sda deploy passed "a b"'
    right
    [[ -z $OUT ]] || add "it says $OUT"
    note "reportDiskHealth ($how): the same body, no token in an argument" "$why"

    why=""
    want --data-urlencode "mac=$MAC" --data-urlencode "sysuuid=u" --data-urlencode "type=error" \
        --data-urlencode $'text=a&b\nc' --data-urlencode "script=bash" --data-urlencode "fogtoken=$BOOT"
    run 'reportToServer error "a&b\nc"'
    right
    note "reportToServer ($how): the same body, no token in an argument" "$why"

    why=""
    want --data-binary "{\"mac\":\"$MAC\",\"fogreporttoken\":\"$REPORT\",\"percent\":1,\"link_mbps\":1000}"
    run 'postStatus a@b'
    right
    [[ $(tail -1 "$SANDBOX/srv/log") == "POST /fos/v1/task/progress application/json" ]] || add "the request is $(tail -1 "$SANDBOX/srv/log")"
    note "fog.statusreporter ($how), the API: the same body, no token in an argument" "$why"

    : > "$SANDBOX/srv/old"
    status="$(printf 'a@b@1000' | base64)"
    for tokens in both boot report none; do
        why=""
        old=() pre=""
        [[ $tokens == both || $tokens == boot ]] && old+=(--data-urlencode "fogtoken=$BOOT") || pre="fogtoken=;"
        [[ $tokens == both || $tokens == report ]] && old+=(--data-urlencode "fogreporttoken=$REPORT") || pre+='rm "$reportfile";'
        want --data-urlencode "sysuuid=u" --data-urlencode "mac=$MAC" --data-urlencode "status=$status" "${old[@]}"
        run "$pre postStatus a@b"
        right
        [[ $(tail -1 "$SANDBOX/srv/log") == "POST /service/progress.php application/x-www-form-urlencoded" ]] || add "the request is $(tail -1 "$SANDBOX/srv/log")"
        note "fog.statusreporter ($how), progress.php, tokens: $tokens" "$why"
    done
    rm "$SANDBOX/srv/old"
done

WEB="$ROOT"
why=""
DATA=""
run "$CALL"
[[ $(tail -1 "$SANDBOX/srv/log") == "GET /service/x.php None" && $OUT == "0|200|##|1|0" ]] || add "$(tail -1 "$SANDBOX/srv/log"), $OUT"
cmp -s "$SANDBOX/caller" "$SANDBOX/left" || add "the stdin of the caller was read"
note "callServer with no data is a GET" "$why"

why=""
printf 'c=SECRET\nd=2\n' > "$SANDBOX/post"
DATA="@$SANDBOX/post"
want --data "$DATA"
run "$CALL"
right
grep -Fxq -- "$DATA" "$SANDBOX"/rec/args.0 || add "the file is not named"
note "callServer with @<file> sends the file" "$why"

why=""
for CURL_RC in 7 90; do
    for DATA in 'a=SECRET' "$LARGE"; do
        run "$CALL"
        [[ $OUT == "1|000|||$CURL_RC" ]] || add "curl exit $CURL_RC gave $OUT"
        clean
    done
done
unset CURL_RC
note "callServer: curl fails and reads nothing, and the exit code is curl's" "$why"

# No other call may give curl post data with a variable as an argument. The one line
# is the file of callServer(). A form field may hold one, but not a token.
why=""
hits=$(grep -rnE -- "--data(-binary|-raw)? [\"'][^\"']*\\$|--data-urlencode \"?[a-z]*(token|key|pass|secret)[a-z]*=" "$OVERLAY" | grep -v '^[^:]*:[0-9]*: *#')
[[ $(grep -c . <<< "$hits") -eq 1 && $hits == *'--data "$data" "$url"'* ]] || add "$hits"
hits=$(grep -rnE 'callServer .*stdin' "$OVERLAY" | grep -v '^[^:]*:[0-9]*: *#')
[[ -z $hits ]] || add "a caller still picks stdin: $hits"
note "no call has its post data as an argument, and no caller picks the way" "$why"

echo
echo "failed: $fails"
[[ $fails -eq 0 ]]
