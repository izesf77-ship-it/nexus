"""Run the Android feed page selector and photo gesture thresholds without network or UI."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
src = root / 'Sources/NexusAndroid'


def snippet(path, declaration):
    source = path.read_text()
    start = source.index(declaration)
    return source[start:source.index('\n}', start) + 2] + '\n'


swift = '''
import Foundation
enum NexusConfig { static let apiURL = URL(string: "https://example.test")! }
struct FeedMedia { let id: String; let url: String; let isVideo: Bool }
'''
swift += snippet(src / 'FeedModel.swift', 'enum FeedMediaURL {')
swift += snippet(src / 'FeedView.swift', 'struct FeedPhoto:')
swift += snippet(src / 'PhotoGestures.swift', 'enum NXPhotoMotion {')
swift += '''
let items = [
    FeedMedia(id:"p1",url:"/first",isVideo:false),
    FeedMedia(id:"v",url:"/clip",isVideo:true),
    FeedMedia(id:"x",url:"https://other.invalid/image",isVideo:false),
    FeedMedia(id:"p2",url:"/second",isVideo:false),
    FeedMedia(id:"u",url:"https://someone@example.test/image",isVideo:false),
    FeedMedia(id:"s",url:"http://example.test/image",isVideo:false),
    FeedMedia(id:"p",url:"https://example.test:9443/image",isVideo:false)
]
let album = FeedPhoto(media:items, selected:3)!
precondition(album.start == 1 && album.id == "p2")
precondition(album.urls.map { $0.path } == ["/first", "/second"])
precondition(FeedPhoto(media:items, selected:0)!.start == 0)
for i in [-1,1,2,4,5,6,7] { precondition(FeedPhoto(media:items,selected:i) == nil) }
let size = CGSize(width:320,height:640)
let delta = CGSize(width:510,height:-600)
precondition(NXPhotoMotion.clamped(delta,in:size,scale:1) == .zero)
precondition(NXPhotoMotion.clamped(delta,in:size,scale:2.5) == CGSize(width:240,height:-480))
precondition(NXPhotoMotion.action(CGSize(width:8,height:131)) == .dismiss)
precondition(NXPhotoMotion.action(CGSize(width:10,height:130)) == .none)
precondition(NXPhotoMotion.action(CGSize(width:12,height:-200)) == .none)
precondition(NXPhotoMotion.action(CGSize(width:201,height:140)) == .previous)
precondition(NXPhotoMotion.action(CGSize(width:-180,height:10)) == .next)
precondition(NXPhotoMotion.action(CGSize(width:35,height:10)) == .none)
print("PASS: album order, selected index, video and URL filtering, image pan bounds, horizontal and vertical gestures")
'''
with tempfile.TemporaryDirectory() as work:
    path = Path(work) / 'main.swift'
    path.write_text(swift)
    subprocess.run([os.environ.get('SWIFT_FRONTEND', 'swift-frontend'), '-interpret', str(path)],
                   timeout=45, check=True)
