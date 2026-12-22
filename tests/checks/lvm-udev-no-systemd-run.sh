#!/bin/bash
#
# Assertion harness for "no udev rule calls systemd-run" (fos#301).
#
#   tests/checks/lvm-udev-no-systemd-run.sh                  # static: post-build script, run on a fixture rule
#   tests/checks/lvm-udev-no-systemd-run.sh -b <rootfs dir>  # also check a built rootfs
#
# Why this exists. Buildroot's lvm2 installs 69-dm-lvm.rules, whose RUN line
# calls /usr/bin/systemd-run. FOS has no systemd, so eudev logs a failure for
# every complete VG. board/FOG/FOS/post-build.sh deletes that RUN line. The
# static pass runs the script on a fixture copy of the rule. With -b it asserts
# that no file under usr/lib/udev/rules.d or etc/udev/rules.d names systemd-run.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$HERE/../.."
POST="$ROOT/Buildroot/board/FOG/FOS/post-build.sh"

target=""
if [[ $1 == -b ]]; then
    target="$2"
    [[ -d $target ]] || { echo "ERROR: -b needs a rootfs directory" >&2; exit 2; }
fi

fails=0
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
pass() { echo "  ok  $*"; }

# 1. The post-build script removes the RUN line and keeps the rest of the rule.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/usr/lib/udev/rules.d"
rule="$tmp/usr/lib/udev/rules.d/69-dm-lvm.rules"
cat > "$rule" <<'RULE'
LABEL="lvm_scan"
IMPORT{program}="/usr/sbin/lvm pvscan --cache --listvg --checkcomplete --vgonline --autoactivation event --udevoutput --journal=output $env{DEVNAME}"
ENV{LVM_VG_NAME_COMPLETE}=="?*", RUN+="/usr/bin/systemd-run --no-block --property DefaultDependencies=no --unit lvm-activate-$env{LVM_VG_NAME_COMPLETE} /usr/sbin/lvm vgchange -aay --autoactivation event $env{LVM_VG_NAME_COMPLETE}"
GOTO="lvm_end"
LABEL="lvm_end"
RULE
if TARGET_DIR="$tmp" sh "$POST" "$tmp"; then
    pass "post-build.sh exits 0 on the fixture rule"
else
    fail "post-build.sh failed on the fixture rule"
fi
if grep -q systemd-run "$rule"; then
    fail "fixture rule still names systemd-run after post-build.sh"
else
    pass "post-build.sh removes the systemd-run RUN line"
fi
if [[ $(grep -c . "$rule") -eq 4 ]] && grep -q '^IMPORT{program}=' "$rule"; then
    pass "post-build.sh keeps the other four lines"
else
    fail "post-build.sh changed more than the RUN line"
fi

# 2. A systemd-run in another shape makes the build fail.
cat > "$rule" <<'RULE'
ENV{X}=="1", PROGRAM="/usr/bin/systemd-run foo"
RULE
if TARGET_DIR="$tmp" sh "$POST" "$tmp" 2>/dev/null; then
    fail "post-build.sh passed a rule that still names systemd-run"
else
    pass "post-build.sh fails when systemd-run remains"
fi

# 3. Optional: a built rootfs has no rule that names systemd-run.
if [[ -n $target ]]; then
    hits=$(grep -rl systemd-run "$target"/usr/lib/udev/rules.d "$target"/etc/udev/rules.d 2>/dev/null)
    if [[ -n $hits ]]; then
        fail "built rootfs names systemd-run in: $hits"
    else
        pass "built rootfs has no udev rule that names systemd-run"
    fi
fi

# 4. Every config that builds lvm2 runs post-build.sh, or its image keeps the
#    rule unchanged. fsx86 had no post-build script before fos#301.
for cfg in "$ROOT"/configs/*.config; do
    grep -qx 'BR2_PACKAGE_LVM2=y' "$cfg" || continue
    name=$(basename "$cfg")
    if grep -qx 'BR2_ROOTFS_POST_BUILD_SCRIPT="board/FOG/FOS/post-build.sh"' "$cfg"; then
        pass "$name builds lvm2 and runs post-build.sh"
    else
        fail "$name builds lvm2 but does not run board/FOG/FOS/post-build.sh"
    fi
done

echo
if [[ $fails -eq 0 ]]; then
    echo "PASS: no udev rule calls systemd-run"
else
    echo "FAILED: $fails check(s)"
    exit 1
fi
