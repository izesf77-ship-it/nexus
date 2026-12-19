"""Run both clients' actual pure layout functions with identical inputs."""
import os, re, subprocess, tempfile
from pathlib import Path
from difflib import unified_diff

root = Path(__file__).resolve().parents[2]
ios = root / 'ios/Nexus'
android = root / 'Sources/NexusAndroid'

def block(source, name):
    return re.search(r'^enum ' + name + r'\b.*?^}', source, re.S | re.M).group()

def run(platform):
    source = ((ios / 'Features' if platform == 'ios' else android) / 'ChatUILayout.swift').read_text()
    cap = re.search(r'static let bubbleMaxWidth: CGFloat = \d+', (ios / 'Design/NexusTheme.swift').read_text()).group()
    preamble = '''
import Foundation
struct NXMedia {
    enum Kind: CaseIterable { case photo, video, videoNote, voice, sticker, document, audio }
    var kind: Kind
    var width: Int?
    var height: Int?
    var waveform: [Int]?
}
'''
    names = ['NXPhotoBubbleLayout','NXVideoNoteBubbleLayout','NXAudioBubbleLayout','NXDocumentBubbleLayout','NXChatBubbleLayout','NXEdgeSwipeBack']
    if platform == 'ios':
        names.insert(0,'NXChatMetrics')
        preamble += 'enum NXMetric { ' + cap + ' }\n'
    cases = '''
for w: CGFloat in [0, 188, 240, 280, 320, 360, 390, 412, 480, 768, 1024] {
    print("back",w,NXEdgeSwipeBack.threshold(containerWidth:w))
    for (x,y) in [(0,0), (1,100), (100,1), (600,800), (400,400)] {
        for kind in NXMedia.Kind.allCases {
            let item = NXMedia(kind:kind,width:x,height:y,waveform:nil)
            print(w,x,y,kind,NXChatBubbleLayout.mediaOnlyBubbleWidth(for:item, transcriptWidth:w))
        }
        print("size", w, NXPhotoBubbleLayout.size(pixelWidth:x,pixelHeight:y,availableWidth:w))
    }
}
for n in [0,1,7,10,12,24,28,30,83,200] {
    let bars = NXAudioBubbleLayout.displayBars(for:(0..<n).map { $0 % 101 })
    print("wave", n, bars, NXAudioBubbleLayout.waveformWidth(barCount:bars.count))
}
for start: CGFloat in [-1,0,22,23,100] {
    for dx: CGFloat in [-5,0,12,60,120] {
        print("edge",start,dx,NXEdgeSwipeBack.offset(startX:start,translation:CGSize(width:dx,height:13)) ?? -1)
    }
}
'''
    if platform == 'android':
        cases = cases.replace('transcriptWidth:', 'listWidth:')
    with tempfile.TemporaryDirectory() as tmp:
        f=Path(tmp)/'main.swift'
        f.write_text(preamble+'\n'.join(block(source,name) for name in names)+cases)
        return subprocess.check_output([os.environ.get('SWIFT_FRONTEND','swift-frontend'),'-interpret',str(f)],text=True).splitlines()

left,right=run('ios'),run('android')
if left!=right:
    print('\n'.join(list(unified_diff(left,right,fromfile='iOS',tofile='Android'))[:22]))
    raise SystemExit(f'{sum(a!=b for a,b in zip(left,right))} mismatches in {len(left)} samples')
print(f'PASS: {len(left)} matching outputs (7 media types, 11 widths, waveforms and edge gestures)')
