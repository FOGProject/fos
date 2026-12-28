#!/bin/sh
#
# Buildroot post-build script for the FOS root filesystem (fogproject#2477).
#
# The lldpd package installs /etc/init.d/S60lldpd. The FOS inittab runs rcS, so
# that script would start lldpd at every boot, without -r, and lldpd would send
# LLDP frames from every host. FOS listens only during the Network Discovery
# task, and fog.netdiscovery starts lldpd itself with -r (receive only). So the
# init script is removed here. tests/checks/lldpd-no-boot.sh checks it.
#
# $1 is the target directory. Buildroot also sets $TARGET_DIR.
rm -f "$TARGET_DIR/etc/init.d/S60lldpd"

# fos#301: Buildroot's lvm2 installs udev rule 69-dm-lvm.rules. Its RUN line
# starts "lvm vgchange -aay" through /usr/bin/systemd-run. FOS has no systemd,
# so eudev logs "failed to execute '/usr/bin/systemd-run'" for every complete
# VG. FOS also must not autoactivate: funcs.sh runs vgchange -ay and -an
# itself during capture and deploy. So the RUN line is deleted. The IMPORT
# line (pvscan) stays. The build fails if the RUN line is absent but
# systemd-run is still named, so an lvm2 upgrade cannot bring it back.
# tests/checks/lvm-udev-no-systemd-run.sh checks it.
LVM_RULE="$TARGET_DIR/usr/lib/udev/rules.d/69-dm-lvm.rules"
if [ -f "$LVM_RULE" ]; then
    sed -i '/RUN+="[^"]*systemd-run/d' "$LVM_RULE"
    if grep -q 'systemd-run' "$LVM_RULE"; then
        echo "post-build.sh: $LVM_RULE still names systemd-run" >&2
        exit 1
    fi
fi

# fos#348: lvm2 in FOS is built without udev sync, so libdevmapper makes the
# device node /dev/mapper/<name> itself. Rule 10-dm.rules then asks for a link of
# the same name, and eudev logs "conflicting device node" for every volume. So
# that line is deleted. The other rules stay, and so do the disk/by-id links of
# 13-dm-disk.rules. The build fails if a link in mapper/ is still there, so an
# lvm2 upgrade cannot bring it back. tests/checks/lvm-udev-no-systemd-run.sh
# checks it.
DM_RULE="$TARGET_DIR/usr/lib/udev/rules.d/10-dm.rules"
if [ -f "$DM_RULE" ]; then
    sed -i '/SYMLINK+="mapper\/\$env{DM_NAME}"/d' "$DM_RULE"
    if grep -qF 'SYMLINK+="mapper/' "$DM_RULE"; then
        echo "post-build.sh: $DM_RULE still makes a link in /dev/mapper" >&2
        exit 1
    fi
fi
