"""Regenerate tui/assets/*.png (square, transparent) from the logos in tui/assets/src.

Sources: AWS Architecture Icons (eks, cloudwatch, iam, elb), CNCF artwork
(istio, kubernetes, prometheus, envoy) and the Kiali project (kiali).
Needs rsvg-convert and Pillow: pip install -r tui/requirements-dev.txt
"""
import io
import pathlib
import subprocess

from PIL import Image

HERE = pathlib.Path(__file__).parent / "assets"
SIZE, PAD = 256, 16

for src in sorted((HERE / "src").iterdir()):
    if src.suffix == ".svg":
        png = subprocess.run(["rsvg-convert", "-h", str(SIZE * 2), str(src)], check=True, capture_output=True).stdout
        im = Image.open(io.BytesIO(png)).convert("RGBA")
    else:
        im = Image.open(src).convert("RGBA")
    im = im.crop(im.getbbox())  # drop built-in padding so every logo fills its box
    box = SIZE - 2 * PAD
    scale = box / max(im.width, im.height)
    im = im.resize((round(im.width * scale), round(im.height * scale)), Image.LANCZOS)
    out = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    out.paste(im, ((SIZE - im.width) // 2, (SIZE - im.height) // 2), im)
    out.save(HERE / f"{src.stem}.png", optimize=True)
    print(src.stem)
