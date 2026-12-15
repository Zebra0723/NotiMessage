#!/usr/bin/env python3
"""Draws Crew's app icon: a green squircle with a white speech bubble whose
tail points right, in the style of the macOS 26 Messages icon (mirrored).

Usage: python3 scripts/make-icon.py [out_dir]
Writes every size the asset catalog needs (16 to 1024) into
mac/Crew/Assets.xcassets/AppIcon.appiconset by default. Needs Pillow and numpy.
"""
import math
import os
import sys

import numpy as np
from PIL import Image, ImageChops, ImageDraw, ImageFilter

SS = 4                  # supersampling factor
N = 1024 * SS           # working canvas
U = N / 1024            # one 1024-grid unit in working pixels

# macOS icon grid: the shape is 824 wide, centred on the 1024 canvas.
SHAPE = 824 * U
CX = CY = N / 2

GREEN_TOP = np.array([88, 242, 112], dtype=np.float64)
GREEN_BOTTOM = np.array([30, 186, 60], dtype=np.float64)
BUBBLE_TOP = np.array([255, 255, 255], dtype=np.float64)
BUBBLE_BOTTOM = np.array([212, 246, 219], dtype=np.float64)


def squircle_mask(size, corner=0.30, p=2.4):
    """A rounded square whose corners are quarter superellipses, which gives
    the smooth (continuous) corners of macOS app icons."""
    yy, xx = np.mgrid[0:N, 0:N].astype(np.float64)
    a = size / 2
    c = corner * size
    dx = np.abs(xx + 0.5 - CX)
    dy = np.abs(yy + 0.5 - CY)
    inside = (dx <= a) & (dy <= a)
    ex = np.clip(dx - (a - c), 0, None) / c
    ey = np.clip(dy - (a - c), 0, None) / c
    inside &= ex ** p + ey ** p <= 1.0
    return Image.fromarray((inside * 255).astype(np.uint8), "L")


def vertical_gradient(top, bottom, y0, y1):
    t = np.clip((np.arange(N, dtype=np.float64) - y0) / (y1 - y0), 0, 1)
    t = t * t * (3 - 2 * t) * 0.35 + t * 0.65  # gentle ease
    rows = top[None, :] * (1 - t[:, None]) + bottom[None, :] * t[:, None]
    img = np.repeat(rows[:, None, :], N, axis=1)
    return Image.fromarray(img.astype(np.uint8), "RGB")


def bezier(p0, p1, p2, p3, steps=64):
    pts = []
    for i in range(steps + 1):
        t = i / steps
        mt = 1 - t
        x = mt**3 * p0[0] + 3 * mt * mt * t * p1[0] + 3 * mt * t * t * p2[0] + t**3 * p3[0]
        y = mt**3 * p0[1] + 3 * mt * mt * t * p1[1] + 3 * mt * t * t * p2[1] + t**3 * p3[1]
        pts.append((x, y))
    return pts


def bubble_mask():
    """An oval speech bubble with a curled tail at the bottom right."""
    bx, by = CX, 482 * U          # bubble centre
    rx, ry = 312 * U, 242 * U     # radii
    m = Image.new("L", (N, N), 0)
    d = ImageDraw.Draw(m)
    d.ellipse([bx - rx, by - ry, bx + rx, by + ry], fill=255)

    def on_oval(deg):
        r = math.radians(deg)
        return (bx + rx * math.cos(r), by + ry * math.sin(r))

    start = on_oval(15)   # where the tail leaves the oval (right side)
    end = on_oval(62)     # where it rejoins (bottom)
    tip = (bx + 0.92 * rx, by + 1.03 * ry)
    # Outer edge: carries on smoothly from the oval's side, then flicks out to a point.
    outer = bezier(start, (start[0] - 0.078 * rx, start[1] + 0.29 * ry),
                   (tip[0] - 0.07 * rx, tip[1] - 0.10 * ry), tip)
    # Inner edge: back from the point in a concave curve to the bottom of the oval.
    inner = bezier(tip, (tip[0] - 0.10 * rx, tip[1]),
                   (end[0] + 0.16 * rx, end[1] + 0.05 * ry), end)
    d.polygon(outer + inner[1:] + [(bx, by)], fill=255)
    return m


