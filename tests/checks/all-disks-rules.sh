#!/bin/bash
#
# Tries checkImageDisks() in funcs.sh, with the real getHardDisk(), on some hundred
# random layouts of an All Disks deploy, and compares each result with a second,
# independent model of the rules in ADR-0030.
#
#   tests/checks/all-disks-rules.sh   # exit non-zero on any difference
#   OVERLAY=<rootfs_overlay> tests/checks/all-disks-rules.sh   # another tree
#   SEED=<n> LAYOUTS=<n> tests/checks/all-disks-rules.sh       # other layouts
#
# Three hard rules are checked apart from the model:
#   1. FOS writes to no disk, unless Host Primary Disk names it, or it has the size of
#      its disk of the image to the byte, or the computer has no more internal disks
#      than the image has disks. And never to a USB disk next to an internal one,
#      unless it is named.
#   2. When a deploy worked with the choice that FOS had before ADR-0030, no disk is
#      written that was left alone then.
#   3. Such a deploy stops only when it wrote to a USB disk that nobody named.
#
# The seed is fixed, so each run has the same layouts. Seed 3 has layouts
# in which an earlier version of the code broke rules 2 and 3. Sizes are small numbers,
# and the need of a disk is a double: all-disks-image.sh checks the real one.
# A pull request tries 300 layouts. The nightly run sets a new SEED each night and
# LAYOUTS=3000. A failed run prints the two numbers that repeat it.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
[[ -f $OVERLAY/usr/share/fog/lib/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $OVERLAY" >&2; exit 2; }
command -v python3 >/dev/null || { echo "FAIL: python3 is not installed"; exit 1; }
SANDBOX="$(mktemp -d)" || exit 1
trap 'rm -rf "$SANDBOX"' EXIT
sed "s#/usr/share/fog/lib#$OVERLAY/usr/share/fog/lib#g" "$OVERLAY/usr/share/fog/lib/funcs.sh" > "$SANDBOX/funcs.sh"

# A layout is a line: sizes of the image ("-" is not known), needs, disks of the
# computer as name:size:removable, and Host Primary Disk. The serial number of
# /dev/t1 is sn-t1, and its WWN is 0xt1.
cat > "$SANDBOX/model.py" <<'PY'
import random, sys
from collections import namedtuple
Disk = namedtuple('Disk', 'name size usb')

def layouts(seed, number):
    r = random.Random(seed)
    for _ in range(number):
        sizes = [r.choice((100, 200, 300, 400)) for _ in range(r.randint(1, 3))]
        needs = [r.choice((s, s, s * 9 // 10, s // 2)) for s in sizes]
        if r.random() < .05:
            sizes = ['-'] * len(sizes)
        disks = ['t%d:%d:%d' % (i, r.choice((100, 200, 300, 400)), r.random() < .3)
                 for i in range(1, r.randint(1, 4) + 1)]
        if r.random() < .15:
            disks += ['mmcblk0:%d:0' % r.choice((100, 200, 300)), 'mmcblk0boot0:4:0']
        if r.random() < .15:
            disks.insert(0, 't5:0:1')
        names = []
        if r.random() < .5:
            names = [r.choice(('/dev/t%d', '/dev/t%d', 'SN-t%d', '0xt%d', '%d00')) % r.randint(1, 4)
                     for _ in range(r.randint(1, 4))]
        print('|'.join((' '.join(map(str, sizes)), ' '.join(map(str, needs)),
                        ' '.join('/dev/' + d for d in disks), ','.join(names))))

def called(disk, name):
    short = disk.name[5:]
    return name.lower() in (disk.name, 'sn-' + short, '0x' + short, str(disk.size))

def resolve(names, disks):
    """The named disks in order, and whether a name is for no disk."""
    named, missing = [], False
    for name in names:
        hits = [d for d in disks if called(d, name)]
        new = [d for d in hits if d not in named]
        named += new[:1]
        missing |= not hits
    return named, missing

def by_size(sizes, disks):
    """Each disk of the image has just one disk of its size, or None."""
    found = [[d for d in disks if d.size == s] for s in sizes]
    return [f[0] for f in found] if all(len(f) == 1 for f in found) and len(set(sizes)) == len(sizes) else None

def fits(target, sizes, needs):
    return all(d.size == s or d.size >= n for d, s, n in zip(target, sizes, needs))

def before(sizes, needs, disks, names):
    """The disks that FOS wrote before ADR-0030, or None when that deploy failed."""
    if names:
        named, _ = resolve(names, disks)
        target = named and named + [d for d in disks if d not in named]
    else:
        target = by_size(sizes, disks) or disks
    return target if target and len(target) <= len(sizes) and fits(target, sizes, needs) else None

def model(sizes, needs, disks, names):
    """The disks for disk 1, 2 and so on of the image, or None for a stop."""
    disks = [d for d in disks if 'boot' not in d.name]
    possible = [d for d in disks if not d.usb] or disks
    target, missing = resolve(names, disks)
    if names and not target or missing and len(set(possible + target)) > len(sizes):
        return None
    target = target[:len(sizes)]
    left = sizes[len(target):]
    free = [d for d in possible if d not in target]
    others = [d for d in disks if d not in target and d not in free]
    if sorted(d.size for d in free if d.size in left) == sorted(left, key=lambda s: (s == '-', s)):
        for s in left:
            target.append([d for d in free if d.size == s and d not in target][0])
    else:
        if len(free) > len(left):
            return None
        other = [s for d, s in zip(free, left) if d.size != s]
        if len(free) == len(left) and any(d.size in other for d in others):
            return None
        if len(free) < len(left) and other and not names and by_size(sizes, disks):
            return None
        target += free
    return target if target and fits(target, sizes, needs) else None

def judge(lines, results):
    bad = stops = worked = 0
    for line, result in zip(lines, results):
        sizes, needs, disks, names = line.split('|')
        sizes = [s if s == '-' else int(s) for s in sizes.split()]
        needs = list(map(int, needs.split()))
        disks = [Disk(n, int(s), rm == '1') for n, s, rm in (d.split(':') for d in disks.split())]
        # As getHardDisk lists them: no empty card reader, and the USB disks last
        disks = sorted((d for d in disks if d.size), key=lambda d: d.usb)
        names = [n for n in names.split(',') if n]
        want = model(sizes, needs, disks, names)
        want = 'GO ' + ' '.join(d.name for d in want) if want else 'STOP'
        why = [] if result == want else ['the model says: ' + want]
        written = [d for name in result.split()[1:] for d in disks if d.name == name]
        old = before(sizes, needs, disks, names)
        internal = [d for d in disks if not d.usb and 'boot' not in d.name]
        for d, size in zip(written, sizes):
            if any(called(d, n) for n in names):
                continue
            if d.usb and internal or d.size != size and len(internal or disks) > len(sizes):
                why.append('rule 1: nothing chose ' + d.name)
        if old:
            worked += 1
            why += ['rule 2: %s was left alone before' % d.name for d in written if d not in old]
            if not written and not any(d.usb and not any(called(d, n) for n in names) for d in old):
                why.append('rule 3: it worked before: ' + ' '.join(d.name for d in old))
        stops += not written
        if why:
            bad += 1
            print('FAIL: image | needs | computer | names: %s\n      FOS: %s; %s' % (line, result, '; '.join(why)))
    if len(results) != len(lines) or not 0 < stops < len(lines) or not worked:
        bad += 1
        print('FAIL: %d results for %d layouts' % (len(results), len(lines)))
    print('%d layouts, %d stops, %d worked before, %d failed' % (len(lines), stops, worked, bad))
    return bad

if sys.argv[1] == 'make':
    layouts(int(sys.argv[2]), int(sys.argv[3]))
else:
    sys.exit(judge(*(open(f).read().splitlines() for f in sys.argv[2:4])) > 0)
PY
SEED=${SEED:-3}
LAYOUTS=${LAYOUTS:-300}
python3 "$SANDBOX/model.py" make "$SEED" "$LAYOUTS" > "$SANDBOX/layouts" || exit 2

(
    . "$SANDBOX/funcs.sh"
    lsblk() {
        local d short="${*: -1}"
        short="${short#/dev/}"
        case $* in
            *KNAME,SIZE*) for d in $COMPUTER; do [[ $d == *:0:* ]] && echo "${d%%:*} 0B" || echo "${d%%:*} 1G"; done ;;
            *TRAN,RM*) [[ " $COMPUTER " == *" /dev/$short:"+([0-9])":1 "* ]] && echo 'TRAN="usb" RM="0"' || echo 'TRAN="sata" RM="0"' ;;
            *SERIAL,WWN*) echo "SERIAL=\"SN-$short\" WWN=\"0x$short\"" ;;
        esac
    }
    blockdev() {
        local d
        for d in $COMPUTER; do
            d="${d%:*}"
            [[ $d == "$2:"* ]] && echo "${d#*:}"
        done
    }
    blkid() { :; }
    imageDiskNeed() { set -- $1 $NEEDS; shift "$1"; echo "$1"; }
    checkImageDiskFiles() { :; }
    validateImageSectorSize() { :; }
    fewerDisksWarning() { :; }
    reportToServer() { :; }
    diskLabel() { echo "$1"; }
    handleError() { echo STOP >&3; exit 1; }
    type=down imgType=mpa img=Lab imagePath="$SANDBOX/image"
    while IFS='|' read -r sizes NEEDS COMPUTER fdrive; do
        rm -rf "$imagePath"
        mkdir "$imagePath"
        number=0
        for size in $sizes; do
            number=$((number + 1))
            touch "$imagePath/d${number}p1.img"
            [[ $size == - ]] || echo "$number:$size" > "$imagePath/d$number.size"
        done
        (getHardDisk; checkImageDisks; echo "GO $disks" >&3) >/dev/null 2>&1
    done < "$SANDBOX/layouts"
) 3> "$SANDBOX/results"
python3 "$SANDBOX/model.py" judge "$SANDBOX/layouts" "$SANDBOX/results" || {
    echo "FAIL: to repeat: SEED=$SEED LAYOUTS=$LAYOUTS tests/checks/all-disks-rules.sh"
    exit 1
}
