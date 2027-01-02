#!/bin/bash
#
# In one boot, after FOS asked hostinfo.php with contentup=1, it does not ask
# again without contentup=1 before the capture ends (fogproject#4130).
#
#   tests/checks/upload-token-kept.sh
#
# The server ends the upload token of the task on such a call. The capture then
# cannot send its files any more, and it can end with old files in the image.
#
# So every caller of fetchHostInfo(), and of the functions that call it, is in the
# list below, with the reason why it is safe. A new caller fails here: show that it cannot run between the request
# of a capture and its end, or that it sends contentup=1, then add it.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

export SANDBOX
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/tmp" "$SANDBOX/bin"

fails=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"
    else
        echo "FAIL: $1 ($2)"
        fails=$((fails + 1))
    fi
}

# <file> <function, or - for none> <what it calls>
#
# bin/fog                a USB boot, and that one never asks with contentup=1
# confirmHostByCards     runs in fetchHostInfo before the first request of the
#                        boot, and once per boot: /tmp/foghost.mac or
#                        /tmp/fog.nohost ends it
# contentRefetch         a deploy only: fog.download and stageContentImage
# continueIntoFirmware   after a completed deploy only
# continueIntoTask       after a registration, into a deploy
# goIsForThisTask        a wipe or a password reset only
# readTaskInfo           sends contentup=1 for a capture: loadTaskInfo at the boot
#                        and contentUpAskAgain before a second one
# captureOsBeforeCheckin only after a capture of this boot completed, and it also
#                        sends contentup=1 when the boot did, so no live token ends
LIST="bin/fog - fetchHostInfo
bin/fog.auto.reg - continueIntoTask
bin/fog.download - contentRefetch
bin/fog.man.reg - continueIntoTask
bin/fog.replacehost - continueIntoTask
etc/init.d/S99fog - continueIntoFirmware
usr/share/fog/lib/capture-os.sh captureOsBeforeCheckin readTaskInfo
usr/share/fog/lib/funcs.sh confirmHostByCards hostinfo.php
usr/share/fog/lib/funcs.sh contentRefetch fetchHostInfo
usr/share/fog/lib/funcs.sh contentUpAskAgain readTaskInfo
usr/share/fog/lib/funcs.sh continueIntoFirmware fetchHostInfo
usr/share/fog/lib/funcs.sh continueIntoTask fetchHostInfo
usr/share/fog/lib/funcs.sh fetchHostInfo hostinfo.php
usr/share/fog/lib/funcs.sh goIsForThisTask fetchHostInfo
usr/share/fog/lib/funcs.sh loadTaskInfo readTaskInfo
usr/share/fog/lib/funcs.sh readTaskInfo fetchHostInfo
usr/share/fog/lib/funcs.sh stageContentImage contentRefetch
usr/share/fog/lib/funcs.sh stageContentImage contentRefetch"
callers=$(
    cd "$OVERLAY" || exit 1
    names='fetchHostInfo|readTaskInfo|contentRefetch|continueIntoTask|continueIntoFirmware|hostinfo[.]php'
    grep -rlE "$names" . | while IFS= read -r f; do
        awk -v f="${f#./}" -v names="$names" '
            /^[ \t]*#/ { next }
            { sub(/[ \t]#[ \t].*/, "") }
            /^[A-Za-z_][A-Za-z0-9_]*\(\)/ { fn = $1; sub(/\(.*/, "", fn); next }
            {
                line = $0
                while (match(line, "(^|[^A-Za-z0-9_])(" names ")([^A-Za-z0-9_]|$)")) {
                    name = substr(line, RSTART, RLENGTH)
                    gsub(/^[^A-Za-z]|[^A-Za-z]$/, "", name)
                    print f, (fn == "" ? "-" : fn), name
                    line = substr(line, RSTART + RLENGTH)
                }
            }
            /^[})]/ { fn = "" }' "$f"
    done | LC_ALL=C sort
)
note "every way to hostinfo.php is in the list" "$([[ $callers == "$LIST" ]] || diff <(echo "$LIST") <(echo "$callers"))"

MAC="02:00:00:00:0E:11"
: > "$SANDBOX/cmdline"
cp "$REPO_LIB/partition-funcs.sh" "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/"
# The /tmp rule goes first: the sandbox itself can be under /tmp.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
printf '#!/bin/bash\necho u\n' > "$SANDBOX/bin/dmidecode"
# fog.curl as hostinfo.php: one line per post.
cat > "$SANDBOX/bin/fog.curl" <<'EOF'
#!/bin/bash
out="" data=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out="$2"; shift ;;
        --data-binary) data="$(cat)"; shift ;;
    esac
    shift
done
echo "$data" >> "$SANDBOX/posts"
echo "[[ -z \$mac ]] && export mac='$MAC'" > "$out"
EOF
chmod +x "$SANDBOX"/bin/*

# boot <script>: runs it in a new shell as a capture that may upload over HTTPS
boot() {
    rm -rf "$SANDBOX/posts" "$SANDBOX/tmp"
    mkdir "$SANDBOX/tmp"
    OUT=$(
        cd "$SANDBOX" || exit 1
        export PATH="$SANDBOX/bin:$PATH" MAC
        bash -c '
            set +u
            . "$SANDBOX/funcs.sh" >/dev/null 2>&1
            getMACAddresses() { echo "$MAC"; }
            callServer() { serverBody=$(printf "ab%.0s" {1..64}); return 0; }
            handleError() { echo "HANDLEERROR: $1"; exit 1; }
            web=https://fog.example/fog/ fogpin=abc taskinfo=1 type=up
            '"$1" 2>&1
    )
}
# asked <number of posts>: that many, and each one with contentup=1
asked() {
    local n up
    n=$(cat "$SANDBOX/posts" 2>/dev/null | grep -c .)
    up=$(cat "$SANDBOX/posts" 2>/dev/null | grep -c '&contentup=1&')
    [[ $n -eq $1 && $up -eq $1 ]] || echo "$up of $n posts carry contentup=1, not $1 of $1: $OUT"
}
boot 'readTaskInfo up; echo "rc=$?"'
note "readTaskInfo for a capture posts contentup=1" "$(asked 1)$([[ $OUT == "rc=0" ]] || echo " $OUT")"
boot 'loadTaskInfo; contentCleanup; contentUpAskAgain; continueIntoFirmware "$SANDBOX/tmp/next.fog"'
note "the boot, a second capture and the end of the task: each post carries it" "$(asked 2)"
boot 'boottype=usb; loadTaskInfo; contentUpWanted && echo wanted'
note "a USB boot never asks with contentup=1" "$(asked 0)$([[ -z $OUT ]] || echo " $OUT")"

echo
echo "failed: $fails"
[[ $fails -eq 0 ]]
