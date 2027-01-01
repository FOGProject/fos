#!/bin/bash
#
# Assertion harness for the capture upload over HTTPS (fogproject#3028, ADR 0046
# amended; the FOS half): contentPut(), contentPutStream(), contentPutStaged(),
# readContentUpVars(), the routing of hostInfoStatements(), the contentup=1 rule
# of loadTaskInfo() and fetchHostInfo(), prepareUploadLocation(), uploadFormat()
# and the savePartition()/savePartclone() rename, in funcs.sh and fog.upload.
#
#   tests/checks/content-put.sh   # run all cases, non-zero on failure
#
# What has to hold:
#
#   * contentPut() sends its stdin in pieces of at most 32 MiB, each with PUT,
#     a Content-Length and offset= the bytes sent so far, then commit (POST)
#     with the total size and the SHA-256 of the whole stream. A stream of no
#     bytes is one zero-byte PUT at offset 0, then commit;
#   * any non-200 answer, a curl failure and a 409 on commit fail the task with
#     the file name and the HTTP status, and no later request is made;
#   * the first file of a capture stream is the bare name (the node has no
#     rename), then .001, .002; a dd image keeps .000;
#   * the three fogcontentup* lines go to /tmp/fogcontentup.vars and never to
#     hinfo.continue, hinfo.txt, hinfo.txt.new or fogcontent.vars, and only the
#     reply to the contentup=1 request replaces that file;
#   * readContentUpVars() accepts exactly three valid values, never exports them,
#     and says one line when the values are partly set or invalid;
#   * contentup=1 is sent only for type=up, not usb, an https:// web= and a
#     fogpin=, only by the taskinfo=1 call of readTaskInfo(): once at boot
#     (loadTaskInfo()) and once before a later capture of the same boot
#     (contentUpAskAgain()), with no repeat. A reply with a token that
#     fog.curl did not reach pinned stops the task; empty values mean NFS;
#   * a capture that is started again in the same boot never uses NFS on the old
#     token: it asks again, and a failed asking captures nothing;
#   * in the background pipeline a failed put writes one error file and
#     contentPut() calls no handleError; the capture path calls it once;
#   * the staging folder keeps the 0600 header file at the end of the task;
#   * file names are URL-encoded and a name the node refuses fails before a request;
#   * fog.upload decides before it sources fog.mount.
#
# Mechanism mirrors tests/checks/https-deploy.sh: a sandbox copy of funcs.sh with
# /proc/cmdline and /tmp/ rewritten, and a fog.curl on the PATH that plays the
# storage node (it keeps the staged .part files and checks size and SHA-256 at
# commit, as ContentEndpoint does) and logs every request.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
UPLOAD_SCRIPT="${UPLOAD_SCRIPT:-$OVERLAY/bin/fog.upload}"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

export SANDBOX
# Without a sandbox the paths below would mean the real /tmp.
SANDBOX="$(mktemp -d)" && [[ -n $SANDBOX ]] || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
export NODE="$SANDBOX/node"
mkdir -p "$SANDBOX/bin" "$NODE"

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
export NODE_TOKEN="$TOKEN"
EMPTYSHA=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855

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

# ---- fog.curl as a storage node (and as the FOG server) ---------------------
cat > "$SANDBOX/bin/fog.curl" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/argv.log"
if [[ $1 != --node-pin ]]; then
    # A call to the FOG server (hostinfo.php): log it with the body on stdin,
    # answer with the reply.
    data=""
    [[ " $* " == *" --data-binary @- "* ]] && data=$(cat)
    echo "$* $data" >> "$SANDBOX/server.argv"
    out=""
    while [[ $# -gt 0 ]]; do
        [[ $1 == -o ]] && out="$2"
        shift
    done
    [[ -n $out && -f $SANDBOX/reply.txt ]] && cp "$SANDBOX/reply.txt" "$out"
    exit "${SERVER_CURL_RC:-0}"
fi
pin="$2"
shift 2
[[ -z $pin ]] && exit 2
[[ -n $NODE_CURL_RC ]] && exit "$NODE_CURL_RC"
method=GET; hdr=""; body=""; wfmt=""; url=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -X) method="$2"; shift ;;
        -H) hdr="${2#@}"; shift ;;
        --data-binary) body="${2#@}"; shift ;;
        --data) shift ;;
        -o) shift ;;
        -w) wfmt="$2"; shift ;;
        -s) ;;
        *) url="$1" ;;
    esac
    shift
done
query="${url#*\?}"
getq() { local v="&$query&"; v="${v#*&$1=}"; [[ $v == "&$query&" ]] && return; echo "${v%%&*}"; }
op=$(getq op); path=$(getq path); offset=$(getq offset); size=$(getq size); sha=$(getq sha256)
cl=-
[[ -n $body ]] && cl=$(wc -c < "$body")
echo "$method $op path=$path offset=$offset size=$size sha=$sha cl=$cl" >> "$SANDBOX/requests.log"
tok=$(sed -n 's/^Authorization: Bearer //p' "$hdr" 2>/dev/null)
code=200
var="NODE_CODE_$op"
if [[ $tok != "$NODE_TOKEN" ]]; then
    code=401
elif [[ -n ${!var} ]]; then
    code="${!var}"
else
    mkdir -p "$NODE/files"
    part="$NODE/files/$path.part"
    case $op in
        reset)
            [[ $method == POST ]] || code=405
            rm -rf "$NODE/files"; mkdir -p "$NODE/files"
            ;;
        put)
            if [[ $method != PUT ]]; then
                code=405
            else
                cur=0; [[ -f $part ]] && cur=$(wc -c < "$part")
                if [[ $cur -ne $offset ]]; then
                    code=409
                else
                    cat "$body" >> "$part"
                    # A node that changes one byte of the first file it is sent.
                    if [[ $NODE_FLIP == "$path" && ! -e $SANDBOX/flipped ]]; then
                        : > "$SANDBOX/flipped"
                        printf '\377' | dd of="$part" bs=1 seek=0 count=1 conv=notrunc 2>/dev/null
                    fi
                fi
            fi
            ;;
        commit)
            if [[ $method != POST ]]; then
                code=405
            elif [[ ! -f $part ]]; then
                code=409
            else
                got=$(sha256sum < "$part"); got="${got%% *}"
                if [[ $(wc -c < "$part") -ne $size || $got != "$sha" ]]; then
                    rm -f "$part"
                    code=409
                else
                    mv "$part" "$NODE/files/$path"
                fi
            fi
            ;;
        *) code=400 ;;
    esac
