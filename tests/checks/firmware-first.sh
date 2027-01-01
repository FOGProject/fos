#!/bin/bash
#
# Assertion harness for firmware-first deploys (fogproject#2457, phase 4):
# a deploy with fwfirst=1 runs the approved firmware updates (fwRunUpdates in
# fwupd-funcs.sh) after its own check-in and before it images.
#
#   tests/checks/firmware-first.sh      # run all cases, exit non-zero on any failure
#
# Runs bin/fog.download and bin/fog.fwupdate as scripts, with the real funcs.sh,
# fwupd-funcs.sh and the real check-in loop of bin/fog.checkin. The doubles:
#
#   fwupdtool, timeout, curl, usleep, dmidecode, reboot, sync, lsblk, blkid, dd,
#   mount, umount  on PATH, the same as tests/checks/firmware-update.sh (the
#       fwupdtool double and the disk doubles are the shared ones in
#       tests/lib/; the devices are its fixture). The curl double answers Pre_Stage1.php with
#       ##@GO, or with a hold for the first FAKE_CHECKIN_N calls.
#   fwLoadMetadata, fwCabFetch  stubbed in the sandbox copy of fwupd-funcs.sh.
#       The trust chain (LVFS signature, CAB SHA-256) is not what changed; it
#       has its own cases in firmware-update.sh. The stubs return success.
#   fog.checkin  a stub copy: it takes the real checkin() function out of
#       bin/fog.checkin and calls it, so the real wait loop runs.
#   fog.checkimgvar, fog.nonimgcomplete  stubs that log their call.
#   stageContentImage  the first imaging step of fog.download. A stub logs
#       "deploy" with the number of ESP mounts still open and ends the script.
#
# Every double that matters writes one line to $SANDBOX/order.log, so a case
# reads the order of the steps of one boot.
#
# Red-proof hooks: DOWNLOAD_SCRIPT points the cases at a modified fog.download
# (one with no firmware-first block), CHECKIN_SCRIPT at a modified fog.checkin
# (one with no ##@WAIT branch), FWUPDATE_SCRIPT at a modified fog.fwupdate and
# FWUPD_FUNCS at a modified fwupd-funcs.sh.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."
OVERLAY="$REPO/Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
DL="${DOWNLOAD_SCRIPT:-$OVERLAY/bin/fog.download}"
CHK="${CHECKIN_SCRIPT:-$OVERLAY/bin/fog.checkin}"
FWU="${FWUPDATE_SCRIPT:-$OVERLAY/bin/fog.fwupdate}"
FWLIB="${FWUPD_FUNCS:-$REPO_LIB/fwupd-funcs.sh}"
. "$HERE/../lib/curl-writeout.sh"
. "$HERE/../lib/disk-doubles.sh"
. "$HERE/../lib/fwupdtool-double.sh"

[[ -f $REPO_LIB/funcs.sh && -f $DL && -f $CHK && -f $FWU && -f $FWLIB ]] || { echo "ERROR: cannot find the scripts under test" >&2; exit 2; }
command -v jq > /dev/null || { echo "ERROR: jq is required" >&2; exit 2; }
REAL_DD=$(command -v dd)

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

FIX="$SANDBOX/fx"
STUBBIN="$SANDBOX/bin"
FWBIN="$SANDBOX/fwbin"
mkdir -p "$FIX" "$SANDBOX/tmp" "$SANDBOX/etc/fwupd/remotes.d" "$STUBBIN" "$FWBIN"
cp "$HERE"/fixtures/firmware-update/getdevices.json "$FIX/"

# The sandbox libraries, as firmware-update.sh makes them: /tmp and /etc/fwupd
# paths go into the sandbox, and the screen is gone.
cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
cp "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/ipv6-funcs.sh"
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"
cat >> "$SANDBOX/funcs.sh" <<'EOF'
clearScreen() { :; }
displayBanner() { :; }
dots() { printf '%s... ' "$*"; }
if [[ ${confirmreboot:-} == 1 ]]; then
    rebootConfirmationPrompt() {
        printf '%s\n' "$1"
        echo "confirm" >> "$SANDBOX/order.log"
        # The task is canceled while the console is waiting. The next
        # Enter and the retry after a reboot failure may only reboot.
        if [[ ! -e $SANDBOX/curl.before-confirm ]]; then
            cp "$SANDBOX/curl.log" "$SANDBOX/curl.before-confirm"
            cp "$SANDBOX/fwupdtool.calls" "$SANDBOX/fwupd.before-confirm"
        fi
        export FAKE_GO="No active task" FAKE_STAGE="No active task"
        return 0
    }
    sleep() {
        [[ $1 != 60 ]] || exit 0
    }
fi
# The first imaging step of fog.download. The deploy is "reached" here: the log
# keeps how many ESP mounts are still open, and nothing is written to a disk.
stageContentImage() {
    echo "deploy mounts=$(cat "$SANDBOX/mounts" 2> /dev/null | wc -l)" >> "$SANDBOX/order.log"
    echo "DEPLOY STARTED"
    exit 0
}
EOF
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#/etc/fwupd/#$SANDBOX/etc/fwupd/#g" \
    "$FWLIB" > "$SANDBOX/fwupd-funcs.sh"
cat >> "$SANDBOX/fwupd-funcs.sh" <<'EOF'
# Trust is checked by firmware-update.sh. Here both steps succeed.
# fog.conf names a metadata file, as the real step leaves it, so the fwupdtool
# double lists Releases.
# FAKE_META_WHY: the metadata does not arrive, for this reason.
fwLoadMetadata() {
    fwMetaWhy=$FAKE_META_WHY
    [[ -n $fwMetaWhy ]] && return 1
    mkdir -p "$lvfs"
    : > "$FIX/firmware.xml.zst"
    printf 'MetadataURI=file://%s\n' "$FIX/firmware.xml.zst" > "$SANDBOX/etc/fwupd/remotes.d/fog.conf"
    fwMetaWhy=""
    return 0
}
fwCabFetch() { mkdir -p "$lvfs"; : > "$lvfs/$1"; return 0; }
EOF

