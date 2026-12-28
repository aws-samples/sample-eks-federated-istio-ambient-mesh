"""Real logos via the terminal's graphics protocol (Sixel or Kitty), when it has one.

textual-image must probe the terminal before Textual starts, so import this
module at the top of the app. FEDMESH_ICONS=off forces the text badges,
FEDMESH_ICONS=on forces images (half-cell blocks if the terminal has no protocol).
"""
from __future__ import annotations

import os
from pathlib import Path

ASSETS = Path(__file__).resolve().parent / "assets"
MODE = os.environ.get("FEDMESH_ICONS", "auto").lower()
GRAPHICS = False
_Image = None

if MODE != "off":
    try:
        from textual_image.renderable import Image as _Renderable
        from textual_image.renderable.sixel import Image as _Sixel
        from textual_image.renderable.tgp import Image as _TGP
        from textual_image.widget import Image as _Image  # type: ignore[assignment]

        GRAPHICS = MODE == "on" or _Renderable in (_Sixel, _TGP)
    except ImportError:  # textual-image not installed: keep the text badges
        GRAPHICS = False


def logo(name: str, **kw):
    """An image widget for tui/assets/<name>.png, or None when images are off."""
    path = ASSETS / f"{name}.png"
    if not GRAPHICS or _Image is None or not path.exists():
        return None
    return _Image(str(path), **kw)
