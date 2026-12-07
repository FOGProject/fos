#!/bin/bash
#
# Assertion harness for the openssl command-line tool, which the Secure Boot
# dbx Update task needs (fogproject#2457 phase 2b).
#
#   tests/checks/openssl-binary-present.sh
#
# Why this exists. fwCertBlocked() in fwupd-funcs.sh checks a dbx X.509 entry
# against each boot program with the openssl CLI (openssl pkcs7, x509 and
# verify). Buildroot builds libopenssl with no-apps unless
# BR2_PACKAGE_LIBOPENSSL_BIN is set (package/libopenssl/libopenssl.mk), and
# FOS had it "not set" in every filesystem config. Without the binary the
# check cannot run, and fog.fwdbx refuses every update that holds an X.509
# entry.
#
# tests/checks/firmware-dbx.sh cannot catch this. It runs the host's own
# openssl, so it proves the check works and is blind to whether the init has
# the tool. That needs a check against the configs.
#
# Scoped to the configs that build fwupd. The x86 init has no fwupd, so it
# runs no firmware task, and its libopenssl stays without the CLI.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."
OVERLAY="$REPO/Buildroot/board/FOG/FOS/rootfs_overlay"

fails=0
checked=0

# Only assert the symbol while code still runs the tool. A comment that names
# openssl does not count, so only lines that are not comments are read.
callers=$(grep -rlE '^[^#]*\<openssl (pkcs7|x509|verify)\>' "$OVERLAY/bin" "$OVERLAY/usr/share/fog/lib" 2>/dev/null)
if [[ -z $callers ]]; then
    echo "SKIP: nothing under the rootfs overlay runs openssl any more"
    exit 0
fi
echo "  called from: $(printf '%s\n' "$callers" | sed "s#^$OVERLAY/##" | tr '\n' ' ')"

for arch in x64 x86 arm64; do
    f="$REPO/configs/fs${arch}.config"
    [[ -f $f ]] || continue
    grep -qxF 'BR2_PACKAGE_FWUPD=y' "$f" || continue
    checked=$((checked + 1))
    for sym in BR2_PACKAGE_LIBOPENSSL=y BR2_PACKAGE_LIBOPENSSL_BIN=y; do
        if grep -qxF "$sym" "$f"; then
            echo "  checked configs/fs${arch}.config: $sym"
        else
            echo "FAIL [configs/fs${arch}.config] builds fwupd, and fog.fwdbx runs" \
                 "openssl, but ${sym%=y} is not set"
            fails=$((fails + 1))
        fi
    done
done

echo
if [[ $checked -eq 0 ]]; then
    echo "FAILED: no filesystem config builds fwupd, so nothing was checked"
    exit 1
fi
if [[ $fails -eq 0 ]]; then
    echo "PASS: the openssl binary is built into $checked config(s) that build fwupd"
    exit 0
fi
echo "FAILED: $fails problem(s) across $checked config(s)"
exit 1
