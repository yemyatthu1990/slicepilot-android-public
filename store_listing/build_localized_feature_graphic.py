#!/usr/bin/env python3
"""Localized Play feature graphics: feature_graphic.png with its tagline and chips redrawn per locale.

    uv run --with pillow python3 store_listing/build_localized_feature_graphic.py
Writes store_listing/feature_graphic_localized/<play-locale>.png (1024x500, opaque RGB). en-US keeps the original.
"""
import pathlib

from PIL import Image, ImageDraw, ImageFont

HERE = pathlib.Path(__file__).resolve().parent
OUT = HERE / "feature_graphic_localized"
FONTS = ["/usr/share/fonts/truetype/ubuntu/UbuntuSans[wdth,wght].ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"]
FONT = next(f for f in FONTS if pathlib.Path(f).exists())
LEFT, RIGHT, TOP, BOTTOM = 70, 580, 264, 370  # the English tagline + chips live inside this box
TEXT_END = 555
COPY = {
    "de-DE": ("3D-Slicer & Customizer für Android", ["Mehrfarbdruck (AMS)", "MakerWorld-Customizer", "Cloud & LAN"]),
    "fr-FR": ("Slicer 3D et personnalisation sur Android", ["AMS multicolore", "Modèles MakerWorld", "Cloud et LAN"]),
    "es-ES": ("Laminador 3D y personalización en Android", ["AMS multicolor", "Modelos MakerWorld", "Nube y LAN"]),
    "it-IT": ("Slicer 3D e personalizzazione su Android", ["AMS multicolore", "Modelli MakerWorld", "Cloud e LAN"]),
    "ru-RU": ("3D-слайсер и настройка моделей", ["Цветная печать AMS", "Модели MakerWorld", "Облако и LAN"]),
}


def smooth(px, x, y, r=8):
    """Average of the row around x, so single noisy pixels do not become vertical streaks."""
    return [sum(px[i, y][c] for i in range(x - r, x + r + 1)) / (2 * r + 1) for c in range(3)]


def font(size, weight):
    f = ImageFont.truetype(FONT, size)
    try:
        f.set_variation_by_axes([weight, 100] if f.get_variation_axes()[0]["name"] in (b"Weight", "Weight") else [100, weight])
    except OSError:
        pass
    return f


def fit(d, texts, size, weight, width, extra=0):
    while size > 10:
        f = font(size, weight)
        if sum(d.textlength(t, font=f) for t in texts) + extra <= width:
            return f
        size -= 0.5
    raise SystemExit(f"does not fit: {texts}")


OUT.mkdir(exist_ok=True)
for loc, (tagline, chips) in COPY.items():
    im = Image.open(HERE / "feature_graphic.png").convert("RGB")
    px = im.load()
    top, bottom = ([smooth(px, x, y) for x in range(LEFT, RIGHT)] for y in (TOP, BOTTOM))
    for x in range(LEFT, RIGHT):  # erase: blend the clean rows just above and below, feathered into the glow at right
        keep = max(0.0, (x - TEXT_END) / (RIGHT - TEXT_END))
        for y in range(TOP, BOTTOM):
            t = (y - TOP) / (BOTTOM - TOP)
            new = [p + (q - p) * t for p, q in zip(top[x - LEFT], bottom[x - LEFT])]
            px[x, y] = tuple(round(n + (o - n) * keep) for n, o in zip(new, px[x, y]))
    d = ImageDraw.Draw(im)
    d.text((78, 293), tagline, font=fit(d, [tagline], 30, 400, 474), fill=(240, 230, 212), anchor="lm")
    pad, gap = 13, 9
    f = fit(d, chips, 17, 500, 476, extra=2 * pad * len(chips) + gap * (len(chips) - 1))
    x = 78
    for c in chips:
        w = d.textlength(c, font=f) + 2 * pad
        chip = Image.new("L", (round(w) * 4, 120))  # drawn at 4x, then scaled: PIL outlines are not antialiased
        fill = chip.copy()
        ImageDraw.Draw(chip).rounded_rectangle((0, 0, chip.width - 1, 119), 60, fill=255)
        ImageDraw.Draw(fill).rounded_rectangle((5, 5, chip.width - 6, 114), 55, fill=255)
        for mask, colour in ((chip, (116, 112, 100)), (fill, (26, 29, 34))):
            im.paste(colour, (round(x), 332), mask.resize((round(w), 30), Image.LANCZOS))
        d.text((x + w / 2, 347), c, font=f, fill=(236, 230, 218), anchor="mm")
        x += w + gap
    im.save(OUT / f"{loc}.png", optimize=True)
    print(loc, im.size)
