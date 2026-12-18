#!/bin/bash
#
# Lint for the closers of a dots() line.
#
#   tests/checks/dots-closers.sh   # exit non-zero when a closer is not dotsEnd
#
# dots() leaves a line open and sets dotsOpen=1. Only dotsEnd() clears the flag. A
# FOS script that closes the line with a bare echo "Done" or echo "Failed" leaves
# the flag set, so a later handleError would print a stray "Failed" before its
# banner. Every closer is therefore dotsEnd "<status>". This check fails when a bare
# echo of Done, Failed, Skipped or Refused is back in any script under the overlay.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${FOS_TEST_ROOT:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"

[[ -d $ROOT ]] || { echo "ERROR: cannot find the overlay at $ROOT" >&2; exit 2; }

# The status word may start a longer text ("Failed, XFS partition cannot be
# expanded"), so only a word boundary after it is required. An unquoted echo Failed
# counts. A message such as "Failed to get an IP" is not a closer: its quote does
# not close after the word, and it is excluded by the boundary rule below.
hits="$(grep -rInE 'echo( -e)? +"?(Done|Failed|Skipped|Refused)("|,|$| |;)' "$ROOT" | grep -vE 'echo +"?(Failed|Done|Skipped|Refused) [a-z]')"
if [[ -z $hits ]]; then
    echo "PASS: no bare echo closer of a dots() line is left"
    exit 0
fi
echo "FAIL: these lines close a dots() line with echo, use dotsEnd:"
printf '%s\n' "$hits" | sed 's/^/      /'
exit 1
