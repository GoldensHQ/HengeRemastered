#!/usr/bin/env python3
"""Compose the xtool app icon from Henge's Icon Composer layers.

Icon Composer (macOS/Xcode) renders AppIcon.icon; the Linux build has no
actool, so this flattens the same two layers (l1 behind l0) onto the document's
linear gradient fill and writes a plain 1024x1024 RGBA PNG for ios/xtool.yml.

No third-party libraries: PNG is decoded/encoded with zlib + the filter rules
(RFC 2083). Run from the repository root:

    python3 tools/xtool/make_icon.py           # rewrite the PNG
    python3 tools/xtool/make_icon.py --check   # fail if it is stale (pixels)
"""
import json
import struct
import sys
import zlib
from pathlib import Path


def paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def read_png(path):
    data = path.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise SystemExit(f"{path}: not a PNG")
    pos, idat, ihdr = 8, [], None
    while pos < len(data):
        (length,) = struct.unpack(">I", data[pos:pos + 4])
        kind = data[pos + 4:pos + 8]
        body = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if kind == b"IHDR":
            ihdr = struct.unpack(">IIBBBBB", body)
        elif kind == b"IDAT":
            idat.append(body)
        elif kind == b"IEND":
            break
    w, h, depth, color, comp, filt, inter = ihdr
    if (depth, color, comp, filt, inter) != (8, 6, 0, 0, 0):
        raise SystemExit(f"{path}: expected 8-bit RGBA, non-interlaced")
    raw = zlib.decompress(b"".join(idat))
    stride = w * 4
    out = bytearray(h * stride)
    prev = bytearray(stride)
    p = 0
    for y in range(h):
        f = raw[p]
        p += 1
        line = bytearray(raw[p:p + stride])
        p += stride
        for i in range(stride):
            a = line[i - 4] if i >= 4 else 0
            b = prev[i]
            c = prev[i - 4] if i >= 4 else 0
            if f == 1:
                line[i] = (line[i] + a) & 255
            elif f == 2:
                line[i] = (line[i] + b) & 255
            elif f == 3:
                line[i] = (line[i] + ((a + b) >> 1)) & 255
            elif f == 4:
                line[i] = (line[i] + paeth(a, b, c)) & 255
            elif f != 0:
                raise SystemExit(f"{path}: bad filter {f}")
        out[y * stride:(y + 1) * stride] = line
        prev = line
    return w, h, out


def write_png(path, w, h, rgba):
    def chunk(kind, body):
        return (struct.pack(">I", len(body)) + kind + body
                + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF))

    stride = w * 4
    raw = b"".join(b"\x00" + rgba[y * stride:(y + 1) * stride] for y in range(h))
    path.write_bytes(
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(raw, 9))
        + chunk(b"IEND", b"")
    )


def main():
    root = Path(__file__).resolve().parents[2]
    icon = root / "ios/Henge/AppIcon.icon"
    doc = json.loads((icon / "icon.json").read_text())

    # The document's fill: a vertical linear gradient. Display P3 values are
    # close enough to sRGB for an icon PNG the Linux build ships as-is.
    stops = []
    for value in doc["fill"]["linear-gradient"]:
        value = value.removeprefix("display-p3:")
        r, g, b, _ = (float(x) for x in value.split(","))
        stops.append((r, g, b))
    (r0, g0, b0), (r1, g1, b1) = stops

    w, h, pixels = read_png(icon / "Assets/l1.png")
    if (w, h) != (1024, 1024):
        raise SystemExit("expected 1024x1024 layers")
    out = bytearray(w * h * 4)
    for y in range(h):
        t = y / (h - 1)
        r = r0 + (r1 - r0) * t
        g = g0 + (g1 - g0) * t
        b = b0 + (b1 - b0) * t
        row = y * w * 4
        for x in range(w):
            i = row + x * 4
            out[i], out[i + 1], out[i + 2], out[i + 3] = (
                int(r * 255 + 0.5), int(g * 255 + 0.5), int(b * 255 + 0.5), 255)

    # l1 is behind l0 (icon.json lists the front layer's group first).
    for name in ("l1.png", "l0.png"):
        _, _, layer = read_png(icon / "Assets" / name)
        for i in range(0, len(out), 4):
            a = layer[i + 3] / 255.0
            if a:
                for c in range(3):
                    out[i + c] = int(layer[i + c] * a + out[i + c] * (1.0 - a) + 0.5)

    target = root / "ios/xtool-build/AppIcon.png"
    if "--check" in sys.argv[1:]:
        # Compare pixels, not file bytes: zlib's output differs between
        # versions (Fedora's and Ubuntu's produce different sizes for the
        # same image), and the PNG's bytes are not what the app shows.
        if not target.is_file():
            raise SystemExit(f"{target.relative_to(root)}: missing; run tools/xtool/make_icon.py")
        cw, ch, current = read_png(target)
        if (cw, ch) != (w, h) or bytes(current) != bytes(out):
            raise SystemExit(f"{target.relative_to(root)}: stale; run tools/xtool/make_icon.py")
        print(f"{target.relative_to(root)}: up to date ({w}x{h})")
        return

    target.parent.mkdir(parents=True, exist_ok=True)
    write_png(target, w, h, out)
    print(f"wrote {target.relative_to(root)} ({w}x{h}, {target.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