fi
[[ -n $wfmt ]] && printf '%s' "$code"
exit 0
EOF
chmod +x "$SANDBOX/bin/fog.curl"
# Doubles for the capture tools. fogzchunk and pigz pass the stream through.
printf '#!/bin/bash\ncat\n' > "$SANDBOX/bin/pigz"
printf '#!/bin/bash\ncat\n' > "$SANDBOX/bin/fogzchunk"
# partclone.<fs> double: writes $PARTCLONE_DATA to the file named by -O.
cat > "$SANDBOX/bin/partclone.extfs" <<'EOF'
#!/bin/bash
out=""
while [[ $# -gt 0 ]]; do
    [[ $1 == -O ]] && out="$2"
    shift
done
cat "$PARTCLONE_DATA" > "$out"
exit 0
EOF
# mv double: logs a rename of a .000 file (what savePartition() and
# savePartclone() do on NFS), then moves for real.
cat > "$SANDBOX/bin/mv" <<'EOF'
#!/bin/bash
[[ "$*" == *.000* ]] && echo "$*" >> "$SANDBOX/mv.log"
exec /bin/mv "$@"
EOF
# jq double: logs the arguments, then runs the real jq (the encoding is applied).
REALJQ="$(command -v jq)"
printf '#!/bin/bash\necho "$*" >> "$SANDBOX/jq.log"\nexec %s "$@"\n' "$REALJQ" > "$SANDBOX/bin/jq"
chmod +x "$SANDBOX/bin/pigz" "$SANDBOX/bin/fogzchunk" "$SANDBOX/bin/partclone.extfs" "$SANDBOX/bin/mv" "$SANDBOX/bin/jq"

# One hostinfo reply, in the shape hostinfo.php prints: a statement per field,
# the value through escapeshellarg(). $1 = file. $2..$4 = up url pin token. A
# value of "-" leaves the statement out. The four deploy names are always there.
mkreply() {
    local out="$1" u="${2-$URL}" p="${3-$PIN}" t="${4-$TOKEN}"
    {
        printf '[[ -z $mac ]] && export mac=%s\n' "'02:00:00:00:0e:11'"
        printf '[[ -z $hostdesc ]] && export hostdesc=%s\n' "'plain'"
        printf "[[ -z \$fogcontenturl ]] && export fogcontenturl=''\n"
        printf "[[ -z \$fogcontentpin ]] && export fogcontentpin=''\n"
        printf "[[ -z \$fogcontenttoken ]] && export fogcontenttoken=''\n"
        printf "[[ -z \$fogcontentmanifest ]] && export fogcontentmanifest=''\n"
        [[ $u != - ]] && printf '[[ -z $fogcontentupurl ]] && export fogcontentupurl=%s\n' "'$u'"
        [[ $p != - ]] && printf '[[ -z $fogcontentuppin ]] && export fogcontentuppin=%s\n' "'$p'"
        [[ $t != - ]] && printf '[[ -z $fogcontentuptoken ]] && export fogcontentuptoken=%s\n' "'$t'"
    } > "$out"
}

# The prelude every case child runs. handleError records and exits 99.
PRE='
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
handleError() { echo "HANDLEERROR: $1"; exit 99; }
install_reply() { # install_reply <reply file> [up]   (what fetchHostInfo and loadTaskInfo do)
    cp "$1" "$SANDBOX/tmp/hinfo.txt"
    moveReportToken $2
    writeHostInfoOverride
    rm -f "$SANDBOX/tmp/hinfo.txt"
}
# What bin/fog.upload does after readContentUpVars, with the real functions.
start_upload() {
    install_reply "$SANDBOX/reply.txt" up
    readContentUpVars
    prepareUploadLocation "$SANDBOX/tmp/fogup"
}
'
BASECMD='loglevel=3 web=https://fog.example/fog/ mac=02:00:00:00:0e:11 img=win imgid=7 imgType=n'

# case_run <kernel command line>   (script on stdin) -> OUT, RC
case_run() {
    rm -rf "$SANDBOX/tmp" "$NODE/files"
    mkdir -p "$SANDBOX/tmp"
    rm -f "$SANDBOX/argv.log" "$SANDBOX/requests.log" "$SANDBOX/server.argv" "$SANDBOX/flipped" "$SANDBOX/calls.log" "$SANDBOX/mv.log" "$SANDBOX/jq.log"
    printf '%s\n' "$1" > "$SANDBOX/cmdline"
    local script
    script="$(cat)"
    OUT=$(cd "$SANDBOX" && PATH="$SANDBOX/bin:$PATH" timeout 120 bash -c "$PRE"$'\n'"$script" _ 2>&1)
    RC=$?
}
reqs() { { cat "$SANDBOX/requests.log"; } 2>/dev/null; }
reqcount() { [[ -f $SANDBOX/requests.log ]] || { echo 0; return; }; wc -l < "$SANDBOX/requests.log"; }

mkreply "$SANDBOX/reply.txt"

# ---- 1. contentPut: pieces, offsets, the commit ------------------------------
# 2 pieces of 32 MiB and 5 bytes: three PUTs.
head -c $((2 * 33554432 + 5)) /dev/urandom > "$SANDBOX/big"
BIGSHA=$(sha256sum "$SANDBOX/big"); BIGSHA="${BIGSHA%% *}"
case_run "$BASECMD" <<'EOF'
start_upload
contentPut d1p2.img < "$SANDBOX/big"
echo "rc=$?"
echo "piece_left=$([[ -e $SANDBOX/tmp/fogup/.piece ]] && echo yes || echo no)"
EOF
check "$RC" 0 'contentPut of a 64 MiB + 5 byte stream finishes'
check "$(reqs)" "POST reset path= offset= size= sha= cl=-
PUT put path=d1p2.img offset=0 size= sha= cl=33554432
PUT put path=d1p2.img offset=33554432 size= sha= cl=33554432
PUT put path=d1p2.img offset=67108864 size= sha= cl=5
POST commit path=d1p2.img offset= size=67108869 sha=$BIGSHA cl=-" 'reset, three PUTs with their offsets and Content-Length, then commit with the total size and the SHA-256 of the whole stream'
check "$(cmp "$SANDBOX/big" "$NODE/files/d1p2.img" && echo same)" same 'the node holds the stream byte for byte'
has "$OUT" "piece_left=no" 'the staged piece is removed'
hasnt "$(cat "$SANDBOX/argv.log")" "$TOKEN" 'the token is in no fog.curl argument'
has "$(cat "$SANDBOX/argv.log")" "--node-pin $PIN" 'every node request uses the node pin'

printf 'mbr bytes\n' > "$SANDBOX/small"
# The same stream through a pipe (what the capture does): pieces fill from short reads.
case_run "$BASECMD" <<'EOF'
start_upload
cat "$SANDBOX/big" | contentPut d1p2.img
echo "rc=$?"
EOF
check "$RC" 0 'contentPut of a 64 MiB + 5 byte stream through a pipe finishes'
check "$(reqs | awk '{print $1, $2, $4, $7}')" "POST reset offset= cl=-
PUT put offset=0 cl=33554432
PUT put offset=33554432 cl=33554432
PUT put offset=67108864 cl=5
POST commit offset= cl=-" 'through a pipe: three pieces with their offsets, then commit'
check "$(reqs | tail -1 | awk '{print $5, $6}')" "size=67108869 sha=$BIGSHA" 'through a pipe: commit carries the total size and the SHA-256 of the source'
check "$(cmp "$SANDBOX/big" "$NODE/files/d1p2.img" && echo same)" same 'through a pipe: the committed bytes equal the source bytes'

# The path= value is URL-encoded with jq @uri, as contentFileUrl() does, and a
# name the node refuses fails before any request.
case_run "$BASECMD" <<'EOF'
start_upload
contentPut d1.mbr < "$SANDBOX/small"
EOF
has "$(cat "$SANDBOX/jq.log" 2>/dev/null)" '--arg p d1.mbr' 'path= goes through the jq @uri encoding'
for bad in 'a b' 'a&b' '.hidden' '-x' 'a/b' "$(printf 'a%.0s' {1..129})"; do
    case_run "$BASECMD" <<EOF
start_upload
contentPut '$bad' < "\$SANDBOX/small"
echo "not reached"
EOF
    check "$RC" 99 "the name '${bad:0:12}' fails the task"
    has "$OUT" "HANDLEERROR: Capture upload of '$bad' refused" "the name '${bad:0:12}' is named in the message"
    check "$(reqs)" "POST reset path= offset= size= sha= cl=-" "the name '${bad:0:12}' makes no request after reset"
done

# ---- 2. a stream of no bytes: one zero-byte PUT, then commit -----------------
: > "$SANDBOX/empty"
case_run "$BASECMD" <<'EOF'
start_upload
contentPut d1.original.fstypes < "$SANDBOX/empty"
echo "rc=$?"
EOF
check "$(reqs)" "POST reset path= offset= size= sha= cl=-
PUT put path=d1.original.fstypes offset=0 size= sha= cl=0
POST commit path=d1.original.fstypes offset= size=0 sha=$EMPTYSHA cl=-" 'an empty file is one zero-byte PUT at offset 0, then commit'
check "$(wc -c < "$NODE/files/d1.original.fstypes")" 0 'the empty file arrives on the node'

# ---- 3. a node that changes one byte -----------------------------------------
printf 'mbr bytes\n' > "$SANDBOX/small"
NODE_FLIP=d1.mbr case_run "$BASECMD" <<'EOF'
start_upload
contentPut d1.mbr < "$SANDBOX/small"
echo "not reached"
EOF
check "$RC" 99 'a one-byte change fails the task'
has "$OUT" "HANDLEERROR: Capture upload of d1.mbr to storage node 10.0.0.5" 'the message names the file and the node'
has "$OUT" "HTTP 409" 'the message names the status of the 409 on commit'
hasnt "$OUT" "not reached" 'the task stops at the 409'
check "$(reqs | tail -1)" "POST commit path=d1.mbr offset= size=10 sha=$(sha256sum < "$SANDBOX/small" | cut -d' ' -f1) cl=-" 'commit was the last request'

# ---- 4. 401, 503, 413, 409 and a curl failure on put ------------------------
for c in 401 503 413 409 411; do
    NODE_CODE_put=$c case_run "$BASECMD" <<'EOF'
start_upload
contentPut d1.mbr < "$SANDBOX/small"
echo "not reached"
EOF
    check "$RC" 99 "a $c from put fails the task"
    has "$OUT" "d1.mbr" "the $c message names the file"
    has "$OUT" "HTTP $c" "the $c message names the status"
    hasnt "$(reqs)" "commit" "no commit follows a $c on put"
done
NODE_CODE_reset=503 case_run "$BASECMD" <<'EOF'
start_upload
echo "not reached"
EOF
check "$RC" 99 'a 503 from reset fails the task: no NFS fallback'
has "$OUT" "HTTP 503" 'the reset message names the status'
hasnt "$OUT" "not reached" 'the capture does not start after a failed reset'
NODE_CURL_RC=7 case_run "$BASECMD" <<'EOF'
start_upload
echo "not reached"
EOF
check "$RC" 99 'a curl failure fails the task'
has "$OUT" "curl exit 7" 'the message carries the curl exit status'

# ---- 5. contentPutStream: names ---------------------------------------------
head -c 250 /dev/urandom > "$SANDBOX/s250"
head -c 200 /dev/urandom > "$SANDBOX/s200"
case_run "$BASECMD" <<'EOF'
start_upload
contentPutStream d1p2.img bare 100 < "$SANDBOX/s250"
EOF
check "$(reqs | grep -v 'POST reset' | grep PUT | awk '{print $3, $4, $7}')" "path=d1p2.img offset=0 cl=100
path=d1p2.img.001 offset=0 cl=100
path=d1p2.img.002 offset=0 cl=50" 'a split stream: the first file is the bare name, then .001 and .002'
check "$(cat "$NODE/files/d1p2.img" "$NODE/files/d1p2.img.001" "$NODE/files/d1p2.img.002" | cmp - "$SANDBOX/s250" && echo same)" same 'the split files make the stream'
case_run "$BASECMD" <<'EOF'
start_upload
contentPutStream d1p2.img bare 100 < "$SANDBOX/s200"
EOF
check "$(ls "$NODE/files" | tr '\n' ' ')" "d1p2.img d1p2.img.001 " 'a stream of an exact multiple makes no trailing empty file'
case_run "$BASECMD" <<'EOF'
start_upload
contentPutStream win "" 100 < "$SANDBOX/s250"
EOF
check "$(ls "$NODE/files" | tr '\n' ' ')" "win.000 win.001 win.002 " 'without "bare" the files are .000, .001, .002 (a dd image)'
case_run "$BASECMD" <<'EOF'
start_upload
contentPutStream d1p1.img bare < "$SANDBOX/small"
EOF
check "$(ls "$NODE/files" | tr '\n' ' ')" "d1p1.img " 'an unsplit stream is the one bare file'

# ---- 6. contentPutStaged: the small files after the capture ------------------
case_run "$BASECMD" <<'EOF'
start_upload
printf 'a\n' > "$SANDBOX/tmp/fogup/d1.partitions"
: > "$SANDBOX/tmp/fogup/d1.has_grub"
printf 'm\n' > "$SANDBOX/tmp/fogup/d1.mbr"
contentPutStaged
echo "left=$(ls "$SANDBOX/tmp/fogup" | wc -l)"
EOF
check "$(ls "$NODE/files" | tr '\n' ' ')" "d1.has_grub d1.mbr d1.partitions " 'every staged file, empty ones too, arrives on the node'
has "$OUT" "left=0" 'the staged files are removed after they are sent'

# ---- 7. uploadFormat: nothing on disk, the right names, the right split ------
for f in 6 5 4 3 2 1; do
    case_run "$BASECMD imgFormat=$f PIGZ_COMP=-6" <<'EOF'
start_upload
contentPutStream() { echo "$*" > "$SANDBOX/stream.args"; cat > /dev/null; }
printf 'data' > "$SANDBOX/data"
uploadFormat "$SANDBOX/tmp/fifo1" "$SANDBOX/tmp/fogup/d1p2.img" bare
cat "$SANDBOX/data" > "$SANDBOX/tmp/fifo1"
wait $formatPID
echo "on_disk=$(ls "$SANDBOX/tmp/fogup" | tr '\n' ' ')"
EOF
    case $f in 6|4|2) want="d1p2.img bare 209715200" ;; *) want="d1p2.img bare" ;; esac
    check "$(cat "$SANDBOX/stream.args")" "$want" "format $f: the name, bare, and the 200 MiB split only for formats 6, 4 and 2"
    has "$OUT"$'\n' "on_disk="$'\n' "format $f: no output file is written to the staging folder"
