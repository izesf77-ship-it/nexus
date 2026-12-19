"""Run the platform-independent chat, UI and recording XCTest cases on a Swift host."""
from pathlib import Path
import tempfile, os, re, subprocess

root = Path(__file__).resolve().parents[2]
core = root / 'ios/Nexus/Core'
tests = (root / 'ios/Tests/Stage17ChatUITests.swift').read_text()
tests += '\n' + (root / 'ios/Tests/Stage17RecordingTests.swift').read_text()
sources = ['import Foundation', 'import XCTest']
sources.append('#if canImport(UIKit)\nimport UIKit\n#endif')
for filename, names in [
    ('Models', ['NXChatFilter', 'NXAvatarPalette', 'OTPCode']),
    ('API', ['APIDevice', 'APIPresencePrivacy']),
    ('Media', ['NXMediaKind', 'NXMedia', 'NXMediaWire', 'NXMediaLimits']),
]:
    source = (core / (filename + '.swift')).read_text()
    for name in names:
        block = re.search(r'^(?:enum|struct) ' + name + r'\b.*?^}', source, re.M | re.S)
        if not block:
            raise RuntimeError('Missing ' + name)
        sources.append(block.group())
sources.extend([(core / 'ThemeSupport.swift').read_text(), (core.parent / 'Design/ThemeModel.swift').read_text()])
# Foundation supplies CGFloat and CGSize on Linux. Only the waveform helper
# from VoiceRecorder is portable, the rest of that class needs AVFoundation.
features = core.parent / 'Features'
sources.append((features / 'RecordingRules.swift').read_text().replace('import CoreGraphics', ''))
waveform = re.search(r'nonisolated static func waveform\(.*?^    }',
                     (features / 'VoiceRecorder.swift').read_text(), re.M | re.S)
if not waveform:
    raise RuntimeError('Missing VoiceRecorder.waveform')
sources.append('enum VoiceRecorder {\n' + waveform.group() + '\n}')


def test_case(name):
    block = re.search(r'^final class ' + name + r': XCTestCase .*?^}', tests, re.M | re.S)
    if not block:
        raise RuntimeError('Missing ' + name)
    methods = re.findall(r'func (test\w+)\(\)', block.group())
    if not methods:
        raise RuntimeError('No tests for ' + name)
    return block.group(), methods


def register(name, methods):
    entries = ', '.join(f'("{method}", {name}.{method})' for method in methods)
    return f'testCase([{entries}])'


def run(sources, cases):
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / 'main.swift'
        path.write_text('\n'.join(sources) + '\nXCTMain([' + ', '.join(cases) + '])')
        swift = os.environ.get('SWIFT_FRONTEND')
        command = [swift, '-interpret'] if swift else ['swift']
        subprocess.run([*command, str(path)], check=True)



layout = (features / 'ChatUILayout.swift').read_text()
cap = re.search(r'static let bubbleMaxWidth: CGFloat = \d+',
                (core.parent / 'Design/NexusTheme.swift').read_text()).group()
metrics = re.search(r'static func metrics\(count:.*?^    }',
                    (features / 'MediaViews.swift').read_text(), re.M | re.S).group()
ios = sources + [layout[layout.index('enum NXChatMetrics'):],
                 'enum NXMetric { ' + cap + ' }', 'enum WaveformView { ' + metrics + ' }']
cases = []
for name in ['NXChatFilterTests', 'NXParityTests', 'NXPackageTests', 'Stage17RecordingTests', 'Stage17ChatUITests']:
    body, methods = test_case(name)
    ios.append(body)
    cases.append(register(name, methods))
print('iOS reference tests', flush=True)
run(ios, cases)

# Reuse the exact iOS expectations against the Android Swift implementation.
# Waveform drawing and player taps go through platform-specific view APIs.
layout = (root / 'Sources/NexusAndroid/ChatUILayout.swift').read_text()
name = 'Stage17ChatUITests'
body, methods = test_case(name)
for method in ['testWaveformMetricsNeverOverflowTheirWidth', 'testVideoNoteTapStateMachine']:
    methods.remove(method)
    body = re.sub(r'^    func ' + method + r'\(\).*?^    }', '', body, flags=re.M | re.S)
for old, new in [('NXMetric.bubbleMaxWidth', 'NXChatBubbleLayout.maxWidth'),
                 ('NXChatMetrics.rowHorizontalPadding', 'NXChatBubbleLayout.listHorizontalPadding'),
                 ('NXChatMetrics.', 'NXChatBubbleLayout.'),
                 ('transcriptWidth:', 'listWidth:')]:
    body = body.replace(old, new)
print('Android layout with iOS test cases', flush=True)
run(sources + [layout[layout.index('enum NXPhotoBubbleLayout'):], body], [register(name, methods)])
