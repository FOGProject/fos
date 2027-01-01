#!/bin/bash
#
# Assertion harness for CONFIG_EXTRA_FIRMWARE in configs/kernel*.config:
#
#   tests/checks/builtin-firmware-config.sh
#
# FOS has no firmware files at run time, so a file that is not built into the
# kernel is missing. The three kernels have the same drivers that need a file,
# and each config has its own list. The Realtek USB files were added to the x64
# list only (fogproject#4583). So the three lists must be the same.
#
# The second part names the files of cards that do not start without them, or
# that had none before (fos#397).

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIGS="$HERE/../../configs"

list() { # list <arch>: the firmware of one kernel, one per line
    sed -n 's/^CONFIG_EXTRA_FIRMWARE="\(.*\)"$/\1/p' "$CONFIGS/kernel$1.config" \
        | tr ' ' '\n' | sort -u
}

needed="
rtl_nic/rtl8153a-2.fw
rtl_nic/rtl8168fp-3.fw rtl_nic/rtl8125bp-2.fw rtl_nic/rtl8125d-1.fw
rtl_nic/rtl8125d-2.fw rtl_nic/rtl8126a-2.fw rtl_nic/rtl8126a-3.fw
bnx2x/bnx2x-e1-7.13.15.0.fw bnx2x/bnx2x-e1h-7.13.15.0.fw bnx2x/bnx2x-e2-7.13.15.0.fw
bnx2/bnx2-mips-06-6.2.3.fw bnx2/bnx2-mips-09-6.2.1b.fw
bnx2/bnx2-rv2p-06-6.0.15.fw bnx2/bnx2-rv2p-09-6.0.17.fw bnx2/bnx2-rv2p-09ax-6.0.17.fw
qed/qed_init_values_zipped-8.59.1.0.bin
ctfw-3.2.5.1.bin ct2fw-3.2.5.1.bin
cxgb3/t3fw-7.12.0.bin cxgb3/t3b_psram-1.1.0.bin cxgb3/t3c_psram-1.1.0.bin
cxgb3/ael2005_opt_edc.bin cxgb3/ael2005_twx_edc.bin cxgb3/ael2020_twx_edc.bin
3com/typhoon.bin
adaptec/starfire_rx.bin adaptec/starfire_tx.bin
e100/d102e_ucode.bin
tehuti/bdx.bin
slicoss/gbdownload.sys slicoss/gbrcvucode.sys
slicoss/oasisdownload.sys slicoss/oasisrcvucode.sys
kaweth/new_code.bin kaweth/new_code_fix.bin
kaweth/trigger_code.bin kaweth/trigger_code_fix.bin
airoha/EthMD32.dm.bin airoha/EthMD32.DSP.bin
advansys/mcode.bin advansys/3550.bin advansys/38C0800.bin advansys/38C1600.bin
qlogic/1040.bin qlogic/1280.bin qlogic/12160.bin
"

fails=0
all="$(list x64; list x86; list arm64; printf '%s\n' $needed)"
all="$(sort -u <<<"$all")"
for arch in x64 x86 arm64; do
    missing="$(comm -23 <(echo "$all") <(list "$arch"))"
    [[ -z $missing ]] && continue
    echo "FAIL kernel$arch.config does not have:" $missing
    fails=$((fails + 1))
done

if [[ $fails -ne 0 ]]; then
    echo "FAILED: $fails problem(s)"
    exit 1
fi
echo "PASS: the three kernels have the same firmware files, with each file that a card needs"
