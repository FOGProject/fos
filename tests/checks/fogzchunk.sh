#!/bin/bash
#
# Assertion harness for fogzchunk, the capture-side compressor that writes one
# zstd frame per content-defined chunk (fogproject#2331 phase B):
#
#   tests/checks/fogzchunk.sh
#
# Why this exists. FOS used to compress image formats 5 and 6 with
# `zstdmt --rsyncable`. fogzchunk cuts the stream at content-defined points and
# writes each chunk as its own frame, so one changed block changes one or two
# frames and the rest of the file stays byte-identical between two captures.
# This check compiles the real fogzchunk.c with the host cc and asserts:
#   - the output decodes to the input (empty, 1 byte, one repeated byte, 32 MiB),
#     and level -0 (which FOG sends) works
#   - empty input is exactly one frame, and `zstd -dc` of it exits 0
#   - `zstd -t` passes; every frame has a checksum and a content size; no frame
#     is over 512 KiB; none but the last is under 32 KiB
#   - -T 1, 4, 8, the default -T, and a ragged pipe at -T 7 write the same
#     bytes, so the output depends neither on threads nor on read() sizes
#   - one byte inserted in the middle leaves at least 95% of the frames identical
#   - a closed stdout, an unreadable stdin and level 22 without --ultra fail
#
# Needs cc, zstd, python3 and zstd.h (libzstd-dev) on the host. A missing one is a
# FAILURE, not a skip: a skip would let CI pass without testing anything.
#
# Parallel-safe: every file lives in one mktemp -d folder; no fixed path, no
# port, no stdin.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/../.."
SRC="$REPO/Buildroot/package/fog/src/fogzchunk.c"
FRAMES="$REPO/tests/lib/zstd-frames.py"

fails=0
checked=0
pass() { checked=$((checked + 1)); echo "  ok   $1"; }
fail() { checked=$((checked + 1)); fails=$((fails + 1)); echo "FAIL $1"; }
# check <description> <command...>: passes when the command exits 0
check() {
    local d="$1"
    shift
    if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi
}

for tool in cc zstd python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "FAIL: $tool is not installed (the check needs cc, zstd, python3 and libzstd-dev)"
        exit 1
    fi
done
[[ -f $SRC ]] || { echo "FAIL: $SRC does not exist"; exit 1; }

W=$(mktemp -d) || { echo "FAIL: mktemp -d"; exit 1; }
trap 'rm -rf "$W"' EXIT

if ! printf '#include <zstd.h>\nint main(void){return 0;}\n' | cc -x c -o "$W/hdr" - -lzstd >"$W/hdr.log" 2>&1; then
    echo "FAIL: zstd.h or libzstd is missing (install libzstd-dev); compiler said:"
    sed 's/^/    /' "$W/hdr.log"
    exit 1
fi
if ! cc -std=c99 -O2 -Wall -Wextra -o "$W/fogzchunk" "$SRC" -lzstd -lpthread 2>"$W/cc.log"; then
    echo "FAIL: fogzchunk.c does not compile:"
    sed 's/^/    /' "$W/cc.log"
    exit 1
fi
Z="$W/fogzchunk"

# --- inputs, from a fixed seed ------------------------------------------------
: >"$W/empty"
printf 'A' >"$W/one"
python3 - "$W/same" "$W/mixed" "$W/mixed-ins" <<'PY'
import random
import sys

same, mixed, mixed_ins = sys.argv[1:4]
open(same, "wb").write(b"\x5a" * (600 * 1024))

# 32 MiB: repeated text runs, runs of one byte and random runs, in a fixed order.
# (/tmp can be RAM and checks run in parallel, so the input stays modest.)
rng = random.Random(20261211)
words = [bytes(rng.choices(b"abcdefghijklmnopqrstuvwxyz", k=rng.randint(3, 9))) for _ in range(400)]
out = bytearray()
target = 32 * 1024 * 1024
while len(out) < target:
    kind = rng.random()
    if kind < 0.45:
        seg = bytearray()
        want = rng.randint(2 * 1024, 96 * 1024)
        while len(seg) < want:
            seg += rng.choice(words) + b" "
        out += seg
    elif kind < 0.6:
        out += bytes([rng.randrange(256)]) * rng.randint(512, 64 * 1024)
    else:
        out += rng.randbytes(rng.randint(512, 48 * 1024))
del out[target:]
open(mixed, "wb").write(out)
mid = len(out) // 2
open(mixed_ins, "wb").write(bytes(out[:mid]) + b"\x00" + bytes(out[mid:]))
PY
if [[ ! -s $W/mixed || ! -s $W/mixed-ins ]]; then
    echo "FAIL: could not make the test inputs"
    exit 1
