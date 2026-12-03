#!/bin/bash
#
# Assertion harness for diskHealthCheck(), the pre-deploy SMART check
# (fogproject#2354).
#
#   tests/checks/disk-health.sh   # run all cases, exit non-zero on any failure
#
# The server sends diskcheck=warn or diskcheck=block. smartctl's exit status is
# a bitmask: bits 3 and 4 (8, 16) mean the disk is failing now, bits 0-2 mean
# smartctl could not ask (common behind Intel RST/VMD or RAID) and must never
# block a deploy.
#
# Mechanism mirrors tests/checks/error-report.sh: source a sandbox copy of the
# library and PATH-shadow smartctl, curl and usleep. curl records its argv, so a
# case can tell an error report from a warning report.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
sed "s#^statefile=.*#statefile=\"$SANDBOX/fog.tls\"#" \
    "$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.curl" > "$STUBBIN/fog.curl"
chmod +x "$STUBBIN/fog.curl"
echo verified > "$SANDBOX/fog.tls"

# curl double: records one line per argument.
cat > "$STUBBIN/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" > "$SANDBOX/curl.argv"
exit 0
EOF
chmod +x "$STUBBIN/curl"

# smartctl double: logs the disk it was asked about, then exits with the code
# for that disk. FAKE_RC is a space-separated list of disk=rc pairs.
cat > "$STUBBIN/smartctl" <<'EOF'
#!/bin/bash
disk="${@: -1}"
echo "$*" >> "$SANDBOX/smartctl.calls"
for pair in $FAKE_RC; do
    [[ ${pair%%=*} == "$disk" ]] && exit "${pair#*=}"
done
exit 0
EOF
chmod +x "$STUBBIN/smartctl"

# nvme double: `nvme smart-log <disk> -o json` prints a Critical Warning byte of
# $FAKE_CW, or fails when FAKE_CW is "fail". The call is logged so a case can
# see it was made. FAKE_CW_VERBOSE=1 prints nvme-cli's verbose shape, where
# critical_warning is an object carrying the byte as .value.
cat > "$STUBBIN/nvme" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/nvme.calls"
[[ $FAKE_CW == fail ]] && exit 1
if [[ -n $FAKE_CW_VERBOSE ]]; then
    echo "{\"critical_warning\": {\"value\": $FAKE_CW, \"temp_threshold\": $(((FAKE_CW & 2) >> 1))}}"
    exit 0
fi
echo "{\"critical_warning\": $FAKE_CW}"
EOF
chmod +x "$STUBBIN/nvme"

# handleWarning waits a minute; a case must not.
printf '#!/bin/bash\nexit 0\n' > "$STUBBIN/usleep"
chmod +x "$STUBBIN/usleep"

PASS=0
FAIL=0

note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"
        FAIL=$((FAIL + 1))
        echo "      out: $(tr '\n' '|' <<< "$OUT" | cut -c1-400)"
    fi
}

# run_check <diskcheck value, may be empty> <disk>... -- drives diskHealthCheck
# in a subshell (handleError exits) and records whether the call returned.
run_check() {
    local dc="$1"
    shift
    rm -f "$SANDBOX/curl.argv" "$SANDBOX/smartctl.calls" "$SANDBOX/nvme.calls"
    OUT="$(
        set +u
        export PATH="$STUBBIN:$PATH"
        export SANDBOX="$SANDBOX" FAKE_RC FAKE_CW FAKE_CW_VERBOSE
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        web="http://fog.example/fog/"
        mac="02:00:00:00:0E:11"
        sysuuid="4c4c4544-0044-0000-8000-000000000000"
        isdebug=""
        if [[ -n $dc ]]; then diskcheck="$dc"; else unset diskcheck; fi
        diskHealthCheck "$@"
        echo "RETURNED"
    )" 2>&1
}

# Counts `smartctl -H` calls only, the health verdict. The detail record the
# deploy path sends also runs `smartctl -j -a` / `-j -l devstat`; those do not
# decide pass or fail, so they are not counted here.
calls() { local n; n=$(grep -c -- '^-H ' "$SANDBOX/smartctl.calls" 2>/dev/null); echo "${n:-0}"; }
report_type() { grep -Fx -e 'type=error' -e 'type=warning' "$SANDBOX/curl.argv" 2>/dev/null; }