done
case_run "$BASECMD imgFormat=1 PIGZ_COMP=-6" <<'EOF'
start_upload
contentPutStream() { echo "[$*]" > "$SANDBOX/stream.args"; cat > /dev/null; }
uploadFormat "$SANDBOX/tmp/fifo1" "$SANDBOX/tmp/fogup/win"
printf 'x' > "$SANDBOX/tmp/fifo1"
wait $formatPID
EOF
check "$(cat "$SANDBOX/stream.args")" "[win ]" 'a dd image (no "bare") keeps .000 as on NFS'

# ---- 8. savePartclone and savePartition: no mv of a file that is not on disk -
printf 'partition data' > "$SANDBOX/pdata"
export PARTCLONE_DATA="$SANDBOX/pdata"
case_run "$BASECMD imgFormat=5 PIGZ_COMP=-6" <<'EOF'
start_upload
savePartclone /dev/fake "$SANDBOX/tmp/fogup/d1p1.img" extfs
echo "rc=$?"
EOF
check "$(ls "$NODE/files" | tr '\n' ' ')" "d1p1.img " 'savePartclone: the node gets d1p1.img, not d1p1.img.000'
check "$(cat "$NODE/files/d1p1.img")" "partition data" 'savePartclone: the node holds the stream'
check "$(cat "$SANDBOX/mv.log" 2>/dev/null)" "" 'savePartclone: no rename of a .000 file that is not on disk'
case_run "$BASECMD imgFormat=6 PIGZ_COMP=-6" <<'EOF'
start_upload
getPartitionNumber() { part_number=2; }
fsTypeSetting() { fstype=extfs; }
getPartType() { parttype=0x83; }
imgPartitionType=all
savePartition /dev/fake2 1 "$SANDBOX/tmp/fogup"
echo "rc=$?"
EOF
check "$(ls "$NODE/files" | tr '\n' ' ')" "d1p2.img " 'savePartition: the node gets d1p2.img'
check "$(cat "$SANDBOX/mv.log" 2>/dev/null)" "" 'savePartition: no rename of a .000 file that is not on disk'
has "$OUT" "Image Captured" 'savePartition reports the capture as done'
# A failed put in the background pipeline: one handleError, with the file and the
# status, from the capture path. contentPut() itself calls none there.
for site in savePartclone savePartition; do
    if [[ $site == savePartclone ]]; then
        call='savePartclone /dev/fake "$SANDBOX/tmp/fogup/d1p1.img" extfs'
        file=d1p1.img
    else
        call='getPartitionNumber() { part_number=2; }; fsTypeSetting() { fstype=extfs; }; getPartType() { parttype=0x83; }; imgPartitionType=all; savePartition /dev/fake2 1 "$SANDBOX/tmp/fogup"'
        file=d1p2.img
    fi
    NODE_CODE_put=503 case_run "$BASECMD imgFormat=5 PIGZ_COMP=-6" <<EOF
