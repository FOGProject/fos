#!/bin/bash
#
# Assertion harness for "no udev rule calls systemd-run" (fos#301) and "no udev
# rule makes a link in /dev/mapper" (fos#348).
#
#   tests/checks/lvm-udev-no-systemd-run.sh                  # static: post-build script, run on a fixture rule
#   tests/checks/lvm-udev-no-systemd-run.sh -b <rootfs dir>  # also check a built rootfs
#
# Why this exists. Buildroot's lvm2 installs 69-dm-lvm.rules, whose RUN line
# calls /usr/bin/systemd-run. FOS has no systemd, so eudev logs a failure for
# every complete VG. board/FOG/FOS/post-build.sh deletes that RUN line. The
# static pass runs the script on a fixture copy of the rule. With -b it asserts
# that no file under usr/lib/udev/rules.d or etc/udev/rules.d names systemd-run.
#
# 10-dm.rules asks for the link /dev/mapper/<name>, where libdevmapper already made
# a device node, and eudev then logs "conflicting device node". post-build.sh
# deletes that line too, and the static pass checks it on a fixture in the same way.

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
tmp=$(mktemp -d) || exit 1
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

# 3. The post-build script removes the /dev/mapper link and keeps the other lines.
rm "$rule"
dmrule="$tmp/usr/lib/udev/rules.d/10-dm.rules"
diskrule="$tmp/usr/lib/udev/rules.d/13-dm-disk.rules"
cat > "$tmp/kept.rules" <<'RULE'
SUBSYSTEM!="block", GOTO="dm_end"
KERNEL!="dm-[0-9]*", GOTO="dm_end"
ENV{DM_NAME}!="?*", IMPORT{program}="/usr/sbin/dmsetup info -j %M -m %m -c --nameprefixes --noheadings --rows -o name,uuid,suspended"
ENV{DM_UDEV_DISABLE_OTHER_RULES_FLAG}=="1", ENV{SYSTEMD_READY}="0"
LABEL="dm_end"
RULE
{
    sed '$d' "$tmp/kept.rules"
    echo 'ENV{DM_UDEV_DISABLE_DM_RULES_FLAG}!="1", ENV{DM_NAME}=="?*", SYMLINK+="mapper/$env{DM_NAME}"'
    tail -n 1 "$tmp/kept.rules"
} > "$dmrule"
echo 'ENV{DM_NAME}=="?*", SYMLINK+="disk/by-id/dm-name-$env{DM_NAME}"' > "$diskrule"
cp "$diskrule" "$tmp/disk.rules"
if TARGET_DIR="$tmp" sh "$POST" "$tmp"; then
    pass "post-build.sh exits 0 on the fixture 10-dm.rules"
else
    fail "post-build.sh failed on the fixture 10-dm.rules"
fi
if grep -qF 'SYMLINK+="mapper/' "$dmrule"; then
    fail "fixture 10-dm.rules still makes a link in /dev/mapper after post-build.sh"
else
    pass "post-build.sh removes the /dev/mapper link"
fi
if cmp -s "$tmp/kept.rules" "$dmrule" && cmp -s "$tmp/disk.rules" "$diskrule"; then
    pass "post-build.sh keeps the other lines of 10-dm.rules, and 13-dm-disk.rules"
else
    fail "post-build.sh changed more than the /dev/mapper link"
fi

# 4. A /dev/mapper link in another shape makes the build fail.
echo 'ENV{DM_NAME}=="?*", SYMLINK+="mapper/%E{DM_NAME}"' > "$dmrule"
if err=$(TARGET_DIR="$tmp" sh "$POST" "$tmp" 2>&1); then
    fail "post-build.sh passed a rule that still makes a link in /dev/mapper"
elif [[ $err == *"10-dm.rules still makes a link in /dev/mapper"* ]]; then
    pass "post-build.sh fails when a /dev/mapper link remains"
else
    fail "post-build.sh failed for another reason: $err"
fi

# 5. Optional: a built rootfs has no rule that names systemd-run.
if [[ -n $target ]]; then
    hits=$(grep -rl systemd-run "$target"/usr/lib/udev/rules.d "$target"/etc/udev/rules.d 2>/dev/null)
    if [[ -n $hits ]]; then
        fail "built rootfs names systemd-run in: $hits"
    else
        pass "built rootfs has no udev rule that names systemd-run"
    fi
fi

# 6. Every config that builds lvm2 runs post-build.sh, or its image keeps the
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
    echo "PASS: no udev rule calls systemd-run or makes a link in /dev/mapper"
else
    echo "FAILED: $fails check(s)"
    exit 1
fi