# 1. Off: unset, empty-equivalent and unknown values never call smartctl.
why=""
FAKE_RC="/dev/sda=8"
for v in "" off yes; do
    run_check "$v" /dev/sda
    [[ $(calls) -ne 0 ]] && why="${why:+$why; }smartctl called with diskcheck='$v'"
    [[ -n $(report_type) ]] && why="${why:+$why; }report sent with diskcheck='$v'"
    [[ $OUT != *RETURNED* ]] && why="${why:+$why; }did not return with diskcheck='$v'"
done
note "off or unknown value: smartctl never called, nothing reported" "$why"

# 2. Passing disk under block.
FAKE_RC="/dev/sda=0"
run_check block /dev/sda
why=""
[[ -n $(report_type) ]] && why="a report was sent for a passing disk"
[[ $OUT != *Passed* ]] && why="${why:+$why; }no Passed line"
[[ $OUT != *RETURNED* ]] && why="${why:+$why; }did not return"
note "pass under block: no report" "$why"

# 3. Failing (8) under warn: warning report, function returns.
FAKE_RC="/dev/sda=8"
run_check warn /dev/sda
why=""
[[ $(report_type) != "type=warning" ]] && why="expected a warning report, got '$(report_type)'"
[[ $OUT != *RETURNED* ]] && why="${why:+$why; }function did not return under warn"
[[ $OUT != *Failing* ]] && why="${why:+$why; }no Failing line"
note "failing rc 8 under warn: warning report, deploy continues" "$why"

# 4. Failing (8) under block: error report, does not return.
run_check block /dev/sda
why=""
[[ $(report_type) != "type=error" ]] && why="expected an error report, got '$(report_type)'"
[[ $OUT == *RETURNED* ]] && why="${why:+$why; }function returned under block"
[[ $OUT != *"SMART reports a failing disk: /dev/sda"* ]] && why="${why:+$why; }disk not named"
note "failing rc 8 under block: error report, deploy stops" "$why"

# 5. rc 16 counts as failing.
FAKE_RC="/dev/sda=16"
run_check block /dev/sda
why=""
[[ $(report_type) != "type=error" ]] && why="rc 16 was not treated as failing"
note "rc 16 (prefail attribute at threshold) is failing" "$why"

# 6. rc 4 (command failed / unknown) never blocks.
FAKE_RC="/dev/sda=4"
run_check block /dev/sda
why=""
[[ -n $(report_type) ]] && why="a report was sent for an unknown result"
[[ $OUT != *RETURNED* ]] && why="${why:+$why; }blocked on an unknown result"
[[ $OUT != *Unknown* ]] && why="${why:+$why; }no Unknown line"
note "rc 4 under block: unknown, no report, no block" "$why"

# 7. rc 2 (cannot open the device) never blocks.
FAKE_RC="/dev/sda=2"
run_check block /dev/sda
why=""
[[ -n $(report_type) ]] && why="a report was sent when the device could not be opened"
[[ $OUT != *RETURNED* ]] && why="${why:+$why; }blocked when the device could not be opened"
note "rc 2 under block: no report, no block" "$why"

# 8. Two disks, one failing: only that disk is named.
FAKE_RC="/dev/sda=0 /dev/sdb=8"
run_check warn /dev/sda /dev/sdb
why=""
sent="$(grep -F -- 'text=' "$SANDBOX/curl.argv" 2>/dev/null)"
[[ $sent != *"failing disk: /dev/sdb"* ]] && why="failing disk not named"
[[ $sent == *"/dev/sda"* ]] && why="${why:+$why; }passing disk named in the report"
[[ $(calls) -ne 2 ]] && why="${why:+$why; }expected 2 smartctl calls, got $(calls)"
note "two disks, one failing: only that disk is named" "$why"

# NVMe disks are read with nvme smart-log, never smartctl: smartctl fails the
# disk on a bare temperature warning (Critical Warning bit 1).
FAKE_RC="/dev/nvme0n1=8"

