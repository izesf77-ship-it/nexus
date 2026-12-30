"""Validate the default palette in real Android tool screenshots.

Run with Python 3 and Pillow against extracted nexus-tools-layouts captures.
The separate design fixture uses the default theme, light for steps 0–9 and
dark with an increased font for steps 10–19. No real account data is used.
"""
from pathlib import Path
import sys
from PIL import Image

SCENES = ("folders", "journal", "queue", "selection", "notes", "reminder",
          "scheduled", "speech", "translation", "storage")
LIGHT = ((241, 244, 249), (255, 255, 255))
DARK = ((12, 19, 31), (19, 30, 46))


def check(frame, expected, other):
    if frame.size != (1080, 2160):
        return "unexpected fixture dimensions"
    # Exclude the Android system bars and the fixture's navigation button.
    region = frame.crop((0, 260, 1080, 1980)).convert("RGB")
    pixels = region.width * region.height
    counts = dict((rgb, n) for n, rgb in region.getcolors(pixels))
    background, card = (counts.get(rgb, 0) / pixels for rgb in expected)
    wrong = sum(counts.get(rgb, 0) for rgb in other) / pixels
    # Require both surfaces. A correct background alone missed the storage bug.
    if background < .05 or card < .025 or wrong > .06:
        return f"background {background:.1%}, card {card:.1%}, opposite palette {wrong:.1%}"
    return None


def main(directory):
    errors = []
    for index in range(20):
        dark = index >= 10
        with Image.open(directory / f"page-{index}.png") as frame:
            error = check(frame, DARK if dark else LIGHT, LIGHT if dark else DARK)
        if error:
            errors.append(f"{index} {SCENES[index % 10]}: {error}")
    if errors:
        raise SystemExit("\n".join(errors))
    print("PASS: 10 screens × 2 palettes, background and card colours")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
