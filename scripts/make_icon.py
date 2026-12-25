"""Draws Support/AppIcon.icns. Needs Pillow. Run it only after changing the design."""

import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

SCALE = 2  # Drawn larger, then reduced for smooth edges.
SIZE = 1024 * SCALE


def box(center, radius):
    return tuple(value * SCALE for value in (center - radius, center - radius, center + radius, center + radius))


def line(draw, points, width, color):
    points = [(x * SCALE, y * SCALE) for x, y in points]
    draw.line(points, fill=color, width=width * SCALE)
    for x, y in points:  # Round ends
        r = width * SCALE / 2
        draw.ellipse((x - r, y - r, x + r, y + r), fill=color)


# macOS expects a rounded square with a margin.
shape = Image.new("L", (SIZE, SIZE))
ImageDraw.Draw(shape).rounded_rectangle(box(512, 412), radius=186 * SCALE, fill=255)
top, bottom = (72, 157, 245), (24, 88, 178)
background = Image.new("RGB", (1, SIZE))
for y in range(SIZE):
    background.putpixel((0, y), tuple(round(a + (b - a) * y / SIZE) for a, b in zip(top, bottom)))
background = background.resize((SIZE, SIZE))

icon = Image.new("RGBA", (SIZE, SIZE))
shadow = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
shadow.paste((0, 0, 0, 80), (0, 10 * SCALE), shape)
icon.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(12 * SCALE)))
icon.paste(background, mask=shape)

draw = ImageDraw.Draw(icon)
draw.ellipse(box(512, 290), fill="#ffffff")
draw.pieslice(box(512, 236), start=-90, end=30, fill="#f47230")
line(draw, [(512, 512), (512, 300)], 40, "#173b66")
line(draw, [(512, 512), (650, 592)], 40, "#173b66")

output = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).parents[1] / "Support/AppIcon.icns"
icon.resize((1024, 1024), Image.LANCZOS).save(output)
