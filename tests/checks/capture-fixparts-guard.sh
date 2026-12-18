#!/bin/bash
#
# Assertion harness for the capture guard on runFixparts() in funcs.sh and the
# GPT-MBR arm of saveOriginalPartitions() in partition-funcs.sh.
#
#   tests/checks/capture-fixparts-guard.sh   # run all cases, exit non-zero on any failure
#
# fos#283: a capture used to run fixparts on the SOURCE disk whenever
# `sgdisk -v` returned non-zero. fixparts rewrites the MBR, so a damaged or
# hybrid source was changed during a capture. A capture ($type=up) now refuses
# instead, and a GPT-MBR source (an MBR plus leftover GPT data) refuses too.
# A deploy ($type=down) and a mode task ($type empty) repair as before.
#
# What this harness locks:
#
#   1. type=up and sgdisk -v failing: getPartitionTableType, hasHybridMBR and
#      hasGPT each raise the capture message naming the disk, and fixparts
#      never runs.
#   2. type=down: fixparts runs once. type empty: fixparts runs.
#   3. saveOriginalPartitions on a GPT-MBR disk raises the GPT-MBR message,
#      runs no fixparts and does not retry.
#   4. A handleError that returns still does not reach fixparts.
#   5. Edges: only the exact value "up" refuses; a missing sgdisk (127) refuses
#      on a capture; sgdisk rc 0 on an MBR disk is unchanged.
#
# Mechanism mirrors tests/checks/move-partition.sh: source a sandbox copy of
# the libraries and PATH-shadow sgdisk, gdisk, fixparts and flock.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
export SANDBOX

cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

# runFixparts feeds fixparts a canned answer file by absolute path.
sed -i -e "s#/usr/share/fog/lib/EOFFIXPARTS#$SANDBOX/EOFFIXPARTS#" "$SANDBOX/funcs.sh"
: > "$SANDBOX/EOFFIXPARTS"

# gdisk -l fixtures, in the shape gdisk prints (two leading spaces).
printf '  MBR: MBR only\n  GPT: not present\n' > "$SANDBOX/gdisk.mbr"
printf '  MBR: protective\n  GPT: present\n' > "$SANDBOX/gdisk.gpt"
printf '  MBR: MBR only\n  GPT: present\n' > "$SANDBOX/gdisk.gptmbr"
printf '  MBR: hybrid\n  GPT: present\n' > "$SANDBOX/gdisk.hybrid"

