#!/usr/bin/env python3
"""List the frames of a zstd file, one line each:

    offset frame_len content_size checksum_flag

Usage: zstd-frames.py <file>        (run by tests/checks/fogzchunk.sh)

Why this exists: `zstd -lv` prints only totals, and the fogzchunk check needs
the content size and the checksum flag of every frame. The walk follows
RFC 8878 section 3.1.1: frame header, then blocks up to the one marked last,
then the 4-byte checksum when the header says there is one. It decodes
nothing, so it is fast on a 64 MiB file.

content_size is -1 when the header does not carry one. A skippable frame
(magic 0x184D2A50 to 0x184D2A5F) is printed with content_size 0 and
checksum_flag 0, and skipped. Exit status 1 and one stderr line on malformed
input (bad magic, truncated frame, reserved block type).
"""
import struct
import sys

ZSTD_MAGIC = 0xFD2FB528
SKIP_MAGIC_BASE = 0x184D2A50


def fail(msg):
    sys.stderr.write("zstd-frames: %s\n" % msg)
    sys.exit(1)


def need(data, pos, n, what):
    if pos + n > len(data):
        fail("truncated %s at offset %d" % (what, pos))


def walk(data):
    pos = 0
    while pos < len(data):
        start = pos
        need(data, pos, 4, "magic")
        magic = struct.unpack_from("<I", data, pos)[0]
        pos += 4

        if (magic & 0xFFFFFFF0) == SKIP_MAGIC_BASE:
            need(data, pos, 4, "skippable frame size")
            size = struct.unpack_from("<I", data, pos)[0]
            pos += 4
            need(data, pos, size, "skippable frame data")
            pos += size
            print(start, pos - start, 0, 0)
            continue
        if magic != ZSTD_MAGIC:
            fail("bad magic 0x%08x at offset %d" % (magic, start))

        # Frame header descriptor: bits 7-6 FCS flag, 5 single segment,
        # 3 reserved (must be 0), 2 checksum, 1-0 dictionary id flag.
        need(data, pos, 1, "frame header descriptor")
        fhd = data[pos]
        pos += 1
        fcs_flag = fhd >> 6
        single = (fhd >> 5) & 1
        if (fhd >> 3) & 1:
            fail("reserved bit set in frame header at offset %d" % start)
        checksum = (fhd >> 2) & 1
        did_flag = fhd & 3

        if not single:
            need(data, pos, 1, "window descriptor")
            pos += 1

        did_size = (0, 1, 2, 4)[did_flag]
        need(data, pos, did_size, "dictionary id")
        pos += did_size

        if fcs_flag == 0:
            fcs_size = 1 if single else 0
        else:
            fcs_size = (0, 2, 4, 8)[fcs_flag]
        need(data, pos, fcs_size, "frame content size")
        if fcs_size == 0:
            content = -1
        else:
            content = int.from_bytes(data[pos:pos + fcs_size], "little")
            if fcs_size == 2:
                content += 256  # two-byte field is stored minus 256
        pos += fcs_size

        # Blocks: 3-byte header, bit 0 last, bits 1-2 type, bits 3-23 size.
        while True:
            need(data, pos, 3, "block header")
            bh = data[pos] | (data[pos + 1] << 8) | (data[pos + 2] << 16)
            pos += 3
            last = bh & 1
            btype = (bh >> 1) & 3
            bsize = bh >> 3
            if btype == 3:
                fail("reserved block type at offset %d" % (pos - 3))
            body = 1 if btype == 1 else bsize  # RLE stores one byte
            need(data, pos, body, "block data")
            pos += body
            if last:
                break

        if checksum:
            need(data, pos, 4, "content checksum")
            pos += 4
        print(start, pos - start, content, checksum)


def main():
    if len(sys.argv) != 2:
        fail("usage: zstd-frames.py <file>")
    try:
        with open(sys.argv[1], "rb") as f:
            data = f.read()
    except OSError as e:
        fail(str(e))
    walk(data)


main()