def main():
    out_dir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
        os.path.dirname(__file__), "..", "mac", "Crew", "Assets.xcassets", "AppIcon.appiconset")

    top = CY - SHAPE / 2
    shape = squircle_mask(SHAPE)

    # Background: green, a little brighter at the top.
    bg = vertical_gradient(GREEN_TOP, GREEN_BOTTOM, top, top + SHAPE)

    # Soft glow near the top, like light through glass.
    glow = Image.new("L", (N, N), 0)
    ImageDraw.Draw(glow).ellipse([CX - 420 * U, top - 260 * U, CX + 420 * U, top + 300 * U], fill=45)
    glow = glow.filter(ImageFilter.GaussianBlur(120 * U))
    bg = Image.composite(Image.new("RGB", (N, N), (255, 255, 255)), bg, glow)

    # The bubble's shadow, then the bubble.
    bubble = bubble_mask()
    shadow = bubble.filter(ImageFilter.GaussianBlur(22 * U))
    shadow = ImageChops.offset(shadow, 0, int(16 * U)).point(lambda v: int(v * 0.30))
    bg = Image.composite(Image.new("RGB", (N, N), (10, 110, 35)), bg, shadow)

    bb = bubble.getbbox()
    fill = vertical_gradient(BUBBLE_TOP, BUBBLE_BOTTOM, bb[1] + 40 * U, bb[3])
    bg = Image.composite(fill, bg, bubble)

    # A thin bright rim inside the bubble's top edge.
    inner = bubble.filter(ImageFilter.GaussianBlur(6 * U)).point(lambda v: 255 if v > 250 else 0)
    rim = ImageChops.subtract(bubble, inner)
    rim_fade = vertical_gradient(np.array([255.0] * 3), np.array([0.0] * 3), bb[1], bb[1] + 200 * U).convert("L")
    rim = ImageChops.multiply(rim, rim_fade).point(lambda v: int(v * 0.6))
    bg = Image.composite(Image.new("RGB", (N, N), (255, 255, 255)), bg, rim)

    # Glass edge on the squircle: lighter at the top, fading out.
    edge_in = shape.filter(ImageFilter.GaussianBlur(2.5 * U)).point(lambda v: 255 if v > 250 else 0)
    edge = ImageChops.subtract(shape, edge_in)
    edge_fade = vertical_gradient(np.array([255.0] * 3), np.array([0.0] * 3), top, top + SHAPE * 0.55).convert("L")
    edge = ImageChops.multiply(edge, edge_fade).point(lambda v: int(v * 0.45))
    bg = Image.composite(Image.new("RGB", (N, N), (255, 255, 255)), bg, edge)

    icon = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    icon.paste(bg, (0, 0), shape)

    # Drop shadow under the whole icon, as macOS draws for app icons.
    drop = shape.filter(ImageFilter.GaussianBlur(14 * U))
    drop = ImageChops.offset(drop, 0, int(10 * U)).point(lambda v: int(v * 0.30))
    base = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    base.putalpha(drop)
    final = Image.alpha_composite(base, icon)

    big = final.resize((1024, 1024), Image.LANCZOS)
    sizes = {
        "icon_16x16.png": 16, "icon_16x16@2x.png": 32,
        "icon_32x32.png": 32, "icon_32x32@2x.png": 64,
        "icon_128x128.png": 128, "icon_128x128@2x.png": 256,
        "icon_256x256.png": 256, "icon_256x256@2x.png": 512,
        "icon_512x512.png": 512, "icon_512x512@2x.png": 1024,
    }
    os.makedirs(out_dir, exist_ok=True)
    for name, px in sizes.items():
        img = big if px == 1024 else big.resize((px, px), Image.LANCZOS)
        img.save(os.path.join(out_dir, name), optimize=True)
    print("wrote", len(sizes), "icons to", os.path.normpath(out_dir))


if __name__ == "__main__":
    main()
