"""Static checks for the narrow Android export boundary. No user data or network."""
from pathlib import Path
import re

base = Path(__file__).resolve().parents[2]
src = base / "Sources/NexusAndroid"
platform = base / "Android/app/src/main/kotlin"
button = (src / "RecoveryExport.swift").read_text()
export = (platform / "RecoveryExport.kt").read_text()
assert button.index("confirmationDialog") < button.index("RecoveryKey.parse") < button.index("saveRecoveryDocument")
assert "NXRecoveryExportButton(" in (src / "Onboarding.swift").read_text()
assert "NXRecoveryExportButton(" in (src / "SettingsView.swift").read_text()
assert "AndroidBridge.cancelRecoveryDocument()" in (src / "Session.swift").read_text()
assert "recoveryExport.clear()" in (platform / "Main.kt").read_text()
assert "Intent.ACTION_CREATE_DOCUMENT" in export
assert export.count("putExtra(") == 2
assert 'putExtra(Intent.EXTRA_TITLE, "NEXUS_Recovery_Key.txt")' in export
assert 'putExtra(Intent.EXTRA_LOCAL_ONLY, true)' in export
assert 'uri.scheme != "content"' in export and 'Activity.RESULT_OK' in export
assert "SystemClock.elapsedRealtime() >= deadline" in export
assert "handler.postDelayed(expire," in export
assert "bytes?.fill(0)" in export and "document.fill(0)" in export
assert re.search(r"Thread\s*\{.*openOutputStream\(uri,.*finally\s*\{\s*document.fill", export, re.S)
for forbidden in ["ACTION_SEND", "cacheDir", "FileProvider", "putString(", "println(", "Log.",
                  "UIPasteboard", "savedInstanceState", "accessToken", "refreshToken", "UserDefaults"]:
    assert forbidden not in export + button, forbidden
print("PASS: export boundary checks for confirmation, local file chooser, expiry, cleanup and no credential in chooser extras")
