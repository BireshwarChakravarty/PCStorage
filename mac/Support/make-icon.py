#!/usr/bin/env python3
"""Draws the PC Storage app icon and writes AppIcon.icns (and a preview PNG).

    python3 make-icon.py            # writes AppIcon.icns and AppIcon.png next to this file

Needs Pillow. The .icns is committed, so building the app does not need this script.
The artwork follows Apple's macOS icon grid: an 824x824 rounded body centred on a
1024x1024 canvas, with a soft drop shadow.
"""
import io
import os
import struct

from PIL import Image, ImageChops, ImageDraw, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
S = 4                      # supersampling factor
N = 1024 * S               # canvas size while drawing


def px(v):
    return int(round(v * S))


def lerp(a, b, t):
    return tuple(int(round(a[i] + (b[i] - a[i]) * t)) for i in range(len(a)))


def vertical_gradient(size, top, bottom):
    w, h = size
    grad = Image.new("RGBA", (1, h))
    for y in range(h):
        grad.putpixel((0, y), lerp(top, bottom, y / max(1, h - 1)))
    return grad.resize((w, h))


def rounded_mask(size, box, radius):
    m = Image.new("L", size, 0)
    ImageDraw.Draw(m).rounded_rectangle(box, radius=radius, fill=255)
    return m


def paste_gradient(canvas, box, radius, top, bottom):
    grad = vertical_gradient(canvas.size, top, bottom)
    canvas.paste(grad, (0, 0), rounded_mask(canvas.size, box, radius))


def draw_icon():
    img = Image.new("RGBA", (N, N), (0, 0, 0, 0))

    # Body: macOS grid (100..924), corner radius ~185.
    body = (px(100), px(100), px(924), px(924))
    radius = px(185)

    # Drop shadow under the body.
    shadow = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle(
        (body[0], body[1] + px(12), body[2], body[3] + px(12)), radius=radius, fill=(0, 0, 0, 110))
    shadow = shadow.filter(ImageFilter.GaussianBlur(px(18)))
    img = Image.alpha_composite(img, shadow)

    # Background: deep blue to teal.
    paste_gradient(img, body, radius, (34, 64, 160, 255), (18, 150, 190, 255))

    # Soft highlight fading out towards the middle of the body.
    hl = Image.new("RGBA", (N, N), (255, 255, 255, 0))
    alpha = Image.new("L", (1, N))
    for y in range(N):
        t = (y - body[1]) / (N * 0.5)
        alpha.putpixel((0, y), int(46 * max(0.0, 1.0 - t) ** 2) if y >= body[1] else 0)
    hl.putalpha(ImageChops.multiply(alpha.resize((N, N)), rounded_mask((N, N), body, radius)))
    img = Image.alpha_composite(img, hl)

    # Three stacked drives.
    left, right = 232, 792
    tops = [258, 432, 606]
    height = 150
    for i, top in enumerate(tops):
        box = (px(left), px(top), px(right), px(top + height))
        r = px(34)

        # Shadow under each drive.
        sh = Image.new("RGBA", (N, N), (0, 0, 0, 0))
        ImageDraw.Draw(sh).rounded_rectangle(
            (box[0], box[1] + px(10), box[2], box[3] + px(10)), radius=r, fill=(6, 22, 60, 120))
        sh = sh.filter(ImageFilter.GaussianBlur(px(12)))
        img = Image.alpha_composite(img, sh)

        # Drive face: near-white with a slight vertical shade.
        face = Image.new("RGBA", (N, N), (0, 0, 0, 0))
        paste_gradient(face, box, r, (252, 253, 255, 255), (214, 224, 238, 255))
        img = Image.alpha_composite(img, face)

        d = ImageDraw.Draw(img)
        cy = top + height / 2
        # Status light: green for each drive.
        led_r = 17
        lx = right - 70
        glow = Image.new("RGBA", (N, N), (0, 0, 0, 0))
        ImageDraw.Draw(glow).ellipse(
            (px(lx - led_r * 2.2), px(cy - led_r * 2.2), px(lx + led_r * 2.2), px(cy + led_r * 2.2)),
            fill=(60, 220, 120, 90))
        glow = glow.filter(ImageFilter.GaussianBlur(px(10)))
        img = Image.alpha_composite(img, glow)
        d = ImageDraw.Draw(img)
        d.ellipse((px(lx - led_r), px(cy - led_r), px(lx + led_r), px(cy + led_r)), fill=(40, 200, 100, 255))
        d.ellipse((px(lx - led_r * 0.45), px(cy - led_r * 0.65), px(lx + led_r * 0.15), px(cy - led_r * 0.05)),
                  fill=(200, 255, 220, 200))

        # Vent slots on the left of the face.
        for k in range(4):
            x0 = left + 58 + k * 38
            d.rounded_rectangle((px(x0), px(cy - 36), px(x0 + 16), px(cy + 36)), radius=px(8),
                                fill=(150, 166, 192, 255))

        # Capacity bar, fuller on each lower drive.
        bar_l, bar_r = left + 230, right - 130
        d.rounded_rectangle((px(bar_l), px(cy - 12), px(bar_r), px(cy + 12)), radius=px(12),
                            fill=(196, 208, 226, 255))
        fill_to = bar_l + (bar_r - bar_l) * (0.35 + 0.2 * i)
        d.rounded_rectangle((px(bar_l), px(cy - 12), px(fill_to), px(cy + 12)), radius=px(12),
                            fill=(38, 110, 210, 255))

    return img.resize((1024, 1024), Image.LANCZOS)


def png_bytes(img, size):
    buf = io.BytesIO()
    img.resize((size, size), Image.LANCZOS).save(buf, format="PNG", optimize=True)
    return buf.getvalue()


def write_icns(img, path):
    # PNG-backed icon types understood by macOS 10.7+.
    types = [
        (b"icp4", 16), (b"icp5", 32), (b"icp6", 64),
        (b"ic07", 128), (b"ic08", 256), (b"ic09", 512), (b"ic10", 1024),
        (b"ic11", 32), (b"ic12", 64), (b"ic13", 256), (b"ic14", 512),
    ]
    chunks = b""
    for code, size in types:
        data = png_bytes(img, size)
        chunks += code + struct.pack(">I", len(data) + 8) + data
    with open(path, "wb") as f:
        f.write(b"icns" + struct.pack(">I", len(chunks) + 8) + chunks)


if __name__ == "__main__":
    icon = draw_icon()
    icon.save(os.path.join(HERE, "AppIcon.png"))
    write_icns(icon, os.path.join(HERE, "AppIcon.icns"))
    print("Wrote AppIcon.icns and AppIcon.png")
