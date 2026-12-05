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