# 9. Critical Warning 0 passes, and smartctl is not used.
FAKE_CW=0
run_check block /dev/nvme0n1
why=""
[[ -n $(report_type) ]] && why="a report was sent for a healthy NVMe disk"
[[ $OUT != *RETURNED* ]] && why="${why:+$why; }did not return"
[[ $(calls) -ne 0 ]] && why="${why:+$why; }smartctl -H was called for an NVMe disk"
[[ -f $SANDBOX/nvme.calls ]] || why="${why:+$why; }nvme smart-log was not called"
note "nvme critical_warning 0: pass, smartctl -H not called" "$why"

# 10. Temperature alone (2) is not a failure.
FAKE_CW=2
run_check block /dev/nvme0n1
why=""
[[ -n $(report_type) ]] && why="a hot but healthy NVMe disk was reported"
[[ $OUT != *RETURNED* ]] && why="${why:+$why; }a hot but healthy NVMe disk blocked the deploy"
[[ $OUT != *"Passed (hot)"* ]] && why="${why:+$why; }no Passed (hot) line"
note "nvme critical_warning 2 (temperature) under block: no report, deploy continues" "$why"

# 11. Spare below threshold (1) fails.
FAKE_CW=1
run_check block /dev/nvme0n1
why=""
[[ $(report_type) != "type=error" ]] && why="expected an error report, got '$(report_type)'"
[[ $OUT == *RETURNED* ]] && why="${why:+$why; }function returned under block"
note "nvme critical_warning 1 under block: error report" "$why"

# 12. Temperature plus spare (3) fails: the mask removes only bit 1.
FAKE_CW=3
run_check block /dev/nvme0n1
why=""
[[ $(report_type) != "type=error" ]] && why="critical_warning 3 was not treated as failing"
note "nvme critical_warning 3 (temperature + spare) is failing" "$why"

# 13. nvme fails: Unknown, no report, no block.
FAKE_CW=fail
run_check block /dev/nvme0n1
why=""
[[ -n $(report_type) ]] && why="a report was sent when nvme smart-log failed"
[[ $OUT != *RETURNED* ]] && why="${why:+$why; }blocked when nvme smart-log failed"
[[ $OUT != *Unknown* ]] && why="${why:+$why; }no Unknown line"
note "nvme smart-log fails under block: unknown, no report, no block" "$why"

# 13b. The verbose JSON shape is read the same: critical_warning is an object
# whose .value is the byte. Read as anything else it would be Unknown, and a
# failing disk would deploy.
FAKE_CW=4 FAKE_CW_VERBOSE=1
run_check block /dev/nvme0n1
why=""
[[ $(report_type) != "type=error" ]] && why="verbose critical_warning 4 was not treated as failing"
note "nvme verbose JSON shape: .value is read" "$why"
FAKE_CW_VERBOSE=""

# 14. The call site. fog.download cannot run outside FOS, so this reads it: the
#     check comes after findHDDInfo and before preparePartitions, and the mpa
#     branch passes every disk while the others pass the primary one.
#     DOWNLOAD_SCRIPT lets the red-proof point it at a modified copy.
DL="${DOWNLOAD_SCRIPT:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/bin/fog.download}"
find_line() { grep -n -m1 -- "$1" "$DL" | cut -d: -f1; }
l_find="$(grep -n -x 'findHDDInfo' "$DL" | tail -1 | cut -d: -f1)"
l_mpa="$(find_line 'diskHealthCheck \$disks')"
l_one="$(find_line 'diskHealthCheck "\$hd"')"
l_prep="$(grep -n -m1 'preparePartitions$' "$DL" | cut -d: -f1)"
why=""
if [[ -z $l_find || -z $l_mpa || -z $l_one || -z $l_prep ]]; then
    why="could not locate findHDDInfo ($l_find), the mpa call ($l_mpa), the single call ($l_one) or preparePartitions ($l_prep)"
else
    ((l_mpa > l_find && l_one > l_find)) || why="the check runs before findHDDInfo, so \$hd and \$disks are empty"
    ((l_mpa < l_prep && l_one < l_prep)) || why="${why:+$why; }the check runs after preparePartitions has written"
    sed -n "$((l_mpa - 1))p" "$DL" | grep -q 'imgType == mpa' || why="${why:+$why; }the \$disks call is not under the mpa test"
fi
note "fog.download calls diskHealthCheck after findHDDInfo, before preparePartitions" "$why"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
exit 0