fi

# --- round trip ---------------------------------------------------------------
for n in empty one same mixed; do
    if "$Z" -T 4 -19 <"$W/$n" >"$W/$n.zst" 2>"$W/$n.err" && zstd -dc "$W/$n.zst" 2>/dev/null | cmp -s - "$W/$n"; then
        pass "round trip at -19: $n"
    else
        fail "round trip at -19: $n"
    fi
done

# --- empty input: exactly one frame -------------------------------------------
python3 "$FRAMES" "$W/empty.zst" >"$W/empty.frames" 2>&1
if [[ $(wc -l <"$W/empty.frames") -eq 1 ]] && awk '{ exit !($3 == 0) }' "$W/empty.frames"; then
    pass "empty input gives exactly one empty frame"
else
    fail "empty input gives exactly one empty frame ($(tr '\n' ';' <"$W/empty.frames"))"
fi
check "zstd -dc of the empty output exits 0" zstd -dc "$W/empty.zst"

# --- frame limits -------------------------------------------------------------
for n in one same mixed; do
    check "zstd -t passes: $n" zstd -t "$W/$n.zst"
    if ! python3 "$FRAMES" "$W/$n.zst" >"$W/$n.frames" 2>"$W/$n.frames.err"; then
        fail "frame walk: $n ($(cat "$W/$n.frames.err"))"
        continue
    fi
    if awk '$4 != 1 || $3 < 0 { bad = 1 } END { exit bad }' "$W/$n.frames"; then
        pass "every frame has a checksum and a content size: $n"
    else
        fail "every frame has a checksum and a content size: $n"
    fi
    if awk '{ if ($3 > 524288) bad = 1; if (NR > 1 && prev < 32768) bad = 1; prev = $3 } END { exit bad }' "$W/$n.frames"; then
        pass "no frame over 512 KiB, none but the last under 32 KiB: $n"
    else
        fail "no frame over 512 KiB, none but the last under 32 KiB: $n"
    fi
done
rm -f "$W/mixed.zst"
# the 32 MiB input must really be cut into many chunks, or the limits prove nothing
frames_n=$(wc -l <"$W/mixed.frames")
if [[ $frames_n -gt 100 ]]; then
    pass "32 MiB input is cut into $frames_n frames"
else
    fail "32 MiB input is cut into many frames (got $frames_n)"
fi

# --- level 0: FOG sends PIGZ_COMP=-0, which zstd maps to its default level ------
if "$Z" -T 4 -0 <"$W/mixed" 2>"$W/l0.err" | zstd -dc 2>/dev/null | cmp -s - "$W/mixed"; then
    pass "round trip at -0: mixed"
else
    fail "round trip at -0: mixed ($(cat "$W/l0.err"))"
fi
# 600 KiB of one byte: the maximum (512 KiB) must cut it, so two frames
if [[ $(wc -l <"$W/same.frames") -eq 2 ]]; then
    pass "600 KiB of one byte is two frames (cut at the 512 KiB maximum)"
else
    fail "600 KiB of one byte is two frames (got $(wc -l <"$W/same.frames"))"
fi

# --- -T determinism -----------------------------------------------------------
#
# Level 9 here, not 19: -T 1 at level 19 is the slow leg and the thread count
# does not change what a level does. The -19 round trip above already ran at -T 4.
"$Z" -T 1 -9 <"$W/mixed" >"$W/mixed.T1" 2>/dev/null
for t in 4 8; do
    "$Z" -T "$t" -9 <"$W/mixed" >"$W/mixed.T$t" 2>/dev/null
    if cmp -s "$W/mixed.T1" "$W/mixed.T$t"; then
        pass "-T $t gives the same bytes as -T 1"
    else
        fail "-T $t gives the same bytes as -T 1"
    fi
    rm -f "$W/mixed.T$t"
done
# the default (-T 0, one worker per CPU) is the case FOS runs
"$Z" -9 <"$W/mixed" >"$W/mixed.T0" 2>/dev/null
if cmp -s "$W/mixed.T1" "$W/mixed.T0"; then
    pass "the default -T gives the same bytes as -T 1"
else
    fail "the default -T gives the same bytes as -T 1"
fi
rm -f "$W/mixed.T0"