STUBBIN="$SANDBOX/bin"
mkdir -p "$STUBBIN"
cat > "$STUBBIN/flock" <<'STUB'
#!/bin/bash
shift
exec "$@"
STUB
# sgdisk double: -v exits with FAKE_SGDISK_V_RC.
cat > "$STUBBIN/sgdisk" <<'STUB'
#!/bin/bash
[[ $1 == -v ]] && exit "${FAKE_SGDISK_V_RC:-0}"
exit 0
STUB
# gdisk double: -l prints the case's fixture.
cat > "$STUBBIN/gdisk" <<'STUB'
#!/bin/bash
cat "$FAKE_GDISK"
STUB
# fixparts double: records every call.
cat > "$STUBBIN/fixparts" <<'STUB'
#!/bin/bash
echo "$*" >> "$SANDBOX/fixparts.calls"
# Old code retried a GPT-MBR disk forever; a failing third call ends that.
[[ $(wc -l < "$SANDBOX/fixparts.calls") -ge 3 ]] && exit 1
exit 0
STUB
chmod +x "$STUBBIN"/*
export PATH="$STUBBIN:$PATH"

# shellcheck disable=SC1090
. "$SANDBOX/funcs.sh" >/dev/null 2>&1
runPartprobe() { :; }
saveSfdiskPartitions() { echo "saveSfdisk $*" >> "$SANDBOX/saves"; }
# Record the error and end the case, as the real handleError ends the task.
handleError() { echo "handleError: $*" >> "$SANDBOX/errors"; exit 1; }

CAP_MSG="FOS does not repair the source disk during a capture."
GPTMBR_MSG="has an MBR partition table and leftover GPT data (GPT-MBR)"

fail=0
reset() { rm -f "$SANDBOX/errors" "$SANDBOX/fixparts.calls" "$SANDBOX/saves"; }
fixparts_calls() { [[ -f $SANDBOX/fixparts.calls ]] && wc -l < "$SANDBOX/fixparts.calls" || echo 0; }
errors() { cat "$SANDBOX/errors" 2>/dev/null; }
verdict() {
    if [[ $2 == ok ]]; then echo "ok    $1"; else echo "FAIL  $1: $3"; fail=1; fi
}

# run_case <name> <rc of sgdisk -v> <gdisk fixture> <type> <function> <want>
#   want = "refuse"  -> capture message naming /dev/sda, no fixparts
#   want = "repair"  -> one fixparts call, no error
run_case() {
    local name="$1" rc="$2" gd="$3" tp="$4" fn="$5" want="$6"
    reset
    export FAKE_SGDISK_V_RC="$rc" FAKE_GDISK="$SANDBOX/$gd"
    ( type="$tp"; "$fn" /dev/sda >/dev/null 2>&1 )
    local e calls
    e="$(errors)"
    calls="$(fixparts_calls)"
    case $want in
        refuse)
            if [[ $e == *"/dev/sda failed the check (sgdisk -v)"* && $e == *"$CAP_MSG"* && $calls -eq 0 ]]; then
                verdict "$name" ok
            else
                verdict "$name" bad "errors='$e' fixparts calls=$calls"
            fi
            ;;
        repair)
            if [[ -z $e && $calls -eq 1 ]]; then
                verdict "$name" ok
            else
                verdict "$name" bad "errors='$e' fixparts calls=$calls"
            fi
            ;;
        none)
            if [[ -z $e && $calls -eq 0 ]]; then
                verdict "$name" ok
            else
                verdict "$name" bad "errors='$e' fixparts calls=$calls"
            fi
            ;;
    esac
}

for fn in getPartitionTableType hasHybridMBR hasGPT; do
    run_case "capture, damaged table: $fn refuses, no fixparts" 2 gdisk.hybrid up "$fn" refuse
    run_case "deploy, damaged table: $fn runs fixparts once" 2 gdisk.hybrid down "$fn" repair
    run_case "mode task (type empty), damaged table: $fn runs fixparts" 2 gdisk.hybrid "" "$fn" repair
    run_case "capture, healthy table: $fn runs nothing" 0 gdisk.hybrid up "$fn" none
done
run_case "UP is not a capture: fixparts runs" 2 gdisk.hybrid UP getPartitionTableType repair
run_case "sgdisk missing (127) on a capture refuses" 127 gdisk.hybrid up getPartitionTableType refuse
run_case "pure MBR, sgdisk 0, capture: unchanged" 0 gdisk.mbr up getPartitionTableType none

# saveOriginalPartitions on a GPT-MBR disk: the GPT-MBR message, no fixparts,
# no retry (one error, no second pass through the saves).
reset
export FAKE_SGDISK_V_RC=0 FAKE_GDISK="$SANDBOX/gdisk.gptmbr"
( type=up; saveOriginalPartitions /dev/sda /images/x 1 >/dev/null 2>&1 )
e="$(errors)"
if [[ $e == *"Disk /dev/sda $GPTMBR_MSG"* && $(fixparts_calls) -eq 0 && ! -f $SANDBOX/saves ]]; then
    verdict "saveOriginalPartitions GPT-MBR refuses, no fixparts, no retry" ok
else
    verdict "saveOriginalPartitions GPT-MBR refuses, no fixparts, no retry" bad "errors='$e' fixparts calls=$(fixparts_calls)"
fi

# A handleError that returns (a double, never the real one) must not fall
# through to fixparts: the guard returns 1 by itself.
reset
export FAKE_SGDISK_V_RC=2 FAKE_GDISK="$SANDBOX/gdisk.hybrid"
handleError() { echo "handleError: $*" >> "$SANDBOX/errors"; }
( type=up; runFixparts /dev/sda >/dev/null 2>&1; echo "rc=$?" > "$SANDBOX/rc" )
if [[ $(cat "$SANDBOX/rc") == rc=1 && $(fixparts_calls) -eq 0 ]]; then
    verdict "returning handleError: runFixparts returns 1 and skips fixparts" ok
else
    verdict "returning handleError: runFixparts returns 1 and skips fixparts" bad "$(cat "$SANDBOX/rc") fixparts calls=$(fixparts_calls)"
fi

[[ $fail -eq 0 ]] && echo "PASS" || echo "FAIL"
exit $fail
