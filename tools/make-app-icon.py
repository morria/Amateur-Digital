#!/usr/bin/env python3
"""Render the app icon and every size in AppIcon.appiconset.

    python3 tools/make-app-icon.py [LABEL]

The glyph is a speech bubble carrying a PSK-style wave whose phase flips
between coloured symbols: digital modes as a conversation.
Requires Pillow. The label font is the system SF Rounded (macOS).
"""
import json
import math
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

LABEL = sys.argv[1] if len(sys.argv) > 1 else "DIGI"

ROOT = Path(__file__).resolve().parent.parent
ICONSET = ROOT / "AmateurDigital/AmateurDigital/Resources/Assets.xcassets/AppIcon.appiconset"
WEBSITE_ICON = ROOT / "website/app-icon.png"

SS = 4                      # supersampling factor
S = 1024 * SS

BG_TOP, BG_BOTTOM = (43, 52, 69), (31, 37, 49)
TEAL, CREAM, YELLOW, CORAL = (125, 181, 172), (241, 234, 219), (227, 199, 107), (217, 132, 106)
SHADOW = (20, 24, 33)


def px(v):
    return int(round(v * SS))


def background():
    img = Image.new("RGB", (S, S))
    d = ImageDraw.Draw(img)
    for y in range(S):
        t = y / (S - 1)
        d.line([(0, y), (S, y)], fill=tuple(round(a + (b - a) * t) for a, b in zip(BG_TOP, BG_BOTTOM)))
    return img


def bubble_mask():
    """Outlined speech bubble with a tail at lower left."""
    x0, y0, x1, y1, r, w = 192, 150, 832, 560, 120, 34
    m = Image.new("L", (S, S), 0)
    d = ImageDraw.Draw(m)
    d.rounded_rectangle([px(x0), px(y0), px(x1), px(y1)], radius=px(r), fill=255)
    d.polygon([(px(300), px(y1 - 40)), (px(272), px(y1 + 84)), (px(430), px(y1 - 40))], fill=255)
    d.rounded_rectangle([px(x0 + w), px(y0 + w), px(x1 - w), px(y1 - w)], radius=px(r - w), fill=0)
    d.polygon([(px(322), px(y1 - 60)), (px(310), px(y1 + 28)), (px(388), px(y1 - 60))], fill=0)
    return m


def wave(d):
    """Three symbols of a carrier; the phase reverses at each boundary."""
    left, right, mid, amp, stroke, gap = 272, 752, 355, 78, 32, 66
    span = (right - left - 2 * gap) / 3
    for i, colour in enumerate((CORAL, CREAM, YELLOW)):
        sx = left + i * (span + gap)
        sign = -1 if i % 2 == 0 else 1
        pts = []
        for k in range(121):
            t = k / 120
            pts.append((px(sx + t * span), px(mid + sign * amp * math.sin(2 * math.pi * t))))
        d.line(pts, fill=colour, width=px(stroke), joint="curve")
        rad = px(stroke) / 2
        for cx, cy in (pts[0], pts[-1]):
            d.ellipse([cx - rad, cy - rad, cx + rad, cy + rad], fill=colour)


def label(img):
    font = ImageFont.truetype("/System/Library/Fonts/SFNSRounded.ttf", px(210))
    try:
        font.set_variation_by_axes([900])
    except Exception:
        pass
    d = ImageDraw.Draw(img)
    # Shrink long labels to keep side margins.
    size = 210
    while d.textlength(LABEL, font=font) > px(800) and size > 80:
        size -= 6
        font = ImageFont.truetype("/System/Library/Fonts/SFNSRounded.ttf", px(size))
        font.set_variation_by_axes([900])
    xy = (S // 2, px(872))
    shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(shadow).text((xy[0], xy[1] + px(10)), LABEL, font=font, fill=SHADOW + (255,), anchor="ms")
    shadow = shadow.filter(ImageFilter.GaussianBlur(px(5)))
    img.paste(shadow, (0, 0), shadow)
    d.text(xy, LABEL, font=font, fill=CREAM, anchor="ms")


def main():
    img = background()
    img.paste(Image.new("RGB", (S, S), TEAL), (0, 0), bubble_mask())
    wave(ImageDraw.Draw(img))
    label(img)
    master = img.resize((1024, 1024), Image.LANCZOS)

    for entry in json.loads((ICONSET / "Contents.json").read_text())["images"]:
        side = round(float(entry["size"].split("x")[0]) * int(entry["scale"][0]))
        master.resize((side, side), Image.LANCZOS).save(ICONSET / entry["filename"])
    master.save(WEBSITE_ICON)
    print(f"Wrote icon set with label {LABEL!r}")


if __name__ == "__main__":
    main()
