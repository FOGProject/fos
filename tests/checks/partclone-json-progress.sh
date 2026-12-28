#!/bin/bash
#
# Imaging progress comes from partclone's own --json-status, not from a FOG
# patch in partclone (fos#323).
#
#   tests/checks/partclone-json-progress.sh   # non-zero on failure
#
# Four things are pinned, because a successful build and a successful deploy
# show none of them:
#
#   No patch file. A patch has to be rebased on every partclone version, and
#   the one FOG carried once ended a restore with a success status.
#
#   The one line we still change, SUBDIRS in Makefile.am, is changed by a hook
#   in partclone.mk. The hook fails the build when upstream changes that line.
#
#   Every partclone call that FOS runs asks for the JSON, with the "=" that
#   getopt needs for an optional argument. A call without it images with no
#   progress on the server, and nothing says why.
#
#   fog.statusreporter cannot end a restore. It signals nothing, stops nothing,
#   and writes nothing that partclone or a script reads.
#
# What the reporter sends from a document is in status-reporting.sh. Its line
# for older servers against the C code of the old patch is here, from
# fixtures/partclone-json/c-golden.txt.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKGDIR="$HERE/../../Buildroot/package/partclone"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPORTER="$OVERLAY/bin/fog.statusreporter"
FIXTURES="$HERE/fixtures/partclone-json"

