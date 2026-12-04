#!/usr/bin/env python3
"""cafixed_cmp.py A B [A2]: compare two cafixed_test outputs (same prefix layout), pixel for pixel.

For each target (.bgra8, .rgba16f) prints identical / differing pixel counts, the largest per-channel difference and
where the differing pixels are (bounding box). With A2 (a second run of A's translator), also prints A vs A2, the
run-to-run noise floor that A vs B is judged against.
"""
import struct
import sys

W, H = 1024, 768


def load(prefix, ext):
    with open(prefix + ext, "rb") as f:
        return f.read()


def half(u):
    return struct.unpack("<e", struct.pack("<H", u))[0]


def cmp(a, b, ext):
    bpp = 4 if ext == ".bgra8" else 8
    diff_px = 0
    maxd = 0.0
    box = [W, H, -1, -1]
    for i in range(W * H):
        pa = a[i * bpp:(i + 1) * bpp]
        pb = b[i * bpp:(i + 1) * bpp]
        if pa == pb:
            continue
        diff_px += 1
        x, y = i % W, i // W
        box = [min(box[0], x), min(box[1], y), max(box[2], x), max(box[3], y)]
        if bpp == 4:
            d = max(abs(pa[c] - pb[c]) for c in range(4)) / 255.0
        else:
            ua = struct.unpack("<4H", pa)
            ub = struct.unpack("<4H", pb)
            d = max(abs(half(ua[c]) - half(ub[c])) for c in range(4))
        maxd = max(maxd, d)
    where = "" if diff_px == 0 else f", in x {box[0]}-{box[2]} y {box[1]}-{box[3]}"
    return f"{ext}: {W * H - diff_px} identical, {diff_px} differ, max channel diff {maxd:.4f}{where}"


def main():
    a, b = sys.argv[1], sys.argv[2]
    for ext in (".bgra8", ".rgba16f"):
        print("A vs B ", cmp(load(a, ext), load(b, ext), ext))
        if len(sys.argv) > 3:
            print("A vs A2", cmp(load(a, ext), load(sys.argv[3], ext), ext))


if __name__ == "__main__":
    main()
