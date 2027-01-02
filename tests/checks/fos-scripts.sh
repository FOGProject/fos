#!/bin/bash
#
# Assertion harness for the scripts FOS runs as root:
# fosScriptsFromServer(), fetchFosScripts(), preparePostInitScripts(),
# finishPostInitScripts() and completeTasking() in funcs.sh, bin/fog,
# bin/fog.download and fog.curl --strict.
#
#   tests/checks/fos-scripts.sh   # run all cases, non-zero on failure
#
# What has to hold:
#
#   * with fosscripts=<group> on the kernel line (or in the hostinfo.php reply
#     of a USB boot) both script trees come from the FOG server and from no
#     share: post-init mounts nothing, and a share that holds a different
#     fog.postinit or fog.postdownload never runs;
#   * a 200 with an empty list stages an empty folder, runs nothing and does not
#     fail the boot;
#   * every failure fails the task through handleError: a 404, a 503, a 413, a
#     size or sha256 mismatch, a cap breach, a bad listing, a curl failure and
#     a fog.curl --strict refusal;
#   * every script request goes through fog.curl --strict, and --strict never
#     uses -k without a pin;
#   * fosscripts is a plain global of 1 to 10 digits, or the boot fails;
#   * with no fosscripts (an older FOG server) FOS reads the share as it did
#     before; an http web= fetches from the FOG server with the same checks;
#   * the post-download tree is fetched before any disk is written, on an NFS
#     deploy and on a multicast deploy, and only that copy is sourced.
#
# Mechanism mirrors tests/checks/https-deploy.sh: a sandbox copy of funcs.sh,
# bin/fog and bin/fog.download with /tmp/, /images and /proc/cmdline rewritten,
# so the real kernel argument import and the real functions run. fog.curl is a
# PATH double that plays the FOG server, mount and umount are doubles.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }
command -v jq >/dev/null || { echo "ERROR: jq is required" >&2; exit 2; }

# A mutation test points these at a copy of the tree it broke.
FUNCS_SRC="${FOS_TEST_FUNCS:-$REPO_LIB/funcs.sh}"
FOG_SRC="${FOS_TEST_FOG:-$OVERLAY/bin/fog}"
DOWNLOAD_SRC="${FOS_TEST_DOWNLOAD:-$OVERLAY/bin/fog.download}"
CURL_SRC="${FOS_TEST_CURL:-$OVERLAY/bin/fog.curl}"

export SANDBOX
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
export STORE="$SANDBOX/store"
mkdir -p "$SANDBOX/bin" "$STORE"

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

# ---- the sandbox library ----------------------------------------------------
cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
[[ -f $REPO_LIB/ipv6-funcs.sh ]] && cp "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/ipv6-funcs.sh"
# The /tmp/ rewrite goes first: the sandbox itself lives under /tmp/.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    -e "s#/imagesinit#$SANDBOX/imagesinit#g" \
    "$FUNCS_SRC" > "$SANDBOX/funcs.sh"
# For fog.download: /images/ is the sandbox share, and completeTasking() sources
# the fog.imgcomplete double.
sed -e "s#/images/#$SANDBOX/images/#g" \
    -e "s#\. /bin/fog\.imgcomplete#. $SANDBOX/bin/fog.imgcomplete#g" \
    "$SANDBOX/funcs.sh" > "$SANDBOX/funcs.dl.sh"
# A USB boot asks hostinfo.php. That call is the outside world: the double
# installs $SANDBOX/usb.reply as the reply, or fails.
sed -e 's#^fetchHostInfo() {#fetchHostInfoReal() {#' "$SANDBOX/funcs.sh" > "$SANDBOX/funcs.usb.sh"
cat >> "$SANDBOX/funcs.usb.sh" <<'EOF'
fetchHostInfo() {
    echo "HOSTINFO" >> "$SANDBOX/events.log"
    hostInfoMac="02:00:00:00:0e:11"
    [[ -f $SANDBOX/usb.reply ]] || return 1
    cp "$SANDBOX/usb.reply" "$SANDBOX/tmp/hinfo.txt"
}
EOF
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#/imagesinit#$SANDBOX/imagesinit#g" \
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs.sh#" \
    "$FOG_SRC" > "$SANDBOX/fogmain"
sed -e "s#^\. $SANDBOX/funcs\.sh#. $SANDBOX/funcs.usb.sh#" "$SANDBOX/fogmain" > "$SANDBOX/fogmain.usb"
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#/images\([/ ]\)#$SANDBOX/images\1#g" \
    -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs.dl.sh#" \
    -e "s#\. /bin/fog\.#. $SANDBOX/bin/fog.#g" \
    -e "s#^findHDDInfo\$#. $SANDBOX/stubs.sh\n&#" \
    "$DOWNLOAD_SRC" > "$SANDBOX/fog.download"
cp "$OVERLAY/bin/fog.checkimgvar" "$SANDBOX/bin/fog.checkimgvar"

# ---- fog.curl as the FOG server ------------------------------------------------
# Every request to service/fosscripts.php is logged with whether it came through
# --strict. Any other request (handleError posts one) is answered empty.
# $FS_CURL_RC makes the call fail before any request, as --strict does when it
# cannot check the TLS key. $FS_LIST_CODE and $FS_FILE_CODE force an HTTP code
# for the listing and for a file, $FS_LISTING serves a listing from a file,
# and $FS_TAMPER serves a file with one byte changed (1 for every file or a path).
cat > "$SANDBOX/bin/fog.curl" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/argv.log"
mode=LOOSE
[[ $1 == --strict ]] && { mode=STRICT; shift; }
out=""; wfmt=""; max=""; url=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out="$2"; shift ;;
        -w) wfmt="$2"; shift ;;
        --max-filesize) max="$2"; shift ;;
        --data|-A) shift ;;
        -*) ;;
        *) url="$1" ;;
    esac
    shift
done
if [[ $url == *service/imagepostdownload.php ]]; then
    echo "IMAGE PLAN $mode" >> "$SANDBOX/events.log"
    printf '%s\n' "$FS_IMAGE_PLAN" > "$out"
    printf '200'
    exit 0
fi
if [[ $url != *service/fosscripts.php* ]]; then
    [[ -n $out ]] && : > "$out"
    [[ -n $wfmt ]] && printf '200'
    exit 0
fi
[[ -n $FS_CURL_RC ]] && exit "$FS_CURL_RC"
echo "$mode $url" >> "$SANDBOX/requests.log"
query="${url#*\?}"
op="${query#op=}"; op="${op%%&*}"
tree="${query#*tree=}"; tree="${tree%%&*}"
group="${query#*group=}"; group="${group%%&*}"
path="${query##*&path=}"
path=$(printf '%b' "${path//%/\\x}")
case $op in
    scripts) echo "SCRIPTS $tree $group" >> "$SANDBOX/events.log" ;;
    script) echo "SCRIPT $tree $path" >> "$SANDBOX/events.log" ;;