# --- the output does not depend on how read() slices the input ----------------
# A pipe fed in ragged writes (1 to 4096 bytes, fixed seed) gives about 16,000
# read() calls of every size. A chunk that ends at a read boundary changes the
# bytes at once. A hash reset at a read boundary heals after 17 bytes, so it
# moves a cut only when a cut point falls in those bytes; this many boundaries
# make that certain. -T 7 also differs from the -T 1 reference.
python3 -c '
import random, sys
rng = random.Random(7)
data = open(sys.argv[1], "rb").read()
out = sys.stdout.buffer
pos = 0
while pos < len(data):
    n = rng.randint(1, 4096)
    out.write(data[pos:pos + n])
    out.flush()
    pos += n
' "$W/mixed" | "$Z" -T 7 -9 >"$W/mixed.rag" 2>/dev/null
if cmp -s "$W/mixed.T1" "$W/mixed.rag"; then
    pass "ragged pipe writes at -T 7 give the same bytes as the file at -T 1"
else
    fail "ragged pipe writes at -T 7 give the same bytes as the file at -T 1"
fi
rm -f "$W/mixed.rag"

# --- one inserted byte leaves most frames alone -------------------------------
"$Z" -T 4 -9 <"$W/mixed-ins" >"$W/mixed-ins.zst" 2>/dev/null
python3 "$FRAMES" "$W/mixed-ins.zst" >"$W/mixed-ins.frames" 2>/dev/null
python3 "$FRAMES" "$W/mixed.T1" >"$W/mixed.T1.frames" 2>/dev/null
reuse=$(python3 - "$W/mixed.T1" "$W/mixed.T1.frames" "$W/mixed-ins.zst" "$W/mixed-ins.frames" <<'PY'
import hashlib
import sys

def hashes(zst, frames):
    data = open(zst, "rb").read()
    out = []
    for line in open(frames):
        off, ln = (int(x) for x in line.split()[:2])
        out.append(hashlib.sha256(data[off:off + ln]).hexdigest())
    return out

a = set(hashes(sys.argv[1], sys.argv[2]))
b = hashes(sys.argv[3], sys.argv[4])
same = sum(1 for h in b if h in a)
print("%d %d" % (same, len(b)))
PY
)
rm -f "$W/mixed-ins.zst" "$W/mixed.T1"
read -r same_n total_n <<<"$reuse"
if [[ -n $total_n && $total_n -gt 0 && $((same_n * 100)) -ge $((total_n * 95)) ]]; then
    pass "one inserted byte leaves $same_n of $total_n frames identical (>= 95%)"
else
    fail "one inserted byte leaves at least 95% of the frames identical (got ${same_n:-?} of ${total_n:-?})"
fi

# --- error exits --------------------------------------------------------------
# A closed pipe: head -c 1 exits after one byte, so fogzchunk's later writes get
# EPIPE. stderr goes to a file, not through the pipe.
"$Z" -T 4 -1 <"$W/mixed" 2>"$W/epipe.err" | head -c 1 >/dev/null
rc=${PIPESTATUS[0]}
if [[ $rc -ne 0 && -s $W/epipe.err ]]; then
    pass "a write to a closed pipe exits non-zero with a message (exit $rc)"
else
    fail "a write to a closed pipe exits non-zero with a message (exit $rc)"
fi
"$Z" -1 <"$W/mixed" >&- 2>"$W/closed.err"
rc=$?
if [[ $rc -ne 0 ]]; then pass "closed stdout exits non-zero (exit $rc)"; else fail "closed stdout exits non-zero"; fi
"$Z" -1 </ >/dev/null 2>"$W/dir.err"
rc=$?
if [[ $rc -ne 0 && -s $W/dir.err ]]; then
    pass "unreadable stdin (a directory) exits non-zero with a message (exit $rc)"
else
    fail "unreadable stdin (a directory) exits non-zero with a message (exit $rc)"
fi
"$Z" -22 <"$W/one" >/dev/null 2>"$W/ultra.err"
rc=$?
if [[ $rc -ne 0 && -s $W/ultra.err ]]; then
    pass "level 22 without --ultra exits non-zero with a message (exit $rc)"
else
    fail "level 22 without --ultra exits non-zero with a message (exit $rc)"
fi
if "$Z" --ultra -22 <"$W/one" 2>/dev/null | zstd -dc 2>/dev/null | cmp -s - "$W/one"; then
    pass "level 22 with --ultra round-trips"
else
    fail "level 22 with --ultra round-trips"
fi

echo
if [[ $fails -eq 0 ]]; then
    echo "PASS: $checked assertions"
    exit 0
fi
echo "FAILED: $fails of $checked assertions"
exit 1
