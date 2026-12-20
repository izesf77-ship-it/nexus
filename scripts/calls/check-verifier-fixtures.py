"""Regression cases for the source verifiers. No application is built or launched."""
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
early = "verify-stage12-e2ee.mjs"
later = "verify-stage13.mjs"
center = "Sources/NexusAndroid/AndroidCallCenter.swift"
app = "Sources/NexusAndroid/NexusAndroidApp.swift"
session = "Sources/NexusAndroid/Session.swift"
shared = "ios/Nexus/Core/MLSChat.swift"

# Remove individual pieces of source evidence in a disposable copy, leaving
# the real project and every device untouched. Require a specific diagnostic.
cases = [
    (early, shared, 'nexus.mls.directResetSeq', 'changed.fixture', 'history.no_envelope_state'),
    (early, shared, 'enum ChatCryptoError:', 'let unexpectedStore = UserDefaults.standard\nenum ChatCryptoError:',
     'history.no_envelope_state'),
    (early, session, 'await ingestLiveMessage(item, chatId: chatId)', '/* fixture */', 'nxek.receive_android'),
    (later, shared, 'MLSDirectResetLog.record(item.chatSeq', 'MLSDirectResetLog.record(otherValue',
     'messages.markerless_existing_group'),
    (later, app, 'return AndroidCallCenter.shared.startRealtime(api: session.api)', '/* fixture */',
     'calls.android_attach_order'),
    (later, app, 'AndroidCallTeardown.shared.register(task)', '/* fixture */', 'calls.android_logout_teardown'),
    (later, center, 'isCallServiceReady && bound &&', '/* fixture */', 'calls.android_ui_gate'),
    (later, center, 'switch await appSession.ingestLiveCallMessage', '/* fixture */', 'calls.android_roster_parity'),
]


def run(directory, script):
    return subprocess.run(['node', 'scripts/calls/' + script], cwd=directory, text=True,
                          stderr=subprocess.STDOUT, stdout=subprocess.PIPE)


with tempfile.TemporaryDirectory() as test:
    directory = Path(test)
    files = subprocess.check_output(['git', 'ls-files', '-z'], cwd=root).decode().split('\0')
    for file in files:
        if file and (root / file).is_file():
            (directory / file).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(root / file, directory / file)
    for script in [early, later]:
        result = run(directory, script)
        if result.returncode:
            raise SystemExit('Baseline failed. Run node scripts/calls/' + script)
    for script, file, before, replacement, expected in cases:
        path = directory / file
        source = path.read_text()
        if before not in source:
            raise SystemExit(f'Outdated fixture for {expected}')
        path.write_text(source.replace(before, replacement))
        result = run(directory, script)
        path.write_text(source)
        if not result.returncode or not any('[FAIL]' in line and expected in line for line in result.stdout.splitlines()):
            raise SystemExit(f'Missing expected diagnostic for {expected}')
        print(f'PASS: fixture rejected by {expected}')