esac
dir=""
case $tree in
    postdownload) dir=postdownloadscripts ;;
    postinit) dir=postinitscripts ;;
esac
code=200
src=""
if [[ $op == scripts && -n $FS_LIST_CODE ]]; then
    code="$FS_LIST_CODE"
elif [[ $op == script && -n $FS_FILE_CODE ]]; then
    code="$FS_FILE_CODE"
elif [[ -z $dir ]]; then
    code=404
elif [[ $op == scripts && -n $FS_LISTING ]]; then
    src="$FS_LISTING"
elif [[ $op == scripts ]]; then
    src="$SANDBOX/listing.out"
    if [[ $group == 0 ]]; then
        jq -cn --arg d "$dir" '{dir: $d, files: []}' > "$src"
    elif [[ -d $STORE/$group/$tree ]]; then
        {
            (
                cd "$STORE/$group/$tree" || exit 1
                find . -type f | sed 's#^\./##' | LC_ALL=C sort | while IFS= read -r f; do
                    jq -cn --arg p "$f" --argjson z "$(wc -c < "$f")" --arg s "$(sha256sum "$f" | cut -d' ' -f1)" \
                        '{path: $p, size: $z, sha256: $s}'
                done
            )
        } | jq -cs --arg d "$dir" '{dir: $d, files: .}' > "$src"
    else
        code=404
    fi
else
    src="$STORE/$group/$tree/$path"
    if [[ -n $src && -f $src && ( $FS_TAMPER == 1 || $FS_TAMPER == "$path" ) ]]; then
        { printf 'X'; tail -c +2 "$src"; } > "$SANDBOX/tampered.out"
        src="$SANDBOX/tampered.out"
    fi
fi
[[ $code == 200 && ! -f $src ]] && code=404
if [[ $code == 200 && -n $out ]]; then
    # curl --max-filesize: stop at the cap and exit 63. 0 means no limit.
    if [[ -n $max && $max -gt 0 && $(wc -c < "$src") -gt $max ]]; then
        head -c "$max" "$src" > "$out"
        [[ -n $wfmt ]] && printf '%s' "$code"
        exit 63
    fi
    cp "$src" "$out"
elif [[ -n $out ]]; then
    : > "$out"
fi
[[ -n $wfmt ]] && printf '%s' "$code"
exit 0
EOF
chmod +x "$SANDBOX/bin/fog.curl"
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/usleep"
chmod +x "$SANDBOX/bin/usleep"

# mount and umount doubles. Each call goes to mount.log. An NFS mount copies
# $SANDBOX/share (the node's export) into the target and writes one event.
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
echo "NFSMOUNT -t $t $o ${dst#"$SANDBOX"/}" >> "$SANDBOX/events.log"
[[ -n $NFS_MOUNT_FAIL ]] && { echo "mount: mounting $src on $dst failed: Connection refused" >&2; exit 32; }
[[ -d $SANDBOX/share ]] && cp -a "$SANDBOX/share/." "$dst/"
exit 0
EOF
printf '#!/bin/bash\necho "$*" >> "$SANDBOX/mount.log"\necho "UMOUNT ${1#"$SANDBOX"/}" >> "$SANDBOX/events.log"\nexit 0\n' > "$SANDBOX/bin/umount"
chmod +x "$SANDBOX/bin/mount" "$SANDBOX/bin/umount"

# The task entry points bin/fog dispatches to write one event each.
for f in fog.download fog.upload fog.wipe; do
    printf '#!/bin/bash\necho "DISPATCH %s" >> "$SANDBOX/events.log"\necho "${PIFOO-unset}" > "$SANDBOX/pifoo.out"\n' "$f" > "$SANDBOX/bin/$f"
    chmod +x "$SANDBOX/bin/$f"
done
# The doubles fog.download sources. fog.mount mounts the share the way a deploy
# does: .mntcheck, and a fog.postdownload that says it came from the share.
for f in fog.checkin fog.inventory fog.imgcomplete; do
    printf ':\n' > "$SANDBOX/bin/$f"
done
cat > "$SANDBOX/bin/fog.mount" <<'EOF'
echo "MOUNT" >> "$SANDBOX/events.log"
mkdir -p "$SANDBOX/images/postdownloadscripts"
: > "$SANDBOX/images/.mntcheck"
printf '%s\n' 'echo "POSTDOWNLOAD from=share path=[$postdownpath]" >> "$SANDBOX/events.log"' > "$SANDBOX/images/postdownloadscripts/fog.postdownload"
EOF
printf 'echo "CHECKMOUNT" >> "$SANDBOX/events.log"\n' > "$SANDBOX/bin/fog.checkmount"
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/fog.statusreporter"
chmod +x "$SANDBOX/bin/fog.statusreporter"
cat > "$SANDBOX/stubs.sh" <<'EOF'
findHDDInfo() { hd=/dev/fogtest; disks="$hd"; }
diskHealthCheck() { :; }
verifySelectedDisk() { :; }
preparePartitions() { :; }
putDataBack() { echo "RESTORE" >> "$SANDBOX/events.log"; restoredParts=/dev/sda1; }
EOF

# ---- the FOG server's script store ----------------------------------------------
# Group 3 holds both trees. Group 4 holds an empty post-download tree and no
# post-init tree. The files are mode 600, so only FOS's chmod 755 makes the
# helpers executable.
buildStore() {
    rm -rf "$STORE"
    mkdir -p "$STORE/3/postinit/sub" "$STORE/3/postdownload/lib" "$STORE/4/postinit" "$STORE/4/postdownload"
    cat > "$STORE/3/postinit/fog.postinit" <<'EOS'
echo "POSTINIT path=[$postinitpath] from=server" >> "$SANDBOX/events.log"
echo "MODES $(stat -c %a "${postinitpath}fog.postinit" "${postinitpath}sub/helper.sh" | tr '\n' ' ')" >> "$SANDBOX/events.log"
"${postinitpath}sub/helper.sh" >> "$SANDBOX/events.log" 2>&1
declare -x PIFOO=server
EOS
    cat > "$STORE/3/postdownload/fog.postdownload" <<'EOS'
echo "POSTDOWNLOAD from=server path=[$postdownpath]" >> "$SANDBOX/events.log"
echo "MODES $(stat -c %a "${postdownpath}fog.postdownload" "${postdownpath}lib/helper.sh" | tr '\n' ' ')" >> "$SANDBOX/events.log"
"${postdownpath}lib/helper.sh" >> "$SANDBOX/events.log" 2>&1
EOS
    printf '#!/bin/bash\necho "HELPER ran"\n' > "$STORE/3/postinit/sub/helper.sh"
    printf '#!/bin/bash\necho "HELPER ran"\n' > "$STORE/3/postdownload/lib/helper.sh"
    find "$STORE" -type f -exec chmod 600 {} +
}
buildStore

