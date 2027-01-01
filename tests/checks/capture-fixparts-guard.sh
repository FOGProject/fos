#!/bin/bash
#
# Assertion harness for the capture guard on runFixparts() in funcs.sh and the
# GPT-MBR arm of saveOriginalPartitions() in partition-funcs.sh.
#
#   tests/checks/capture-fixparts-guard.sh   # run all cases, exit non-zero on any failure
#
# fos#283: a capture runs fixparts on the SOURCE disk whenever `sgdisk -v`
# returns non-zero. fixparts rewrites the MBR, so the source is changed.
# fos#284 made a capture refuse. This follow-up restores the repair as the
# default and makes it visible: handleWarning reports it to the Task Log. The
# kernel argument captureautorepair=0 (FOG server setting
# FOG_CAPTURE_AUTO_REPAIR) turns it off and restores the refusal.
#
# What this harness locks:
#
#   1. type=up, sgdisk -v failing, default: fixparts runs once and the warning
#      is reported. captureautorepair=0: the capture message, no fixparts.
#   2. type=down: fixparts runs once. type empty: fixparts runs.
#   3. saveOriginalPartitions on a GPT-MBR disk: default runs fixparts once and
#      re-reads once (error if still GPT-MBR, no loop; continues if changed);
#      captureautorepair=0 raises the GPT-MBR message with no fixparts.
#   4. A handleError that returns still does not reach fixparts (opt-out).
#   5. type=down with nombr=1 (one partition, fogproject#4683): fixparts never
#      runs. A capture of one partition still repairs. gdisk gets an empty
#      input, because it asks a question on a disk with both tables.
#   6. Edges: only the exact value "up" refuses; a missing sgdisk (127) refuses
#      on a capture; sgdisk rc 0 on an MBR disk is unchanged.
#
# Mechanism mirrors tests/checks/move-partition.sh: source a sandbox copy of
# the libraries and PATH-shadow sgdisk, gdisk, fixparts and flock.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"

[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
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
if [[ -n $FAKE_GDISK_ASKS ]]; then
    read -r -t 2 answer
    [[ $? -gt 128 ]] && echo waited >> "$SANDBOX/gdisk.waited"
fi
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
saveImageTable() { echo "saveImageTable $*" >> "$SANDBOX/saves"; }
saveLocalTableCopy() { :; }
# Record the error and end the case, as the real handleError ends the task.
handleError() { echo "handleError: $*" >> "$SANDBOX/errors"; exit 1; }
# handleWarning reports type=warning to the Task Log and sleeps a minute; record it.
handleWarning() { echo "$*" >> "$SANDBOX/warnings"; }

CAP_MSG="FOS does not repair the source disk during a capture."
WARN_MSG="FOS repaired the partition table on /dev/sda with fixparts before the capture (sgdisk -v failed). The source disk was changed. Set captureautorepair=0 to stop the capture instead."
GPTMBR_MSG="has an MBR partition table and leftover GPT data (GPT-MBR)"

fail=0
reset() { rm -f "$SANDBOX/errors" "$SANDBOX/fixparts.calls" "$SANDBOX/saves" "$SANDBOX/warnings"; }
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
    # refuse = the opt-out (captureautorepair=0); everything else = the default
    if [[ $want == refuse ]]; then
        ( type="$tp"; captureautorepair=0; "$fn" /dev/sda >/dev/null 2>&1 )
    else
        ( type="$tp"; "$fn" /dev/sda >/dev/null 2>&1 )
    fi
    local e calls
    e="$(errors)"
    calls="$(fixparts_calls)"
    case $want in
        warn)
            if [[ -z $e && $calls -eq 1 && $(wc -l < "$SANDBOX/warnings" 2>/dev/null) -eq 1 && $(cat "$SANDBOX/warnings") == *"$WARN_MSG"* ]]; then
                verdict "$name" ok
            else
                verdict "$name" bad "errors='$e' fixparts calls=$calls warnings='$(cat "$SANDBOX/warnings" 2>/dev/null)'"
            fi
            ;;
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
    run_case "capture, damaged table, default: $fn repairs once and warns" 2 gdisk.hybrid up "$fn" warn
    run_case "capture, damaged table, captureautorepair=0: $fn refuses, no fixparts" 2 gdisk.hybrid up "$fn" refuse
    run_case "deploy, damaged table: $fn runs fixparts once" 2 gdisk.hybrid down "$fn" repair
    run_case "mode task (type empty), damaged table: $fn runs fixparts" 2 gdisk.hybrid "" "$fn" repair
    run_case "capture, healthy table: $fn runs nothing" 0 gdisk.hybrid up "$fn" none
