"""Check the light verified-chat fixture from codex/compare-screens (Pillow)."""
import argparse
import re
import xml.etree.ElementTree as ET
from pathlib import Path

from PIL import Image


def verify(directory, page):
    tree = ET.parse(directory / f"{page}.xml")
    image = Image.open(directory / f"{page}.png").convert("RGB")

    def box(label):
        for node in tree.iter("node"):
            if label in (node.get("text"), node.get("content-desc")):
                return tuple(map(int, re.findall(r"-?\d+", node.get("bounds"))))
        raise ValueError(f"{page}: missing {label}")

    back, phone, video, menu = buttons = [box(label) for label in
        ("Назад", "Аудиозвонок", "Видеозвонок", "Действия с чатом")]
    tick = box("Подтверждённый аккаунт")
    title = box("Александра Крылова")
    subtitle = box("сквозное шифрование")
    dp = (back[2] - back[0]) / 44
    if dp <= 0 or menu[2] > image.width:
        raise ValueError(f"{page}: header outside screen")
    for left, right in zip(buttons, buttons[1:]):
        if left[2] > right[0] or abs(sum(left[1::2]) - sum(right[1::2])) > 2:
            raise ValueError(f"{page}: overlapping or misaligned actions")
    if not (back[2] < title[0] < title[2] <= tick[0] < tick[2] <= phone[0]
            and title[3] <= subtitle[1] and subtitle[2] <= phone[0]):
        raise ValueError(f"{page}: title, badge or status collides with another element")
    if abs(sum(title[1::2]) - sum(tick[1::2])) > 2 * dp:
        raise ValueError(f"{page}: verification mark not centered")
    # Use the empty left margin, away from clock, wallpaper and rounded buttons.
    x = back[0] // 2
    top = image.getpixel((x, back[1] // 2))
    bar = image.getpixel((x, (back[1] + back[3]) // 2))
    if max(abs(a - b) for a, b in zip(top, bar)) > 3:
        raise ValueError(f"{page}: status bar {top} / toolbar {bar} mismatch")
    # A missing ellipsis used to leave a large blank space before the badge.
    ink = [x for x in range(title[0], title[2])
           if any(max(image.getpixel((x, y))) < 120 for y in range(title[1], title[3]))]
    if not ink or tick[0] - ink[-1] > 16 * dp:
        raise ValueError(f"{page}: excessive gap between visible title and badge")
    pixels = [image.getpixel((x, y)) for x in range(tick[0], tick[2])
              for y in range(tick[1], tick[3])]
    blue = sum(b > r + 80 and b > g + 35 for r, g, b in pixels)
    white = sum(min(rgb) > 245 for rgb in pixels)
    if not (blue > len(pixels) * .45 and white > len(pixels) * .025):
        raise ValueError(f"{page}: missing blue circle or white check")
    print(f"PASS: {page} at {image.width / dp:.0f} dp, header {bar}, "
          f"badge gap to call button {(phone[0] - tick[2]) / dp:.1f} dp")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("pages", nargs="*", default=["direct", "reopened", "narrow"])
    args = parser.parse_args()
    for name in args.pages:
        verify(args.directory, name)
