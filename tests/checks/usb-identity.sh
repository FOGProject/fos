#!/bin/bash
#
# The identity that a boot from USB sends (fogproject#4645).
#
#   tests/checks/usb-identity.sh   # run all cases, non-zero on failure
#
# A boot from USB has no boot menu, and a network card can belong to another
# computer. What has to hold:
#
#   * with boottype=usb, the key request and the settings request carry the
#     UUID, the two serials, the asset tag and the memory serials, encoded as
#     the inventory sends them;
#   * when the key reply names a host in X-FOG-Host-MAC, FOS asks with that MAC
#     from then on;
#   * with no header (an older server, or the host of the cards) FOS asks with
#     the MACs of the cards, as before;
#   * a network boot sends task hardware without changing host resolution.
#
# fog.curl, dmidecode and the memory serials are doubles.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay"
REPO_LIB="$OVERLAY/usr/share/fog/lib"
[[ -f $REPO_LIB/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $REPO_LIB" >&2; exit 2; }

SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
export SANDBOX
mkdir -p "$SANDBOX/tmp" "$SANDBOX/bin"

cp "$REPO_LIB/partition-funcs.sh" "$REPO_LIB/ipv6-funcs.sh" "$SANDBOX/"
# The /tmp rule goes first: the sandbox itself can be under /tmp.
sed -e "s#/tmp/#$SANDBOX/tmp/#g" \
    -e "s#^\. /usr/share/fog/lib/partition-funcs\.sh#. $SANDBOX/partition-funcs.sh#" \
    -e "s#^\. /usr/share/fog/lib/ipv6-funcs\.sh#. $SANDBOX/ipv6-funcs.sh#" \
    -e "s#/proc/cmdline#$SANDBOX/cmdline#g" \
    "$REPO_LIB/funcs.sh" > "$SANDBOX/funcs.sh"

cat > "$SANDBOX/bin/dmidecode" <<'EOF2'
#!/bin/bash
case $2 in
    system-uuid) echo 45460000-0000-4000-8000-0000000000C3 ;;
    system-serial-number) echo 'SER  3' ;;
    baseboard-serial-number) echo MB-3 ;;
    chassis-asset-tag) echo 'Tag-3' ;;
esac
EOF2
printf '#!/bin/bash\nexit 0\n' > "$SANDBOX/bin/usleep"
cp "$HERE/../lib/curl-writeout.sh" "$SANDBOX/bin/curl-writeout.sh"
# Logs each request. $HOSTMAC is the header of the key reply.
cat > "$SANDBOX/bin/fog.curl" <<'EOF2'
#!/bin/bash
args=("$@")
out="" data="" url=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out="$2"; shift ;;
        --data-binary) data="$(cat)"; shift ;;
        -w|-A|--max-time) shift ;;
        http*) url="$1" ;;
    esac
    shift
done
. "$(dirname "$0")/curl-writeout.sh"
echo "${url##*/} $data" >> "$SANDBOX/asked"
if [[ $url == */hostgetkey.php ]]; then
    printf 'aa%.0s' {1..64}
    FAKE_HOST_MAC="$HOSTMAC" curl_writeout 200 "" "${args[@]}"
else
    echo "[[ -z \$mac ]] && export mac='x'" > "$out"
fi
EOF2
chmod +x "$SANDBOX"/bin/*

fails=0
check() { # check <got> <want> <text>
    if [[ $1 == "$2" ]]; then
        echo "PASS: $3"
    else
        echo "FAIL: $3 (got '$1', want '$2')"
        fails=$((fails + 1))
    fi
}

CARDS="02:46:45:00:00:01"
OWNHOST="02:46:45:00:00:03"
# run <boottype>: one fetchHostInfo in a new shell. KEY and INFO are the bodies.
run() {
    rm -rf "$SANDBOX/asked" "$SANDBOX/tmp"
    mkdir -p "$SANDBOX/tmp"
    printf 'quiet\n' > "$SANDBOX/cmdline"
    OUT=$(
        cd "$SANDBOX" || exit 1
        export CARDS boottype="$1" web=http://192.0.2.1/fog/ PATH="$SANDBOX/bin:$PATH"
        bash -c '
            . "$SANDBOX/funcs.sh" >/dev/null 2>&1
            getMACAddresses() { echo "$CARDS"; }
            getMemSerials() { printf "MEM-A\n\nMEM-B\n"; }
            fetchHostInfo
            echo "$hostInfoMac"' 2>&1
    )
    KEY=$(sed -n 's/^hostgetkey\.php //p' "$SANDBOX/asked")
    INFO=$(sed -n 's/^hostinfo\.php //p' "$SANDBOX/asked")
}
# field <body> <name>: the posted value, decoded
field() { tr '&' '\n' <<< "$1" | sed -n "s/^$2=//p" | base64 -d 2>/dev/null; }

export HOSTMAC="$OWNHOST"
run usb
for body in "$KEY" "$INFO"; do
    check "$(field "$body" sysuuid)" 45460000-0000-4000-8000-0000000000c3 '1. the UUID, in lower case'
    check "$(field "$body" sysserial)|$(field "$body" mbserial)|$(field "$body" caseasset)" \
        'ser 3|mb-3|tag-3' '1. the serials and the asset tag, as the inventory sends them'
    check "$(field "$body" memserials)" $'MEM-A\n\nMEM-B' '1. the memory serials, one per line'
done
check "$OUT" "$OWNHOST" '2. the host of the header names the computer'
check "$(field "$KEY" mac)" "$CARDS" '2b. the key is asked with the MACs of the cards'
check "$(grep -o 'mac=[0-9a-f:|]*' <<< "$INFO")" "mac=$OWNHOST" '2c. the settings are asked with the MAC of the header'

HOSTMAC=""
run usb
check "$OUT $(grep -o 'mac=[0-9a-f:|]*' <<< "$INFO")" "$CARDS mac=$CARDS" '3. with no header, the MACs of the cards'

run ""
hardware='&waiting_uuid=45460000-0000-4000-8000-0000000000C3&waiting_serial=SER%20%203'
check "$KEY" "mac=$(echo "$CARDS" | base64)$hardware" '4. the key request includes task hardware without USB identity'
check "${INFO%%&mac=*}" "sysuuid=45460000-0000-4000-8000-0000000000c3$hardware" '4b. and the settings request'

# The inventory post of a deploy names the same host: its token is of that one.
sed -n '/^origmac=\$mac$/,/^origmac=""$/p' "$OVERLAY/bin/fog.download" \
    | sed 's#^\. /bin/fog\.inventory .*#base64 -d <<< "$mac"#' > "$SANDBOX/inventory-mac"
for want in "$OWNHOST" "$CARDS"; do
    rm -rf "$SANDBOX/tmp"; mkdir -p "$SANDBOX/tmp"
    [[ $want == "$CARDS" ]] || echo "$want" > "$SANDBOX/tmp/foghost.mac"
    got=$(export CARDS boottype=usb PATH="$SANDBOX/bin:$PATH"; cd "$SANDBOX" && bash -c '
        . "$SANDBOX/funcs.sh" >/dev/null 2>&1
        getMACAddresses() { echo "$CARDS"; }
        . "$SANDBOX/inventory-mac"' 2>&1)
    check "$got" "$want" "5. the inventory of a deploy is posted as $want"
done

[[ $fails -eq 0 ]] || { echo "$fails failed" >&2; exit 1; }
echo "All passed"
