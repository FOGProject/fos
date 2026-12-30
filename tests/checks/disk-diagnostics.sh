#!/bin/bash
#
# Assertion harness for the disk health record and the Disk Diagnostics task
# (fogproject#2354, round 2).
#
#   tests/checks/disk-diagnostics.sh   # run all cases, exit non-zero on any failure
#
# Covers diskHealthVerdict(), diskHealthDetail(), diskSelfTest(),
# reportDiskHealth(), the deploy path of diskHealthCheck() and the whole of
# bin/fog.diskdiag. smartctl, nvme, curl, usleep and dmidecode are doubles on
# PATH; jq is the real one. The curl double answers by URL and records every
# POST, so a case can read what the server would have received.
#
# The fixtures under fixtures/disk-diagnostics are smartctl 7.x JSON. The NVMe
# one is a real `smartctl -j -a` capture with the serial replaced and a few
# counters changed. The ATA ones are built from the key names that
# smartmontools' ataprint.cpp writes (ata_smart_attributes.table[].raw.value,
# wwn.naa/oui/id, ata_device_statistics.pages[].table[], and
# ata_smart_data.self_test.status), because no SATA disk was on the machine.
#
# Red-proof hooks: DISKDIAG_SCRIPT and FUNCS_SCRIPT point a case at a modified
# copy of fog.diskdiag or funcs.sh.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
FUNCS="${FUNCS_SCRIPT:-$REPO_LIB/funcs.sh}"
DIAG="${DISKDIAG_SCRIPT:-$OVERLAY/bin/fog.diskdiag}"

[[ -f $FUNCS && -f $DIAG ]] || { echo "ERROR: cannot find funcs.sh or fog.diskdiag" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

FIX="$SANDBOX/fx"
mkdir -p "$FIX"
cp "$HERE"/fixtures/disk-diagnostics/*.json "$FIX/"

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#/tmp/fogreport\.#$SANDBOX/fogreport.#g" \
    "$FUNCS" > "$SANDBOX/funcs.sh"
# What a task needs from the machine: no lsblk, no screen, no key press.
cat >> "$SANDBOX/funcs.sh" <<'EOF'
# FAKE_MD is "disk=array" pairs (a bare disk is a member of md0), the members of
# a host's arrays. FAKE_MDM is "array=disk,disk" pairs, what sysfs slaves/ holds.
mdHolders() { local p; for p in $FAKE_MD; do [[ ${p%%=*} == "$1" ]] && { [[ $p == *=* ]] && echo "${p#*=}" || echo md0; }; done; return 0; }
mdMembers() { local p; for p in $FAKE_MDM; do [[ ${p%%=*} == "${1##*/}" ]] && tr , '\n' <<< "${p#*=}"; done; return 0; }
clearScreen() { :; }
displayBanner() { :; }
debugPause() { :; }
resultPause() { :; }
dots() { printf '%s... ' "$*"; }
EOF
sed -e "s#^\. /usr/share/fog/lib/funcs\.sh#. $SANDBOX/funcs.sh#" \
    -e "s#^\. /bin/fog\.nonimgcomplete#. $SANDBOX/nonimgcomplete.sh#" \
    "$DIAG" > "$SANDBOX/fog.diskdiag"
echo 'echo "COMPLETE" >> "$SANDBOX/complete.marker"' > "$SANDBOX/nonimgcomplete.sh"

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" "$OVERLAY/bin/fog.curl" > "$STUBBIN/fog.curl"
chmod +x "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"

# curl: one line per call in curl.log, "<url> <data>". FAKE_DH picks the answer
# of service/diskhealth.php: ok (##), 404, empty (200 and no body), down (no
# connection). Pre_Stage1 always sends the go.
cat > "$STUBBIN/curl" <<'EOF'
#!/bin/bash
data="" url="" prev=""
for a in "$@"; do
    [[ $prev == --data-binary && $a == @- ]] && data=$(cat)
    prev="$a"
    url="$a"
done
echo "$url $data" >> "$SANDBOX/curl.log"
args="$*"
echo "${args//$'\n'/ }" >> "$SANDBOX/curl.args"
body="##" code=200
case $url in
    *Pre_Stage1.php) body="##@GO" ;;
    *service/diskhealth.php)
        case ${FAKE_DH:-ok} in
            404) body="Not Found" code=404 ;;
            empty) body="" ;;
            down) exit 7 ;;
        esac ;;
esac
printf '%s\n\n%s' "$body" "$code"
EOF
chmod +x "$STUBBIN/curl"