# The prelude every case child runs.
PRE='
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
'
BASECMD='loglevel=3 web=https://fog.example/fog/ mac=02:00:00:00:0e:11 img=win imgid=7 imgType=n osClass=linux storage=10.0.0.5:/images/'

# case_run <kernel command line>   (script on stdin) -> OUT, RC
case_run() {
    rm -rf "$SANDBOX/tmp"
    mkdir -p "$SANDBOX/tmp"
    rm -f "$SANDBOX/argv.log" "$SANDBOX/requests.log" "$SANDBOX/events.log" "$SANDBOX/mount.log" "$SANDBOX/pifoo.out" "$SANDBOX/usb.reply"
    printf '%s\n' "$1" > "$SANDBOX/cmdline"
    local script
    script="$(cat)"
    OUT=$(cd "$SANDBOX" && PATH="$SANDBOX/bin:$PATH" timeout 60 bash -c "$PRE"$'\n'"$script" _ 2>&1)
    RC=$?
    EV=$(cat "$SANDBOX/events.log" 2>/dev/null)
    REQ=$(cat "$SANDBOX/requests.log" 2>/dev/null)
    MNT=$(cat "$SANDBOX/mount.log" 2>/dev/null)
}
SI="$SANDBOX/imagesinit"
# The share holds its own post-init tree, in both folders, and its own
# post-download tree. Every file says it came from the share.
share() {
    rm -rf "$SANDBOX/share"
    mkdir -p "$SANDBOX/share/postinitscripts" "$SANDBOX/share/dev/postinitscripts" "$SANDBOX/share/postdownloadscripts"
    : > "$SANDBOX/share/.mntcheck"
    printf '%s\n' 'echo "POSTINIT path=[$postinitpath] from=share" >> "$SANDBOX/events.log"' 'declare -x PIFOO=share' > "$SANDBOX/share/postinitscripts/fog.postinit"
    printf '%s\n' 'echo "POSTINIT path=[$postinitpath] from=share-dev" >> "$SANDBOX/events.log"' 'declare -x PIFOO=share-dev' > "$SANDBOX/share/dev/postinitscripts/fog.postinit"
    printf '%s\n' 'echo "POSTDOWNLOAD from=share-tree" >> "$SANDBOX/events.log"' > "$SANDBOX/share/postdownloadscripts/fog.postdownload"
}
share
# pi_run <extra kernel args> [env assignment...]: bin/fog, from the sandbox copy.
pi_run() {
    local extra="$1"
    shift
    rm -rf "$SANDBOX/imagesinit"
    mkdir -p "$SANDBOX/imagesinit"
    case_run "$BASECMD $extra" <<<"$([[ $# -gt 0 ]] && printf 'export %s\n' "$@")
bash \"\$SANDBOX/fogmain\""
}
# dl_run <extra kernel args> [env assignment...]: bin/fog.download, from the sandbox copy.
dl_run() {
    local extra="$1"
    shift
    rm -rf "$SANDBOX/images" "$SANDBOX/tmp/fogscripts"
    mkdir -p "$SANDBOX/images"
    case_run "$BASECMD type=down $extra" <<<"$([[ $# -gt 0 ]] && printf 'export %s\n' "$@")
bash \"\${DLRUN:-\$SANDBOX/fog.download}\""
}

# ---- 1. post-init from the FOG server: no mount, the share never runs ---------------
pi_run "type=down fosscripts=3"
check "$RC" 0 'post-init, fosscripts=3: bin/fog goes on to the task'
check "$EV" "$(printf 'UMOUNT imagesinit\nSCRIPTS postinit 3\nSCRIPT postinit fog.postinit\nSCRIPT postinit sub/helper.sh\nPOSTINIT path=[%s/postinitscripts/] from=server\nMODES 755 755 \nHELPER ran\nDISPATCH fog.download' "$SI")" 'post-init, fosscripts=3: the listing, both files, then the staged fog.postinit with $postinitpath on the staged folder, then the task'
check "$(grep -c -e '-t nfs' "$SANDBOX/mount.log")" 0 'post-init, fosscripts=3: FOS mounts nothing (no mount -t nfs)'
hasnt "$EV" "from=share" 'post-init, fosscripts=3: the share holds a different fog.postinit and it does not run'
check "$(cat "$SANDBOX/pifoo.out" 2>/dev/null)" server 'post-init, fosscripts=3: a declare -x in fog.postinit reaches the task (bin/fog sources it at the top level)'
check "$(find "$SI" -mindepth 1 | wc -l)" 0 'post-init, fosscripts=3: the staged tree is removed after the scripts'
check "$REQ" "$(printf 'STRICT https://fog.example/fog/service/fosscripts.php?op=scripts&tree=postinit&group=3\nSTRICT https://fog.example/fog/service/fosscripts.php?op=script&tree=postinit&group=3&path=fog.postinit\nSTRICT https://fog.example/fog/service/fosscripts.php?op=script&tree=postinit&group=3&path=sub%%2Fhelper.sh')" 'post-init, fosscripts=3: every request goes through fog.curl --strict, to the FOG server, with the group'
# every task type and a taskless boot get the same
for kind in "type=up" "mode=wipe" "mode=autoreg" ""; do
    pi_run "$kind fosscripts=3"
    has "$EV" "POSTINIT path=[$SI/postinitscripts/] from=server" "post-init, fosscripts=3 [$kind]: the server copy runs"
    hasnt "$EV" "from=share" "post-init, fosscripts=3 [$kind]: the share copy never runs"
    check "$(grep -c -e '-t nfs' "$SANDBOX/mount.log")" 0 "post-init, fosscripts=3 [$kind]: FOS mounts nothing"
done

