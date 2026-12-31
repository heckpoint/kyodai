#!/usr/bin/env python3
"""Generates Windows multi-resolution kyodai_icon.ico from kyodai_icon.svg.

Requires rsvg-convert (librsvg) and Pillow. Renders directly from SVG so the
result stays sharp at every shell size (16px Explorer list up to 256px large).
Re-run after changing kyodai_icon.svg:
    python3 tools/build_icons.py
"""
from pathlib import Path
import subprocess
import tempfile

from PIL import Image

REPO_ROOT = Path(__file__).resolve().parent.parent
SVG_SOURCE = REPO_ROOT / "kyodai_icon.svg"
ICO_DEST = REPO_ROOT / "kyodai_icon.ico"
ICO_SIZES = [(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)]


def render_png(svg_path: Path, size: int, dest: Path) -> None:
    subprocess.run(
        [
            "rsvg-convert",
            "-w",
            str(size),
            "-h",
            str(size),
            "-o",
            str(dest),
            str(svg_path),
        ],
        check=True,
    )


def main() -> None:
    if not SVG_SOURCE.is_file():
        raise SystemExit(f"Missing source SVG: {SVG_SOURCE}")

    with tempfile.TemporaryDirectory(prefix="kyodai-icon-") as tmp:
        tmp_path = Path(tmp)
        # Render each target size from vector directly, then let Pillow pack
        # them as native-resolution frames in one .ico container.
        largest = max(s[0] for s in ICO_SIZES)
        base_png = tmp_path / "base.png"
        render_png(SVG_SOURCE, largest, base_png)
        base = Image.open(base_png).convert("RGBA")

        # Pillow's ICO writer resizes base internally when given `sizes`.
        base.save(ICO_DEST, format="ICO", sizes=ICO_SIZES)

    with Image.open(ICO_DEST) as check:
        embedded = sorted(check.info.get("sizes", []))
    expected = sorted(ICO_SIZES)
    if embedded != expected:
        raise SystemExit(f"Unexpected .ico sizes: {embedded} (expected {expected})")
    print(f"Wrote {ICO_DEST.name} ({ICO_DEST.stat().st_size} bytes, sizes: {[s[0] for s in embedded]})")


if __name__ == "__main__":
    main()