start_upload
$call
echo "not reached"
EOF
    check "$RC" 99 "$site: a failed put in the pipeline fails the capture"
    check "$(printf '%s\n' "$OUT" | grep -c HANDLEERROR)" 1 "$site: exactly one handleError"
    has "$OUT" "HANDLEERROR: Capture upload of $file to storage node 10.0.0.5" "$site: the one message names the file and the node"
    has "$OUT" "failed: HTTP 503" "$site: the one message names the status"
    hasnt "$OUT" "Failed to complete capture" "$site: the generic capture message is replaced by the upload's"
    hasnt "$OUT" "Server Disk Space Available" "$site: no blank disk space line"
    has "$(cat "$SANDBOX/tmp/fogup/.error" 2>/dev/null)" "HTTP 503" "$site: the pipeline left its message in the error file"
done
# A capture that fails for another reason (no error file) keeps the generic message.
case_run "$BASECMD imgFormat=5 PIGZ_COMP=-6" <<'EOF'
start_upload
partclone.extfs() { local o=""; while [[ $# -gt 0 ]]; do [[ $1 == -O ]] && o="$2"; shift; done; : > "$o"; return 3; }
savePartclone /dev/fake "$SANDBOX/tmp/fogup/d1p1.img" extfs
EOF
has "$OUT" "HANDLEERROR: Failed to complete capture" 'a capture failure with no upload error keeps the generic message'
hasnt "$OUT" "Server Disk Space Available" 'no disk space line over HTTPS, with or without an upload error'
# The task ends: the header file is still 0600 when the staging folder is
# cleaned up (chmod -R 775 must not touch it).
case_run "$BASECMD type=up" <<'EOF'
start_upload
printf 'm\n' > "$SANDBOX/tmp/fogup/d1.mbr"
killStatusReporter() { echo "hdr_mode=$(stat -c %a "$SANDBOX/tmp/fogup/.hdr")"; }
removeFosSecrets() { :; }
imagePath="$SANDBOX/tmp/fogup"
completeTasking
EOF
has "$OUT" "hdr_mode=600" 'the header file with the token stays 0600 through completeTasking'

# ---- 9. the three lines go to fogcontentup.vars only -------------------------
export TOKEN_UNDER_TEST="$TOKEN"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt" up
echo "continue=[$(cat "$SANDBOX/tmp/hinfo.continue")]"
echo "up_mode=$(stat -c %a "$SANDBOX/tmp/fogcontentup.vars")"
echo "up_lines=$(wc -l < "$SANDBOX/tmp/fogcontentup.vars")"
echo "up_token=$(grep -c "$TOKEN_UNDER_TEST" "$SANDBOX/tmp/fogcontentup.vars")"
echo "deploy_has_up=$(grep -c fogcontentup "$SANDBOX/tmp/fogcontent.vars")"
echo "deploy_lines=$(wc -l < "$SANDBOX/tmp/fogcontent.vars")"
EOF
has "$OUT" "up_mode=600" 'fogcontentup.vars is 0600'
has "$OUT" "up_lines=3" 'fogcontentup.vars holds the three statements'
has "$OUT" "up_token=1" 'the upload token is in fogcontentup.vars'
has "$OUT" "deploy_has_up=0" 'fogcontent.vars holds no fogcontentup line'
has "$OUT" "deploy_lines=4" 'fogcontent.vars still holds exactly the four deploy statements'
hasnt "$OUT" "fogcontent" 'no fogcontent or fogcontentup name is in hinfo.continue'
hasnt "$OUT" "$TOKEN" 'the upload token is not in hinfo.continue'
has "$OUT" "export hostdesc='plain'" 'the other statements still reach hinfo.continue'
# A reply to a call that did not ask never replaces the file: the server sends
# the three names empty, and a call that does not ask leaves its token alone.
mkreply "$SANDBOX/reply.empty" "" "" ""
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt" up
install_reply "$SANDBOX/reply.empty"
cp "$SANDBOX/reply.empty" "$SANDBOX/tmp/hinfo.txt"
splitHostInfoReply "$SANDBOX/tmp/hinfo.txt" /dev/null
echo "after_refetch=$(grep -c "$TOKEN_UNDER_TEST" "$SANDBOX/tmp/fogcontentup.vars")"
readContentUpVars
echo "on=$(contentUpOn && echo yes || echo no)"
EOF
has "$OUT" "after_refetch=1" 'a plain write and a re-fetch leave the upload token in place'
has "$OUT" "on=yes" 'the upload values still read after those calls'
# hostInfoStatements itself: the default target is /dev/null, and the override.
case_run "$BASECMD" <<'EOF'
hostInfoStatements split "$SANDBOX/tmp/deploy.vars" "$SANDBOX/reply.txt" > "$SANDBOX/tmp/out.txt"
echo "default_file=$([[ -e $SANDBOX/tmp/fogcontentup.vars ]] && echo yes || echo no)"
echo "stdout_up=$(grep -c fogcontentup "$SANDBOX/tmp/out.txt")"
echo "deploy_up=$(grep -c fogcontentup "$SANDBOX/tmp/deploy.vars")"
hostInfoStatements split "$SANDBOX/tmp/deploy.vars" "$SANDBOX/reply.txt" "$SANDBOX/tmp/up.vars" > "$SANDBOX/tmp/out.txt"
echo "given_up=$(grep -c fogcontentup "$SANDBOX/tmp/up.vars")"
EOF
has "$OUT" "default_file=no" 'hostInfoStatements writes no fogcontentup file by default'
has "$OUT" "stdout_up=0" 'hostInfoStatements prints no fogcontentup line'
has "$OUT" "deploy_up=0" 'hostInfoStatements writes no fogcontentup line to the deploy file'
has "$OUT" "given_up=3" 'hostInfoStatements writes the three lines to the file a caller passes'
# The token mode (moveReportToken, in fetchHostInfo) takes the three lines out
# of the reply: hinfo.txt and hinfo.txt.new never hold one.
case_run "$BASECMD" <<'EOF'
cp "$SANDBOX/reply.txt" "$SANDBOX/tmp/hinfo.txt"
moveReportToken up
echo "up_file=$(grep -c fogcontentup "$SANDBOX/tmp/fogcontentup.vars")"
echo "up_mode=$(stat -c %a "$SANDBOX/tmp/fogcontentup.vars")"
echo "hinfo_up=$(grep -c fogcontentup "$SANDBOX/tmp/hinfo.txt")"
echo "hinfo_new=$([[ -e $SANDBOX/tmp/hinfo.txt.new ]] && echo yes || echo no)"
echo "hinfo_keeps=$(grep -c "export hostdesc=" "$SANDBOX/tmp/hinfo.txt")"
rm -f "$SANDBOX/tmp/fogcontentup.vars"
cp "$SANDBOX/reply.txt" "$SANDBOX/tmp/hinfo.txt"
moveReportToken
echo "plain_file=$([[ -e $SANDBOX/tmp/fogcontentup.vars ]] && echo yes || echo no)"
echo "plain_hinfo_up=$(grep -c fogcontentup "$SANDBOX/tmp/hinfo.txt")"
echo "token_anywhere=$(grep -l "$TOKEN_UNDER_TEST" "$SANDBOX"/tmp/hinfo* 2>/dev/null | wc -l)"
EOF
has "$OUT" "up_file=3" 'the call that asked has its three lines in fogcontentup.vars'
has "$OUT" "up_mode=600" 'that file is 0600'
has "$OUT" "hinfo_up=0" 'hinfo.txt holds no fogcontentup line after the call that asked'
has "$OUT" "hinfo_new=no" 'hinfo.txt.new is gone'
has "$OUT" "hinfo_keeps=1" 'the other statements stay in hinfo.txt'
has "$OUT" "plain_file=no" 'a call that did not ask writes no fogcontentup.vars'
has "$OUT" "plain_hinfo_up=0" 'hinfo.txt holds no fogcontentup line after a call that did not ask'
has "$OUT" "token_anywhere=0" 'no hinfo* file holds the upload token'

# ---- 10. readContentUpVars: shapes, and never exported -----------------------
case_run "$BASECMD cuToken=x cuUrl=y" <<'EOF'
install_reply "$SANDBOX/reply.txt" up
readContentUpVars
echo "rc=$?"
echo "url=[$cuUrl] pin=[$cuPin] token=[$cuToken]"
echo "env_has=$(env | grep -c -e cuToken -e cuUrl -e cuPin -e fogcontent)"
for n in cuToken cuUrl cuPin fogcontentuptoken fogcontentupurl fogcontentuppin; do
    echo "child_$n=[$(bash -c "echo \"\$$n\"")]"
done
EOF
has "$OUT" "rc=0" 'a good file is offered'
has "$OUT" "url=[$URL] pin=[$PIN] token=[$TOKEN]" 'the three values are parsed'
has "$OUT" "env_has=0" 'no cu* or fogcontent* name is in the environment, even after cuToken=x was on the kernel line'
for n in cuToken cuUrl cuPin fogcontentuptoken fogcontentupurl fogcontentuppin; do
    has "$OUT"$'\n' "child_$n=[]"$'\n' "a child process sees an empty $n"
done
shape() { # shape <label> <expect on|quiet|noisy> <url> <pin> <token>
    mkreply "$SANDBOX/shape.txt" "$3" "$4" "$5"
    case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/shape.txt" up
readContentUpVars
echo "on=$(contentUpOn && echo yes || echo no) url=[$cuUrl] pin=[$cuPin] token=[$cuToken]"
EOF
    case $2 in
        on) has "$OUT" "on=yes url=[$3]" "$1" ;;
        quiet)
            has "$OUT" "on=no url=[] pin=[] token=[]" "$1"
            hasnt "$OUT" "not usable" "$1 (no line: the server offered nothing)"
            ;;
        noisy)
            # Values present but unusable: the server may hold a token, so
            # the task stops instead of capturing over NFS.
            check "$RC" 99 "$1 (the task stops)"
            has "$OUT" "HANDLEERROR: The server's HTTPS upload values are not usable" "$1 (the error says so)"
            hasnt "$OUT" "on=" "$1 (nothing runs after the error)"
            ;;
    esac
}
shape 'a webroot other than fog is accepted' on 'https://node.example/mysite/service/content.php' "$PIN" "$TOKEN"
shape 'a bracketed IPv6 host with a port is accepted' on 'https://[2001:db8::1]:8443/fog/service/content.php' "$PIN" "$TOKEN"
shape 'all three empty is not offered, and says nothing' quiet "" "" ""
shape 'an http URL is not offered' noisy 'http://10.0.0.5/fog/service/content.php' "$PIN" "$TOKEN"
shape 'a URL with another script is not offered' noisy 'https://10.0.0.5/fog/service/other.php' "$PIN" "$TOKEN"
shape 'a .. component is not offered' noisy 'https://10.0.0.5/fog/../service/content.php' "$PIN" "$TOKEN"
shape 'a short pin is not offered' noisy "$URL" "${PIN:1}" "$TOKEN"
shape 'an upper-case token is not offered' noisy "$URL" "$PIN" "${TOKEN^^}"
shape 'only the URL set is not offered' noisy "$URL" "" ""
shape 'a missing token statement is not offered' noisy "$URL" "$PIN" "-"
{ cat "$SANDBOX/reply.txt"; printf "[[ -z \$fogcontentuptoken ]] && export fogcontentuptoken='%s'\n" "$TOKEN"; } > "$SANDBOX/dup.txt"
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/dup.txt" up
readContentUpVars
echo "on=$(contentUpOn && echo yes || echo no) token=[$cuToken]"
EOF
check "$RC" 99 'a duplicate name stops the task'
has "$OUT" "HANDLEERROR: The server's HTTPS upload values are not usable" 'a duplicate name: the error says so'
case_run "$BASECMD" <<'EOF'
install_reply "$SANDBOX/reply.txt" up
echo "export fogcontentupextra='x'" >> "$SANDBOX/tmp/fogcontentup.vars"
readContentUpVars
echo "on=$(contentUpOn && echo yes || echo no) token=[$cuToken]"
EOF
check "$RC" 99 'a stray line stops the task'
has "$OUT" "HANDLEERROR: The server's HTTPS upload values are not usable" 'a stray line: the error says so'
case_run "$BASECMD" <<'EOF'
readContentUpVars
echo "rc=$? on=$(contentUpOn && echo yes || echo no)"
EOF
check "$OUT" "rc=1 on=no" 'no file (an older server, or not asked) is not offered, and says nothing'
case_run "$BASECMD boottype=usb" <<'EOF'
install_reply "$SANDBOX/reply.txt" up
readContentUpVars
echo "on=$(contentUpOn && echo yes || echo no) token=[$cuToken]"
EOF
check "$OUT" "on=no token=[]" 'a USB boot is not offered'
case_run "$BASECMD a;readonly\${IFS}cuToken=x" <<'EOF'
install_reply "$SANDBOX/reply.txt" up
readContentUpVars
echo "on=$(contentUpOn && echo yes || echo no)"
EOF
check "$RC" 99 'a readonly cuToken from the kernel line, with values present, stops the task'
has "$OUT" "HANDLEERROR: The shell cannot hold the server's HTTPS upload values" 'the error says the shell cannot hold the values'