REWRITE=(-e "s#/tmp/#$SANDBOX/tmp/#g"
         -e "s#/etc/fwupd/#$SANDBOX/etc/fwupd/#g"
         -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs.sh#"
         -e "s#^\( *\)\. /usr/share/fog/lib/fwupd-funcs\.sh#\1. $SANDBOX/fwupd-funcs.sh#"
         -e "s#\. /bin/fog\.checkin#. $SANDBOX/fog.checkin.stub#"
         -e "s#\. /bin/fog\.checkimgvar#. $SANDBOX/checkimgvar.stub#"
         -e "s#\. /bin/fog\.nonimgcomplete#. $SANDBOX/nonimgcomplete.stub#g")
sed "${REWRITE[@]}" "$DL" > "$SANDBOX/fog.download"
sed "${REWRITE[@]}" "$FWU" > "$SANDBOX/fog.fwupdate"
echo 'echo "checkimgvar" >> "$SANDBOX/order.log"' > "$SANDBOX/checkimgvar.stub"
echo 'echo "complete" >> "$SANDBOX/order.log"' > "$SANDBOX/nonimgcomplete.stub"
# The real checkin() of bin/fog.checkin, from "checkin() {" to the first "}" in
# column 0, called as the script calls it. The sandbox rewrites its /tmp paths.
{
    echo 'sysuuid=$(dmidecode -s system-uuid)'
    sed -n '/^checkin() {$/,/^}$/p' "$CHK"
    echo 'poststring="sysuuid=${sysuuid}&mac=$mac&type=$type"'
    grep -F '&fwfirst=1' "$CHK"
    sed -n '/^case "\$fwVerifyPhase" in$/,/^esac$/p' "$CHK"
    echo '[[ $mc == yes ]] && php_post=mc_checkin.php || php_post=Pre_Stage1.php'
    echo 'checkin "$poststring" "$php_post"'
} | sed "s#/tmp/#$SANDBOX/tmp/#g" > "$SANDBOX/fog.checkin.stub"

sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" "$OVERLAY/bin/fog.curl" > "$STUBBIN/fog.curl"
chmod +x "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"
cp "$HERE/../lib/curl-writeout.sh" "$SANDBOX/curl-writeout.sh"

# curl: one line per call in curl.log. Pre_Stage1 sends the go, or a hold for
# the first FAKE_CHECKIN_N calls; firmware.php takes the posts.
cat > "$STUBBIN/curl" <<'EOF'
#!/bin/bash
. "$SANDBOX/curl-writeout.sh"
data="" url="" out="" prev="" fields=""
for a in "$@"; do
    [[ $prev == --data ]] && data="$a"
    [[ $prev == --data-binary && $a == @- ]] && data=$(cat)
    [[ $prev == -o ]] && out="$a"
    [[ $prev == --data-urlencode ]] && fields+="$a"$'\n'
    prev="$a"
    url="$a"
done
echo "$url $data" >> "$SANDBOX/curl.log"
body="##" code=200
case $url in
    *Pre_Stage1.php|*service/mc_checkin.php)
        if [[ $data == *'&fwstage=1'* ]]; then
            echo "stage" >> "$SANDBOX/order.log"
            if [[ $FAKE_VERIFY == 1 ]]; then
                body="${FAKE_PREPARE:-##@VERIFY}"
                echo "prepare" >> "$SANDBOX/order.log"
            else
                body="${FAKE_STAGE:-##@GO}"
            fi
        else
            n=$(grep -c -e 'Pre_Stage1.php' -e 'mc_checkin.php' "$SANDBOX/curl.log")
            body="${FAKE_GO:-##@GO}"
            if [[ -n $FAKE_CHECKIN_N && $n -le $FAKE_CHECKIN_N ]]; then
                body="$FAKE_CHECKIN_BODY"
                echo "checkin-hold" >> "$SANDBOX/order.log"
            elif [[ $FAKE_VERIFY == 1 && $data == *'&firmware_verification=prepare'* ]]; then
                body="${FAKE_PREPARE:-##@VERIFY}"
                echo "prepare" >> "$SANDBOX/order.log"
            elif [[ $FAKE_VERIFY == 1 && $data == *'&firmware_verification=admit'* ]]; then
                body="${FAKE_ADMIT:-##@GO}"
                echo "admit" >> "$SANDBOX/order.log"
            else
                echo "checkin" >> "$SANDBOX/order.log"
            fi
        fi ;;
    *service/taskerror.php)
        printf '%s' "$fields" >> "$SANDBOX/report.log"
        echo "report" >> "$SANDBOX/order.log" ;;
    *service/firmware.php)
        if [[ $data == @* ]]; then
            n=$(ls "$SANDBOX"/fwpost.* 2>/dev/null | wc -l)
            cp "${data#@}" "$SANDBOX/fwpost.$((n + 1))"
        fi
        if [[ $data == @* ]] && grep -q '&firmware_verification=final' "${data#@}"; then
            echo "final" >> "$SANDBOX/order.log"
            body="${FAKE_FINAL_REPLY:-##@OBSERVED}"
            code="${FAKE_FINAL_STATUS:-200}"
        else
            echo "post" >> "$SANDBOX/order.log"
        fi ;;
esac
if [[ -n $out ]]; then
    printf '%s' "$body" > "$out"
else
    printf '%s' "$body"
fi
curl_writeout "$code" "" "$@"
EOF
chmod +x "$STUBBIN/curl"

# fwupdtool: the double of tests/lib/fwupdtool-double.sh. With ORDER_LOG set it
# logs "scan" and "install <plugin>". An install on a uefi_capsule device stages
# the capsule on the ESP (the device keeps its version, UpdateState 4).
write_fwupdtool_double "$FWBIN"

