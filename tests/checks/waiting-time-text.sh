#!/bin/bash
#
# sec2string() prints a time with units. It said "5" for five seconds, "1:5" for
# 65 seconds and nothing for zero.
#
#   tests/checks/waiting-time-text.sh

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FUNCS="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib/funcs.sh"
handleError() { echo "HANDLEERROR"; }
eval "$(awk '/^sec2string\(\)/ { on = 1 } on { print } on && /^}/ { on = 0 }' "$FUNCS")"

fails=0
while IFS='|' read -r seconds want; do
    got=$(sec2string "$seconds")
    if [[ $got == "$want" ]]; then
        echo "PASS: $seconds seconds"
    else
        echo "FAIL: $seconds seconds: got \"$got\", want \"$want\""
        fails=$((fails + 1))
    fi
done <<'EOF'
0|0 s
5|5 s
60|1 min
65|1 min 5 s
3600|1 h
36000|10 h
90061|1 d 1 h 1 min 1 s
EOF
echo "failed: $fails"
[[ $fails -eq 0 ]]
