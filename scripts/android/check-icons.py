"""Verify the Android symbol catalog and optionally its placement in an APK."""
from pathlib import Path
from xml.etree import ElementTree
import json
import sys
import zipfile

root = Path(__file__).resolve().parents[2] / "Sources/NexusAndroid/Resources"
assets = root / "Module.xcassets"
# Each of these previously produced a warning triangle on the emulator.
required = set("""
arrow.clockwise camera doc.on.doc doc.text eye folder iphone
line.3.horizontal.decrease.circle mic.fill paintbrush person.2 photo
qrcode questionmark.circle shield square.and.pencil video
arrow.up arrow.down.circle photo.on.rectangle link pause.fill
""".split())
icons = {item.stem: item for item in assets.glob("*.symbolset")}
if missing := required - icons.keys():
    raise SystemExit(f"Missing Android symbol sets: {sorted(missing)}")

files = [root / "MaterialIcons-LICENSE.txt"]
for name, folder in icons.items():
    manifest = folder / "Contents.json"
    symbol = json.loads(manifest.read_text())["symbols"][0]
    svg = folder / symbol["filename"]
    xml = ElementTree.parse(svg)
    paths = xml.findall(".//{*}g[@id='Symbols']/{*}g[@id='Regular-M']/{*}path")
    if not paths or any(not p.get("d") for p in paths):
        raise SystemExit(f"No vector path for {name}")
    files.extend([manifest, svg])

if len(sys.argv) > 1:
    with zipfile.ZipFile(sys.argv[1]) as apk:
        for path in files:
            dest = "assets/nexus/android/Resources/" + path.relative_to(root).as_posix()
            if apk.read(dest) != path.read_bytes():
                raise SystemExit(f"Unexpected APK asset: {dest}")
    print(f"PASS: {len(files)} packaged files match the source, including the license")
print(f"PASS: {len(icons)} Android vector icons, all {len(required)} previously missing screen icons covered")
