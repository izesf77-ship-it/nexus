"""Run the platform-independent chat/UI XCTest cases on a Swift host."""
from pathlib import Path
import tempfile, os, re, subprocess

root = Path(__file__).resolve().parents[2]
core = root / 'ios/Nexus/Core'
tests = (root / 'ios/Tests/Stage17ChatUITests.swift').read_text()
sources = ['import Foundation', 'import XCTest']
sources.append('#if canImport(UIKit)\nimport UIKit\n#endif')
for filename, names in [
    ('Models', ['NXChatFilter', 'NXAvatarPalette', 'OTPCode']),
    ('API', ['APIDevice', 'APIPresencePrivacy']),
    ('Media', ['NXMediaKind', 'NXMedia', 'NXMediaError', 'NXMediaWire']),
]:
    source = (core / (filename + '.swift')).read_text()
    for name in names:
        block = re.search(r'^(?:enum|struct) ' + name + r'\b.*?^}', source, re.M | re.S)
        if not block:
            raise RuntimeError('Missing ' + name)
        sources.append(block.group())
sources.extend([(core / 'ThemeSupport.swift').read_text(), (core.parent / 'Design/ThemeModel.swift').read_text()])
cases = []
for name in ['NXChatFilterTests', 'NXParityTests', 'NXPackageTests']:
    block = re.search(r'^final class ' + name + r': XCTestCase .*?^}', tests, re.M | re.S)
    if not block:
        raise RuntimeError('Missing ' + name)
    sources.append(block.group())
    methods = re.findall(r'func (test\w+)\(\)', block.group())
    if not methods:
        raise RuntimeError('No tests for ' + name)
    entries = ', '.join(f'("{method}", {name}.{method})' for method in methods)
    cases.append(f'testCase([{entries}])')
sources.append('XCTMain([' + ', '.join(cases) + '])')
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / 'main.swift'
    path.write_text('\n'.join(sources))
    swift = os.environ.get('SWIFT_FRONTEND')
    command = [swift, '-interpret'] if swift else ['swift']
    subprocess.run([*command, str(path)], check=True)
