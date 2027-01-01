#!/bin/bash
#
# fog.screenreporter sends the text screen of a task (fogproject#4012). What has
# to hold:
#
#   * a screen is sent with the token of the task, and the token is not on a
#     command line;
#   * nothing is sent without a token, or while the hold file exists, also when
#     the file appears while the screen is read: a password can be on it;
#   * the page with the one-time password makes the hold file first;
#   * an answer that is not 200 slows it down, and 404 and 409 end it.
#
#   tests/checks/screen-reporter.sh   # non-zero on failure

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
SANDBOX="$(mktemp -d)" || exit 1
export SANDBOX
trap 'rm -rf "$SANDBOX"' EXIT
BIN="$SANDBOX/bin"
mkdir -p "$BIN"

sed -e "s#/tmp/fog#$SANDBOX/fog#g" -e "s#/dev/vcsa1#$SANDBOX/vcsa#" -e "s#/dev/tty1#$SANDBOX/tty#" \
    "$OVERLAY/bin/fog.screenreporter" > "$BIN/reporter"
{ printf '\2\50\0\0'; printf 'H\7i\7'; } > "$SANDBOX/vcsa"
: > "$SANDBOX/tty"
printf '#!/bin/bash\necho "1 2"\n' > "$BIN/stty"
# During the read of the screen, a case can make the hold file
printf '#!/bin/bash\n[[ -e $SANDBOX/race ]] && : > "$SANDBOX/fog.noscreen"\nexec gzip -c\n' > "$BIN/pigz"
printf '#!/bin/bash\necho "$1" >> "$SANDBOX/sleeps"\n[[ $(wc -l < "$SANDBOX/sleeps") -lt ${SLEEPS:-2} ]] || kill "$PPID"\n' > "$BIN/sleep"
cat > "$BIN/fog.curl" <<'EOF'
#!/bin/bash
echo "$*" >> "$SANDBOX/args"
cat >> "$SANDBOX/posts"
echo >> "$SANDBOX/posts"
url="${*: -1}"
[[ -e $SANDBOX/redirect ]] && url="http://fog/management/index.php"
printf '{"status":"ok","next_s":7}\n%s %s' "$(< "$SANDBOX/code")" "$url"
EOF
chmod +x "$BIN"/*

PASS=0
FAIL=0
check() {
    if eval "$2"; then
        echo "PASS: $1"; PASS=$((PASS + 1))
    else
        echo "FAIL: $1"; FAIL=$((FAIL + 1))
    fi
}
TOKEN=$(printf 'a%.0s' {1..64})
# run <code> [token]
run() {
    rm -f "$SANDBOX"/{args,posts,sleeps}
    touch "$SANDBOX"/{args,posts,sleeps}
    echo "$1" > "$SANDBOX/code"
    [[ -n $2 ]] && echo "export fogreporttoken='$2'" > "$SANDBOX/fogreport.vars" || rm -f "$SANDBOX/fogreport.vars"
    PATH="$BIN:$PATH" timeout 20 bash "$BIN/reporter" 00:11:22:33:44:55 http://fog/ "${3-}" 2>/dev/null
}
sleeps() { tr '\n' ' ' < "$SANDBOX/sleeps"; }

run 200 "$TOKEN"
check "a screen is sent with the token" '[[ $(jq -r .fogreporttoken "$SANDBOX/posts") == "$TOKEN" ]]'
check "it is the text and the colors, without the first four bytes" \
    '[[ $(jq -r .screen "$SANDBOX/posts" | base64 -d | gzip -dc | od -An -c | tr -d " \n") == "H\ai\a" ]]'
check "the token is not on the command line" '! grep -q "$TOKEN" "$SANDBOX/args"'
check "an unchanged screen is not sent again, and the server sets the wait" '[[ $(wc -l < "$SANDBOX/posts") -eq 1 && $(sleeps) == "7 7 " ]]'

run 200
check "no token: nothing is sent" '[[ ! -s $SANDBOX/posts ]]'

: > "$SANDBOX/fog.noscreen"
run 200 "$TOKEN"
check "the hold file: nothing is sent" '[[ ! -s $SANDBOX/posts && $(sleeps) == "3 3 " ]]'
rm -f "$SANDBOX/fog.noscreen"

: > "$SANDBOX/race"
run 200 "$TOKEN"
check "a hold file that appears during the read: nothing is sent" '[[ ! -s $SANDBOX/posts ]]'
rm -f "$SANDBOX/race" "$SANDBOX/fog.noscreen"

for code in 401 422 500; do
    run "$code" "$TOKEN"
    check "$code: 15 seconds to the next one" '[[ $(sleeps) == "15 15 " ]]'
done
for code in 404 405 409; do
    run "$code" "$TOKEN"
    check "$code ends it" '[[ -z $(sleeps) ]]'
done

export SLEEPS=9
run 401 "$TOKEN"
check "401 to each post: an older server, so the third one ends it" '[[ $(wc -l < "$SANDBOX/posts") -eq 3 && $(sleeps) == "15 15 " ]]'
: > "$SANDBOX/redirect"
run 200 "$TOKEN"
check "a redirect to the login page ends it" '[[ $(wc -l < "$SANDBOX/posts") -eq 1 && -z $(sleeps) ]]'
rm -f "$SANDBOX/redirect"

echo aa:bb:cc:dd:ee:ff > "$SANDBOX/foghost.mac"
run 200 "$TOKEN" last
check "last: one screen, after the time in which the server drops it" '[[ $(wc -l < "$SANDBOX/posts") -eq 1 && $(sleeps) == "3 " ]]'
check "it names the host that the server registered" '[[ $(jq -r .mac "$SANDBOX/posts") == aa:bb:cc:dd:ee:ff ]]'
run 200 "$TOKEN"
check "the one in the background ends then" '[[ ! -s $SANDBOX/posts && -z $(sleeps) ]]'
rm -f "$SANDBOX"/{foghost.mac,fog.lastscreen}
run 200 "" last
check "last, with no token: no wait" '[[ ! -s $SANDBOX/posts && -z $(sleeps) ]]'

# handleError() sends the error before it deletes the token and ends the task,
# and before it prints the kernel line, which can hold a password.
order=$(sed -n '/^handleError() {/,/^}/p' "$OVERLAY/usr/share/fog/lib/funcs.sh" \
    | grep -oE 'echo -e "\$str|fog\.screenreporter .* last|rm -f /tmp/fogreport\.vars|reportToServer error|cat /proc/cmdline' | cut -c1-12 | tr '\n' ,)
check "the error screen is sent in the right place" '[[ $order == "echo -e \"\$st,fog.screenre,rm -f /tmp/f,reportToServ,cat /proc/cm," ]]'

# The page with the password, as the library prints it
sed -n '/^sbMokInstructions() {/,/^}/p' "$OVERLAY/usr/share/fog/lib/secureboot-funcs.sh" \
    | sed "s#/tmp/fog#$SANDBOX/fog#g" > "$SANDBOX/instructions"
first=$(sed -n '2p' "$SANDBOX/instructions")
check "the hold file comes before the first line of the page" '[[ $first == *": > $SANDBOX/fog.noscreen" ]]'
# shellcheck disable=SC1091
. "$SANDBOX/instructions"
page=$(sbMokInstructions fixture)
check "also when the page is only stored for the reboot question" '[[ -e $SANDBOX/fog.noscreen && $page == *fixture* ]]'
check "a typed product key is cleared before the deploy starts" \
    'grep -A1 "^\[\[ -n \$productKey .* && clear$" "$OVERLAY/bin/fog.man.reg" | grep -q "&& continueIntoTask$"'

echo
echo "passed $PASS, failed $FAIL"
[[ $FAIL -eq 0 ]]
