"""The Skip reflector binds Kotlin companion members, not top-level Kotlin objects."""
from pathlib import Path
import re

base = Path(__file__).resolve().parents[2]
targets = set()
for file in (base / 'Sources/NexusAndroid').glob('*.swift'):
    targets.update(re.findall(r'forStaticsOfClassName: "nexus.android.(\w+)"', file.read_text()))
assert "MediaBridge" in targets
for name in targets:
    code = (base / f'Android/app/src/main/kotlin/{name}.kt').read_text()
    assert f"class {name} " in code and "companion object {" in code, name
print(f"PASS: {len(targets)} Kotlin static bridge targets expose companion objects to Skip")