done
for fn in getPartitionTableType hasHybridMBR hasGPT; do
    nombr=1
    run_case "deploy of one partition, damaged table: $fn runs nothing" 2 gdisk.gptmbr down "$fn" none
    run_case "capture of one partition, damaged table: $fn repairs once and warns" 2 gdisk.hybrid up "$fn" warn
    rm -f "$SANDBOX/gdisk.waited"
    FAKE_SGDISK_V_RC=2 FAKE_GDISK="$SANDBOX/gdisk.gptmbr"
    export FAKE_SGDISK_V_RC FAKE_GDISK
    ( type=down; export FAKE_GDISK_ASKS=1; "$fn" /dev/sda >/dev/null 2>&1 ) < <(exec sleep 5)
    [[ ! -e $SANDBOX/gdisk.waited ]] && verdict "deploy of one partition: gdisk never waits for a key in $fn" ok \
        || verdict "deploy of one partition: gdisk never waits for a key in $fn" bad "it waited"
    nombr=""
done
run_case "UP is not a capture: fixparts runs" 2 gdisk.hybrid UP getPartitionTableType repair
run_case "sgdisk missing (127) on a capture, captureautorepair=0, refuses" 127 gdisk.hybrid up getPartitionTableType refuse
run_case "pure MBR, sgdisk 0, capture: unchanged" 0 gdisk.mbr up getPartitionTableType none

# Only the exact value 0 turns the repair off.
reset
export FAKE_SGDISK_V_RC=2 FAKE_GDISK="$SANDBOX/gdisk.hybrid"
( type=up; captureautorepair=1; runFixparts /dev/sda >/dev/null 2>&1 )
if [[ -z $(errors) && $(fixparts_calls) -eq 1 ]]; then
    verdict "captureautorepair=1 still repairs (only 0 turns it off)" ok
else
    verdict "captureautorepair=1 still repairs (only 0 turns it off)" bad "errors='$(errors)' fixparts calls=$(fixparts_calls)"
fi

# saveOriginalPartitions on a GPT-MBR disk, captureautorepair=0: the GPT-MBR
# message, no fixparts, no retry (one error, no second pass through the saves).
reset
export FAKE_SGDISK_V_RC=0 FAKE_GDISK="$SANDBOX/gdisk.gptmbr"
( type=up; captureautorepair=0; saveOriginalPartitions /dev/sda /images/x 1 >/dev/null 2>&1 )
e="$(errors)"
if [[ $e == *"Disk /dev/sda $GPTMBR_MSG"* && $(fixparts_calls) -eq 0 && ! -f $SANDBOX/saves ]]; then
    verdict "saveOriginalPartitions GPT-MBR, captureautorepair=0: refuses, no fixparts, no retry" ok
else
    verdict "saveOriginalPartitions GPT-MBR, captureautorepair=0: refuses, no fixparts, no retry" bad "errors='$e' fixparts calls=$(fixparts_calls)"
fi

# A disk that FOS only reads: no advice to repair the table before Windows is off.
reset
( type=up; captureautorepair=0; cachedParts=" /dev/sda3"; getDiskFromPartition() { disk=/dev/sda; }; saveOriginalPartitions /dev/sda /images/x 1 >/dev/null 2>&1 )
e="$(errors)"
if [[ $e == *"needs a repair (MBR with leftover GPT data)"*"FOS only reads the disk"* && $e != *fixparts* && $(fixparts_calls) -eq 0 ]]; then
    verdict "saveOriginalPartitions GPT-MBR, Fast Startup, captureautorepair=0: says to shut Windows down" ok
