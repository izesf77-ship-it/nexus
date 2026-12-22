"""Measure the Android chat controls in offline emulator UIAutomator dumps."""
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

from PIL import Image


def check(path, empty, wrapped):
    rects = {}
    for node in ET.parse(path).iter("node"):
        key = node.get("content-desc")
        if node.get("class") == "android.widget.EditText":
            key = "editor"
            assert bool(node.get("text")) != empty, f"{path}: wrong draft state"
        if key:
            rects[key] = tuple(map(int, re.findall(r"-?\d+", node.get("bounds"))))
    tools = ["Прикрепить", "Стикеры"]
    if empty:
        tools.append("Видеосообщение")
    tools += ["editor", "Эмодзи", "Голосовое сообщение" if empty else "Отправить"]
    _, top, _, bottom = rects["Прикрепить"]
    height = bottom - top
    tolerance = max(1, round(height / 44))
    edge = 0
    for name in tools:
        x, y, right, base = rects[name]
        assert right > x >= edge, f"{path}: {name} overlaps its neighbour"
        edge = right
        if name == "editor" and not wrapped:
            # Android may expand accessibility bounds symmetrically to 48dp.
            assert abs((y + base) - (top + bottom)) <= 2, f"{path}: editor center shifted"
            continue
        assert abs(base - bottom) <= tolerance, f"{path}: uneven baseline for {name}"
        if name == "editor" and wrapped:
            assert top - y > height / 3, f"{path}: editor did not grow"
        else:
            assert abs(y - top) <= tolerance, f"{path}: {name} starts {y - top}px from toolbar"
    if not wrapped:
        # Light-theme offline fixture. Sample inside the pills, away from
        # glyphs, icons, rounded corners and the translucent outline.
        with Image.open(path.with_suffix(".png")) as image:
            def bounds(x):
                white = [row for row in range(top - height // 2, bottom + height // 5)
                         if min(image.getpixel((x, row))[:3]) >= 250]
                return min(white), max(white)
            left = bounds(rects["Прикрепить"][0] + round(height * .72))
            right = bounds(rects["Эмодзи"][0] - round(height * .6))
            assert abs(left[0] - right[0]) <= 1 and abs(left[1] - right[1]) <= 1, (left, right)
            print(path.name, "visible edges", left, right)
    else:
        print(path.name, "wrapped editor height", bottom - rects["editor"][1])


if __name__ == "__main__":
    root = Path(sys.argv[1])
    check(root / "13.xml", empty=False, wrapped=False)
    check(root / "14.xml", empty=True, wrapped=False)
    check(root / "28.xml", empty=False, wrapped=True)