[[ -f $REPORTER && -f $PKGDIR/partclone.mk ]] || { echo "ERROR: run from a FOS checkout" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

PASS=0
FAIL=0
note() {
    if [[ -z $2 ]]; then
        echo "PASS: $1"; PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($2)"; FAIL=$((FAIL + 1))
    fi
}

# ------------------------------------------------------------------ 1. patch
patches=$(find "$PKGDIR" -maxdepth 1 -name '*.patch')
[[ -z $patches ]] \
    && note "1. partclone carries no patch file" "" \
    || note "1. partclone carries no patch file" "${patches//$'\n'/ }"

# ------------------------------------------------------------------- 2. hook
# The hook as make runs it, with Buildroot's $(SED), on a Makefile.am that has
# the upstream line and on one that does not.
{
    printf 'SED := sed -i -e\n'
    awk '/^define PARTCLONE_SKIP_DOCS_AND_TESTS$/,/^endef$/' "$PKGDIR/partclone.mk"
    printf 'hook:\n\t$(PARTCLONE_SKIP_DOCS_AND_TESTS)\n'
} > "$SANDBOX/hook.mk"
runHook() {
    printf 'AUTOMAKE_OPTIONS = subdir-objects \n%s\n\nACLOCAL_AMFLAGS = -I m4\n' "$1" > "$SANDBOX/Makefile.am"
    # $(@D) is make's own variable, the folder of the target: "." here.
    make -s -C "$SANDBOX" -f hook.mk hook >/dev/null 2>&1
}
grep -q '^PARTCLONE_POST_PATCH_HOOKS += PARTCLONE_SKIP_DOCS_AND_TESTS$' "$PKGDIR/partclone.mk" \
    && note "2a. partclone.mk registers the hook" "" \
    || note "2a. partclone.mk registers the hook" "no PARTCLONE_POST_PATCH_HOOKS line"
runHook 'SUBDIRS= po src docs tests' && grep -qx 'SUBDIRS= po src' "$SANDBOX/Makefile.am" \
    && note "2b. the hook removes docs and tests" "" \
    || note "2b. the hook removes docs and tests" "$(grep SUBDIRS "$SANDBOX/Makefile.am")"
for line in 'SUBDIRS= po src docs tests fuse' 'SUBDIRS = po src docs tests' 'SUBDIRS= po src'; do
    if runHook "$line"; then
        note "2c. the build fails on '$line'" "the hook succeeded"
    else
        note "2c. the build fails on '$line'" ""
    fi
done

# ------------------------------------------------------------------ 3. calls
# A live call is partclone.<name> followed by an option, outside a comment and
# outside the CMD text of an error message.
calls=$(grep -rnE 'partclone\.[$a-z0-9+]+[[:space:]]+-' "$OVERLAY/bin" "$OVERLAY/usr/share/fog" |
    grep -vE '^[^:]+:[0-9]+:[[:space:]]*#|handleError|^[^:]+:[0-9]+:[[:space:]]*echo ')
count=$(grep -c . <<< "$calls")
[[ $count -ge 7 ]] \
    && note "3a. the partclone calls are found" "" \
    || note "3a. the partclone calls are found" "found $count, expected at least 7"
missing=$(grep -vE 'partclone\.[$a-z0-9+]+ (.* )?--json-status=/tmp/partclone\.json ' <<< "$calls")
[[ -z $missing ]] \
    && note "3b. every partclone call writes /tmp/partclone.json" "" \
    || note "3b. every partclone call writes /tmp/partclone.json" "$(cut -d: -f1,2 <<< "$missing" | tr '\n' ' ')"
grep -qx 'jsonfile="/tmp/partclone.json"' "$REPORTER" \
    && note "3c. the reporter reads that file" "" \
    || note "3c. the reporter reads that file" "no jsonfile=/tmp/partclone.json"

# --------------------------------------------------------------- 4. reporter
code=$(sed 's/^[[:space:]]*#.*//' "$REPORTER")
enders=$(grep -nwE 'kill|pkill|killall|reboot|poweroff|halt|shutdown|exit|handleError|mkfifo|set -e' <<< "$code")
[[ -z $enders ]] \
    && note "4a. the reporter signals and ends nothing" "" \
    || note "4a. the reporter signals and ends nothing" "${enders//$'\n'/; }"
writes=$(grep -nE '>[[:space:]]*"?\$\{?(jsonfile|reportfile)|>[[:space:]]*/tmp/' <<< "$code")
[[ -z $writes ]] \
    && note "4b. the reporter writes no file of the task" "" \
    || note "4b. the reporter writes no file of the task" "${writes//$'\n'/; }"

# ---------------------------------------------------------------- 5. golden
# Each row: the seven values of a document that the real json_status.c wrote,
# then the line the old patch's C code wrote for the same counters.
eval "$(awk '/^readStatus\(\) \{/,/^}/' "$REPORTER")"
jsonfile="$SANDBOX/partclone.json"
rows=0
bad=""
while IFS='|' read -r block current total pct rate elapsed remaining want; do
    [[ $block == '#'* ]] && continue
    rows=$((rows + 1))
    sed -e "s/\"block_size\": [0-9]*/\"block_size\": $block/" \
        -e "s/\"current_block\": [0-9]*/\"current_block\": $current/" \
        -e "s/\"total_block\": [0-9]*/\"total_block\": $total/" \
        -e "s/\"data_percent\": [0-9.]*/\"data_percent\": $pct/" \
        -e "s/\"rate_bytes_per_sec\": [0-9]*/\"rate_bytes_per_sec\": $rate/" \
        -e "s/\"elapsed_sec\": [0-9]*/\"elapsed_sec\": $elapsed/" \
        -e "s/\"remaining_sec\": [0-9]*/\"remaining_sec\": $remaining/" \
        "$FIXTURES/capture-running.json" > "$jsonfile"
    status=""
    declare -F readStatus >/dev/null && readStatus
    [[ $status == "$want" ]] || bad+="want '$want' got '$status'; "
done < "$FIXTURES/c-golden.txt"
[[ $rows -ge 20 && -z $bad ]] \
    && note "5. the line is byte for byte the C patch's ($rows rows)" "" \
    || note "5. the line is byte for byte the C patch's ($rows rows)" "${bad:0:600}"

echo
echo "passed: $PASS, failed: $FAIL"
[[ $FAIL -eq 0 ]]
