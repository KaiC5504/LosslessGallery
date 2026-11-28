#!/usr/bin/env python3
"""Draw the 1024 px app icon.

    uv run --with pillow python scripts/make_icon.py

The result is RGB on purpose: App Store validation rejects an icon with an alpha channel.
"""

from pathlib import Path

from PIL import Image, ImageDraw, ImageOps

SIZE = 1024
# Drawn at twice the size and scaled down, which is what smooths the edges.
SCALE = 2
OUT = (Path(__file__).resolve().parents[1]
       / "ios/Sources/App/Assets.xcassets/AppIcon.appiconset/icon-1024.png")


def main() -> None:
    big = SIZE * SCALE
    gradient = Image.linear_gradient("L").resize((big, big), Image.BILINEAR)
    canvas = ImageOps.colorize(gradient, black="#17284a", white="#0a6b7d")
    draw = ImageDraw.Draw(canvas)

    frame = (int(big * 0.2), int(big * 0.2), int(big * 0.8), int(big * 0.8))
    draw.rounded_rectangle(frame, radius=int(big * 0.09), outline="white", width=int(big * 0.035))

    cx, cy = big // 2, big // 2
    half_height = int(big * 0.14)
    left, right = cx - int(big * 0.09), cx + int(big * 0.14)
    draw.polygon([(left, cy - half_height), (left, cy + half_height), (right, cy)], fill="white")

    OUT.parent.mkdir(parents=True, exist_ok=True)
    canvas.resize((SIZE, SIZE), Image.LANCZOS).convert("RGB").save(OUT, optimize=True)


if __name__ == "__main__":
    main()
