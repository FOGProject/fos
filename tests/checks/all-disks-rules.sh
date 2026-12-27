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
# The one hard rule is checked apart from the model: FOS writes to no disk, unless
#   - Host Primary Disk names it, or
#   - it has the size of its disk of the image to the byte, or
#   - the computer has no more internal disks than the image has disks,
# and never to a USB disk next to an internal one, unless it is named.
#
# The seed is fixed, so each run has the same layouts. Sizes are small numbers, and
# the need of a disk is a double: all-disks-image.sh checks the real one.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY="${OVERLAY:-$HERE/../../Buildroot/board/FOG/FOS/rootfs_overlay}"
[[ -f $OVERLAY/usr/share/fog/lib/funcs.sh ]] || { echo "ERROR: cannot find funcs.sh under $OVERLAY" >&2; exit 2; }
command -v python3 >/dev/null || { echo "FAIL: python3 is not installed"; exit 1; }
SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
sed "s#/usr/share/fog/lib#$OVERLAY/usr/share/fog/lib#g" "$OVERLAY/usr/share/fog/lib/funcs.sh" > "$SANDBOX/funcs.sh"

# A layout is a line: sizes of the image, needs, disks of the computer as
# name:size:removable, and Host Primary Disk. "-" is a size that is not known.
cat > "$SANDBOX/model.py" <<'PY'
import random, sys

def layouts(seed, number):
    r = random.Random(seed)
    for _ in range(number):
        sizes = [r.choice((100, 200, 300, 400)) for _ in range(r.randint(1, 3))]
        needs = [r.choice((s, s, s * 9 // 10, s // 2)) for s in sizes]
        if r.random() < .1:
            sizes[r.randrange(len(sizes))] = '-'
        disks = ['/dev/t%d:%d:%d' % (i, r.choice((100, 200, 300, 400)), r.random() < .2)
                 for i in range(1, r.randint(1, 5) + 1)]
        names = []
        if r.random() < .5:
            names = [r.choice(['/dev/t%d' % r.randint(1, 5), '/dev/t%d' % r.randint(1, 5), '/dev/old', '300'])
                     for _ in range(r.randint(1, 4))]
        print('|'.join((' '.join(map(str, sizes)), ' '.join(map(str, needs)), ' '.join(disks), ','.join(names))))

def model(sizes, needs, disks, names):
    """The disks for disk 1, 2 and so on of the image, or None for a stop."""
    internal = [d for d in disks if not d[2]]
    listed = internal + [d for d in disks if d[2]]
    found = []
    for name in names:
        hit = [d for d in listed if d not in found and name in (d[0], str(d[1]))]
        found.append(hit[0] if hit else None)
    if names and not any(found):
        return None
    named = [d for d in found if d]
    if len(names) <= len(sizes) and found[:len(named)] != named:
        return None
    target = named[:len(sizes)]
    left = list(range(len(target), len(sizes)))
    free = [d for d in (internal or listed) if d not in target]
    if None in found and left and free:
        return None
    of = lambda size: [d for d in free if d[1] == size]
    if all(len(of(sizes[i])) == len([k for k in left if sizes[k] == sizes[i]]) for i in left):
        for i in left:
            target.append([d for d in of(sizes[i]) if d not in target][0])
    elif len(free) <= len(left):
        target += free
    else:
        return None
    if not target or any(d[1] != sizes[i] and d[1] < needs[i] for i, d in enumerate(target)):
        return None
    return target

def judge(lines, results):
    bad = stops = 0
    for line, result in zip(lines, results):
        sizes, needs, disks, names = line.split('|')
        sizes = [s if s == '-' else int(s) for s in sizes.split()]
        disks = [(n, int(s), rm == '1') for n, s, rm in (d.split(':') for d in disks.split())]
        names = [n for n in names.split(',') if n]
        want = model(sizes, list(map(int, needs.split())), disks, names)
        want = 'GO ' + ' '.join(d[0] for d in want) if want else 'STOP'
        why = [] if result == want else ['the model says: ' + want]
        stops += result == 'STOP'
        internal = [d for d in disks if not d[2]]
        for i, name in enumerate(result.split()[1:]):
            d = [d for d in disks if d[0] == name][0]
            if name in names or str(d[1]) in names:
                continue
            if d[2] and internal:
                why.append('hard rule: a USB disk ' + name)
            if d[1] != sizes[i] and len(internal or disks) > len(sizes):
                why.append('hard rule: nothing chose ' + name)
        if why:
            bad += 1
            print('FAIL: image | needs | computer | names: %s\n      FOS: %s; %s' % (line, result, '; '.join(why)))
    if len(results) != len(lines) or not 0 < stops < len(lines):
        bad += 1
        print('FAIL: %d results for %d layouts, %d stops' % (len(results), len(lines), stops))
    print('%d layouts, %d stops, %d failed' % (len(lines), stops, bad))
    return bad

if sys.argv[1] == 'make':
    layouts(int(sys.argv[2]), int(sys.argv[3]))
else:
    sys.exit(judge(*(open(f).read().splitlines() for f in sys.argv[2:4])) > 0)
PY
python3 "$SANDBOX/model.py" make "${SEED:-1}" "${LAYOUTS:-300}" > "$SANDBOX/layouts" || exit 2

(
    . "$SANDBOX/funcs.sh"
    lsblk() {
        local d
        case $* in
            *KNAME,SIZE*) for d in $COMPUTER; do echo "${d%%:*} 1G"; done ;;
            *TRAN,RM*) [[ " $COMPUTER " == *" ${*: -1}:"+([0-9])":1 "* ]] && echo 'TRAN="usb" RM="0"' || echo 'TRAN="sata" RM="0"' ;;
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
python3 "$SANDBOX/model.py" judge "$SANDBOX/layouts" "$SANDBOX/results"