else
    verdict "saveOriginalPartitions GPT-MBR, Fast Startup, captureautorepair=0: says to shut Windows down" bad "errors='$e' fixparts calls=$(fixparts_calls)"
fi

# Default, fixparts does NOT change the type: exactly one fixparts, one warning,
# then the GPT-MBR message. A loop would reach the stub's third-call failure.
reset
export FAKE_SGDISK_V_RC=0 FAKE_GDISK="$SANDBOX/gdisk.gptmbr"
( type=up; saveOriginalPartitions /dev/sda /images/x 1 >/dev/null 2>&1 )
e="$(errors)"
if [[ $e == *"Disk /dev/sda $GPTMBR_MSG"* && $(fixparts_calls) -eq 1 && ! -f $SANDBOX/saves ]]; then
    verdict "saveOriginalPartitions GPT-MBR, default, type unchanged: one fixparts then error, no loop" ok
else
    verdict "saveOriginalPartitions GPT-MBR, default, type unchanged: one fixparts then error, no loop" bad "errors='$e' fixparts calls=$(fixparts_calls)"
fi

# Default, fixparts turns GPT-MBR into MBR: the capture continues and saves.
cat > "$STUBBIN/fixparts" <<'STUB'
#!/bin/bash
echo "$*" >> "$SANDBOX/fixparts.calls"
cp "$SANDBOX/gdisk.mbr" "$SANDBOX/gdisk.live"
exit 0
STUB
reset
cp "$SANDBOX/gdisk.gptmbr" "$SANDBOX/gdisk.live"
export FAKE_SGDISK_V_RC=0 FAKE_GDISK="$SANDBOX/gdisk.live"
( type=up; saveOriginalPartitions /dev/sda /images/x 1 >/dev/null 2>&1 )
if [[ -z $(errors) && $(fixparts_calls) -eq 1 && -f $SANDBOX/saves ]]; then
    verdict "saveOriginalPartitions GPT-MBR, default, type becomes MBR: capture continues" ok
else
    verdict "saveOriginalPartitions GPT-MBR, default, type becomes MBR: capture continues" bad "errors='$(errors)' fixparts calls=$(fixparts_calls)"
fi
# sgdisk -v passed on this disk, so the Task Log warning must name the real
# reason, not "sgdisk -v failed".
w="$(cat "$SANDBOX/warnings" 2>/dev/null)"
if [[ $w == *"before the capture (MBR with leftover GPT data)."* && $w != *"sgdisk -v failed"* ]]; then
    verdict "saveOriginalPartitions GPT-MBR, default: warning names leftover GPT data" ok
else
    verdict "saveOriginalPartitions GPT-MBR, default: warning names leftover GPT data" bad "warnings='$w'"
fi

# A handleError that returns (a double, never the real one) must not fall
# through to fixparts: the guard returns 1 by itself.
reset
export FAKE_SGDISK_V_RC=2 FAKE_GDISK="$SANDBOX/gdisk.hybrid"
handleError() { echo "handleError: $*" >> "$SANDBOX/errors"; }
( type=up; captureautorepair=0; runFixparts /dev/sda >/dev/null 2>&1; echo "rc=$?" > "$SANDBOX/rc" )
if [[ $(cat "$SANDBOX/rc") == rc=1 && $(fixparts_calls) -eq 0 ]]; then
    verdict "returning handleError: runFixparts returns 1 and skips fixparts" ok
else
    verdict "returning handleError: runFixparts returns 1 and skips fixparts" bad "$(cat "$SANDBOX/rc") fixparts calls=$(fixparts_calls)"
fi

[[ $fail -eq 0 ]] && echo "PASS" || echo "FAIL"
exit $fail