# ---- 2. an empty list runs nothing and does not fail the boot -----------------------
# group 0 (no valid storage node), a group whose tree is empty
for g in 0 4; do
    pi_run "type=down fosscripts=$g"
    check "$RC" 0 "post-init, fosscripts=$g, empty list: the boot goes on"
    check "$EV" "$(printf 'UMOUNT imagesinit\nSCRIPTS postinit %s\nDISPATCH fog.download' "$g")" "post-init, fosscripts=$g, empty list: nothing runs and nothing is fetched"
    hasnt "$OUT" "No such file" "post-init, fosscripts=$g, empty list: no error line"
    check "$(find "$SI" -mindepth 1 | wc -l)" 0 "post-init, fosscripts=$g, empty list: the empty folder is removed"
    check "$(grep -c -e '-t nfs' "$SANDBOX/mount.log")" 0 "post-init, fosscripts=$g, empty list: FOS mounts nothing"
done
# a tree with files and no fog.postinit: nothing is sourced
mv "$STORE/3/postinit/fog.postinit" "$SANDBOX/fog.postinit.keep"
pi_run "type=down fosscripts=3"
mv "$SANDBOX/fog.postinit.keep" "$STORE/3/postinit/fog.postinit"
check "$RC" 0 'post-init, a tree with no fog.postinit: the boot goes on'
check "$EV" "$(printf 'UMOUNT imagesinit\nSCRIPTS postinit 3\nSCRIPT postinit sub/helper.sh\nDISPATCH fog.download')" 'post-init, a tree with no fog.postinit: nothing is sourced'
# the same for post-download: group 4 holds an empty tree
dl_run "fosscripts=4"
check "$RC" 0 'post-download, empty list: the deploy completes'
check "$EV" "$(printf 'SCRIPTS postdownload 4\nMOUNT\nCHECKMOUNT\nRESTORE')" 'post-download, empty list: no script runs, the share one never runs either'

# The group dispatcher still runs first in the completion path. A plan uses
# the native tree and checks every required name before restoring anything.
printf '#!/bin/bash\necho "first image script"\n' > "$STORE/3/postdownload/first.sh"
printf '#!/bin/bash\necho "second image script"\n' > "$STORE/3/postdownload/second.sh"
BOOT_TOKEN=$(printf 'a%.0s' {1..64})
dl_run "fosscripts=3 imagepostdownload=1 fogtoken=$BOOT_TOKEN" \
    "FS_IMAGE_PLAN='{\"version\":1,\"group\":3,\"owner\":3,\"names\":[\"first.sh\",\"second.sh\"]}'"
check "$RC" 0 'image scripts: successful restore and script list'
has "$EV" "IMAGE PLAN STRICT" 'image scripts: the plan comes from the FOG server in strict mode'
has "$EV" $'RESTORE\nPOSTDOWNLOAD' 'image scripts: the group dispatcher runs after restore'
has "$OUT" $'first image script\n * Running image post-download script second.sh\nsecond image script' 'image scripts: execution is in assignment order'

printf '#!/bin/bash\nexit 17\n' > "$STORE/3/postdownload/first.sh"
dl_run "fosscripts=3 imagepostdownload=1 fogtoken=$BOOT_TOKEN" \
    "FS_IMAGE_PLAN='{\"version\":1,\"group\":3,\"owner\":3,\"names\":[\"first.sh\",\"second.sh\"]}'"
check "$RC" 1 'image scripts: a nonzero exit fails the task'
has "$EV" "RESTORE" 'image scripts: the restore already ran before the script error'
has "$OUT" "Image post-download script first.sh failed (exit 17)" 'image scripts: the reason identifies the script and exit'
hasnt "$OUT" "second image script" 'image scripts: no subsequent script runs'

dl_run "fosscripts=3 imagepostdownload=1 fogtoken=$BOOT_TOKEN" \
    "FS_IMAGE_PLAN='{\"version\":1,\"group\":3,\"owner\":3,\"names\":[\"missing.sh\"]}'"
check "$RC" 1 'image scripts: a missing required file fails preflight'
has "$OUT" "Required image script missing.sh is unavailable in storage group 3" 'image scripts: missing file and group are named'
hasnt "$EV" "RESTORE" 'image scripts: no restore on a preflight failure'

dl_run "fosscripts=3 imagepostdownload=1 fogtoken=$BOOT_TOKEN" \
    "FS_IMAGE_PLAN='{\"version\":1,\"group\":3,\"owner\":3,\"names\":[\"first.sh\"]}'" FS_TAMPER=first.sh
check "$RC" 1 'image scripts: a changed download fails preflight'
has "$OUT" "the script first.sh differs from the listing" 'image scripts: the native hash check names the changed file'
hasnt "$EV" "RESTORE" 'image scripts: no restore after a hash mismatch'
rm -f "$STORE/3/postdownload/first.sh" "$STORE/3/postdownload/second.sh"