# ---- 11. contentup=1: when, and only on the taskinfo call --------------------
UPCMD='loglevel=3 mac=02:00:00:00:0e:11 ftp= img=win taskinfo=1 fogpin=abc type=up web=https://fog.example/fog/'
loadcase() { # loadcase <kernel line>   -> the fetchHostInfo arguments, one call per line
    case_run "$1" <<'EOF'
fetchHostInfo() {
    echo "$*" >> "$SANDBOX/calls.log"
    # As the real one: a key failure returns before the post; the post of a
    # contentup=1 call first leaves the marker.
    [[ -n $FAIL_KEY ]] && return 1
    [[ $2 == *contentup=1* ]] && : > "$SANDBOX/tmp/fogcontentup.asked"
    [[ -n $FAIL_UP && $2 == *contentup=1* ]] && return 1
    [[ -n $FAIL_ALL ]] && return 1
    cp "$SANDBOX/$REPLY_FILE" "$SANDBOX/tmp/hinfo.txt"
    # What the real fetchHostInfo does with the reply.
    if [[ $2 == *contentup=1* ]]; then moveReportToken up; else moveReportToken; fi
}
eval "$LOAD_PRE"
loadTaskInfo
echo "after_loadTaskInfo"
readContentUpVars
echo "after_readContentUpVars"
EOF
    LC=""
    [[ -f $SANDBOX/calls.log ]] && LC=$(cat "$SANDBOX/calls.log")
}
export REPLY_FILE=reply.txt
loadcase "$UPCMD"
check "$LC" 'strict &taskinfo=1&content=1&contentup=1' 'a capture over https with a pin asks for an upload token'
has "$(cat "$SANDBOX/tmp/fogcontentup.vars" 2>/dev/null)" "fogcontentupurl" 'a good asking leaves the values in fogcontentup.vars'
hasnt "$(cat "$SANDBOX/tmp/hinfo.continue" 2>/dev/null)" "fogcontent" 'a good asking keeps every fogcontent name out of hinfo.continue'
has "$OUT" "after_loadTaskInfo" 'pinned and offered: the task goes on to upload'
hasnt "$OUT" "HANDLEERROR" 'pinned and offered: no error'
check "$([[ -e $SANDBOX/tmp/fogcontentup.asked ]] && echo yes || echo no)" no 'a read reply removes the marker'
loadcase "${UPCMD/type=up/type=down}"
check "$LC" 'strict &taskinfo=1&content=1' 'a deploy does not'
loadcase "${UPCMD/type=up/}"
check "$LC" 'strict &taskinfo=1&content=1' 'no type does not'
loadcase "${UPCMD/https:/http:}"
check "$LC" 'strict &taskinfo=1&content=1' 'web=http:// does not'
loadcase "${UPCMD/fogpin=abc/}"
check "$LC" 'strict &taskinfo=1&content=1' 'no fogpin= does not'
loadcase "$UPCMD boottype=usb"
check "$LC" '' 'a USB boot makes no loadTaskInfo call at all'
export FAIL_UP=1
loadcase "$UPCMD"
unset FAIL_UP
check "$LC" 'strict &taskinfo=1&content=1&contentup=1' 'a failed asking is the one call of the boot: no repeat'
# The server may have minted a token before the reply was lost: an NFS capture
# would then never be moved into place, so the task stops.
# loadTaskInfo() runs in S99fog, where handleError() would skip the reboot, so
# it only returns; fog.upload's readContentUpVars() stops the task.
has "$OUT" "after_loadTaskInfo" 'a failed asking returns from loadTaskInfo (no stop at S99fog level)'
check "$RC" 99 'a failed asking stops the task in fog.upload'
has "$OUT" "HANDLEERROR: Could not read the capture upload settings" 'the error says the upload settings were not read'
hasnt "$OUT" "after_readContentUpVars" 'a failed asking does not go on to capture over NFS'
# A key failure returns before hostinfo.php is posted: nothing was minted, so
# the capture uses NFS with the boot settings, as before.
FAIL_KEY=1 loadcase "$UPCMD"
has "$OUT" "after_readContentUpVars" 'a key failure before the post captures over NFS as before'
hasnt "$OUT" "HANDLEERROR" 'a key failure before the post is no error'
check "$([[ -e $SANDBOX/tmp/fogcontentup.vars ]] && echo yes || echo no)" no 'after a failed asking there is no upload file'
# An earlier boot of the task can have left a token on the server. So fog.upload
# asks once more after such a failure, and only a second key failure means NFS.
askcase() { # askcase <what the second call does: ok, key or post>
    SECOND=$1 case_run "$UPCMD" <<'EOF'
fetchHostInfo() {
    echo "$*" >> "$SANDBOX/calls.log"
    [[ $(wc -l < "$SANDBOX/calls.log") -eq 1 || $SECOND == key ]] && return 1
    : > "$SANDBOX/tmp/fogcontentup.asked"
    [[ $SECOND == post ]] && return 1
    cp "$SANDBOX/$REPLY_FILE" "$SANDBOX/tmp/hinfo.txt"
    moveReportToken up
}
loadTaskInfo
contentUpAskAgain
readContentUpVars
echo "after_readContentUpVars url=${cuUrl:+set}"
contentUpAskAgain
EOF
    check "$(grep -c 'contentup=1' "$SANDBOX/calls.log")" 2 "key failure at boot, second asking $1: asked once more, with no repeat"
}
askcase ok
has "$OUT" "after_readContentUpVars url=set" 'key failure at boot, then an offer: the capture uses HTTPS'
hasnt "$OUT" "HANDLEERROR" 'key failure at boot, then an offer: no error'
askcase key
has "$OUT" "after_readContentUpVars url=" 'a key failure at both askings captures over NFS'
hasnt "$OUT" "url=set" 'a key failure at both askings has no upload address'
hasnt "$OUT" "HANDLEERROR" 'a key failure never stops a first capture'
askcase post
has "$OUT" "HANDLEERROR: Could not read the capture upload settings" 'a second asking that fails after the post stops the task'
hasnt "$OUT" "after_readContentUpVars" 'a second asking that fails after the post never uses NFS'
# A failed call that did not ask keeps today's behavior: the boot settings stand.
FAIL_ALL=1 loadcase "${UPCMD/type=up/type=down}"
has "$OUT" "Could not read the task settings" 'a failed deploy call says so and the kernel settings stand'
has "$OUT" "after_loadTaskInfo" 'a failed deploy call goes on'
check "$([[ -e $SANDBOX/tmp/fogcontentup.ended ]] && echo yes || echo no)" no 'a failed deploy call leaves no marker to ask again'
# The outcome of the one call when the server offers nothing.
mkreply "$SANDBOX/reply.nothing" "" "" ""
REPLY_FILE=reply.nothing loadcase "$UPCMD"
has "$OUT" "after_loadTaskInfo" 'values empty: the task goes on, over NFS'
hasnt "$OUT" "HANDLEERROR" 'values empty: no error'
check "$(grep -c "fogcontentuptoken='[^']" "$SANDBOX/tmp/fogcontentup.vars" 2>/dev/null)" 0 'values empty: no token is kept'
# No other call sends it: contentRefetch() and continueIntoTask() with the same kernel line.
case_run "$UPCMD" <<'EOF'
fetchHostInfo() { echo "$*" >> "$SANDBOX/calls.log"; return 1; }
usleep() { :; }
contentRefetch
continueIntoTask
EOF
check "$(cat "$SANDBOX/calls.log")" 'strict &taskinfo=1&content=1
strict &content=1' 'contentRefetch() and continueIntoTask() never send contentup=1'
# The code lines that name it: the one in readTaskInfo and the check in fetchHostInfo.
codelines=$(grep -n 'contentup=1' "$REPO_LIB/funcs.sh" "$OVERLAY"/bin/* | grep -v '^[^:]*:[0-9]*:[[:space:]]*#' | wc -l)
check "$codelines" 2 'contentup=1 appears in two lines of code: readTaskInfo() and the check in fetchHostInfo()'
# The real fetchHostInfo() sets the marker after its key check and only in the
# contentup=1 branch: a key failure must never stop a capture.
check "$(awk '/^fetchHostInfo\(\) \{/ {f=1} f && /return 1/ && !k {k=NR} f && /fogcontentup.asked/ && !/^[[:space:]]*#/ {print (k && NR > k) ? "after" : "before"; exit}' "$REPO_LIB/funcs.sh")" after 'fetchHostInfo() sets the marker after the key check'
# readTaskInfo makes exactly one fetchHostInfo call: no loop around it.
check "$(awk '/^readTaskInfo\(\) \{/ {f=1} f && /fetchHostInfo/ && !/^[[:space:]]*#/ {n++} f && /^}/ {print n; exit}' "$REPO_LIB/funcs.sh")" 1 'readTaskInfo() calls fetchHostInfo in one place'

# ---- 12. fetchHostInfo: the same call as before, and where the token goes ----
fetchcase() { # fetchcase <post data>
    case_run "$UPCMD" <<EOF
getMACAddresses() { echo 02:00:00:00:0e:11; }
dmidecode() { echo 11111111-2222; }
callServer() { serverBody=\$(printf 'a%.0s' {1..128}); serverReason=""; return 0; }
fetchHostInfo strict "$1"
echo "rc=\$?"
echo "up_file=\$(grep -c fogcontentup "\$SANDBOX/tmp/fogcontentup.vars" 2>/dev/null)"
echo "hinfo_up=\$(grep -c fogcontentup "\$SANDBOX/tmp/hinfo.txt")"
EOF
    FC=$(cat "$SANDBOX/server.argv" 2>/dev/null)
}
fetchcase '&taskinfo=1&content=1&contentup=1'
has "$FC" '-Ls -o' 'the contentup=1 call is the plain fog.curl call'
hasnt "$FC" '--strict' 'the contentup=1 call is not --strict: one call, no repeat'
has "$OUT" 'up_file=3' 'the contentup=1 call puts the three lines in fogcontentup.vars'
has "$OUT" 'hinfo_up=0' 'the contentup=1 call leaves none in hinfo.txt'
fetchcase '&taskinfo=1&content=1'
hasnt "$FC" '--strict' 'a call without contentup=1 is not --strict'
has "$OUT" 'hinfo_up=0' 'a call without contentup=1 leaves none in hinfo.txt'
hasnt "$OUT" 'up_file=3' 'a call without contentup=1 writes no fogcontentup.vars'
fetchcase '&content=1'
hasnt "$FC" 'contentup' 'a plain content=1 call does not ask'

# ---- 13. fog.upload decides before the mount, and the cleanup ----------------
l_read=$(grep -n '^if readContentUpVars; then' "$UPLOAD_SCRIPT" | head -1 | cut -d: -f1)
l_mount=$(grep -n '\. /bin/fog\.mount$' "$UPLOAD_SCRIPT" | head -1 | cut -d: -f1)
l_check=$(grep -n '\. /bin/fog\.checkmount$' "$UPLOAD_SCRIPT" | head -1 | cut -d: -f1)
l_size=$(grep -n '\. /bin/fog\.checkmountdrivesize$' "$UPLOAD_SCRIPT" | head -1 | cut -d: -f1)
l_else=$(grep -n '^else$' "$UPLOAD_SCRIPT" | head -1 | cut -d: -f1)
l_fi=$(grep -n '^fi$' "$UPLOAD_SCRIPT" | head -1 | cut -d: -f1)
if [[ -z $l_read || -z $l_mount || -z $l_check || -z $l_size || -z $l_else || -z $l_fi ]]; then
    echo "FAIL: could not find readContentUpVars, the mount lines or the else/fi in fog.upload"
    fails=$((fails + 1))
elif ((l_read < l_else && l_else < l_mount && l_mount < l_check && l_check < l_size && l_size < l_fi)); then
    :
else
    echo "FAIL: fog.upload must run readContentUpVars first, and source fog.mount, fog.checkmount and fog.checkmountdrivesize only in its else branch"
    fails=$((fails + 1))
fi
check "$(grep -c 'imagePath="\$contentUpDir"' "$UPLOAD_SCRIPT")" 1 'fog.upload stages in the one staging folder variable when offered'
check "$(grep -c '/tmp/fogup' "$UPLOAD_SCRIPT")" 0 'fog.upload names no literal staging folder'
check "$(grep -v '^[[:space:]]*#' "$REPO_LIB/funcs.sh" | grep -c '/tmp/fogup[^c]')" 1 'funcs.sh names the staging folder once (contentUpDir)'
case_run "$BASECMD" <<'EOF'
start_upload
printf 'x' > "$SANDBOX/tmp/fogup/d1.mbr"
contentCleanup
echo "vars=$([[ -e $SANDBOX/tmp/fogcontentup.vars ]] && echo yes || echo no)"
echo "stage=$([[ -e $SANDBOX/tmp/fogup ]] && echo yes || echo no)"
echo "token=[${cuToken-unset}] url=[${cuUrl-unset}]"
echo "on=$(contentUpOn && echo yes || echo no)"
EOF
has "$OUT" "vars=no" 'contentCleanup removes fogcontentup.vars'
has "$OUT" "stage=no" 'contentCleanup removes the staging folder and the header file'
has "$OUT" "token=[unset] url=[unset]" 'contentCleanup unsets the cu* variables'
has "$OUT" "on=no" 'the upload is off after the cleanup'

# ---- 14. a capture that is started again in the same boot --------------------
# handleError() removes the upload settings, but the server can still hold the
# token. Then an NFS capture is lost, or a partial HTTPS capture replaces the
# good image. So the next fog.upload asks again before it chooses HTTPS or NFS.
#
# The real top of fog.upload runs, up to fog.checkimgvar, with the real
# handleError(), contentCleanup() and fetchHostInfo(). The fog.* scripts that it
# sources are doubles that only log, so nothing is mounted. Every step is a new
# shell on one /tmp, as on a client.
cat > "$SANDBOX/upload-lib.sh" <<'EOF'
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
getMACAddresses() { echo 02:00:00:00:0e:11; }
dmidecode() { echo 11111111-2222; }
callServer() {
    serverReason=""
    serverBody=$(printf 'a%.0s' {1..128})
    [[ -z $KEY_REFUSED ]] || serverBody="Host token is currently in use"
}
# What handleError() does besides the cleanup: disks, the report, the reboot.
for name in resetTerminal closeLayer closeClearKeyPart closeLuks restoreSourceTableOnError \
    restoreHybridSourceOnError growSourceBackOnError reportToServer printClientAddresses usleep debugPause; do
    eval "$name() { :; }"
done
unset name
# prepareUploadLocation() runs chmod -R and rm -Rf on its folder. On a wrong
# choice (what these cases look for) that is the NFS path, and a computer that
# runs this check can have a real /images. So it never leaves the sandbox.
eval "real_$(declare -f prepareUploadLocation)"
prepareUploadLocation() {
    [[ $1 == "$SANDBOX"/* ]] || { echo "outside the sandbox: $1"; exit 98; }
    real_prepareUploadLocation "$@"
}
EOF
for name in checkin mount checkmount checkmountdrivesize; do
    printf 'echo "%s" >> "$SANDBOX/events.log"\n' "$name" > "$SANDBOX/double.fog.$name"
done
# Without this line, or with a real script left in, the cases would run the rest
# of fog.upload with the tools of this computer. So stop here then.
grep -qx '\. /bin/fog\.checkimgvar' "$UPLOAD_SCRIPT" || { echo "FAIL: fog.upload has no '. /bin/fog.checkimgvar' line"; exit 1; }
awk '/^\. \/bin\/fog\.checkimgvar$/ {exit} {print}' "$UPLOAD_SCRIPT" \
    | sed -e "s#\"/images/#\"$SANDBOX/images/#" \
        -e "s#\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/upload-lib.sh#" \
        -e "s#\. /bin/fog\.#. $SANDBOX/double.fog.#" > "$SANDBOX/upload-head.sh"
if grep '\. /' "$SANDBOX/upload-head.sh" | grep -vF ". $SANDBOX/"; then
    echo "FAIL: the top of fog.upload sources a real script"
    exit 1
fi

step() { # step <script>   -> OUT, RC
    OUT=$(cd "$SANDBOX" && PATH="$SANDBOX/bin:$PATH" timeout 120 bash -c "$1" _ 2>&1 </dev/null)
    RC=$?
}
boot() { # boot <kernel line>   (what S99fog does; empties /tmp and the logs)
    case_run "$1" <<<':'
    rm -f "$SANDBOX/events.log" "$SANDBOX/server.argv"
    step '. "$SANDBOX/upload-lib.sh"; loadTaskInfo'
}
upload() { # upload <what the capture does after the choice>   (one run of fog.upload)
    rm -f "$SANDBOX/events.log" "$SANDBOX/requests.log" "$SANDBOX/server.argv"
    step ". \"\$SANDBOX/upload-head.sh\"; echo \"chose=\$imagePath\"; $1"
    EV=$(cat "$SANDBOX/events.log" 2>/dev/null)
}
# The hostinfo.php requests of the last step, and those that asked for a token.
asked() { { cat "$SANDBOX/server.argv"; } 2>/dev/null | grep -c "$1"; }
marker() { [[ -e $SANDBOX/tmp/fogcontentup.ended ]] && echo yes || echo no; }
SEND='prepareUploadLocation "$imagePath"; contentPut d1p1.img < "$SANDBOX/small"; '
DROP="$SEND"'handleError "the network dropped"'
NFSRUN='checkin
mount
checkmount
checkmountdrivesize'
ASKFAIL='FOG could not get new upload settings from the server, so nothing was captured. Check the network and that the task is still active, then start the capture again.'
TOKEN2="$(printf 'cd%.0s' {1..32})"
mkreply "$SANDBOX/reply.first"
mkreply "$SANDBOX/reply.second" "$URL" "$PIN" "$TOKEN2"
printf 'Invalid tasking!\n' > "$SANDBOX/reply.error"
use_reply() { cp "$SANDBOX/reply.$1" "$SANDBOX/reply.txt"; }

# The boot and the first run: one request in all, as before.
use_reply first
boot "$UPCMD"
check "$(asked 'contentup=1')" 1 'the boot asks for an upload token once'
upload "$DROP"
check "$(asked .)" 0 'a first run sends no second hostinfo.php request'
check "$EV" checkin 'a first run with an offer mounts nothing'
has "$OUT" "chose=$SANDBOX/tmp/fogup" 'a first run with an offer captures over HTTPS'
check "$RC" 1 'the first run ends in handleError'
check "$(marker)" yes 'handleError in a capture leaves the marker'
check "$(cat "$SANDBOX/tmp/fogcontentup.ended")" '' 'the marker holds nothing'
check "$([[ -e $SANDBOX/tmp/fogcontentup.vars ]] && echo yes || echo no)" no 'handleError still removes the upload settings'

# A failed asking: nothing is captured, and the marker stays. The key can be
# refused, the post can fail, or the body can be an error text.
failed_ask() { # failed_ask <label>
    check "$RC" 1 "$1: the capture stops"
    has "$OUT" "$ASKFAIL" "$1: the error says what to do"
    hasnt "$OUT" "chose=" "$1: no transport is chosen"
    check "$EV" checkin "$1: nothing is mounted"
    check "$(reqcount)" 0 "$1: nothing is sent to the storage node"
    check "$([[ -e $SANDBOX/tmp/fogup ]] && echo yes || echo no)" no "$1: nothing is staged"
    check "$(marker)" yes "$1: the marker stays"
}
KEY_REFUSED=1 upload "$DROP"
failed_ask 'a refused host key'
check "$(asked .)" 0 'a refused host key: hostinfo.php is not asked'
export SERVER_CURL_RC=7
upload "$DROP"
unset SERVER_CURL_RC
failed_ask 'a failed post'
check "$(asked 'contentup=1')" 1 'a failed post: one request, no repeat'
use_reply error
upload "$DROP"
failed_ask 'an error body'

# The next run asks again, gets a new token and uses HTTPS with it.
use_reply second
export NODE_TOKEN="$TOKEN2"
upload "$DROP"
check "$(asked 'contentup=1')" 1 'a second run sends contentup=1 once'
check "$(asked .)" 1 'a second run sends one hostinfo.php request'
has "$(cat "$SANDBOX/server.argv" 2>/dev/null)" '&taskinfo=1&content=1&contentup=1' 'a second run asks as the boot does'
check "$EV" checkin 'a second run with an offer mounts nothing'
has "$OUT" "chose=$SANDBOX/tmp/fogup" 'a second run with an offer captures over HTTPS'
check "$(reqs | awk '{print $1, $2}')" 'POST reset
PUT put
POST commit' 'a second run uploads with the new token'
check "$(grep -c "fogcontent" "$SANDBOX/tmp/hinfo.continue")" 0 'a second run keeps every fogcontent name out of hinfo.continue'

# A third run asks again. This one ends well, and leaves the marker too.
upload "$SEND"'echo "marker=$(ls "$SANDBOX/tmp" | grep -c "^fogcontentup.ended$")"; contentCleanup'
check "$RC" 0 'a third run ends well'
check "$(asked 'contentup=1')" 1 'a third run asks again'
has "$OUT" 'marker=0' 'a good reply removes the marker'
check "$(marker)" yes 'a capture that ended well leaves the marker'

# An empty offer: the server cleared the token, so NFS is right.
use_reply nothing
upload 'handleError "stop"'
check "$(asked 'contentup=1')" 1 'an empty offer: asked once'
check "$EV" "$NFSRUN" 'an empty offer: the second run uses NFS'
has "$OUT" "chose=$SANDBOX/images/" 'an empty offer: the image path is the NFS one'

# Ctrl-C runs no cleanup: the settings stay, so the next run needs no request.
use_reply first
export NODE_TOKEN="$TOKEN"
boot "$UPCMD"
check "$(marker)" no 'the boot starts with no marker'
upload "$SEND"'exit 130'
check "$(marker)" no 'an interrupted run leaves no marker'
upload "$SEND"
check "$(asked .)" 0 'after an interrupted run: no new request'
check "$EV" checkin 'after an interrupted run: still HTTPS'

# loadTaskInfo() removes an old marker, as it removes the other files. The call
# fails after its post here: a key failure would leave a new one (section 11).
case_run "$UPCMD" <<'EOF'
: > "$SANDBOX/tmp/fogcontentup.ended"
fetchHostInfo() { : > "$SANDBOX/tmp/fogcontentup.asked"; return 1; }
loadTaskInfo
EOF
check "$(marker)" no 'loadTaskInfo removes the marker'

# A server without taskinfo=1 gave this boot no token, so nothing asks later.
case_run "${UPCMD/taskinfo=1 /}" <<<'contentCleanup'
check "$(marker)" no 'the end of a capture on an older server leaves no marker'
case_run "$UPCMD" <<<'contentCleanup'
check "$(marker)" yes 'the end of a capture on a server that gives tokens leaves the marker'

# No marker where FOS never asks for a token, so those runs stay as they were.
for line in "${UPCMD/type=up/type=down}" "$UPCMD boottype=usb" "${UPCMD/https:/http:}" "${UPCMD/fogpin=abc/}"; do
    case_run "$line" <<<'contentCleanup'
    check "$(marker)" no "no marker with: $line"
done
use_reply nothing
boot "${UPCMD/https:/http:}"
upload 'handleError "stop"'
upload 'handleError "stop"'
check "$(asked .)" 0 'an http:// server: a second run sends no request'
check "$EV" "$NFSRUN" 'an http:// server: a second run uses NFS as before'
use_reply first

if [[ $fails -gt 0 ]]; then
    echo "FAILED: $fails"
    exit 1
fi
echo "content-put: all checks passed"
exit 0
