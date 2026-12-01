#!/usr/bin/env python3
"""make-icns: write a Mac icon file (.icns) from the fleet's PNG logos, on any machine.

  make-icns.py <folder with <size>x<size>/apps/acf.png> <out.icns>

An .icns is a list of pictures, each under a four-letter name that says its size. The PNGs go in
as they are. A size whose PNG is missing, or is not the size its folder says, is left out; with
none at all the program fails.
"""
import os
import struct
import sys

PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
# name in the .icns -> pixels (the @2x names hold the next size up)
KINDS = (("icp4", 16), ("icp5", 32), ("icp6", 64), ("ic07", 128), ("ic08", 256), ("ic09", 512),
         ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512))
MAX_PNG = 8 * 1024 * 1024


def read_png(path, size):
    """The PNG's bytes when it is a PNG of size x size pixels, else None."""
    try:
        with open(path, "rb") as f:
            data = f.read(MAX_PNG + 1)
    except OSError:
        return None
    if len(data) > MAX_PNG or data[:8] != PNG_MAGIC or data[12:16] != b"IHDR":
        return None
    return data if struct.unpack(">II", data[16:24]) == (size, size) else None


def main(argv):
    if len(argv) != 3:
        sys.stderr.write(__doc__.split("\n\n")[1] + "\n")
        return 2
    root, out = argv[1], argv[2]
    body = b""
    for name, size in KINDS:
        png = read_png(os.path.join(root, f"{size}x{size}", "apps", "acf.png"), size)
        if png:
            body += name.encode("ascii") + struct.pack(">I", len(png) + 8) + png
    if not body:
        sys.stderr.write(f"make-icns: no usable acf.png under {root}\n")
        return 1
    with open(out, "wb") as f:
        f.write(b"icns" + struct.pack(">I", len(body) + 8) + body)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