# ---- 3. every failure fails the task through handleError ----------------------------
# The line names the tree and the reason. Nothing runs, nothing is mounted, and
# the task never starts.
SHA=$(sha256sum "$STORE/3/postinit/fog.postinit" | cut -d' ' -f1)
SIZE=$(wc -c < "$STORE/3/postinit/fog.postinit")
pi_fail() { # <label> <reason fragment> <env assignment...>
    local label="$1" reason="$2"
    shift 2
    pi_run "type=down fosscripts=3" "$@"
    check "$RC" 1 "post-init, $label: the task fails"
    has "$OUT" "The postinit scripts from the FOG server failed: $reason" "post-init, $label: the line names the tree and the reason"
    has "$OUT" "An error has been detected!" "post-init, $label: handleError reports it"
    hasnt "$EV" "POSTINIT" "post-init, $label: no post-init script runs"
    hasnt "$EV" "DISPATCH" "post-init, $label: the task stops"
    check "$(grep -c -e '-t nfs' "$SANDBOX/mount.log")" 0 "post-init, $label: no share is read as a fallback"
}
dl_fail() { # <label> <reason fragment> <env assignment...>
    local label="$1" reason="$2"
    shift 2
    dl_run "fosscripts=3" "$@"
    check "$RC" 1 "post-download, $label: the task fails"
    has "$OUT" "The postdownload scripts from the FOG server failed: $reason" "post-download, $label: the line names the tree and the reason"
    has "$OUT" "An error has been detected!" "post-download, $label: handleError reports it"
    hasnt "$EV" "RESTORE" "post-download, $label: no restore"
    hasnt "$EV" "MOUNT" "post-download, $label: no share mount"
    hasnt "$EV" "POSTDOWNLOAD" "post-download, $label: no post-download script runs"
}
both_fail() { # <label> <reason fragment> <env assignment...>
    pi_fail "$@"
    dl_fail "$@"
}
both_fail 'a 404 on the listing' 'the listing request answered HTTP 404, an unknown tree or storage group 3' FS_LIST_CODE=404
both_fail 'a 503 on the listing (a group that is not imported)' 'the listing request answered HTTP 503, the script set of storage group 3 is not imported' FS_LIST_CODE=503
both_fail 'a 413 on the listing (a cap breach on the server)' 'the listing request answered HTTP 413, the scripts are over a cap' FS_LIST_CODE=413
both_fail 'a 500 on the listing' 'the listing request answered HTTP 500' FS_LIST_CODE=500
both_fail 'curl failing on the listing' 'the listing request failed (curl exit 7)' FS_CURL_RC=7
both_fail 'a fog.curl --strict refusal' 'no request was sent: the TLS key of the FOG server cannot be checked' FS_CURL_RC=2
both_fail 'a TLS pin mismatch' "the FOG server's TLS key does not match fogpin= (curl exit 90)" FS_CURL_RC=90
both_fail 'a 404 on a file' 'could not fetch the script' FS_FILE_CODE=404
both_fail 'a 503 on a file' 'could not fetch the script' FS_FILE_CODE=503
pi_fail 'a hash mismatch' 'the script fog.postinit differs from the listing' FS_TAMPER=1
dl_fail 'a hash mismatch' 'the script fog.postdownload differs from the listing' FS_TAMPER=1
pi_listing() { # <file> <dir> <jq files expression>
    jq -cn --argjson z "$SIZE" --arg s "$SHA" --arg d "$2" "{dir: \$d, files: $3}" > "$1"
}
pi_listing "$SANDBOX/l.size" postinitscripts '[{path: "fog.postinit", size: ($z + 1), sha256: $s}]'
pi_fail 'a size mismatch' 'the script fog.postinit differs from the listing' FS_LISTING="$SANDBOX/l.size"
pi_listing "$SANDBOX/l.dir" postdownloadscripts '[]'
pi_fail 'the post-download folder as dir' 'the listing names a folder that is not the postinit scripts folder' FS_LISTING="$SANDBOX/l.dir"
pi_listing "$SANDBOX/l.dir2" dev/postinitscripts '[]'
pi_fail 'a dir the share used (dev/postinitscripts)' 'the listing names a folder that is not the postinit scripts folder' FS_LISTING="$SANDBOX/l.dir2"
pi_listing "$SANDBOX/l.dir3" ../postinitscripts '[]'
pi_fail 'a dir outside the base' 'the listing names a folder that is not the postinit scripts folder' FS_LISTING="$SANDBOX/l.dir3"
pi_listing "$SANDBOX/l.path" postinitscripts '[{path: "../fog.postinit", size: $z, sha256: $s}]'
pi_fail 'a path outside the folder' 'the listing names a path that is not a plain relative path' FS_LISTING="$SANDBOX/l.path"
pi_listing "$SANDBOX/l.abs" postinitscripts '[{path: "/etc/fog.postinit", size: $z, sha256: $s}]'
pi_fail 'an absolute path' 'the listing names a path that is not a plain relative path' FS_LISTING="$SANDBOX/l.abs"
pi_listing "$SANDBOX/l.parse" postinitscripts '[{path: "fog.postinit", size: "12", sha256: $s}]'
pi_fail 'a listing that does not parse' 'the listing did not parse' FS_LISTING="$SANDBOX/l.parse"
pi_listing "$SANDBOX/l.count" postinitscripts '[range(1001) | {path: "f\(.)", size: 0, sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"}]'
pi_fail 'over the file count cap (1001 files)' 'the scripts are over a cap' FS_LISTING="$SANDBOX/l.count"
pi_listing "$SANDBOX/l.file" postinitscripts '[{path: "big", size: 16777217, sha256: $s}]'
pi_fail 'over the per-file cap (16 MiB + 1)' 'the scripts are over a cap' FS_LISTING="$SANDBOX/l.file"
pi_listing "$SANDBOX/l.total" postinitscripts '[range(5) | {path: "f\(.)", size: 16777216, sha256: $s}]'
pi_fail 'over the total cap (5 x 16 MiB)' 'the scripts are over a cap' FS_LISTING="$SANDBOX/l.total"
# At the caps exactly: the checks pass, and the first file is fetched.
pi_listing "$SANDBOX/l.atcap" postinitscripts '[range(4) | {path: "f\(.)", size: 16777216, sha256: $s}]'
pi_run "type=down fosscripts=3" FS_LISTING="$SANDBOX/l.atcap"
has "$EV" "SCRIPT postinit f0" 'post-init, a listing at the total cap (4 x 16 MiB) passes the cap check'
# The listing request is capped at 1 MiB, and the per-file fetch at the listed size.
pi_run "type=down fosscripts=3"
has "$(cat "$SANDBOX/argv.log")" "--strict -s --max-filesize 1048576 " 'the listing request passes --max-filesize 1048576'
has "$(cat "$SANDBOX/argv.log")" "--max-filesize $SIZE " 'a script request passes --max-filesize <listed size>'
# the listing and a file the post-download tree names
PDSHA=$(sha256sum "$STORE/3/postdownload/fog.postdownload" | cut -d' ' -f1)
PDSIZE=$(wc -c < "$STORE/3/postdownload/fog.postdownload")
jq -cn --argjson z "$PDSIZE" --arg s "$PDSHA" '{dir: "postdownloadscripts", files: [{path: "fog.postdownload", size: ($z + 1), sha256: $s}]}' > "$SANDBOX/l.pdsize"
dl_fail 'a size mismatch' 'the script fog.postdownload differs from the listing' FS_LISTING="$SANDBOX/l.pdsize"
jq -cn '{dir: "postinitscripts", files: []}' > "$SANDBOX/l.pddir"
dl_fail 'the post-init folder as dir' 'the listing names a folder that is not the postdownload scripts folder' FS_LISTING="$SANDBOX/l.pddir"
# a folder that is already there (a share still mounted) is never written into
rm -rf "$SI" "$SANDBOX/events.log"
case_run "$BASECMD type=down fosscripts=3" <<'EOF'
mkdir -p "$SANDBOX/imagesinit/postinitscripts"
printf 'keep\n' > "$SANDBOX/imagesinit/postinitscripts/fog.postinit"
bash "$SANDBOX/fogmain"
EOF
check "$RC" 1 'post-init, the staged folder already there: the task fails'
has "$OUT" "already exists" 'post-init, the staged folder already there: the line says so'
check "$(cat "$SI/postinitscripts/fog.postinit")" keep 'post-init, the staged folder already there: nothing is written into it'