# smartctl. -H: exit FAKE_RC (disk=rc pairs). -j -a and -j -l devstat: a fixture
# per disk, exit FAKE_A_RC. -t short: exit FAKE_T_RC. -j -c -l selftest: the
# fixture for the next state in FAKE_ST (disk=state,state,... the last repeats).
cat > "$STUBBIN/smartctl" <<'EOF'
#!/bin/bash
disk="${@: -1}"
base="${disk##*/}"
echo "$*" >> "$SANDBOX/smartctl.calls"
pair() { local p; for p in $1; do [[ ${p%%=*} == "$disk" ]] && { echo "${p#*=}"; return; }; done; echo "${2:-0}"; }
case "$*" in
    "-H "*) exit "$(pair "$FAKE_RC")" ;;
    "-j -a "*)
        [[ -f $FIX/$base.a.json ]] && cat "$FIX/$base.a.json"
        exit "$(pair "$FAKE_A_RC")" ;;
    "-j -l devstat "*)
        [[ -f $FIX/$base.devstat.json ]] && cat "$FIX/$base.devstat.json"
        exit 0 ;;
    "-t short "*) exit "$(pair "$FAKE_T_RC")" ;;
    "-j -c -l selftest "*)
        seq="$(pair "$FAKE_ST" running)"
        IFS=, read -ra states <<< "$seq"
        n=$(cat "$SANDBOX/st.$base" 2>/dev/null || echo 0)
        echo $((n + 1)) > "$SANDBOX/st.$base"
        i=$n; ((i >= ${#states[@]})) && i=$((${#states[@]} - 1))
        cat "$FIX/$base.st.${states[$i]}.json"
        exit 0 ;;
    "-j -c "*)
        [[ -f $FIX/$base.c.json ]] && cat "$FIX/$base.c.json"
        exit 0 ;;
    "-j -l selftest "*)
        # The log as it was before the test started.
        if [[ -f $FIX/$base.st.before.json ]]; then cat "$FIX/$base.st.before.json"; else echo '{}'; fi
        exit 0 ;;
esac
exit 0
EOF
chmod +x "$STUBBIN/smartctl"

# lsblk: the pool query lists FAKE_DISKS (and FAKE_ZERO as 0B); the per-disk
# query says usb and removable for the disks in FAKE_USB.
cat > "$STUBBIN/lsblk" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/lsblk.calls"
case "$*" in
    "-dpno KNAME,SIZE "*)
        for d in $FAKE_DISKS; do echo "$d 100G"; done
        for d in $FAKE_ZERO; do echo "$d 0B"; done ;;
    "-pdPno SERIAL,WWN "*) echo 'SERIAL="" WWN=""' ;;
    # FAKE_PK is "partition=disk" pairs: the parent disk of a partition.
    "-dno PKNAME "*)
        d="${@: -1}"; d="${d##*/}"
        for p in $FAKE_PK; do [[ ${p%%=*} == "$d" ]] && echo "${p#*=}"; done ;;
    "-dPno TRAN,RM "*)
        d="${@: -1}"
        if grep -qxF -- "$d" <<< "${FAKE_USB//[[:space:]]/$'\n'}"; then
            echo 'TRAN="usb" RM="1"'
        else
            echo 'TRAN="sata" RM="0"'
        fi ;;
esac
exit 0
EOF
chmod +x "$STUBBIN/lsblk"
# getHardDisk() reads a size and a UUID of each disk to match Host Primary Disk.
printf '#!/bin/bash\necho 1000000000\n' > "$STUBBIN/blockdev"
printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/blkid"
chmod +x "$STUBBIN/blockdev" "$STUBBIN/blkid"

cat > "$STUBBIN/nvme" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/nvme.calls"
[[ $FAKE_CW == fail ]] && exit 1
echo "{\"critical_warning\": ${FAKE_CW:-0}}"
EOF
chmod +x "$STUBBIN/nvme"

# timeout: records its arguments, runs the command after "-k 5 30", or gives up
# with 124 like the real one when FAKE_TIMEOUT is set.
cat > "$STUBBIN/timeout" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/timeout.calls"
[[ -n $FAKE_TIMEOUT ]] && exit 124
shift 3
exec "$@"
EOF
chmod +x "$STUBBIN/timeout"

# usleep records its argument and does not sleep, so a case can count the waits.
cat > "$STUBBIN/usleep" <<'EOF'
#!/bin/bash
echo "$1" >> "$SANDBOX/usleep.calls"
exit 0
EOF
chmod +x "$STUBBIN/usleep"
printf '#!/bin/bash\necho 4c4c4544-0044-0000-8000-000000000000\n' > "$STUBBIN/dmidecode"
chmod +x "$STUBBIN/dmidecode"

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"
        FAIL=$((FAIL + 1))
        echo "      out: $(tr '\n' '|' <<< "$OUT" | cut -c1-500)"
    fi
}

reset() {
    rm -f "$SANDBOX"/curl.log "$SANDBOX"/curl.args "$SANDBOX"/smartctl.calls "$SANDBOX"/usleep.calls \
          "$SANDBOX"/timeout.calls "$SANDBOX"/nvme.calls "$SANDBOX"/complete.marker "$SANDBOX"/st.*
    FAKE_RC="" FAKE_A_RC="" FAKE_T_RC="" FAKE_ST="" FAKE_CW=0 FAKE_DH=ok FAKE_DISKS=""
    FAKE_MD="" FAKE_MDM="" FAKE_USB="" FAKE_ZERO="" FAKE_TIMEOUT=""
    DISKDIAG_SELFTEST_CAP="" DISKDIAG_POLL_SECS="" DC="" TOKEN=""
}

# env_run <command>... : runs in a subshell with the doubles on PATH and the
# FOS variables a task has. OUT is its output.
env_run() {
    OUT="$(
        set +u
        export PATH="$STUBBIN:$PATH"
        export SANDBOX FIX FAKE_RC FAKE_A_RC FAKE_T_RC FAKE_ST FAKE_CW FAKE_DH FAKE_DISKS FAKE_TIMEOUT FAKE_MD FAKE_MDM FAKE_USB FAKE_ZERO \
               DISKDIAG_SELFTEST_CAP DISKDIAG_POLL_SECS
        export web="http://fog.example/fog/" mac="02:00:00:00:0E:11" isdebug=""
        [[ -n $TOKEN ]] && export fogtoken="$TOKEN"
        [[ -n $DC ]] && export diskcheck="$DC"
        # No stdin: the task waits for a key press at the end.
        "$@" < /dev/null
    )" 2>&1
}

# Sourced in a subshell, so the dh_* globals are read in the same one.
detail_of() {
    env_run bash -c ". '$SANDBOX/funcs.sh' >/dev/null 2>&1; diskHealthDetail '$1'
        printf '%s|' \"\$dh_model\" \"\$dh_serial\" \"\$dh_firmware\" \"\$dh_wwn\" \"\$dh_protocol\" \"\$dh_sizebytes\" \
            \"\$dh_tempc\" \"\$dh_wearpct\" \"\$dh_mediaerrors\" \"\$dh_reallocated\" \"\$dh_pending\" \"\$dh_poweronhours\""
}
call_funcs() {
    env_run bash -c ". '$SANDBOX/funcs.sh' >/dev/null 2>&1; $*"
}
run_deploy() {
    env_run bash -c ". '$SANDBOX/funcs.sh' >/dev/null 2>&1; diskcheck='$DC'; diskHealthCheck $*; echo RETURNED"
}
run_diag() { env_run bash "$SANDBOX/fog.diskdiag"; }

