#!/usr/bin/env python3
"""Draws the app icon (an original waveform design) as a 1024x1024 PNG.

Standard library only, so it runs on a bare build machine.
Usage: make_icon.py OUTPUT.png
"""
import math
import struct
import sys
import zlib

SIZE = 1024
MARGIN = 100          # Apple's icon grid leaves a transparent border
RADIUS = 185          # corner radius of the rounded square
TOP = (22, 58, 64)    # background gradient, top
BOTTOM = (8, 16, 22)  # background gradient, bottom
BAR = (64, 224, 128)  # waveform colour
BAR_DIM = (36, 132, 92)

# Bar heights as a fraction of the available height: a burst that swells and fades.
BARS = 19
HEIGHTS = [
    0.10 + 0.82 * abs(math.sin(i * 0.62 + 0.4)) * math.exp(-((i - 9) / 7.5) ** 2)
    for i in range(BARS)
]


def rounded_rect_distance(x, y, x0, y0, x1, y1, r):
    """Signed distance from (x, y) to a rounded rectangle; negative is inside."""
    cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
    hx, hy = (x1 - x0) / 2 - r, (y1 - y0) / 2 - r
    dx, dy = abs(x - cx) - hx, abs(y - cy) - hy
    outside = math.hypot(max(dx, 0.0), max(dy, 0.0))
    inside = min(max(dx, dy), 0.0)
    return outside + inside - r


def coverage(distance):
    """Anti-aliased coverage from a signed distance."""
    return min(1.0, max(0.0, 0.5 - distance))


def mix(a, b, t):
    return tuple(a[i] + (b[i] - a[i]) * t for i in range(3))


def render():
    lo, hi = MARGIN, SIZE - MARGIN
    inner = 150                      # padding between the square's edge and the bars
    left, right = lo + inner, hi - inner
    pitch = (right - left) / BARS
    bar_w = pitch * 0.56
    mid = SIZE / 2
    max_half = (hi - lo) / 2 - inner + 30

    rows = bytearray()
    for y in range(SIZE):
        rows.append(0)  # PNG filter type: none
        t = min(1.0, max(0.0, (y - lo) / (hi - lo)))
        base = mix(TOP, BOTTOM, t)
        for x in range(SIZE):
            px, py = x + 0.5, y + 0.5
            alpha = coverage(rounded_rect_distance(px, py, lo, lo, hi, hi, RADIUS))
            if alpha <= 0.0:
                rows += b"\x00\x00\x00\x00"
                continue
            colour = base
            # Faint centre line, like the zero line of a waveform display.
            if left <= px <= right and abs(py - mid) < 1.5:
                colour = mix(colour, BAR_DIM, 0.55)
            if left <= px < right:
                index = int((px - left) / pitch)
                bx = left + (index + 0.5) * pitch
                half = max_half * HEIGHTS[index]
                d = rounded_rect_distance(
                    px, py, bx - bar_w / 2, mid - half, bx + bar_w / 2, mid + half, bar_w / 2
                )
                c = coverage(d)
                if c > 0.0:
                    shade = mix(BAR, BAR_DIM, min(1.0, abs(py - mid) / max_half) * 0.6)
                    colour = mix(colour, shade, c)
            rows += bytes(
                (int(colour[0] + 0.5), int(colour[1] + 0.5), int(colour[2] + 0.5), int(alpha * 255 + 0.5))
            )
    return bytes(rows)


def chunk(kind, data):
    body = kind + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: make_icon.py OUTPUT.png")
    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 6, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(render(), 9))
    png += chunk(b"IEND", b"")
    with open(sys.argv[1], "wb") as handle:
        handle.write(png)


if __name__ == "__main__":
    main()
