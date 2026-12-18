#!/bin/bash
#
# Lint for the closers of a dots() line.
#
#   tests/checks/dots-closers.sh   # exit non-zero when a closer is not dotsEnd
#
# dots() leaves a line open and sets dotsOpen=1. Only dotsEnd() clears the flag. A
# FOS script that closes the line with a bare echo leaves the flag set, so a later
# handleError would print a stray "Failed" before its banner. Every closer is
# therefore dotsEnd, whatever it prints. This check fails on two things, in every
# file under the overlay:
#
#   1. A bare echo of the words Done, Failed, Skipped or Refused.
#   2. An echo that follows a dots call: after a line that calls dots, the scan
#      reads the next lines (up to 12, skipping blanks and comments). It stops at
#      dotsEnd, checkStatus, handleError, handleWarning, the end of a block (fi,
#      esac, done, return, continue, exit, a closing brace) or the next dots call.
#      The first echo it meets before that stop is a closer. A "&& echo" or
#      "|| echo" counts as an echo. An echo that redirects to a file or a
#      descriptor (a ">" on the line) is not a closer.
#
# What it does not check: a closer written with printf or echo -n, and a closer
# that sits more than 12 lines after its dots call.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${FOS_TEST_ROOT:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"

[[ -d $ROOT ]] || { echo "ERROR: cannot find the overlay at $ROOT" >&2; exit 2; }

# 1. The status word may start a longer text ("Failed, XFS partition cannot be
# expanded"), so only a word boundary after it is required. An unquoted echo Failed
# counts. A message such as "Failed to get an IP" is not a closer.
words="$(grep -rInE 'echo( -e)? +"?(Done|Failed|Skipped|Refused)("|,|$| |;)' "$ROOT" | grep -vE 'echo +"?(Failed|Done|Skipped|Refused) [a-z]')"

# 2. The echo that follows a dots call.
files="$(grep -rIlE '(^|[^A-Za-z_])dots "' "$ROOT")"
after=""
if [[ -n $files ]]; then
    after="$(printf '%s\n' "$files" | xargs gawk '
        FNR == 1 { armed = 0 }
        /^[ \t]*#/ || /^[ \t]*$/ { next }
        {
            if (armed) {
                if ($0 ~ /dotsEnd|checkStatus|handleError|handleWarning|^[ \t]*(fi|esac|done|return|continue|exit)([ \t;]|$)|^[ \t]*\}/) { armed = 0 }
                else if (($0 ~ /^[ \t]*echo([ \t]|$)/ || $0 ~ /(&&|\|\|)[ \t]*echo[ \t]/) && $0 !~ />/) { print FILENAME ":" FNR ": " $0; armed = 0 }
                else if (++n > 12) armed = 0
            }
            if ($0 ~ /(^|[^A-Za-z_])dots "/ && $0 !~ /^[ \t]*dots\(\)/) { armed = 1; n = 0 }
        }')"
fi

if [[ -z $words && -z $after ]]; then
    echo "PASS: no echo closer of a dots() line is left"
    exit 0
fi
echo "FAIL: these lines close a dots() line with echo, use dotsEnd:"
printf '%s\n%s\n' "$words" "$after" | grep -v '^$' | sed 's/^/      /'
exit 1
