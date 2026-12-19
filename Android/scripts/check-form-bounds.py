"""Reject clipped registration and sign-in controls in Android UIAutomator dumps."""
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


def check(path, labels):
    tree = ET.parse(path)
    nodes = list(tree.iter('node'))
    bounds = lambda node: list(map(int, re.findall(r'-?\d+', node.get('bounds', ''))))
    width = max(bounds(n)[2] for n in nodes)
    for label in labels:
        matches = [bounds(n) for n in nodes if n.get('text') == label]
        if not any(0 < left < right < width and top < bottom for left, top, right, bottom in matches):
            raise SystemExit(f"{path.name}: missing or clipped {label!r} ({matches}, screen width {width})")
    print(f"PASS: {path.name} — {len(labels)} controls fit inside the viewport")


if __name__ == '__main__':
    folder = Path(sys.argv[1])
    check(folder / "login.xml", ["С возвращением", "Username", "Recovery key", "Вставить", "Войти"])
    check(folder / "registration.xml", ["Шаг 1 из 2", "Создайте аккаунт", "Username", "Email", "Получить код"])
