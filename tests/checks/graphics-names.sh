#!/bin/bash
# getGraphics() keeps a vendor name that holds a comma whole
# (FOGProject/fogproject#3539).
set -u

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
command -v jq >/dev/null || { echo "SKIP: jq is not installed"; exit 0; }
eval "$(sed -n '/^getGraphics() {$/,/^}$/p' "$root/Buildroot/board/FOG/FOS/rootfs_overlay/usr/share/fog/lib/funcs.sh")"

fail=0
lshw() { echo "$cards"; }
check() {
    getGraphics
    if [[ $inventory_graphics_vendor == "$2" && $inventory_graphics_product == "$3" ]]; then
        echo "ok   $1"
    else
        echo "FAIL $1: got [$inventory_graphics_vendor] [$inventory_graphics_product]"
        fail=1
    fi
}

cards='[{"vendor":"Red Hat, Inc.","product":"Virtio 1.0 GPU"}]'
check 'one card, a comma in the vendor' 'Red Hat, Inc.' 'Virtio 1.0 GPU'
cards='[{"vendor":"NVIDIA Corporation","product":"TU117M"},{"vendor":"Advanced Micro Devices, Inc. [AMD/ATI]","product":"Cezanne"}]'
check 'two cards stay in step' 'NVIDIA Corporation,Advanced Micro Devices, Inc. [AMD/ATI]' 'TU117M,Cezanne'
cards='[{"vendor":"Intel Corporation","product":"HD Graphics 630"}]'
check 'no comma' 'Intel Corporation' 'HD Graphics 630'
cards='[{"product":"no vendor"}]'
check 'a card with no vendor is left out' '' ''

exit $fail