printf '#!/bin/bash\nif [[ $2 == fwupdtool ]]; then shift; exec "$@"; fi\nshift; exec "$@"\n' > "$STUBBIN/timeout"
printf '#!/bin/bash\necho "usleep $*" >> "$SANDBOX/usleep.calls"\nexit 0\n' > "$STUBBIN/usleep"
printf '#!/bin/bash\necho 4c4c4544-0044-0000-8000-000000000000\n' > "$STUBBIN/dmidecode"
printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/sync"
cat > "$STUBBIN/reboot" <<'EOF'
#!/bin/bash
echo "reboot" >> "$SANDBOX/order.log"
if [[ ${confirmreboot:-} == 1 ]]; then
    [[ $(grep -c '^reboot$' "$SANDBOX/order.log") -eq 2 ]] || exit 1
fi
exit 0
EOF
chmod +x "$STUBBIN"/*
write_disk_doubles "$STUBBIN"
# umount logs its call, then does what the disk double does.
mv "$STUBBIN/umount" "$STUBBIN/umount.real"
cat > "$STUBBIN/umount" <<'EOF'
#!/bin/bash
echo "umount" >> "$SANDBOX/order.log"
# FAKE_UMOUNT_FAIL: the ESP stays mounted, as with a busy volume.
[[ -n $FAKE_UMOUNT_FAIL ]] && exit 32
exec "$(dirname "$0")/umount.real" "$@"
EOF
chmod +x "$STUBBIN/umount"

host_windows() {
    disk sda
    part sda1 "$ESP_TYPE" 'MSDOS5.0'
    part sda2 "$BASIC_TYPE" "${1:-NTFS    }"
}

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"
        FAIL=$((FAIL + 1))
        echo "      order: $(order)"
        echo "      out: $(tr '\n' '|' <<< "$OUT" | cut -c1-700)"
    fi
}
join_why() { local w="" x; for x in "$@"; do [[ -n $x ]] && w="${w:+$w; }$x"; done; echo "$w"; }

NVME_ID=$(jq -r '.Devices[] | select(.Name == "KXG60ZNV512G NVMe KIOXIA 512GB") | .DeviceId' "$FIX/getdevices.json")
CAPSULE_ID=$(jq -r '.Devices[] | select(.Plugin == "uefi_capsule") | .DeviceId' "$FIX/getdevices.json")
CAPSULE_CAB=$(jq -r '[.Devices[].Releases[]? | select(.Version == "1.2.4") | .Locations[] | select(startswith("https://"))][0] | split("/") | last' "$FIX/getdevices.json")
COD_SUMMARY="UEFI System Resource Table device (Updated via capsule-on-disk)"
FIXTURE_ORIG="$SANDBOX/getdevices.orig.json"
cp "$FIX/getdevices.json" "$FIXTURE_ORIG"
# A device set with no capsule device, and one whose capsule takes capsule-on-disk.
jq 'del(.Devices[] | select(.Plugin == "uefi_capsule"))' "$FIXTURE_ORIG" > "$SANDBOX/getdevices.nocap.json"
jq --arg s "$COD_SUMMARY" '.Devices |= map(if .Plugin == "uefi_capsule" then .Summary = $s else . end)' "$FIXTURE_ORIG" > "$SANDBOX/getdevices.cod.json"

order() { tr '\n' ' ' < "$SANDBOX/order.log" 2> /dev/null; }
clear_logs() {
    rm -f "$SANDBOX"/report.log "$SANDBOX"/order.log "$SANDBOX"/curl.log "$SANDBOX"/fwupdtool.calls "$SANDBOX"/usleep.calls \
          "$SANDBOX"/lsblk.calls "$SANDBOX"/dd.calls "$SANDBOX"/mount.calls "$SANDBOX"/umount.calls "$SANDBOX"/fwpost.* \
          "$SANDBOX"/curl.before-confirm "$SANDBOX"/fwupd.before-confirm
    : > "$SANDBOX/order.log"
}
# reset DEVICES: a new host. DEVICES is nocap, cod or orig.
reset() {
    clear_logs
    rm -f "$SANDBOX"/installed.list "$SANDBOX"/staged.list "$SANDBOX"/applied.list "$SANDBOX"/mounts "$SANDBOX"/blockdevs
    rm -rf "$SANDBOX"/tmp/* "$SANDBOX/devs"
    mkdir -p "$SANDBOX/devs"
    case ${1:-nocap} in
        nocap) cp "$SANDBOX/getdevices.nocap.json" "$FIX/getdevices.json" ;;
        cod) cp "$SANDBOX/getdevices.cod.json" "$FIX/getdevices.json" ;;
        *) cp "$FIXTURE_ORIG" "$FIX/getdevices.json" ;;
    esac
    FAKE_AFTER=done FAKE_CHECKIN_N="" FAKE_CHECKIN_BODY="" FWFIRST="" FAKE_UMOUNT_FAIL=""
    FAKE_META_WHY="" FAKE_GO="" FWAFTER="" FAKE_STAGE="" CONFIRM_REBOOT=""
    FAKE_VERIFY="" FAKE_PREPARE="" FAKE_ADMIT="" FAKE_FINAL_REPLY="" FAKE_FINAL_STATUS=""
    FOGTASKID="" FAKE_TASK=""
}
# The host restarts after a capsule run: /tmp is gone, the logs start again,
# and the firmware applies each staged capsule. The ESP stays.
next_boot() {
    clear_logs
    rm -rf "$SANDBOX"/tmp/*
    rm -f "$SANDBOX/installed.list" "$SANDBOX/mounts"
    cat "$SANDBOX/staged.list" >> "$SANDBOX/applied.list" 2> /dev/null
    rm -f "$SANDBOX/staged.list"
}
# run <script>: the script with the doubles on PATH and the FOS variables of a
# task. FWFIRST sets fwfirst. OUT is the output, RC the exit status.
run() {
    OUT="$(
        set +u
        export PATH="$FWBIN:$STUBBIN:$PATH"
        export SANDBOX FIX REAL_DD FAKE_AFTER FAKE_CHECKIN_N FAKE_CHECKIN_BODY FAKE_UMOUNT_FAIL FAKE_META_WHY FAKE_GO FAKE_STAGE
        export FAKE_VERIFY FAKE_PREPARE FAKE_ADMIT FAKE_FINAL_REPLY FAKE_FINAL_STATUS
        export ORDER_LOG="$SANDBOX/order.log"
        unset FWUPD_UEFI_ESP_PATH fwfirst fwafter confirmreboot mc fogtaskid
        [[ -n $FOGTASKID ]] && export fogtaskid="$FOGTASKID" FAKE_TASK
        [[ -n $CONFIRM_REBOOT ]] && export confirmreboot="$CONFIRM_REBOOT"
        [[ -n $FWAFTER ]] && export fwafter="$FWAFTER"
        [[ -n $FWFIRST ]] && export fwfirst="$FWFIRST"
        [[ $FWFIRST == mc ]] && export mc=yes
        export web="http://fog.example/fog/" mac="02:00:00:00:0E:11" img=testimg
        bash "$SANDBOX/$1" < /dev/null
        echo "RC=$?"
    )" 2>&1
    RC=$(sed -n 's/^RC=//p' <<< "$OUT")
}
# The order of the firmware steps, as a pattern check: every word of $@ appears
# in order.
in_order() {
    local o=" $(order)" w
    for w; do
        [[ $o == *" $w "* ]] || { echo "no '$w' in the right place"; return; }
        o=" ${o#*" $w "}"
    done
}
# Every $@ is in the reports that went to the task log.
report_has() {
    local r w
    r=$(cat "$SANDBOX/report.log" 2> /dev/null)
    for w; do [[ $r == *"$w"* ]] || return 1; done
}
count() { grep -c "^$1\( \|\$\)" "$SANDBOX/order.log" 2> /dev/null; }
esp_file() { [[ -e $SANDBOX/devs/sda1.fs/$1 ]]; }

# 1. Firmware Update task, no capsule: the same steps in the same order, the
# same posts, then the completion. One check-in, one scan before and one after,
# the offer post, the install, the final post, the unmount, then complete.
reset orig
host_windows
FWFIRST=""
run fog.fwupdate
why=$(in_order checkin scan post install scan post umount complete)
[[ $(count checkin) -eq 1 && $(count post) -eq 2 && $(count reboot) -eq 0 ]] || why=$(join_why "$why" "checkin/post/reboot counts: $(count checkin)/$(count post)/$(count reboot)")
[[ $OUT == *"Firmware Update Results"* ]] || why=$(join_why "$why" "no results table")
note "Firmware Update task: check-in, scan, offer post, install, scan, post, unmount, complete" "$why"

# 2. Firmware Update task, capsule staged: reboot after the unmount, no completion.
reset cod
host_windows
run fog.fwupdate
why=$(in_order checkin scan post install scan post umount reboot)
[[ $(count complete) -eq 0 ]] || why=$(join_why "$why" "the task completed")
esp_file EFI/fog/fwupdate-staged || why=$(join_why "$why" "no marker")
note "Firmware Update task, capsule staged: marker, unmount, reboot, no completion" "$why"

# 3. A deploy without fwfirst runs no firmware step.
reset orig
host_windows
run fog.download
why=""
[[ $(order) == "checkin checkimgvar deploy mounts=0 " ]] || why="order is '$(order)'"
[[ ! -e $SANDBOX/fwupdtool.calls && ! -e $SANDBOX/mount.calls ]] || why=$(join_why "$why" "fwupdtool or mount was called")
[[ $RC == 0 && $OUT == *"DEPLOY STARTED"* ]] || why=$(join_why "$why" "the deploy did not start")
note "a deploy without fwfirst runs no firmware step" "$why"

# 4. fwfirst=0 is no firmware step either.
reset orig
host_windows
FWFIRST=0
run fog.download
why=""
[[ $(order) == "checkin checkimgvar deploy mounts=0 " && ! -e $SANDBOX/fwupdtool.calls ]] || why="order is '$(order)'"
note "fwfirst=0 runs no firmware step" "$why"

# 5. fwfirst=1, no capsule: one check-in, the firmware installs and posts, the
# ESP is unmounted, then the deploy, in one boot.
reset nocap
host_windows
FWFIRST=1
run fog.download
why=$(in_order checkin scan post install scan post umount checkimgvar deploy)
[[ $(count checkin) -eq 1 && $(count reboot) -eq 0 && $(count complete) -eq 0 ]] || why=$(join_why "$why" "counts checkin/reboot/complete: $(count checkin)/$(count reboot)/$(count complete)")
[[ $(order) == *"deploy mounts=0 " ]] || why=$(join_why "$why" "the ESP was still mounted at the deploy")
[[ $(count report) -eq 0 ]] || why=$(join_why "$why" "a clean run reported '$(cat "$SANDBOX/report.log")'")
[[ $OUT == *"Firmware Update Results"* && $RC == 0 ]] || why=$(join_why "$why" "no results table or the deploy did not start")
note "fwfirst=1, no capsule: check-in, firmware installs and posts, ESP unmounted, then the deploy" "$why"

# 6. fwfirst=1, capsule staged: the host reboots, the task is not completed,
# and the deploy does not start. Model the report token already loaded by FOS
# from hostinfo. A fresh boot receives a different token for the same task.
reset cod
host_windows
FWFIRST=1
first_token=$(printf '%064d' 1)
reboot_token=$(printf '%064d' 2)
printf "export fogreporttoken='%s'\n" "$first_token" > "$SANDBOX/tmp/fogreport.vars"
run fog.download
why=$(in_order checkin scan post install scan post umount reboot)
[[ $(count complete) -eq 0 && $(count deploy) -eq 0 ]] || why=$(join_why "$why" "completed or deployed after staging a capsule")
esp_file EFI/fog/fwupdate-staged || why=$(join_why "$why" "no marker on the ESP")
[[ $(count checkin) -eq 1 ]] || why=$(join_why "$why" "$(count checkin) check-ins")
[[ $(count reboot) -eq 1 ]] || why=$(join_why "$why" "expected exactly one reboot")
grep -q "&fogreporttoken=$first_token" "$SANDBOX/fwpost.1" || why=$(join_why "$why" "first post did not carry its boot's report token")
grep -q '&firmware_verification=final' "$SANDBOX"/fwpost.* && why=$(join_why "$why" "sent a final observation before reboot")
note "fwfirst=1, capsule staged: advisory inventory, one reboot, no deploy" "$why"

# 7. The next boot, marker present: the same deploy checks in, runs the second
# pass (the capsule applied), removes the marker, posts the inventory, and the
# deploy goes on. No second staging, no second reboot.
next_boot applied
FWFIRST=1
printf "export fogreporttoken='%s'\n" "$reboot_token" > "$SANDBOX/tmp/fogreport.vars"
run fog.download
why=$(in_order checkin scan post umount checkimgvar deploy)
esp_file EFI/fog/fwupdate-staged && why=$(join_why "$why" "the marker is still on the ESP")
[[ $(count reboot) -eq 0 && $(count "install uefi_capsule") -eq 0 ]] || why=$(join_why "$why" "rebooted or staged the capsule again")
[[ $OUT == *"Checking the capsules staged before the reboot"* ]] || why=$(join_why "$why" "no second pass")
[[ $(count post) -ge 1 ]] || why=$(join_why "$why" "no inventory post")
[[ $(order) == *"deploy mounts=0 " ]] || why=$(join_why "$why" "the ESP was still mounted at the deploy")
grep -q "&fogreporttoken=$reboot_token" "$SANDBOX/fwpost.1" || why=$(join_why "$why" "the rebooted host did not report with its current token")
grep -q -e "&fogreporttoken=$first_token" -e '&firmware_verification=final' "$SANDBOX"/fwpost.* && why=$(join_why "$why" "the legacy path sent a stale token or a final report")
note "fwfirst=1, marker present: new token on the advisory report, no second reboot, then deploy" "$why"

# 7b. The note of a canceled Firmware Update task, or a write that was
# interrupted, does not stop a deploy: it is removed and the deploy goes on.
for left in fwupdate-staged fwupdate-staged.new; do
    reset nocap
    host_windows
    FWFIRST=1
    mkdir -p "$SANDBOX/devs/sda1.fs/EFI/fog"
    printf '#task 41\n#report \n' > "$SANDBOX/devs/sda1.fs/EFI/fog/$left"
    run fog.download
    why=$(in_order checkin scan post install scan post umount checkimgvar deploy)
    esp_file "EFI/fog/$left" && why=$(join_why "$why" "the leftover note is still on the ESP")
    note "fwfirst=1, a leftover note ($left) of another task: removed, then the deploy" "$why"
done

# A required verification prepares on each boot and keeps the final scan and
# imaging admission after the capsule reboot. Tokens stand in for hostinfo.
reset nocap
host_windows
FWFIRST=1
FAKE_VERIFY=1
run fog.download
why=$(in_order prepare scan post install scan post umount scan final admit checkimgvar deploy)
[[ $(count reboot) -eq 0 && $(count final) -eq 1 ]] || why=$(join_why "$why" "the same-boot update did not finish before its one final observation")
note "verification required: a firmware update without reboot finishes before the final scan" "$why"

reset cod
host_windows
FWFIRST=1
FAKE_VERIFY=1
printf "export fogreporttoken='%s'\n" "$first_token" > "$SANDBOX/tmp/fogreport.vars"
run fog.download
why=$(in_order prepare scan post install scan post umount reboot)
[[ $(count reboot) -eq 1 && $(count admit) -eq 0 && $(count final) -eq 0 && $(count deploy) -eq 0 ]] || why=$(join_why "$why" "the first boot did not stop at one reboot")
grep -q "firmware_verification=prepare&fogreporttoken=$first_token" "$SANDBOX/curl.log" || why=$(join_why "$why" "preparation did not use this boot's token")
note "verification required: prepare and reboot without a final scan or admission" "$why"

next_boot applied
printf "export fogreporttoken='%s'\n" "$reboot_token" > "$SANDBOX/tmp/fogreport.vars"
run fog.download
why=$(in_order prepare scan post umount scan final admit checkimgvar deploy)
[[ $(count reboot) -eq 0 && $(count "install uefi_capsule") -eq 0 && $(count final) -eq 1 && $(count admit) -eq 1 ]] || why=$(join_why "$why" "unexpected reboot, install, final report, or admission count")
grep -q "firmware_verification=prepare&fogreporttoken=$reboot_token" "$SANDBOX/curl.log" || why=$(join_why "$why" "preparation did not run with the new token")
grep -q "firmware_verification=admit&fogreporttoken=$reboot_token" "$SANDBOX/curl.log" || why=$(join_why "$why" "admission did not use the new token")
grep -q "&fogreporttoken=$reboot_token&firmware_verification=final" "$SANDBOX"/fwpost.* || why=$(join_why "$why" "the final observation did not use the new token")
note "verification required: reprepare on the next boot, report, then admit without rebooting again" "$why"

reset nocap
host_windows
FAKE_VERIFY=1
FAKE_PREPARE='##@VERIFY nofirmware'
FAKE_FINAL_REPLY='##'
run fog.download
why=$(in_order prepare scan final report)
[[ $(count admit) -eq 0 && $(count deploy) -eq 0 ]] || why=$(join_why "$why" "a legacy report acknowledgment let the deploy continue")
note "verification required: no admission after an unacknowledged final report" "$why"

reset nocap
host_windows
FAKE_VERIFY=1
FAKE_PREPARE='##@VERIFY nofirmware'
FAKE_FINAL_REPLY='##'
FAKE_FINAL_STATUS=409
run fog.download
why=$(in_order prepare scan final admit checkimgvar deploy)
[[ $(count report) -eq 0 ]] || why=$(join_why "$why" "the report conflict was treated as a failed deployment")
note "verification required: a conflicting repeat leaves the admission decision to Core" "$why"

reset nocap
host_windows
FWFIRST=mc
FAKE_VERIFY=1
FAKE_PREPARE='##@VERIFY nofirmware'
FAKE_ADMIT='##@FAIL The installed firmware is below the minimum'
run fog.download
why=$(in_order stage prepare scan final admit report)
[[ $(count install) -eq 0 && $(count reboot) -eq 0 && $(count deploy) -eq 0 ]] || why=$(join_why "$why" "a refused participant updated, rebooted, or reached imaging")
[[ $OUT == *"The installed firmware is below the minimum"* ]] || why=$(join_why "$why" "no server refusal reason")
note "multicast verification required: an observed report alone does not admit a participant" "$why"

# 8. A failed install still deploys: the device keeps its old version.
reset nocap
host_windows
FWFIRST=1
FAKE_AFTER=same
run fog.download
why=$(in_order install scan post umount deploy)
[[ $OUT == *"failed"* ]] || why=$(join_why "$why" "the failure is not in the results")
[[ $(count report) -eq 1 ]] || why=$(join_why "$why" "$(count report) reports, not 1")
report_has "type=warning" "Firmware updates before the deploy:" ": failed: " || why=$(join_why "$why" "the report is '$(cat "$SANDBOX/report.log" 2> /dev/null)'")
[[ -z $(in_order report deploy) && ! $(cat "$SANDBOX/usleep.calls" 2> /dev/null) == *60000000* ]] || why=$(join_why "$why" "the report held the deploy, or came after it")
note "a failed install still deploys, and the task log gets one warning" "$why"

# 9. A BitLocker volume skips the capsule, and the deploy goes on.
reset cod
host_windows '-FVE-FS-'
FWFIRST=1
run fog.download
why=$(in_order checkin scan post umount deploy)
[[ $OUT == *"BitLocker"* ]] || why=$(join_why "$why" "no BitLocker reason")
[[ $(count reboot) -eq 0 && $(count "install uefi_capsule") -eq 0 ]] || why=$(join_why "$why" "staged a capsule")
report_has "type=warning" "BitLocker volume" || why=$(join_why "$why" "no warning in the task log")
note "a BitLocker skip still deploys, and the task log says so" "$why"

# 10. No ESP skips the capsule, and the deploy goes on.
reset cod
disk sda
part sda1 "$BASIC_TYPE" 'NTFS    '
FWFIRST=1
run fog.download
why=$(in_order checkin scan post deploy)
[[ $OUT == *"no EFI system partition"* ]] || why=$(join_why "$why" "no ESP reason")
[[ $(count reboot) -eq 0 && $(count "install uefi_capsule") -eq 0 ]] || why=$(join_why "$why" "staged a capsule")
note "an ESP skip (no ESP) still deploys" "$why"

# 11. An ESP that does not mount skips the capsule, and the deploy goes on.
reset cod
host_windows
FWFIRST=1
mv "$SANDBOX/devs/sda1.fs" "$SANDBOX/devs/sda1.fs.gone"
run fog.download
why=$(in_order checkin scan post deploy)
[[ $OUT == *"did not mount"* ]] || why=$(join_why "$why" "no mount reason")
note "an ESP skip (does not mount) still deploys" "$why"

# 12. A hold: the check-in waits on ##@WAIT, prints the server's text without
# the prefix, takes no firmware step meanwhile, and proceeds on ##@GO.
reset nocap
host_windows
FWFIRST=1
FAKE_CHECKIN_N=2
FAKE_CHECKIN_BODY="##@WAIT 2 firmware updates are running; the limit is 2"
run fog.download
why=""
[[ $(count checkin-hold) -eq 2 && $(count checkin) -eq 1 ]] || why="holds/go: $(count checkin-hold)/$(count checkin)"
[[ $OUT == *"2 firmware updates are running; the limit is 2 (waiting 0 s)"* && $OUT == *"limit is 2 (waiting 30 s)"* ]] || why=$(join_why "$why" "the wait text is wrong")
[[ $OUT != *"##@WAIT"* ]] || why=$(join_why "$why" "the prefix is printed")
[[ $(grep -c 'usleep 30000000' "$SANDBOX/usleep.calls") -eq 2 ]] || why=$(join_why "$why" "no 30 s sleep per hold")
o=$(order)
[[ $o == "checkin-hold checkin-hold checkin scan "* ]] || why=$(join_why "$why" "firmware step before the go")
[[ $o == *"deploy mounts=0 " ]] || why=$(join_why "$why" "the deploy did not start after the go")
note "fog.checkin waits on ##@WAIT (the server's text, 30 s) and proceeds on ##@GO" "$why"

# 13. ##@GO at once: no wait.
reset nocap
host_windows
FWFIRST=1
run fog.download
why=""
[[ $OUT != *"waiting"* && $(count checkin-hold) -eq 0 ]] || why="waited on a go"
note "fog.checkin proceeds on ##@GO without a wait" "$why"

# 14. A deploy that staged a capsule whose marker cannot be written (a file
# named EFI/fog is in the way) still reboots before it images, and never
# completes. Without the marker the next boot runs a first pass.
reset cod
host_windows
mkdir -p "$SANDBOX/devs/sda1.fs/EFI"
: > "$SANDBOX/devs/sda1.fs/EFI/fog"
FWFIRST=1
run fog.download
why=$(in_order checkin scan post install scan post umount reboot)
[[ $(count "install uefi_capsule") -eq 1 ]] || why=$(join_why "$why" "the capsule was not staged")
[[ $(count deploy) -eq 0 && $(count complete) -eq 0 ]] || why=$(join_why "$why" "deployed or completed over a staged capsule")
[[ $OUT == *"staged, not checked"* ]] || why=$(join_why "$why" "no staged-not-checked result")
note "a deploy with a staged capsule and no marker still reboots before it images" "$why"

# 15. A deploy whose ESP does not unmount stops with an error and writes no disk.
reset nocap
host_windows
FWFIRST=1
FAKE_UMOUNT_FAIL=1
run fog.download
why=""
[[ $OUT == *"An error has been detected"* && $OUT == *"Could not unmount the EFI system partition after the firmware updates"* ]] || why="no error banner or message"
[[ $RC == 1 ]] || why=$(join_why "$why" "exit status $RC, not 1")
[[ $(count deploy) -eq 0 && $(count checkimgvar) -eq 0 ]] || why=$(join_why "$why" "the deploy went on")
note "a deploy whose ESP does not unmount stops with an error" "$why"

# 16. The same unmount failure in a Firmware Update task is unchanged: it prints
# the line and the task completes.
reset nocap
host_windows
FAKE_UMOUNT_FAIL=1
run fog.fwupdate
why=""
[[ $OUT == *"Could not unmount the EFI system partition"* && $OUT != *"An error has been detected"* ]] || why="the task did not print its line, or it raised an error"
[[ $(count complete) -eq 1 ]] || why=$(join_why "$why" "the task did not complete")
note "an unmount failure in a Firmware Update task prints a line and completes" "$why"

# 17. No metadata: the deploy goes on, and the task log says why. A backslash in
# the reason arrives as it is.
reset nocap
host_windows
FWFIRST=1
FAKE_META_WHY='HTTP 404 for firmware.xml.zst a\nb'
run fog.download
why=$(in_order checkin report checkimgvar deploy)
report_has "type=warning" 'No firmware updates: HTTP 404 for firmware.xml.zst a\nb' || why=$(join_why "$why" "the report is '$(cat "$SANDBOX/report.log" 2> /dev/null)'")
note "no metadata: the deploy goes on, and the task log says why" "$why"

# 18. "##@GO nofirmware": the server took the step away. FOS said it had the
# step, does no firmware work, reports nothing, and deploys.
reset nocap
host_windows
FWFIRST=1
FAKE_GO="##@GO nofirmware"
run fog.download
why=""
[[ $(order) == "checkin checkimgvar deploy mounts=0 " && ! -e $SANDBOX/fwupdtool.calls ]] || why="order is '$(order)'"
grep -q 'Pre_Stage1.php.*&fwfirst=1' "$SANDBOX/curl.log" || why=$(join_why "$why" "the check-in did not say fwfirst=1")
note "##@GO nofirmware: no firmware step, no report, then the deploy" "$why"

# 19. A deploy without the step does not send fwfirst.
reset nocap
host_windows
run fog.download
why=""
grep -q 'fwfirst' "$SANDBOX/curl.log" && why="the check-in sent fwfirst"
note "a deploy without the firmware step does not send fwfirst" "$why"

# 19. fwafter=1 (fogproject#3147): the update follows a deploy in the same boot.
# No prompt, and its own answer replaces the one the deploy left for S99fog.
reset nocap
host_windows
FWAFTER=1
echo 0 > "$SANDBOX/tmp/shutdown.fog"
echo 'echo "complete" >> "$SANDBOX/order.log"; serverShutdown=1' > "$SANDBOX/nonimgcomplete.stub"
run fog.fwupdate
why=$(in_order checkin scan post install scan post complete)
[[ $OUT != *"Press [Enter]"* ]] || why=$(join_why "$why" "it waits at the prompt")
[[ $(cat "$SANDBOX/tmp/shutdown.fog") == 1 ]] || why=$(join_why "$why" "shutdown.fog is '$(cat "$SANDBOX/tmp/shutdown.fog")'")
note "after a deploy: no prompt, and the firmware task decides the final action" "$why"

# 20. The same with a capsule: the reboot comes first, and the task log says
# that the result is still open.
reset cod
host_windows
FWAFTER=1
echo 0 > "$SANDBOX/tmp/shutdown.fog"
run fog.fwupdate
why=$(in_order checkin report reboot)
[[ $(count complete) -eq 0 ]] || why=$(join_why "$why" "the task completed before the capsule was judged")
report_has "type=warning" "The result is not verified" || why=$(join_why "$why" "the report is '$(cat "$SANDBOX/report.log" 2> /dev/null)'")
note "after a deploy, with a capsule: the task log says the result is open, then the reboot" "$why"

# 21. A Firmware Update task of its own keeps its prompt, sends no such report
# and leaves shutdown.fog alone.
reset nocap
host_windows
run fog.fwupdate
why=""
[[ $OUT == *"Press [Enter]"* ]] || why="no prompt"
[[ ! -e $SANDBOX/tmp/shutdown.fog && $(count report) -eq 0 ]] || why=$(join_why "$why" "it wrote shutdown.fog or a report")
note "a Firmware Update task without a deploy is unchanged" "$why"

# 22. fwfirst=mc (fogproject#3147): a multicast deploy updates before the
# check-in that joins its session, and that check-in does not ask again.
reset nocap
host_windows
FWFIRST=mc
run fog.download
why=$(in_order stage scan post install scan post umount checkin checkimgvar deploy)
[[ $(count stage) -eq 1 && $(count checkin) -eq 1 && $(count reboot) -eq 0 ]] || why=$(join_why "$why" "counts stage/checkin/reboot: $(count stage)/$(count checkin)/$(count reboot)")
grep -q 'fwfirst' "$SANDBOX/curl.log" && why=$(join_why "$why" "a check-in sent fwfirst")
note "multicast: the firmware step, then one check-in that joins, then the deploy" "$why"

# 23. A capsule: the host reboots and has not joined.
reset cod
host_windows
FWFIRST=mc
run fog.download
why=$(in_order stage scan post install scan post umount reboot)
[[ $(count checkin) -eq 0 && $(count deploy) -eq 0 ]] || why=$(join_why "$why" "joined or deployed before the capsule reboot")
note "multicast, capsule staged: the reboot comes before the host joins" "$why"

# 24. The next boot judges the capsule, then joins.
next_boot applied
FWFIRST=mc
run fog.download
why=$(in_order stage scan post umount checkin checkimgvar deploy)
[[ $(count reboot) -eq 0 && $OUT == *"Checking the capsules staged before the reboot"* ]] || why=$(join_why "$why" "no second pass, or a second reboot")
note "multicast, back from the capsule reboot: second pass, then the host joins" "$why"

# 25. The server leaves the step out.
reset nocap
host_windows
FWFIRST=mc
FAKE_STAGE="##@GO nofirmware"
run fog.download
why=""
[[ $(order) == "stage checkin checkimgvar deploy mounts=0 " && ! -e $SANDBOX/fwupdtool.calls ]] || why="order is '$(order)'"
note "multicast, ##@GO nofirmware: no firmware step, the host joins" "$why"

# 26. No usable answer: the host does not wait for firmware for ever.
reset nocap
host_windows
FWFIRST=mc
FAKE_STAGE="Failed to update Task"
run fog.download
why=""
[[ $(count stage) -eq 10 && $(count checkin) -eq 1 && $(count scan) -eq 0 && $(order) == *"checkin checkimgvar deploy mounts=0 " ]] || why="order is '$(order)'"
[[ $OUT == *"No firmware updates: "*"Failed to update Task"* ]] || why=$(join_why "$why" "no reason on the screen")
note "multicast, no usable answer: ten tries, then the host joins" "$why"

# 27. ##@FAIL: the session started without the host. The task fails with the
# server's reason, and the disk is not touched.
reset nocap
host_windows
FWFIRST=mc
FAKE_GO="##@FAIL The multicast session started"
run fog.download
why=$(in_order stage scan umount checkin report)
[[ $(count deploy) -eq 0 && $(count checkin) -eq 1 ]] || why=$(join_why "$why" "it deployed or asked again")
report_has "type=error" "The multicast session started" || why=$(join_why "$why" "the report is '$(cat "$SANDBOX/report.log" 2> /dev/null)'")
grep -q '##@FAIL' "$SANDBOX/report.log" && why=$(join_why "$why" "the report has the marker")
note "##@FAIL: the task fails with the reason, before the deploy" "$why"

# 28. The task was canceled, or another one took its place (fogproject#4576).
# The server names it with X-FOG-Task: none. No firmware is written, nothing is
# deployed, and no report ends the newer task.
GONE='The task this machine started is no longer active.'
for workflow in standalone first-unicast first-multicast; do
    reset orig
    host_windows
    FAKE_GO="$GONE" FAKE_STAGE="$GONE" FOGTASKID=41 FAKE_TASK=none
    script=fog.download
    case $workflow in
        standalone) script=fog.fwupdate ;;
        first-unicast) FWFIRST=1 ;;
        first-multicast) FWFIRST=mc ;;
    esac
    run "$script"
    why=""
    [[ $RC != 0 && ! -e $SANDBOX/fwupdtool.calls && $(count deploy) -eq 0 && $(count complete) -eq 0 ]] || why="it went on: $(order)"
    [[ $(count report) -eq 0 ]] || why=$(join_why "$why" "it sent a report")
    [[ $OUT == *"This task is no longer active in FOG"*"$GONE"* ]] || why=$(join_why "$why" "no clear text")
    note "$workflow: a task that is gone stops before any firmware write" "$why"
done

# 29. The task ends while the firmware step runs. The step has written the ESP,
# so the text must not say that the disk did not change.
reset orig
host_windows
FWFIRST=mc FAKE_GO="$GONE" FOGTASKID=41 FAKE_TASK=none
run fog.download
why=$(in_order stage install umount checkin)
# The step itself can send a warning before the check-in.
[[ $RC != 0 && $(count deploy) -eq 0 ]] && ! report_has type=error || why=$(join_why "$why" "it deployed or sent an error report")
[[ $OUT == *"So FOS stops, and it does not write the image."* && $OUT != *"does not change the disk"* ]] || why=$(join_why "$why" "wrong text")
note "a task that ends during the firmware step: no deploy, and a true text" "$why"

# Cancellation during confirmation, reached through each real reboot caller.
# No server call, install, completion or imaging may follow the first Enter.
for workflow in standalone after-deploy first-unicast first-multicast; do
    reset cod
    host_windows
    CONFIRM_REBOOT=1
    script=fog.fwupdate
    case $workflow in
        after-deploy) FWAFTER=1 ;;
        first-unicast) script=fog.download; FWFIRST=1 ;;
        first-multicast) script=fog.download; FWFIRST=mc ;;
    esac
    run "$script"
    why=$(in_order install umount confirm reboot confirm reboot)
    [[ $(order) == *" confirm reboot confirm reboot " ]] || why=$(join_why "$why" "activity after confirmation: $(order)")
    cmp -s "$SANDBOX/curl.before-confirm" "$SANDBOX/curl.log" || why=$(join_why "$why" "a server call followed confirmation")
    cmp -s "$SANDBOX/fwupd.before-confirm" "$SANDBOX/fwupdtool.calls" || why=$(join_why "$why" "fwupd ran after confirmation")
    [[ $(count complete) -eq 0 && $(count deploy) -eq 0 && $RC == 0 ]] || why=$(join_why "$why" "the task completed or continued")
    [[ $OUT != *"Press [Enter] key to continue"* ]] || why=$(join_why "$why" "the old timed prompt also ran")
    note "$workflow: confirming after cancellation only reboots, including retry" "$why"
done

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
