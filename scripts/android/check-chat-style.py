"""Compare Android appearance results with the iOS formulas using the shared color math."""
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
ios = root / 'ios/Nexus'
android = (root / 'Sources/NexusAndroid/ChatStyleRules.swift').read_text()
reference = (ios / 'Design/NexusTheme.swift').read_text()
presets = (ios / 'Design/ChatBackdrop.swift').read_text()
assert presets[presets.index('struct NXBubbleColorPreset:'):presets.index('// MARK: - Конфигурация')].strip() in android
math = (ios / 'Core/ThemeSupport.swift').read_text()
swift = math[math.index('import Foundation'):math.index('enum NXThemeError:')]
swift += '''
struct ChatMessage { let senderId: String; let createdAt: Date }
struct Reference {
    let outgoingHex: UInt32?
    let outgoingHexEnd: UInt32?
'''
swift += reference[reference.index('    private var outgoingTextSamples:'):reference.index('    /// Текст исходящего пузыря.')]
swift += '''
    var result: (UInt32, Double) {
        let color = outgoingTextHex!
        return (color, outgoingTextSamples.map { NXColorMath.contrastRatio(color, $0) }.min()!)
    }
}
'''
date = reference[reference.index('enum NXDate {'):reference.index('    static func full(_ date:',reference.index('enum NXDate {'))]
swift += date.replace('enum NXDate', 'enum IOSDate') + '}\n'
swift += android.replace('import NexusCore', '')
swift += '''
let colors = (NXBubbleColors.outgoing + NXBubbleColors.incoming).map { $0.hex } + [0x000000, 0x777777, 0xE2B045, 0x0071BE]
var count = 0
for start in colors {
    for end in colors.map({ Optional($0) }) + [nil] {
        let expected = Reference(outgoingHex:start, outgoingHexEnd:end).result
        let actual = NXBubbleContrast.outgoing(start, end:end)
        precondition(actual.text == expected.0 && abs(actual.ratio - expected.1) < 0.0000001)
        count += 1
    }
}
let now = Date()
for offset in [-500, -30, -2, -1, 0] {
    let date = Calendar.current.date(byAdding:.day, value:offset, to:now)!
    precondition(NXDate.dayHeader(date) == IOSDate.dayHeader(date))
    precondition(NXDate.listStamp(date) == IOSDate.listStamp(date))
    precondition(NXDate.timeString(date) == IOSDate.timeString(date))
}
var calendar = Calendar(identifier:.gregorian)
calendar.timeZone = TimeZone(secondsFromGMT:0)!
let epoch = calendar.startOfDay(for:now)
let list = [("a",-1),("a",0),("a",299),("a",599),("b",600),("b",601)].map {
    ChatMessage(senderId:$0.0, createdAt:epoch.addingTimeInterval(Double($0.1)))
}
let positions = list.indices.map { NXBubblePosition(list,index:$0,calendar:calendar) }
precondition(positions.map { $0.showsDay } == [true,true,false,false,false,false])
precondition(positions.map { $0.first } == [true,true,false,true,true,false])
precondition(positions.map { $0.last } == [true,false,true,true,false,true])
print("PASS: 12 iOS swatches, " + String(count) + " contrast comparisons, list and day labels, midnight, 299/300 second boundary and sender changes")
'''
with tempfile.TemporaryDirectory() as work:
    path = Path(work) / 'main.swift'
    path.write_text(swift)
    subprocess.run([os.environ.get('SWIFT_FRONTEND', 'swift-frontend'), '-interpret', str(path)],
                   timeout=45, check=True)
