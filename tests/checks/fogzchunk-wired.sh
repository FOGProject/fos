#!/bin/bash
#
# Assertion harness for the wiring of fogzchunk (fogproject#2331 phase B):
#
#   tests/checks/fogzchunk-wired.sh
#
# Why this exists. fogzchunk.sh proves the program works; it cannot prove FOS
# calls it or ships it. This check pins both halves, as fixparts-binary-present.sh
# does for fixparts:
#   - uploadFormat() in funcs.sh calls fogzchunk for image formats 5 (zstd) and
#     6 (zstd split), and for no other format
#   - the fog Buildroot package depends on zstd, builds fogzchunk and installs
#     it to /bin/fogzchunk
# A zstd image captured by a call that is not wired would be a one-frame-per-
# block zstdmt file again, with no error anywhere.
#
# Like fixparts-binary-present.sh, this cannot prove the binary is in a built
# init. Inspect output/target/bin/fogzchunk in a fssource<arch>/ for that.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."
FUNCS="$REPO/Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib/funcs.sh"
PKG="$REPO/Buildroot/package/fog"

fails=0
checked=0
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
ok() { echo "  ok   $1"; }

# The body of uploadFormat(), from its definition to the closing brace in column 0.
body=$(awk '/^uploadFormat\(\) \{/ { on = 1 } on { print } on && /^}/ { exit }' "$FUNCS")
if [[ -z $body ]]; then
    bad "uploadFormat() not found in funcs.sh"
    echo "FAILED: $fails problem(s)"
    exit 1
fi

# The command line of one case arm, e.g. the lines between "6)" and its ";;".
arm() {
    printf '%s\n' "$body" | awk -v n="$1" '
        $1 == n ")" || ($1 == "*)" && n == "*") { on = 1; next }
        on && /;;/ { exit }
        on { print }'
}

for f in 6 5; do
    checked=$((checked + 1))
    if arm "$f" | grep -Eq '(^|[ (;|])fogzchunk --ultra \$PIGZ_COMP'; then
        ok "format $f calls fogzchunk --ultra \$PIGZ_COMP"
    else
        bad "format $f does not call fogzchunk --ultra \$PIGZ_COMP"
    fi
    if arm "$f" | grep -qw zstdmt; then
        bad "format $f still calls zstdmt"
    fi
done
for f in 4 3 2 '*'; do
    checked=$((checked + 1))
    if [[ -z $(arm "$f") ]]; then
        bad "could not read the format $f arm of uploadFormat()"
    elif arm "$f" | grep -qw fogzchunk; then
        bad "format $f calls fogzchunk; only formats 5 and 6 should"
    else
        ok "format $f does not call fogzchunk"
    fi
done

checked=$((checked + 1))
if grep -Eq '^FOG_DEPENDENCIES = .*\bzstd\b' "$PKG/fog.mk"; then
    ok "fog.mk depends on zstd"
else
    bad "fog.mk does not list zstd in FOG_DEPENDENCIES"
fi
checked=$((checked + 1))
if grep -qxF '	select BR2_PACKAGE_ZSTD' "$PKG/Config.in"; then
    ok "Config.in selects BR2_PACKAGE_ZSTD"
else
    bad "Config.in does not select BR2_PACKAGE_ZSTD"
fi
checked=$((checked + 1))
if grep -Eq '^fogzchunk:' "$PKG/src/Makefile" && grep -Eq '^all:.*\bfogzchunk\b' "$PKG/src/Makefile" &&
   grep -q 'fogzchunk.c.*-lzstd' "$PKG/src/Makefile"; then
    ok "src/Makefile builds fogzchunk from fogzchunk.c with -lzstd"
else
    bad "src/Makefile does not build fogzchunk from fogzchunk.c with -lzstd"
fi
checked=$((checked + 1))
if grep -q 'INSTALL.* -m 0755 .*(@D)/fogzchunk .*TARGET_DIR)/bin/fogzchunk' "$PKG/fog.mk"; then
    ok "fog.mk installs /bin/fogzchunk (0755)"
else
    bad "fog.mk does not install /bin/fogzchunk with mode 0755"
fi
checked=$((checked + 1))
if grep -q 'STRIPCMD.*TARGET_DIR)/bin/fogzchunk' "$PKG/fog.mk"; then
    ok "fog.mk strips /bin/fogzchunk"
else
    bad "fog.mk does not strip /bin/fogzchunk"
fi
checked=$((checked + 1))
if grep -q 'CFLAGS="\$(TARGET_CFLAGS)"' "$PKG/fog.mk"; then
    ok "fog.mk passes CFLAGS to the sub-make"
else
    bad "fog.mk does not pass CFLAGS to the sub-make"
fi

echo
if [[ $fails -eq 0 ]]; then
    echo "PASS: fogzchunk is wired ($checked checks)"
    exit 0
fi
echo "FAILED: $fails problem(s) in $checked checks"
exit 1
