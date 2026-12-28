#!/bin/bash
#
# Assertion harness for installDebugSshKeys() in funcs.sh (fogproject#2193).
#
#   tests/checks/debug-ssh-keys.sh   # run all cases, non-zero on failure
#
# A debug task installs the SSH public keys the server sends, so an
# administrator can reach the FOS shell over SSH. That writes root's
# authorized_keys, so what has to hold is about who decides the keys:
#
#   * the keys come only from the stored hostinfo.php reply. A kernel argument
#     named debugsshkeys is ignored, whether the reply sends the field empty
#     (not a debug task) or not at all (an older server). Anyone who can edit a
#     host's kernel arguments must not be able to add a root key;
#   * only lines that start with a public key type are written, so a decoded
#     line that carries an authorized_keys option (command=, from=) is dropped;
#   * the file is 0600 in a 0700 .ssh, and the home is not group or world
#     writable, or sshd's StrictModes refuses the keys;
#   * the global addresses are printed, and loopback and link-local are not;
#   * the function always returns 0, so a problem never stops the debug shell.
#
# Mechanism mirrors tests/checks/register-continue.sh: a sandbox copy of
# funcs.sh with /proc/cmdline and /tmp/hinfo.* rewritten, so the real kernel
# argument import and the real writeHostInfoOverride() run. The reply lines
# have the shape hostinfo.php prints: "[[ -z $x ]] && export x=" plus
# escapeshellarg() of the value. ip is a PATH double that prints
# fixtures/busybox-ip-o-addr.txt, a capture of FOS's busybox `ip -o addr show`
# with the addresses replaced by documentation ranges.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LIB="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT

KEY1='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKmk2dg0NjYwNzg5MDEyMzQ1Njc4OTAxMjM0NTY3 admin@example'
KEY2='ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTY= second'
EVIL='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEVWSUxFVklMRVZJTEVWSUxFVklMRVZJTEVWSUwx attacker'
b64() { printf '%s\n' "$@" | base64 | tr -d '\n'; }

fails=0
check() {
    if [[ $1 == "$2" ]]; then
        return 0
    fi
    echo "FAIL: $3"
    echo "      expected: $2"
    echo "      got:      $1"
    fails=$((fails + 1))
}

mkdir -p "$SANDBOX/bin"
cat > "$SANDBOX/bin/ip" <<EOF
#!/bin/bash
[[ "\$*" == "-o addr show" ]] && cat "$HERE/fixtures/busybox-ip-o-addr.txt"
EOF
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/pidof"
chmod +x "$SANDBOX/bin/ip" "$SANDBOX/bin/pidof"
cp "$REPO_LIB/partition-funcs.sh" "$SANDBOX/partition-funcs.sh"
sed -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    -e "s#/tmp/hinfo\.#$SANDBOX/hinfo.#g" \
    -e "s#/tmp/fogcontent\.#$SANDBOX/fogcontent.#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

# One case: $1 = the kernel command line, $2 = the hostinfo reply. Runs in a
# child bash, as fog.debug does: it sources funcs.sh (which imports the kernel
# arguments), the reply becomes hinfo.continue through writeHostInfoOverride(),
# and installDebugSshKeys runs with root's home in the sandbox.
runCase() {
    rm -rf "$SANDBOX/root" "$SANDBOX/hinfo."*
    mkdir -p "$SANDBOX/root"
    chmod 775 "$SANDBOX/root"
    printf '%s\n' "$1" > "$SANDBOX/cmdline"
    [[ -n $2 ]] && printf '%s\n' "$2" > "$SANDBOX/hinfo.txt"
    OUT=$(PATH="$SANDBOX/bin:$PATH" bash -c '
        . "$1/funcs.sh" >/dev/null 2>&1
        [[ -f $1/hinfo.txt ]] && writeHostInfoOverride
        installDebugSshKeys "$1/root"
        echo "rc=$?"
    ' _ "$SANDBOX" 2>&1)
    AK="$SANDBOX/root/.ssh/authorized_keys"
}
reply() {
    printf '[[ -z $mac ]] && export mac=%s\n' "'02:00:00:00:0e:11'"
    [[ $# -gt 0 ]] && printf '[[ -z $debugsshkeys ]] && export debugsshkeys=%s\n' "'$1'"
}

# ---- 1. a debug task: the server's keys are installed ----------------------
runCase "loglevel=3 mac=02:00:00:00:0e:11 isdebug=yes" \
    "$(reply "$(b64 "$KEY1" "command=\"/bin/sh\" $EVIL" "not a key" "$KEY2")")"
check "$(cat "$AK" 2>/dev/null)" "$KEY1"$'\n'"$KEY2" 'only the public key lines reach authorized_keys'
check "$(stat -c %a "$AK" 2>/dev/null)" 600 'authorized_keys is 0600'
check "$(stat -c %a "$SANDBOX/root/.ssh" 2>/dev/null)" 700 '.ssh is 0700'
check "$(stat -c %a "$SANDBOX/root")" 755 'the home loses group write, as sshd StrictModes needs'
check "$(grep -c 'ssh root@' <<<"$OUT")" 3 'three global addresses are printed'
check "$(grep -cx '     ssh root@192.0.2.10' <<<"$OUT")" 1 'the primary IPv4 address is printed bare'
check "$(grep -cx '     ssh root@2001:db8::10' <<<"$OUT")" 1 'the global IPv6 address is printed bare'
check "$(grep -cE '127\.0\.0\.1|::1$|fe80::' <<<"$OUT")" 0 'loopback and link-local are not printed'
check "$(tail -1 <<<"$OUT")" rc=0 'a debug task returns 0'

# ---- 2. a kernel argument cannot add a key --------------------------------
# The reply sends the field empty: not a debug task, or no keys configured.
runCase "loglevel=3 mac=02:00:00:00:0e:11 debugsshkeys=$(b64 "$EVIL")" "$(reply '')"
check "$([[ -e $AK ]] && echo written || echo absent)" absent 'a kernel argument is ignored when the reply sends the field empty'
check "$(tail -1 <<<"$OUT")" rc=0 'an empty field returns 0'
# An older server sends no field at all.
runCase "loglevel=3 mac=02:00:00:00:0e:11 debugsshkeys=$(b64 "$EVIL")" "$(reply)"
check "$([[ -e $AK ]] && echo written || echo absent)" absent 'a kernel argument is ignored when the reply has no field'
# No reply at all: a boot without taskinfo=1, or a failed fetch.
runCase "loglevel=3 mac=02:00:00:00:0e:11 debugsshkeys=$(b64 "$EVIL")" ""
check "$([[ -e $AK ]] && echo written || echo absent)" absent 'a kernel argument is ignored when there is no stored reply'
check "$(tail -1 <<<"$OUT")" rc=0 'no stored reply returns 0'

# ---- 3. a value that decodes to no key ------------------------------------
runCase "loglevel=3 mac=02:00:00:00:0e:11" "$(reply "$(b64 'command="/bin/sh" '"$EVIL")")"
check "$([[ -e $AK ]] && echo written || echo absent)" absent 'a value with only option lines writes nothing'
check "$(grep -c 'none could be read' <<<"$OUT")" 1 'a value with no key says so'
check "$(tail -1 <<<"$OUT")" rc=0 'a value with no key returns 0'

if [[ $fails -gt 0 ]]; then
    exit 1
fi
echo "PASS debug-ssh-keys"
exit 0
