#!/bin/bash
#
# The Lenovo Ice Lake entry of the kernel patch (fogproject#4564).
#
#   tests/checks/lenovo-iil-ec-patch.sh
#
# Lenovo laptops with "IIL" in the product version have a wrong ECDT. Without
# this entry, the kernel disables IRQ 9, and a V14-IIL finds no network with
# some USB adapters. The entry is lost without a word when a new version of
# patch/kernel/linux.patch drops it. When the pinned kernel has the mainline
# commit 464349a58944, remove the entry and this file.

PATCH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../patch/kernel/linux.patch"
[[ -f $PATCH ]] || { echo "ERROR: $PATCH not found" >&2; exit 2; }

want='+		.callback = ec_honor_dsdt_gpe,
+		.matches = {
+			DMI_MATCH(DMI_SYS_VENDOR, "LENOVO"),
+			DMI_MATCH(DMI_PRODUCT_VERSION, "IIL"),
+		},'
hunk="$(sed -n '\#^+++ b/drivers/acpi/ec\.c$#,/^--- /p' "$PATCH")"
if [[ $hunk == *"$want"* ]]; then
    echo "ok    the EC driver uses the GPE of the DSDT on a Lenovo Ice Lake laptop"
    exit 0
fi
echo "FAIL  the EC driver uses the GPE of the DSDT on a Lenovo Ice Lake laptop"
exit 1