# ---- 4. fosscripts is a plain global of 1 to 10 digits ---------------------------------
bad_name() { # <label> <kernel args> <reason fragment>
    pi_run "type=down $2"
    check "$RC" 1 "post-init, $1: the boot fails"
    has "$OUT" "$3" "post-init, $1: the line says why"
    hasnt "$EV" "POSTINIT" "post-init, $1: nothing runs"
    hasnt "$EV" "DISPATCH" "post-init, $1: the task stops"
    check "$REQ" "" "post-init, $1: no request is sent"
    check "$(grep -c -e '-t nfs' "$SANDBOX/mount.log")" 0 "post-init, $1: no share is read as a fallback"
}
bad_name 'fosscripts=abc' 'fosscripts=abc' 'that is not a number (fosscripts=abc)'
bad_name 'fosscripts=3x' 'fosscripts=3x' 'that is not a number (fosscripts=3x)'
bad_name 'fosscripts=-1' 'fosscripts=-1' 'that is not a number (fosscripts=-1)'
bad_name 'fosscripts=11 digits' 'fosscripts=12345678901' 'that is not a number (fosscripts=12345678901)'
bad_name 'a readonly fosscripts' 'a;readonly${IFS}fosscripts=3;b=1' 'gave the variable fosscripts an attribute'
bad_name 'a nameref fosscripts' 'victim=3 a;declare${IFS}-n${IFS}fosscripts=victim;b=1' 'gave the variable fosscripts an attribute'
bad_name 'an integer fosscripts' 'a;declare${IFS}-i${IFS}fosscripts=3;b=1' 'gave the variable fosscripts an attribute'
pi_run "type=down fosscripts=1234567890"
has "$REQ" "group=1234567890" 'post-init, fosscripts of 10 digits: accepted'
# the same for the post-download step
dl_run "fosscripts=abc"
check "$RC" 1 'post-download, fosscripts=abc: the task fails'
hasnt "$EV" "RESTORE" 'post-download, fosscripts=abc: no restore'
hasnt "$EV" "MOUNT" 'post-download, fosscripts=abc: no share mount'

# ---- 5. no fosscripts: the share, as release 20261208-055020 does -----------------------
NFS_PI="$(printf 'UMOUNT imagesinit\nNFSMOUNT -t nfs nolock,rsize=32768,wsize=32768,noatime imagesinit\nPOSTINIT path=[%s/postinitscripts/] from=share\nUMOUNT imagesinit' "$SI")"
pi_run "type=down"
check "$EV" "$NFS_PI"$'\nDISPATCH fog.download' 'post-init, no fosscripts, a deploy: the NFS mount and its fog.postinit (postinitscripts/ first), as before'
check "$(cat "$SANDBOX/pifoo.out" 2>/dev/null)" share 'post-init, no fosscripts: a declare -x in fog.postinit reaches the task, as before'
check "$REQ" "" 'post-init, no fosscripts: nothing is asked of fosscripts.php'
pi_run "type=up"
check "$EV" "$NFS_PI"$'\nDISPATCH fog.upload' 'post-init, no fosscripts, a capture: the NFS mount and its fog.postinit, as before'
pi_run "mode=wipe"
check "$EV" "$NFS_PI"$'\nDISPATCH fog.wipe' 'post-init, no fosscripts, a non-imaging task: the NFS mount and its fog.postinit, as before'
pi_run "type=down mc=yes"
check "$EV" "$NFS_PI"$'\nDISPATCH fog.download' 'post-init, no fosscripts, multicast: the NFS mount and its fog.postinit, as before'
# dev/postinitscripts/ when the top-level folder has no fog.postinit
rm -f "$SANDBOX/share/postinitscripts/fog.postinit"
pi_run "type=down"
check "$EV" "$(printf 'UMOUNT imagesinit\nNFSMOUNT -t nfs nolock,rsize=32768,wsize=32768,noatime imagesinit\nPOSTINIT path=[%s/dev/postinitscripts/] from=share-dev\nUMOUNT imagesinit\nDISPATCH fog.download' "$SI")" 'post-init, no fosscripts: dev/postinitscripts/ when postinitscripts/ has no fog.postinit, as before'
# no fog.postinit in either folder: nothing is sourced, no relative fog.postinit
rm -f "$SANDBOX/share/dev/postinitscripts/fog.postinit"
printf '%s\n' 'echo "POSTINIT relative" >> "$SANDBOX/events.log"' > "$SANDBOX/bin/fog.postinit"
pi_run "type=up"
rm -f "$SANDBOX/bin/fog.postinit"
check "$EV" "$(printf 'UMOUNT imagesinit\nNFSMOUNT -t nfs nolock,rsize=32768,wsize=32768,noatime imagesinit\nUMOUNT imagesinit\nDISPATCH fog.upload')" 'post-init, no fosscripts, a share with no fog.postinit: the share is unmounted, and no relative fog.postinit is sourced'
# a failed NFS mount still prints Skipped and goes on
share
pi_run "type=up" NFS_MOUNT_FAIL=1
check "$RC" 0 'post-init, no fosscripts, a failed mount: bin/fog goes on'
has "$OUT" "Skipped" 'post-init, no fosscripts, a failed mount: Skipped'
# the post-download tree of the share, on an NFS deploy
dl_run ""
check "$RC" 0 'post-download, no fosscripts: the deploy completes'
check "$EV" "$(printf 'MOUNT\nCHECKMOUNT\nRESTORE\nPOSTDOWNLOAD from=share path=[%s/images/postdownloadscripts/]' "$SANDBOX")" 'post-download, no fosscripts: the NFS deploy sources the share copy, as before'
check "$REQ" "" 'post-download, no fosscripts: nothing is asked of fosscripts.php'

