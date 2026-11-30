#!/usr/bin/env python3
"""Rebuild the NotchHermes icon with Apple-correct geometry.

macOS app icons are NOT full-bleed: the artwork sits in an 824x824 rounded rect
(corner radius ~185px) centered on the 1024x1024 canvas with ~100px margins.
The current icon is full-bleed with ~69px corners — the "wrong rounded corners"
the user reported. Re-compose the existing artwork at 824x824 centered, masked
with the proper radius, then regenerate iconset + icns.
"""
import subprocess

from PIL import Image, ImageDraw

SRC = "/Users/simonjouanique/Developer/NotchHermes/icon_1024.png"
OUT = "/Users/simonjouanique/Developer/NotchHermes/icon_1024_fixed.png"
ICONSET = "/Users/simonjouanique/Developer/NotchHermes/AppIcon.iconset"
ICNS = "/Users/simonjouanique/Developer/NotchHermes/AppIcon.icns"

CANVAS = 1024
ART = 824
MARGIN = (CANVAS - ART) // 2          # 100
RADIUS = 186                          # Apple macOS icon template corner radius

src = Image.open(SRC).convert("RGBA")
art = src.resize((ART, ART), Image.LANCZOS)

canvas = Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 0))
canvas.paste(art, (MARGIN, MARGIN))

# Rounded-rect mask with Apple's corner radius
mask = Image.new("L", (CANVAS, CANVAS), 0)
d = ImageDraw.Draw(mask)
d.rounded_rectangle([MARGIN, MARGIN, MARGIN + ART - 1, MARGIN + ART - 1],
                    radius=RADIUS, fill=255)
canvas.putalpha(Image.composite(canvas.split()[3], Image.new("L", (CANVAS, CANVAS), 0), mask))
canvas.save(OUT)
print(f"wrote {OUT}")

# Rebuild the iconset + icns
sizes = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
subprocess.run(["rm", "-rf", ICONSET], check=True)
subprocess.run(["mkdir", ICONSET], check=True)
for size, scale in sizes:
    px = size * scale
    name = f"icon_{size}x{size}@{scale}x.png" if scale > 1 else f"icon_{size}x{size}.png"
    canvas.resize((px, px), Image.LANCZOS).save(f"{ICONSET}/{name}")
subprocess.run(["iconutil", "-c", "icns", ICONSET, "-o", ICNS], check=True)
print(f"wrote {ICNS}")
