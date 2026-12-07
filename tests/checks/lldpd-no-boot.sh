#!/bin/bash
#
# Assertion harness for "lldpd never starts at boot" (fogproject#2477).
#
#   tests/checks/lldpd-no-boot.sh                      # static: configs and post-build script
#   tests/checks/lldpd-no-boot.sh -b <rootfs dir>      # also check a built rootfs
#
# Why this exists. Buildroot's lldpd package installs /etc/init.d/S60lldpd, and
# the FOS inittab runs rcS, so lldpd would start at every boot without -r and
# send LLDP frames from every host. FOS listens only in the Network Discovery
# task (bin/fog.netdiscovery starts lldpd -r itself). The post-build script
# board/FOG/FOS/post-build.sh removes the init script from the rootfs.
#
# The static pass asserts that both configs name the post-build script and
# that the script removes S60lldpd. With -b it asserts that the file is absent
# from a built rootfs (for example fssourcex64/output/target) and that lldpd is
# present there, so an absent init script is not just an absent package.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$HERE/../.."
BOARD="$ROOT/Buildroot/board/FOG/FOS"
POST="$BOARD/post-build.sh"
WANT='board/FOG/FOS/post-build.sh'

target=""
if [[ $1 == -b ]]; then
    target="$2"
    [[ -d $target ]] || { echo "ERROR: -b needs a rootfs directory" >&2; exit 2; }
fi

fails=0
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
pass() { echo "  ok  $*"; }

# 1. Both configs name the post-build script, in the same path form as the overlay.
for cfg in fsx64 fsarm64; do
    if grep -qx "BR2_ROOTFS_POST_BUILD_SCRIPT=\"$WANT\"" "$ROOT/configs/$cfg.config"; then
        pass "$cfg.config sets BR2_ROOTFS_POST_BUILD_SCRIPT=$WANT"
    else
        fail "$cfg.config does not set BR2_ROOTFS_POST_BUILD_SCRIPT=\"$WANT\""
    fi
done

# 2. The script exists, is executable, and removes the init script.
if [[ -x $POST ]]; then
    pass "post-build.sh is executable"
else
    fail "$POST is missing or not executable"
fi
if grep -qE '^rm -f "\$TARGET_DIR/etc/init\.d/S60lldpd"$' "$POST" 2>/dev/null; then
    pass "post-build.sh removes /etc/init.d/S60lldpd"
else
    fail "post-build.sh has no 'rm -f \"\$TARGET_DIR/etc/init.d/S60lldpd\"'"
fi

# 3. Optional: a built rootfs holds lldpd and no lldpd init script.
if [[ -n $target ]]; then
    if [[ -x $target/usr/sbin/lldpd ]]; then
        pass "built rootfs has usr/sbin/lldpd"
    else
        fail "built rootfs has no usr/sbin/lldpd ($target)"
    fi
    if [[ -x $target/usr/sbin/lldpcli ]]; then
        pass "built rootfs has usr/sbin/lldpcli"
    else
        fail "built rootfs has no usr/sbin/lldpcli ($target)"
    fi
    if [[ -e $target/etc/init.d/S60lldpd ]]; then
        fail "built rootfs still has etc/init.d/S60lldpd"
    else
        pass "built rootfs has no etc/init.d/S60lldpd"
    fi
    if ls "$target"/etc/init.d/ 2>/dev/null | grep -qi lldp; then
        fail "built rootfs has an lldp init script in etc/init.d"
    fi
fi

echo
if [[ $fails -eq 0 ]]; then
    echo "PASS: lldpd is not started at boot"
else
    echo "FAILED: $fails check(s)"
    exit 1
fi
