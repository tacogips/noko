#!/usr/bin/env python3
"""Render the desktop stage icon into an explicitly chosen, new ICNS file."""

import argparse
import binascii
import hashlib
import struct
import zlib

# Each modern ICNS representation is a distinct tag, including tagged Retina
# variants that have the same pixel dimensions as other representations.
SIZES = (
    (b"icp4", 16), (b"icp5", 32), (b"ic07", 128), (b"ic08", 256),
    (b"ic09", 512), (b"ic10", 1024), (b"ic11", 32), (b"ic12", 64),
    (b"ic13", 256), (b"ic14", 512),
)

# Original pixel-grid artwork. Use a repeated RGBA sample, so all
# representations retain the same angular N and preserve transparent corners.
ARTWORK = (
    "................",
    "...bbbbbbbbbb...",
    "..bbbbbbbbbbbb..",
    ".bbbbbbbbbbbbbb.",
    ".bbbwwbbbbwwbbb.",
    ".bbbwwwbbbwwbbb.",
    ".bbbwwwwbbwwbbb.",
    ".bbbwwbwwbwwbbb.",
    ".bbbwwbbwwwwbbb.",
    ".bbbwwbbbwwwbbb.",
    ".bbbwwbbbbwwbbb.",
    ".bbbbbbbbbbbbbb.",
    ".bbbbbbbbbbbbbb.",
    "..bbbbbbbbbbbb..",
    "...bbbbbbbbbb...",
    "................",
)
COLORS = {
    ".": b"\0\0\0\0",
    "b": bytes((34, 62, 115, 255)),
    "w": bytes((241, 247, 252, 255)),
}


def png_chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", binascii.crc32(kind + data))


def png(size):
    scale = size // len(ARTWORK)
    rows = []
    for line in ARTWORK:
        row = b"\0" + b"".join(COLORS[point] * scale for point in line)
        rows.append(row * scale)
    # Fixed compression parameters and filtering make generation reproducible
    # with the same recorded zlib version.
    compressed = zlib.compress(b"".join(rows), level=9)
    return (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
        + png_chunk(b"IDAT", compressed)
        + png_chunk(b"IEND", b"")
    )


def make_icon():
    entries = []
    for tag, size in SIZES:
        raster = png(size)
        entries.append(tag + struct.pack(">I", len(raster) + 8) + raster)
    body = b"".join(entries)
    return b"icns" + struct.pack(">I", len(body) + 8) + body


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=argparse.FileType("xb"))
    args = parser.parse_args()
    data = make_icon()
    with args.output as output:
        output.write(data)
    print(f"{hashlib.sha256(data).hexdigest()}  zlib={zlib.ZLIB_RUNTIME_VERSION}")


if __name__ == "__main__":
    main()
