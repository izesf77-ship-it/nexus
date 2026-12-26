"""Release defaults for private Android state and file sharing."""
from pathlib import Path
from xml.etree import ElementTree as ET

main = Path(__file__).resolve().parents[2] / "Android/app/src/main"
a = "{http://schemas.android.com/apk/res/android}"
app = ET.parse(main / "AndroidManifest.xml").find("application")
for key in ("allowBackup", "fullBackupContent", "usesCleartextTraffic"):
    assert app.get(a + key) == "false", key
assert app.get(a + "dataExtractionRules") == "@xml/nexus_data_extraction"
rules = ET.parse(main / "res/xml/nexus_data_extraction.xml")
domains = set("root file database sharedpref external device_root device_file device_database device_sharedpref".split())
for mode in ("cloud-backup", "device-transfer"):
    blocked = {x.get("domain") for x in rules.findall(mode + "/exclude") if x.get("path") == "."}
    assert domains <= blocked, (mode, domains - blocked)
for component in app:
    if component.tag in ("service", "provider", "receiver", "activity", "activity-alias"):
        expected = "true" if component.get(a+"name") == ".MainActivity" else "false"
        assert component.get(a+"exported") == expected, component.get(a+"name")
paths = ET.parse(main / "res/xml/nexus_paths.xml")
assert {(x.tag, x.get("path")) for x in paths.getroot()} == {
    ("cache-path", "camera/"), ("cache-path", "media-cache/"),
    ("files-path", "documents/"), ("cache-path", "themes/"),
}
print("PASS: Android backup, transfer, cleartext policy, exported components and file sharing paths")
