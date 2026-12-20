"""Exercise the Android selection path on private files with stand-ins for JNI codecs."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
src = root / 'Sources/NexusAndroid'


def snippet(file, start, end='\n}'):
    text = file.read_text()
    i = text.index(start)
    return text[i:text.index(end, i)+len(end)] + '\n'


media = root / 'ios/Nexus/Core/Media.swift'
swift = 'import Foundation\n'
swift += snippet(media, 'enum NXMediaKind:')
swift += snippet(media, 'struct NXMediaDraft')
swift += snippet(media, 'enum NXMediaLimits')
swift += snippet(src / 'AttachmentReview.swift', 'final class NXAttachmentBatch')
swift += snippet(src / 'AndroidBridge.swift', 'struct AndroidMediaEvent')
swift += '''
final class AndroidMediaStore {
    static let shared = AndroidMediaStore()
    let outboxDirectory = URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
'''
swift += snippet(src / 'AndroidMediaStore.swift', '    func outboxURL(', '\n    }')
swift += '}\nenum NXMediaDrafts {\n'
swift += snippet(src / 'AndroidMediaStore.swift', '    static func document(', '\n    }')
swift += '''
}
enum NXVideoTools {
    struct Metadata {
        let duration = 7.0
        let width = 90, height = 160
        let thumbnail: Data? = Data([1])
    }
    static func metadata(for url:URL,square:Bool)->Metadata? {
        precondition(!square)
        return (try? Data(contentsOf:url)) == Data([2]) ? Metadata() : nil
    }
}
enum AndroidBridge {
    static var payload = ""
    static var requests: Set<String> = []
    static func pickAttachments(_ request:String,source:String)->Bool { requests.insert(request).inserted }
    static func pollEvents(channel:String,kinds:Set<String>,seconds:Double,handler:([AndroidMediaEvent])->Bool) {
        precondition(kinds == [channel] && requests.contains(channel))
        precondition(handler([AndroidMediaEvent(kind:channel,path:nil,duration:nil,message:nil,selection:payload)]))
    }
    static func resizeJpeg(_ src:String,_ dst:String,maxDimension:Int,quality:Int)->Bool {
        precondition(quality == 90 && maxDimension == 4096)
        do { try FileManager.default.copyItem(atPath:src,toPath:dst); return true } catch { return false }
    }
    static func thumbnailJpeg(_ src:String,_ dst:String,maxDimension:Int,limit:Int)->Bool {
        FileManager.default.createFile(atPath:dst,contents:Data([9]))
    }
    static func imageSize(_ path:String)->(width:Int,height:Int)? { (320,200) }
}
'''
swift += (src / 'AndroidFilePicker.swift').read_text().replace('import NexusCore','')
swift += '''
let fm = FileManager.default
let dir = AndroidMediaStore.shared.outboxDirectory
func count() -> Int { try! fm.contentsOfDirectory(atPath:dir.path).count }
func item(_ kind:String, _ name:String, _ bytes:[UInt8]) throws -> [String:String] {
    let path = dir.appendingPathComponent(UUID().uuidString)
    try Data(bytes).write(to:path)
    return ["name":name,"mime":kind=="video" ? "video/mp4" : "application/octet-stream","path":path.path,"kind":kind]
}
func select(_ files:[[String:String]], _ source:AndroidFilePicker.Source) throws -> NXAttachmentBatch? {
    AndroidBridge.payload = String(decoding:try JSONSerialization.data(withJSONObject:files),as:UTF8.self)
    var result: NXAttachmentBatch?
    AndroidFilePicker.pick(source, onPicked: { result = AndroidFilePicker.prepare($0) },
                           onError: { _ in preconditionFailure("unexpected picker error") })
    return result
}
let base = count()
var docs = try select([item("document","Карта.txt",[1,2]),item("document","Карта.txt",[3])],.documents)
precondition(docs!.drafts.map { $0.name } == ["Карта.txt","Карта.txt"])
precondition(docs!.drafts[0].localURL != docs!.drafts[1].localURL)
precondition(docs!.drafts.map { $0.size } == [2,1] && count() == base + 2)
docs = nil
precondition(count() == base)
let invalid = try select([item("document","A",[3]),item("document","B",[]),item("document","C",[4])],.documents)
precondition(invalid == nil && count() == base)
let cancel = try select([],.gallery)
precondition(cancel == nil)
let failed = try select([item("photo","Camera",[1]),item("video","broken",[8])],.gallery)
precondition(failed == nil && count() == base)
var mixed = try select([item("photo","Photo",[1]),item("video","Видео.mp4",[2])],.gallery)
precondition(mixed!.drafts.map { $0.kind } == [.photo,.video])
let picked = mixed!.take([1])
precondition(picked[0].duration == 7 && picked[0].height == 160 && picked[0].mime == "video/mp4")
precondition(mixed!.take([0]).isEmpty)
mixed = nil
precondition(count() == base + 1)
try fm.removeItem(at:picked[0].localURL)
precondition(count() == base && AndroidBridge.requests.count == 5)
print("PASS: private copies, same-name documents, cancel and partial failure cleanup, unique picker requests, mixed photo and video metadata, send ownership")
'''
with tempfile.TemporaryDirectory() as work:
    path = Path(work) / 'main.swift'
    path.write_text(swift)
    subprocess.run([os.environ.get('SWIFT_FRONTEND', 'swift-frontend'), '-interpret', str(path)],
                   cwd=work, timeout=60, check=True)