# ---- 6. an http web=: the FOG server too, over HTTP, never the share -----------------------
# An HTTP netboot fetches from the same endpoint with the same checks, so a
# script saved in the editor (which writes only the server's store) runs.
HTTPCMD='web=http://fog.example/fog/'
pi_run "type=down fosscripts=3 $HTTPCMD"
check "$RC" 0 'post-init, http web=: bin/fog goes on'
check "$EV" "$(printf 'UMOUNT imagesinit\nSCRIPTS postinit 3\nSCRIPT postinit fog.postinit\nSCRIPT postinit sub/helper.sh\nPOSTINIT path=[%s/postinitscripts/] from=server\nMODES 755 755 \nHELPER ran\nDISPATCH fog.download' "$SI")" 'post-init, http web=: the staged server copy runs, not the share'
check "$(grep -c -e '-t nfs' "$SANDBOX/mount.log")" 0 'post-init, http web=: FOS mounts nothing'
hasnt "$EV" "from=share" 'post-init, http web=: the share fog.postinit does not run'
check "$REQ" "$(printf 'STRICT http://fog.example/fog/service/fosscripts.php?op=scripts&tree=postinit&group=3\nSTRICT http://fog.example/fog/service/fosscripts.php?op=script&tree=postinit&group=3&path=fog.postinit\nSTRICT http://fog.example/fog/service/fosscripts.php?op=script&tree=postinit&group=3&path=sub%%2Fhelper.sh')" 'post-init, http web=: every request goes to the FOG server over http, through fog.curl --strict'
hasnt "$OUT" "WARNING: web= is plain http" 'post-init, http web=: no share warning'
dl_run "fosscripts=3 $HTTPCMD"
check "$RC" 0 'post-download, http web=: the deploy completes'
has "$EV" "POSTDOWNLOAD from=server path=" 'post-download, http web=: the staged server copy runs'
hasnt "$EV" "from=share" 'post-download, http web=: the share copy never runs'
has "$REQ" "STRICT http://fog.example/fog/service/fosscripts.php?op=scripts&tree=postdownload&group=3" 'post-download, http web=: the listing comes from the FOG server over http'
# a size or sha256 mismatch fails the boot on http as on https
share
pi_run "type=down fosscripts=3 $HTTPCMD" FS_TAMPER=1
check "$RC" 1 'post-init, http web=, a sha256 mismatch: the boot fails'
hasnt "$EV" "POSTINIT" 'post-init, http web=, a sha256 mismatch: nothing runs'
# a web= that is neither http nor https cannot be fetched from: the boot fails
pi_run "type=down fosscripts=3 web=ftp://fog.example/fog/"
check "$RC" 1 'post-init, web= is not http or https: the boot fails'
has "$OUT" "web= is not an http or https URL" 'post-init, web= is not http or https: the line says why'
hasnt "$EV" "POSTINIT" 'post-init, web= is not http or https: nothing runs'

# ---- 7. post-download: fetched before any disk is written, only that copy runs ---------------
STAGED="$SANDBOX/tmp/fogscripts/postdownloadscripts/"
SERVER_POST="$(printf 'POSTDOWNLOAD from=server path=[%s]\nMODES 755 755 \nHELPER ran' "$STAGED")"
# an NFS deploy: the share is mounted as always, and its fog.postdownload never runs
dl_run "fosscripts=3"
check "$RC" 0 'NFS deploy, fosscripts=3: completes'
check "$EV" "$(printf 'SCRIPTS postdownload 3\nSCRIPT postdownload fog.postdownload\nSCRIPT postdownload lib/helper.sh\nMOUNT\nCHECKMOUNT\nRESTORE\n%s' "$SERVER_POST")" 'NFS deploy, fosscripts=3: the tree is fetched before the mount and the restore; only the staged fog.postdownload runs'
hasnt "$EV" "from=share" 'NFS deploy, fosscripts=3: the share fog.postdownload never runs'
check "$REQ" "$(printf 'STRICT https://fog.example/fog/service/fosscripts.php?op=scripts&tree=postdownload&group=3\nSTRICT https://fog.example/fog/service/fosscripts.php?op=script&tree=postdownload&group=3&path=fog.postdownload\nSTRICT https://fog.example/fog/service/fosscripts.php?op=script&tree=postdownload&group=3&path=lib%%2Fhelper.sh')" 'NFS deploy, fosscripts=3: every request goes through fog.curl --strict'
# a multicast deploy
dl_run "fosscripts=3 mc=yes"
check "$RC" 0 'multicast deploy, fosscripts=3: completes'
has "$EV" "$SERVER_POST" 'multicast deploy, fosscripts=3: the staged fog.postdownload runs'
hasnt "$EV" "from=share" 'multicast deploy, fosscripts=3: the share fog.postdownload never runs'
check "$(grep -c '^SCRIPTS' <<<"$EV")" 1 'multicast deploy, fosscripts=3: the tree is fetched once'
# a share that holds nothing named postdownloadscripts, and a symlink there
for shape in none symlink; do
    rm -rf "$SANDBOX/share"; mkdir -p "$SANDBOX/share/other"
    printf '%s\n' 'echo "POSTDOWNLOAD from=share-link" >> "$SANDBOX/events.log"' > "$SANDBOX/share/other/fog.postdownload"
    [[ $shape == symlink ]] && ln -s other "$SANDBOX/share/postdownloadscripts"
    dl_run "fosscripts=3"
    has "$EV" "$SERVER_POST" "NFS deploy, a $shape on the share: the staged fog.postdownload runs"
    hasnt "$EV" "from=share" "NFS deploy, a $shape on the share: no share copy runs"
done
rm -rf "$SANDBOX/share"
share
# the stage call names a folder other than the one completeTasking() reads
# (the two /tmp/fogscripts literals drifted apart): the guard fails the task
sed -e "s#fetchFosScripts postdownload $SANDBOX/tmp/fogscripts\$#fetchFosScripts postdownload $SANDBOX/tmp/fogscripts2#" \
    "$SANDBOX/fog.download" > "$SANDBOX/fog.download.drift"
check "$(grep -c "fogscripts2\$" "$SANDBOX/fog.download.drift")" 1 'drift copy: the fetch call names a different folder'
dl_run "fosscripts=3" DLRUN="$SANDBOX/fog.download.drift"
rm -rf "$SANDBOX/tmp/fogscripts2"
check "$RC" 1 'staged folder not the one completeTasking reads: the task fails'
has "$OUT" "The staged post-download scripts are not in $STAGED" 'staged folder not the one completeTasking reads: the guard line'
hasnt "$EV" "POSTDOWNLOAD" 'staged folder not the one completeTasking reads: no post-download script runs'
# the tree comes before the inventory and every disk write
DL="$DOWNLOAD_SRC"
fetch_at=$(grep -n '^    fetchFosScripts postdownload' "$DL" | cut -d: -f1)
inv_at=$(grep -n '^\. /bin/fog\.inventory' "$DL" | cut -d: -f1)
mnt_at=$(grep -n '^    \. /bin/fog\.mount' "$DL" | cut -d: -f1)
check "$([[ -n $fetch_at && -n $inv_at && $fetch_at -lt $inv_at ]] && echo before)" before 'fog.download fetches the post-download tree before fog.inventory'
check "$([[ -n $fetch_at && -n $mnt_at && $fetch_at -lt $mnt_at ]] && echo before)" before 'fog.download fetches the post-download tree before the share mount'
# completeTasking() names no path under /images for a script when the server serves them
check "$(grep -c 'stageContentScripts\|contentScriptsDir' "$FUNCS_SRC" "$DL" "$FOG_SRC" | awk -F: '{s += $2} END {print s + 0}')" 0 'no node script fetch is left (stageContentScripts, contentScriptsDir)'