# post <n> <field> : a field of the nth diskhealth POST, decoded.
post() {
    local line v
    line=$(grep -F 'service/diskhealth.php' "$SANDBOX/curl.log" | sed -n "${1}p")
    v=$(tr '&' '\n' <<< "${line#* }" | sed -n "s/^$2=//p" | head -1)
    v=${v//+/ }
    printf '%b' "${v//%/\\x}"
}
nposts() { grep -cF 'service/diskhealth.php' "$SANDBOX/curl.log" 2>/dev/null || echo 0; }
tcalls() { local n; n=$(grep -c -- '^-t ' "$SANDBOX/smartctl.calls" 2>/dev/null); echo "${n:-0}"; }

# 1. Verdict: the one function both paths use.
reset
v() { FAKE_RC="$2" FAKE_CW="$3"; call_funcs "diskHealthVerdict $1"; echo "$OUT"; }
why=""
[[ $(v /dev/sda "/dev/sda=0" 0) == passed ]] || why="sata rc 0 is not passed"
[[ $(v /dev/sda "/dev/sda=8" 0) == failing ]] || why="${why:+$why; }sata rc 8 is not failing"
[[ $(v /dev/sda "/dev/sda=4" 0) == unknown ]] || why="${why:+$why; }sata rc 4 is not unknown"
[[ $(v /dev/nvme0n1 "" 2) == hot ]] || why="${why:+$why; }nvme 2 is not hot"
[[ $(v /dev/nvme0n1 "" 3) == failing ]] || why="${why:+$why; }nvme 3 is not failing"
[[ $(v /dev/nvme0n1 "" fail) == unknown ]] || why="${why:+$why; }nvme read failure is not unknown"
note "diskHealthVerdict: passed, failing, unknown, hot" "$why"

# 2. Detail, ATA.
reset
detail_of /dev/sda
want="Samsung SSD 860 EVO 500GB|S0000FAKE0002|RVT04B6Q|5.002538.139c67200|ATA|500107862016|34|9||2|1|21050|"
note "diskHealthDetail maps an ATA disk (wwn, reallocated, pending, wear from devstat)" "$([[ $OUT == "$want" ]] || echo "got '$OUT'")"

# 3. Detail, NVMe.
detail_of /dev/nvme0n1
want="Samsung SSD 990 PRO 1TB|S0000FAKE0001|3B2QJXD7||NVMe|1000204886016|41|7|3|||1234|"
note "diskHealthDetail maps an NVMe disk (wear, media errors)" "$([[ $OUT == "$want" ]] || echo "got '$OUT'")"

# 4. Unreadable disk: every field empty, and the verdict is unknown.
reset
FAKE_A_RC="/dev/sdz=2" FAKE_RC="/dev/sdz=2"
detail_of /dev/sdz
why=""
[[ $OUT == "||||||||||||" ]] || why="fields not empty: '$OUT'"
call_funcs "diskHealthVerdict /dev/sdz"
[[ $OUT == unknown ]] || why="${why:+$why; }verdict '$OUT'"
note "unreadable disk: empty detail, unknown verdict" "$why"

# 5. A smartctl that prints nothing at all is the same.
reset
detail_of /dev/sdq
note "no smartctl output: empty detail" "$([[ $OUT == "||||||||||||" ]] || echo "got '$OUT'")"

# 5b. smartctl that could not open the device gives nothing, whatever it printed.
reset
printf '{"device":{"protocol":"ATA"},"model_name":"Half Read","serial_number":"X1"}' > "$FIX/sdy.a.json"
FAKE_A_RC="/dev/sdy=2"
detail_of /dev/sdy
note "smartctl exit bit 1 (cannot open): empty detail" "$([[ $OUT == "||||||||||||" ]] || echo "got '$OUT'")"

# 5c. The read is bounded: smartctl runs under timeout, and a timeout leaves
# every field empty instead of failing or hanging the caller.
reset
rm -f "$SANDBOX/timeout.calls"
detail_of /dev/sda
why=""
grep -q 'smartctl -j -a /dev/sda' "$SANDBOX/timeout.calls" 2>/dev/null || why="smartctl -j -a did not run under timeout"
grep -q 'smartctl -j -l devstat /dev/sda' "$SANDBOX/timeout.calls" 2>/dev/null || why="${why:+$why; }devstat did not run under timeout"
FAKE_TIMEOUT=1 detail_of /dev/sda
[[ $OUT == "||||||||||||" ]] || why="${why:+$why; }timed-out smartctl left fields: '$OUT'"
note "diskHealthDetail: smartctl bounded by timeout; a timeout leaves empty fields" "$why"

# 6. Control characters are removed, and a missing field is empty.
reset
printf '{"device":{"protocol":"ATA"},"model_name":"Evil\\u0007Model\\nLine\\u007f","serial_number":"AB\\tCD","temperature":{"current":-5}}' > "$FIX/sdc.a.json"
detail_of /dev/sdc
note "control characters stripped; absent and negative values empty" "$([[ $OUT == "EvilModelLine|ABCD|||ATA||||||||" ]] || echo "got '$OUT'")"

# 7. ATA wear is not taken from vendor attributes 231/233.
reset
printf '{"device":{"protocol":"ATA"},"ata_smart_attributes":{"table":[{"id":231,"raw":{"value":12}},{"id":233,"raw":{"value":13}}]}}' > "$FIX/sdd.a.json"
detail_of /dev/sdd
note "ATA wear stays empty without the endurance indicator" "$([[ $OUT == "||||ATA||||||||" ]] || echo "got '$OUT'")"

# 8. Deploy path: one report per disk, each BEFORE the error report of a block.
reset
DC=block FAKE_RC="/dev/sda=0 /dev/sdb=8" FAKE_DISKS=""
run_deploy /dev/sda /dev/sdb
why=""
[[ $(nposts) -eq 2 ]] || why="expected 2 reports, got $(nposts)"
[[ $(post 1 disk) == /dev/sda && $(post 1 result) == passed && $(post 1 source) == deploy ]] || why="${why:+$why; }report 1 wrong"
[[ $(post 2 disk) == /dev/sdb && $(post 2 result) == failing && $(post 2 source) == deploy ]] || why="${why:+$why; }report 2 wrong"
[[ $OUT == *RETURNED* ]] && why="${why:+$why; }block did not stop"
last_dh=$(grep -nF 'service/diskhealth.php' "$SANDBOX/curl.log" | tail -1 | cut -d: -f1)
err_line=$(grep -nF 'service/taskerror.php' "$SANDBOX/curl.log" | head -1 | cut -d: -f1)
[[ -n $err_line && $last_dh -lt $err_line ]] || why="${why:+$why; }error report (line '$err_line') is not after the last disk report (line '$last_dh')"
note "deploy block: every disk reported with source=deploy before the error report" "$why"

# 9. Warn path, and the fields of a record: mac, no token unless set, no detail.
reset
DC=warn FAKE_RC="/dev/sda=0"
run_deploy /dev/sda
why=""
[[ $(post 1 mac) == "02:00:00:00:0E:11" ]] || why="mac '$(post 1 mac)'"
grep -q 'fogtoken=' "$SANDBOX/curl.log" && why="${why:+$why; }fogtoken sent without a token"
[[ $(post 1 model) == "Samsung SSD 860 EVO 500GB" && $(post 1 tempc) == 34 && $(post 1 wearpct) == 9 ]] || why="${why:+$why; }deploy record lacks the detail"
[[ $(post 1 selftest) == "" ]] || why="${why:+$why; }deploy record carries a self-test"
TOKEN='tok&en=1 2' run_deploy /dev/sda
[[ $(post 2 fogtoken) == 'tok&en=1 2' ]] || why="${why:+$why; }fogtoken not encoded and sent: '$(post 2 fogtoken)'"
TOKEN=""
note "deploy record: mac, fogtoken only when set and URL-encoded" "$why"

# 9b. The report token from hostinfo.php rides on the record (fogproject#2549),
# next to fogtoken, which stays. With no token file the field is left out.
reset
DC=warn FAKE_RC="/dev/sda=0"
REPORT_TOKEN=$(printf 'f6%.0s' {1..32})
printf "export fogreporttoken='%s'\n" "$REPORT_TOKEN" > "$SANDBOX/fogreport.vars"
TOKEN='tok' run_deploy /dev/sda
why=""
[[ $(post 1 fogreporttoken) == "$REPORT_TOKEN" ]] || why="fogreporttoken '$(post 1 fogreporttoken)'"
[[ $(post 1 fogtoken) == tok ]] || why="${why:+$why; }fogtoken '$(post 1 fogtoken)'"
rm -f "$SANDBOX/fogreport.vars"
run_deploy /dev/sda
grep -q 'fogreporttoken=' <<< "$(grep -F 'service/diskhealth.php' "$SANDBOX/curl.log" | sed -n 2p)" && why="${why:+$why; }fogreporttoken sent with no token file"
note "deploy record: fogreporttoken from the token file, beside fogtoken" "$why"

# 10. Off: the disk is still recorded, and a failing disk neither warns nor blocks.
reset
DC="" FAKE_RC="/dev/sda=8"
run_deploy /dev/sda
why=""
[[ $(nposts) -eq 1 && $(post 1 result) == failing && $(post 1 source) == deploy ]] || why="expected 1 deploy record with result failing, got $(nposts)"
[[ $OUT == *RETURNED* && $OUT != *"has been detected"* ]] || why="${why:+$why; }it warned or blocked"
note "diskcheck off: the disk is recorded, nothing warns or blocks" "$why"

# 11. A failed POST never stops the deploy check.
why=""
for mode in 404 empty down; do
    reset
    DC=warn FAKE_DH=$mode FAKE_RC="/dev/sda=0 /dev/sdb=0"
    run_deploy /dev/sda /dev/sdb
    [[ $OUT == *RETURNED* ]] || why="${why:+$why; }$mode: did not return"
    [[ $OUT == *"Could not send the disk health record for /dev/sdb"* ]] || why="${why:+$why; }$mode: no note"
    # The deploy path never retries and never sleeps, whatever went wrong.
    [[ $(nposts) -eq 2 ]] || why="${why:+$why; }$mode: expected 1 try per disk, got $(nposts)"
    [[ -f $SANDBOX/usleep.calls ]] && why="${why:+$why; }$mode: the deploy path slept"
done
note "deploy report (404, empty, no connection): one try, no sleep, one-line note, deploy continues" "$why"

# 11b. Every deploy POST has a 5 s limit; every diagnostics POST has a 10 s one.
reset
DC=warn FAKE_RC="/dev/sda=0"
run_deploy /dev/sda
why=""
grep -F 'service/diskhealth.php' "$SANDBOX/curl.args" | grep -q -- '--max-time 5 ' || why="deploy POST has no --max-time 5"
reset
FAKE_DISKS="/dev/sda" FAKE_ST="/dev/sda=passed" FAKE_DH=down
run_diag
grep -F 'service/diskhealth.php' "$SANDBOX/curl.args" | grep -vq -- '--max-time 10 ' && why="${why:+$why; }a diagnostics POST lacks --max-time 10"
[[ $(nposts) -eq 3 ]] || why="${why:+$why; }diagnostics: expected 3 tries, got $(nposts)"
note "POST limits: deploy --max-time 5, diagnostics --max-time 10 with retries" "$why"

# 12. Diagnostics: every disk posted with source=diagnostics, self-test results.
reset
FAKE_DISKS="/dev/nvme0n1 /dev/sda" FAKE_ST="/dev/nvme0n1=running,passed /dev/sda=running,failed"
run_diag
why=""
[[ $(nposts) -eq 2 ]] || why="expected 2 reports, got $(nposts)"
[[ $(post 1 source) == diagnostics && $(post 2 source) == diagnostics ]] || why="${why:+$why; }source"
[[ $(post 1 selftest) == passed && $(post 2 selftest) == failed ]] || why="${why:+$why; }selftest '$(post 1 selftest)' '$(post 2 selftest)'"
[[ $(post 1 model) == "Samsung SSD 990 PRO 1TB" && $(post 1 wearpct) == 7 && $(post 1 mediaerrors) == 3 ]] || why="${why:+$why; }nvme detail not sent"
[[ $(post 2 reallocated) == 2 && $(post 2 pending) == 1 && $(post 2 wwn) == 5.002538.139c67200 ]] || why="${why:+$why; }ata detail not sent"
[[ $(post 1 result) == passed ]] || why="${why:+$why; }verdict"
[[ -f $SANDBOX/complete.marker ]] || why="${why:+$why; }task not completed"
[[ $OUT == *"Disk Diagnostics"* && $OUT == *"Samsung SSD 860 EVO"* ]] || why="${why:+$why; }no summary on screen"
note "diagnostics: one source=diagnostics record per disk, self-test passed and failed, task completes" "$why"

# 13. Runs whatever diskcheck says, and a failing disk completes the task.
reset
DC=block FAKE_DISKS="/dev/sda" FAKE_RC="/dev/sda=8" FAKE_ST="/dev/sda=passed"
run_diag
why=""
[[ $(post 1 result) == failing ]] || why="verdict '$(post 1 result)'"
[[ -f $SANDBOX/complete.marker ]] || why="${why:+$why; }a failing disk stopped the task"
[[ $OUT == *"error has been detected"* ]] && why="${why:+$why; }failing disk raised an error"
DC=""
note "a failing disk is reported, not an error; diskcheck does not matter" "$why"

# 14. Timeout: bounded by the cap, counted in polls.
reset
FAKE_DISKS="/dev/sda" FAKE_ST="/dev/sda=running" DISKDIAG_SELFTEST_CAP=30 DISKDIAG_POLL_SECS=10
run_diag
why=""
[[ $(post 1 selftest) == timeout ]] || why="selftest '$(post 1 selftest)'"
polls=$(grep -c -- '-j -c -l selftest' "$SANDBOX/smartctl.calls")
[[ $polls -eq 3 ]] || why="${why:+$why; }expected 3 polls, got $polls"
[[ -f $SANDBOX/complete.marker ]] || why="${why:+$why; }task not completed after a timeout"
note "self-test that never ends: timeout after cap/poll polls, task completes" "$why"

# 14b. The shipped cap is 10 minutes per disk.
reset
FAKE_DISKS="/dev/sda" FAKE_ST="/dev/sda=running"
run_diag
polls=$(grep -c -- '-j -c -l selftest' "$SANDBOX/smartctl.calls")
note "default cap: 600 s in 10 s polls = 60 polls" "$([[ $polls -eq 60 ]] || echo "got $polls polls")"

# 15. Unsupported: smartctl refuses -t, or the protocol is not ATA/NVMe.
reset
FAKE_DISKS="/dev/sda /dev/sdz" FAKE_T_RC="/dev/sda=4" FAKE_RC="/dev/sdz=2" FAKE_A_RC="/dev/sdz=2"
run_diag
why=""
[[ $(post 1 selftest) == unsupported ]] || why="refused -t: '$(post 1 selftest)'"
[[ $(post 2 selftest) == unsupported && $(post 2 result) == unknown ]] || why="${why:+$why; }unreadable disk: '$(post 2 selftest)' '$(post 2 result)'"
[[ $(tcalls) -eq 1 ]] || why="${why:+$why; }-t was sent to a disk smartctl cannot read ($(tcalls))"
note "self-test unsupported: refused by smartctl, or unreadable disk" "$why"

# 16. A failed POST does not stop the task.
reset
FAKE_DISKS="/dev/sda /dev/nvme0n1" FAKE_DH=404 FAKE_ST="/dev/sda=passed /dev/nvme0n1=passed"
run_diag
why=""
[[ $(nposts) -eq 2 ]] || why="expected both disks tried, got $(nposts)"
[[ -f $SANDBOX/complete.marker ]] || why="${why:+$why; }task did not complete"
note "diagnostics: a 404 from an older server is harmless" "$why"

# 17. Only a short self-test is ever started, and the task checks in first.
reset
FAKE_DISKS="/dev/sda /dev/nvme0n1" FAKE_ST="/dev/sda=passed /dev/nvme0n1=passed"
run_diag
why=""
[[ $(tcalls) -eq 2 ]] || why="expected 2 self-tests, got $(tcalls)"
grep -- '^-t ' "$SANDBOX/smartctl.calls" | grep -qv '^-t short ' && why="${why:+$why; }a self-test other than short was started"
[[ $(head -1 "$SANDBOX/curl.log") == *Pre_Stage1.php* ]] || why="${why:+$why; }no check-in before the first disk"
note "only smartctl -t short runs, after the check-in" "$why"

# 18. The dispatcher and the file mode.
why=""
DISPATCH="${DISPATCH_SCRIPT:-$OVERLAY/bin/fog}"
grep -qE '^\s+diskdiag\)' "$DISPATCH" && grep -A1 -E '^\s+diskdiag\)' "$DISPATCH" | grep -q 'fog.diskdiag' || why="bin/fog has no diskdiag arm"
[[ -x $OVERLAY/bin/fog.diskdiag ]] || why="${why:+$why; }fog.diskdiag is not executable"
note "bin/fog dispatches mode=diskdiag to an executable fog.diskdiag" "$why"

# 19. Static: nothing that writes to a disk, in the task or in the functions it
# calls. The long self-test is also out: it runs for hours.
fn_text() { awk -v n="$1" '$0 ~ "^" n "\\(\\) \\{" {p=1} p {print} p && /^}/ {exit}' "$FUNCS"; }
code="$( { cat "$DIAG"; for f in diskHealthVerdict diskHealthDetail diskSelfTest reportDiskHealth; do fn_text "$f"; done; } | grep -v '^[[:space:]]*#')"
why=""
for pat in 'parted' 'sfdisk' 'sgdisk' 'fdisk' 'mkfs' 'wipefs' 'blkdiscard' 'fstrim' 'dd of=' 'badblocks' 'nvme format' 'nvme sanitize' 'hdparm' 'smartctl -t long' 'smartctl -t select' 'smartctl -t offline' 'shred' 'partclone' 'mkswap'; do
    grep -q -- "$pat" <<< "$code" && why="${why:+$why; }found '$pat'"
done
grep -o 'smartctl -t [a-z]*' <<< "$code" | grep -qv 'smartctl -t short' && why="${why:+$why; }a -t type other than short"
[[ $(fn_text diskSelfTest | wc -l) -gt 5 ]] || why="${why:+$why; }could not extract diskSelfTest"
note "fog.diskdiag and its functions contain no writing command and no long self-test" "$why"

# 20. The result is reported inside the loop, and the task completes last.
l_rep=$(grep -n 'reportDiskHealth' "$DIAG" | head -1 | cut -d: -f1)
l_done=$(grep -n 'fog.nonimgcomplete' "$DIAG" | tail -1 | cut -d: -f1)
note "fog.diskdiag reports before it completes the task" "$([[ -n $l_rep && -n $l_done && $l_rep -lt $l_done ]] || echo "report '$l_rep', complete '$l_done'")"

# 21. getAllHardDisks: the whole pool, from lsblk. 0B disks and md array
# devices are out, md member disks stay in, and USB and removable disks come last.
reset
FAKE_DISKS="/dev/sdx /dev/nvme9n1 /dev/sdv /dev/md0 /dev/sdu" FAKE_ZERO="/dev/sdw" FAKE_USB="/dev/sdx" FAKE_MD="/dev/sdv"
call_funcs 'getAllHardDisks; echo "$disks|$hd"'
note "getAllHardDisks: every physical disk (md members in, /dev/md* out), internal first, no 0B" "$([[ $OUT == "/dev/nvme9n1 /dev/sdv /dev/sdu /dev/sdx|/dev/nvme9n1" ]] || echo "got '$OUT'")"

# 22. Every disk is verdict-checked and self-tested through the real helper.
reset
FAKE_DISKS="/dev/nvme0n1 /dev/md0 /dev/sda /dev/sdv /dev/sdz" FAKE_MD="/dev/sdv" FAKE_ZERO="/dev/sdw" FAKE_ST="/dev/nvme0n1=passed /dev/sda=passed" FAKE_A_RC="/dev/sdz=2" FAKE_RC="/dev/sdz=2"
run_diag
why=""
[[ $(nposts) -eq 4 ]] || why="expected 4 reports, got $(nposts)"
[[ $(post 2 disk) == /dev/sda && $(post 3 disk) == /dev/sdv && $(post 4 disk) == /dev/sdz ]] || why="${why:+$why; }disks: '$(post 1 disk) $(post 2 disk) $(post 3 disk) $(post 4 disk)'"
note "diagnostics reports every disk on the host (real getAllHardDisks, stubbed lsblk)" "$why"

# 23. The verdict calls are bounded, and a timeout is unknown, not failing.
reset
DC=warn FAKE_RC="/dev/sda=0" FAKE_CW=0
run_deploy /dev/sda /dev/nvme0n1
why=""
grep -q -- '-k 2 15 smartctl -H /dev/sda' "$SANDBOX/timeout.calls" || why="smartctl -H not under timeout -k 2 15"
grep -q -- '-k 2 15 nvme smart-log /dev/nvme0n1' "$SANDBOX/timeout.calls" || why="${why:+$why; }nvme smart-log not under timeout -k 2 15"
grep -q -- '-k 2 15 smartctl -j -a /dev/sda' "$SANDBOX/timeout.calls" || why="${why:+$why; }detail not under timeout -k 2 15"
reset
FAKE_RC="/dev/sda=8" FAKE_TIMEOUT=1
call_funcs 'diskHealthVerdict /dev/sda; diskHealthVerdict /dev/nvme0n1'
[[ $OUT == $'unknown\nunknown' ]] || why="${why:+$why; }timed-out verdicts: '$OUT'"
note "verdict and detail calls run under timeout -k 2 15; a timeout is unknown" "$why"

# 24. Self-test calls are bounded.
reset
FAKE_DISKS="/dev/sda" FAKE_ST="/dev/sda=passed"
run_diag
why=""
grep -q -- '-k 2 30 smartctl -t short /dev/sda' "$SANDBOX/timeout.calls" || why="-t short not under timeout -k 2 30"
grep -q -- '-k 2 30 smartctl -j -c -l selftest /dev/sda' "$SANDBOX/timeout.calls" || why="${why:+$why; }poll not under timeout -k 2 30"
note "smartctl -t short and every poll run under timeout -k 2 30" "$why"

# 25. NVMe without the self-test command: unsupported at once, nothing started.
reset
FAKE_DISKS="/dev/nvme1n1"
run_diag
why=""
[[ $(post 1 selftest) == unsupported ]] || why="selftest '$(post 1 selftest)'"
[[ $(tcalls) -eq 0 ]] || why="${why:+$why; }a self-test was started"
grep -q -- '-l selftest' "$SANDBOX/smartctl.calls" && why="${why:+$why; }the log was polled"
grep -qx 10000000 "$SANDBOX/usleep.calls" 2>/dev/null && why="${why:+$why; }it waited for a poll"
note "NVMe without self-test support: unsupported, no start, zero polls" "$why"

# 26. NVMe: no log entry ever appears after the start: unsupported after 3 polls.
reset
FAKE_DISKS="/dev/nvme0n1" FAKE_ST="/dev/nvme0n1=none"
run_diag
why=""
[[ $(post 1 selftest) == unsupported ]] || why="selftest '$(post 1 selftest)'"
polls=$(grep -c -- '-j -c -l selftest' "$SANDBOX/smartctl.calls")
[[ $polls -eq 3 ]] || why="${why:+$why; }expected 3 polls, got $polls"
note "NVMe with no self-test log after the start: unsupported after 3 polls, not the cap" "$why"

# 27. NVMe: the log still holds the OLD result. It is not this test's result.
reset
for k in a c st.passed st.running; do cp "$FIX/nvme0n1.$k.json" "$FIX/nvme2n1.$k.json"; done
cp "$FIX/nvme0n1.st.passed.json" "$FIX/nvme2n1.st.before.json"
FAKE_DISKS="/dev/nvme2n1" FAKE_ST="/dev/nvme2n1=passed"
run_diag
why=""
[[ $(post 1 selftest) == unsupported ]] || why="an old result was taken as new: '$(post 1 selftest)'"
reset
FAKE_DISKS="/dev/nvme2n1" FAKE_ST="/dev/nvme2n1=running,passed"
run_diag
[[ $(post 1 selftest) == passed ]] || why="${why:+$why; }a result after a running test was refused: '$(post 1 selftest)'"
# The test passes again in the same hour and finishes before the first poll:
# the new entry equals the old one, but the log gained a line. That is a result.
reset
cp "$FIX/nvme0n1.st.passed2.json" "$FIX/nvme2n1.st.passed2.json"
FAKE_DISKS="/dev/nvme2n1" FAKE_ST="/dev/nvme2n1=passed2"
run_diag
[[ $(post 1 selftest) == passed ]] || why="${why:+$why; }a repeat pass identical to the old entry was refused: '$(post 1 selftest)'"
note "NVMe: an unchanged old log is no result; a new entry is, even one identical to the last" "$why"

# 28. Aborted: NVMe result codes 1-4, 8, 9 are aborted, 5-7 failed.
reset
FAKE_DISKS="/dev/nvme0n1" FAKE_ST="/dev/nvme0n1=aborted"
run_diag
why=""
[[ $(post 1 selftest) == aborted ]] || why="NVMe reset abort: '$(post 1 selftest)'"
[[ $(grep -c -- '-j -c -l selftest' "$SANDBOX/smartctl.calls") -eq 1 ]] || why="${why:+$why; }NVMe aborted kept polling"
note "NVMe aborted result (code 2) is aborted after one poll" "$why"

# 29. Aborted and failed ATA results are decided from the status value alone.
reset
FAKE_DISKS="/dev/sda" FAKE_ST="/dev/sda=aborted"
run_diag
why=""
[[ $(post 1 selftest) == aborted ]] || why="ATA host abort: '$(post 1 selftest)'"
[[ $(grep -c -- '-j -c -l selftest' "$SANDBOX/smartctl.calls") -eq 1 ]] || why="${why:+$why; }ATA aborted kept polling"
reset
FAKE_DISKS="/dev/sda" FAKE_ST="/dev/sda=fatal"
run_diag
[[ $(post 1 selftest) == aborted ]] || why="${why:+$why; }ATA status 0x30 (smartctl gives no pass or fail): '$(post 1 selftest)'"
[[ $(grep -c -- '-j -c -l selftest' "$SANDBOX/smartctl.calls") -eq 1 ]] || why="${why:+$why; }ATA fatal kept polling to the cap"
note "ATA aborted (0x19) and fatal/unknown (0x30) are aborted, one poll each" "$why"

# 30. Failed: NVMe result code 7 is failed, decided in one poll.
reset
FAKE_DISKS="/dev/nvme0n1" FAKE_ST="/dev/nvme0n1=failed"
run_diag
why=""
[[ $(post 1 selftest) == failed ]] || why="NVMe code 7: '$(post 1 selftest)'"
[[ $(grep -c -- '-j -c -l selftest' "$SANDBOX/smartctl.calls") -eq 1 ]] || why="${why:+$why; }NVMe failed kept polling"
note "NVMe failed result (code 7) is failed after one poll" "$why"

# 30. Host Primary Disk: a task that checks disks checks the disks it names, in
# its order, and every disk when it names none. getHardDisk() itself still
# returns the named disks first and then the rest, as imaging needs.
reset
FAKE_DISKS="/dev/sdu /dev/sdv /dev/sdy"
why=""
fdrive_disks() { call_funcs "fdrive='$1'; getAllHardDisks; echo \"\$disks|\$hd\""; }
fdrive_disks "/dev/sdv"
[[ $OUT == "/dev/sdv|/dev/sdv" ]] || why="one named disk: '$OUT'"
fdrive_disks "/dev/sdy,/dev/sdu"
[[ $OUT == "/dev/sdy /dev/sdu|/dev/sdy" ]] || why="${why:+$why; }two named disks, in fdrive order: '$OUT'"
fdrive_disks ""
[[ $OUT == "/dev/sdu /dev/sdv /dev/sdy|/dev/sdu" ]] || why="${why:+$why; }fdrive unset: '$OUT'"
call_funcs "fdrive='/dev/sdv'; getHardDisk; echo \"\$disks|\$hd\""
[[ $OUT == "/dev/sdv /dev/sdu /dev/sdy|/dev/sdv" ]] || why="${why:+$why; }getHardDisk changed: '$OUT'"
note "getAllHardDisks: fdrive names the disks checked (one, two in order), none named means all" "$why"

# 31. The tasks that work on every disk use getAllHardDisks, never getHardDisk
# "true" (getHardDisk ignores its arguments and returns one disk). TASK_DIR lets
# the red-proof point at modified copies.
why=""
TD="${TASK_DIR:-$OVERLAY/bin}"
for s in fog.surfacetest fog.testdisk fog.photorec fog.diskdiag; do
    grep -q 'getHardDisk "true"' "$TD/$s" && why="${why:+$why; }$s still calls getHardDisk \"true\""
done
# testdisk and photorec read partitions, which are on the md array: logical pool.
# surfacetest and diskdiag read each physical disk: the physical pool.
for s in fog.testdisk fog.photorec; do
    grep -q '^getAllHardDisks logical$' "$TD/$s" || why="${why:+$why; }$s does not call getAllHardDisks logical"
done
for s in fog.surfacetest fog.diskdiag; do
    grep -q '^getAllHardDisks$' "$TD/$s" || why="${why:+$why; }$s does not call getAllHardDisks without an argument"
done
note "testdisk and photorec use the logical pool; surfacetest and diskdiag the physical one" "$why"

# 32. The logical pool: an md array in (and first), its running members out;
# a member whose array is not running stays in. That last rule differs from
# getHardDisk() ON PURPOSE: getHardDisk() falls back to such members only when no
# other internal disk exists, a check task wants every disk it can check. The
# physical pool is unchanged.
reset
FAKE_DISKS="/dev/sdu /dev/sdv /dev/sdy /dev/md0 /dev/sdx" FAKE_MD="/dev/sdu /dev/sdv" FAKE_USB="/dev/sdx"
why=""
call_funcs 'getAllHardDisks logical; echo "$disks|$hd"'
[[ $OUT == "/dev/md0 /dev/sdy /dev/sdx|/dev/md0" ]] || why="logical with a running array: '$OUT'"
call_funcs 'getAllHardDisks; echo "$disks|$hd"'
[[ $OUT == "/dev/sdu /dev/sdv /dev/sdy /dev/sdx|/dev/sdu" ]] || why="${why:+$why; }physical pool changed: '$OUT'"
FAKE_DISKS="/dev/sdu /dev/sdv /dev/sdy"
call_funcs 'getAllHardDisks logical; echo "$disks|$hd"'
[[ $OUT == "/dev/sdu /dev/sdv /dev/sdy|/dev/sdu" ]] || why="${why:+$why; }members of an array that is not running: '$OUT'"
note "getAllHardDisks logical: md array in, running members out; physical pool unchanged" "$why"

# 32b. Two arrays, one running (md0) and one not (md1, absent from lsblk). The
# members of md1 stay in the logical pool although other internal disks exist,
# which getHardDisk() would not do. That is the intended difference.
reset
FAKE_DISKS="/dev/sdu /dev/sdv /dev/sdt /dev/sdr /dev/md0 /dev/sdy" FAKE_MD="/dev/sdu=md0 /dev/sdv=md0 /dev/sdt=md1 /dev/sdr=md1"
why=""
call_funcs 'getAllHardDisks logical; echo "$disks|$hd"'
[[ $OUT == "/dev/md0 /dev/sdt /dev/sdr /dev/sdy|/dev/md0" ]] || why="logical, one array running: '$OUT'"
call_funcs 'getAllHardDisks; echo "$disks|$hd"'
[[ $OUT == "/dev/sdu /dev/sdv /dev/sdt /dev/sdr /dev/sdy|/dev/sdu" ]] || why="${why:+$why; }physical, two arrays: '$OUT'"
note "logical pool: members of a running array out, of a non-running array in (differs from getHardDisk on purpose)" "$why"

# 33. Host Primary Disk on an md host. fdrive is matched against every disk,
# members and arrays included. The physical pool turns a named array into its
# members, each disk once; the logical pool keeps what was named.
reset
FAKE_DISKS="/dev/sdu /dev/sdv /dev/sdy /dev/md0" FAKE_MD="/dev/sdu /dev/sdv" FAKE_MDM="md0=/dev/sdu,/dev/sdv"
why=""
check_fd() { # <fdrive> <logical|physical> <expected disks>
    local arg=""; [[ $2 == logical ]] && arg=logical
    call_funcs "fdrive='$1'; getAllHardDisks $arg; echo \"\$disks|\$hd\""
    [[ $OUT == "$3|${3%% *}" ]] || why="${why:+$why; }fdrive=$1 ($2): '$OUT', expected '$3'"
}
check_fd /dev/sdv physical "/dev/sdv"
check_fd /dev/sdv logical "/dev/sdv"
check_fd /dev/md0 physical "/dev/sdu /dev/sdv"
check_fd /dev/md0 logical "/dev/md0"
check_fd "/dev/md0,/dev/sdu" physical "/dev/sdu /dev/sdv"
check_fd "/dev/sdy,/dev/md0" physical "/dev/sdy /dev/sdu /dev/sdv"
call_funcs "fdrive='/dev/nothing'; getAllHardDisks; echo RETURNED"
[[ $OUT == *"No valid drives found for 'Host Primary Disk'='/dev/nothing'"* && $OUT != *RETURNED* ]] || why="${why:+$why; }no match did not raise the getHardDisk error: '$OUT'"
note "fdrive on an md host: a member by itself, an array as its members (physical) or as named (logical), no match is an error" "$why"

# 34. The real mdMembers(), against a fake sysfs tree (the other cases stub it).
# md0 is built from two partitions and one whole disk: sda1 and sda2 both map to
# sda, which is printed once, in slave order.
reset
sys="$SANDBOX/sys"
rm -rf "$sys"
mkdir -p "$sys/block/md0/slaves/sda1" "$sys/block/md0/slaves/sda2" "$sys/block/md0/slaves/sdb" \
         "$sys/block/md0/slaves/nvme0n1p2"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    "$FUNCS" > "$SANDBOX/funcs-real.sh"
FAKE_PK="sda1=sda sda2=sda nvme0n1p2=nvme0n1" \
    env_run bash -c "export FAKE_PK; . '$SANDBOX/funcs-real.sh' >/dev/null 2>&1; SYSFS_ROOT='$sys' mdMembers /dev/md0 | xargs"
why=""
got=$(tail -1 <<< "$OUT")
# The glob lists slaves in name order: nvme0n1p2, sda1, sda2, sdb.
[[ $got == "/dev/nvme0n1 /dev/sda /dev/sdb" ]] || why="got '$got'"
note "mdMembers maps partition slaves to their disks, once each (real function, fake sysfs)" "$why"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
exit 0