# ---- 8. a USB boot takes fosscripts from the hostinfo.php reply --------------------------------
usb_run() { # <reply line or ->
    rm -rf "$SANDBOX/imagesinit"; mkdir -p "$SANDBOX/imagesinit"
    # With no reply, storage is empty and the share mount fails, as it does today.
    case_run "loglevel=3 boottype=usb web=https://fog.example/fog/ type=down" <<<"$([[ $1 != - ]] && printf "printf '%%s\\\\n' %q > \"\$SANDBOX/usb.reply\"\n" "$1")
$([[ $1 == - ]] && echo 'export NFS_MOUNT_FAIL=1')
bash \"\$SANDBOX/fogmain.usb\""
}
# Every server sends the mac line, and bin/fog reads no reply without it
usb_run "[[ -z \$mac ]] && export mac=''; export fosscripts='3'; export storage='10.0.0.5:/images/'"
check "$RC" 0 'USB boot, fosscripts in the reply: bin/fog goes on'
has "$EV" "SCRIPTS postinit 3" 'USB boot, fosscripts in the reply: the post-init tree of that group is fetched'
has "$EV" "POSTINIT path=[$SI/postinitscripts/] from=server" 'USB boot, fosscripts in the reply: the server copy runs'
check "$(grep -c -e '-t nfs' "$SANDBOX/mount.log" 2>/dev/null)" 0 'USB boot, fosscripts in the reply: FOS mounts nothing'
# the reply fails: storage is empty too, and no script runs
usb_run -
check "$RC" 0 'USB boot, no reply: bin/fog goes on'
hasnt "$EV" "POSTINIT" 'USB boot, no reply: no script runs'
check "$REQ" "" 'USB boot, no reply: nothing is asked of fosscripts.php'

# ---- 9. fog.curl --strict --------------------------------------------------------------------------
# The real fog.curl, with a curl double. FC_PROBE_RC is the exit status of the
# first curl call (the probe of $web), the call after it is the request.
sed -e "s#/tmp/fog\.tls#$SANDBOX/tmp/fog.tls#" "$CURL_SRC" > "$SANDBOX/fog.curl.real"
mkdir -p "$SANDBOX/cbin"
cat > "$SANDBOX/cbin/curl" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/curl.log"
if [[ $1 == -sL && $2 == -o ]]; then
    exit "${FC_PROBE_RC:-0}"
fi
exit 0
EOF
chmod +x "$SANDBOX/cbin/curl"
curl_run() { # <env assignments...> -- <fog.curl arguments...>
    rm -rf "$SANDBOX/tmp"; mkdir -p "$SANDBOX/tmp"; rm -f "$SANDBOX/curl.log"
    local envs=()
    while [[ $1 != -- ]]; do envs+=("$1"); shift; done
    shift
    OUT=$(cd "$SANDBOX" && env "${envs[@]}" PATH="$SANDBOX/cbin:$PATH" bash "$SANDBOX/fog.curl.real" "$@" 2>&1)
    RC=$?
    CL=$(cat "$SANDBOX/curl.log" 2>/dev/null)
}
# no pin, the chain verifies: the request is made, with no -k
curl_run web=https://fog.example/ -- --strict -s https://fog.example/x
check "$RC" 0 'fog.curl --strict, chain verifies: succeeds'
check "$CL" "$(printf -- '-sL -o /dev/null --connect-timeout 5 --max-time 10 https://fog.example/\n-s https://fog.example/x')" 'fog.curl --strict, chain verifies: one probe, then the request with no -k and no --strict argument'
# an http web= (HTTP netboot): the request is made over http, with no -k
curl_run web=http://fog.example/ -- --strict -s http://fog.example/x
check "$RC" 0 'fog.curl --strict, http web=: succeeds'
check "$CL" "$(printf -- '-sL -o /dev/null --connect-timeout 5 --max-time 10 http://fog.example/\n-s http://fog.example/x')" 'fog.curl --strict, http web=: one probe, then the http request with no -k'
# no pin, the chain does not verify: refused, no request, never -k
for rc in 60 77; do
    curl_run web=https://fog.example/ FC_PROBE_RC=$rc -- --strict -s https://fog.example/x
    check "$RC" 2 "fog.curl --strict, probe exit $rc (no pin): exits 2"
    has "$OUT" "Refusing to fetch the scripts FOS runs as root" "fog.curl --strict, probe exit $rc (no pin): says why"
    check "$CL" "-sL -o /dev/null --connect-timeout 5 --max-time 10 https://fog.example/" "fog.curl --strict, probe exit $rc (no pin): the probe is the only curl call, no request"
    hasnt "$CL" " -k" "fog.curl --strict, probe exit $rc (no pin): never -k"
    check "$([[ -e $SANDBOX/tmp/fog.tls ]] && echo recorded || echo none)" none "fog.curl --strict, probe exit $rc (no pin): nothing is recorded for the other calls"
done
# the state file already says insecure: refused with no probe and no request
mkdir -p "$SANDBOX/tmp"
curl_run web=https://fog.example/ FC_PROBE_RC=60 -- -s https://fog.example/warm
check "$(cat "$SANDBOX/tmp/fog.tls")" insecure 'fog.curl, probe exit 60, no --strict: records insecure (as before)'
has "$OUT" "WARNING: cannot verify the TLS certificate" 'fog.curl, probe exit 60, no --strict: the warning prints (as before)'
has "$CL" "-k -s https://fog.example/warm" 'fog.curl, probe exit 60, no --strict: -k is used (as before)'
rm -f "$SANDBOX/curl.log"
OUT=$(cd "$SANDBOX" && env web=https://fog.example/ PATH="$SANDBOX/cbin:$PATH" bash "$SANDBOX/fog.curl.real" --strict -s https://fog.example/x 2>&1)
RC=$?
check "$RC" 2 'fog.curl --strict, state file says insecure: exits 2'
check "$(cat "$SANDBOX/curl.log" 2>/dev/null)" "" 'fog.curl --strict, state file says insecure: no curl call at all'
# a pin: the pinned mode, the pin decides
curl_run web=https://fog.example/ fogpin="$(printf 'A%.0s' {1..43})" FC_PROBE_RC=60 -- --strict -s https://fog.example/x
check "$RC" 0 'fog.curl --strict, fogpin= set: succeeds even when the chain does not verify'
check "$CL" "-k --pinnedpubkey sha256//$(printf 'A%.0s' {1..43})= -s https://fog.example/x" 'fog.curl --strict, fogpin= set: the request is pinned'

if [[ $fails -gt 0 ]]; then
    echo "FAILED: $fails"
    exit 1
fi
echo "PASS fos-scripts"
exit 0
