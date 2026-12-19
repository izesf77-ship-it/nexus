"""Run the shared upload against a loopback server and check ownership of picker copies."""
from email.parser import BytesParser
from email.policy import default
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import os
import subprocess
import tempfile
import threading

root = Path(__file__).resolve().parents[2]
core = root / 'ios/Nexus/Core'
media = (core / 'Media.swift').read_text()
feed = (core / 'FeedAPI.swift').read_text()
api = (core / 'API.swift').read_text()
review = (root / 'Sources/NexusAndroid/AttachmentReview.swift').read_text()


def block(source, declaration, indent=''):
    start = source.index(indent + declaration)
    return source[start:source.index('\n' + indent + '}', start)] + '\n' + indent + '}\n'


class LocalUpload(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        assert self.path == '/v1/feed/media'
        assert self.headers['X-Device-Id'] == 'test-device'
        body = self.rfile.read(int(self.headers['Content-Length']))
        content = b'Content-Type: ' + self.headers['Content-Type'].encode() + b'\r\n\r\n' + body
        parts = list(BytesParser(policy=default).parsebytes(content).iter_parts())
        assert len(parts) == 1
        part = parts[0]
        assert part.get_param('name', header='Content-Disposition') == 'file'
        assert part.get_content_type() == 'video/mp4'
        assert part.get_payload(decode=True) == b'\0\0\0\x18ftypisom' + bytes([91]) * 650000
        calls.append(self.headers['Authorization'])
        self.send_response(401 if len(calls) == 1 else 201)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(b'{"id":"test-id","kind":"video","url":"/v1/feed/media/test-id"}')


swift = '''
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
'''
swift += block(media, 'enum NXMediaKind:')
swift += block(media, 'struct NXMediaDraft')
swift += block(review, 'final class NXAttachmentBatch')
swift += block(feed, 'struct FeedMediaUpload')
swift += block(feed, 'final class FeedVideoDraft')
swift += '''
struct SessionExpiredError: Error {}
actor APIClient {
    let urlSession = URLSession(configuration: .ephemeral)
    var token: String? = "first"
    var deviceId: String? = "test-device"
    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:PORT" + path)! }
    func coordinatedRefresh() async throws -> Bool { token = "second"; return true }
    func decodeError(_ data: Data, status: Int) -> Error { URLError(.badServerResponse) }
'''
swift += block(api, 'func uploadFeedVideo', '    ')
swift += '''
}
func scratch(_ bytes: Data) throws -> URL {
    let file = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(UUID().uuidString)
    try bytes.write(to: file)
    return file
}
func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath:url.path) }
func testSelection() throws {
    let copies = try (1...3).map { try scratch(Data([UInt8($0)])) }
    var batch: NXAttachmentBatch? = NXAttachmentBatch(copies.map {
        NXMediaDraft(kind:.photo, name:"img", mime:"image/jpeg", localURL:$0)
    })
    let selected = batch!.take([2,0,2,-1,9])
    precondition(selected.map { $0.localURL } == [copies[2], copies[0]])
    precondition(batch!.take([1]).isEmpty)
    batch = nil
    precondition(exists(copies[2]) && exists(copies[0]) && !exists(copies[1]))
    var cancelled: NXAttachmentBatch? = NXAttachmentBatch(selected)
    precondition(cancelled!.drafts.count == 2)
    cancelled = nil
    precondition(!copies.contains(where:exists))
}
func testUpload() async throws {
    let head = Data([0,0,0,24]) + Data("ftyp".utf8)
    for brand in ["isom", "mp42", "qt  "] {
        let file = try scratch(head + Data(brand.utf8))
        let clip = try FeedVideoDraft(temporaryFile:file)
        precondition(clip.bytes == 12)
    }
    for bytes in [Data(), head, head + Data("heic".utf8)] {
        let file = try scratch(bytes)
        let rejected = try? FeedVideoDraft(temporaryFile:file)
        precondition(rejected == nil && !exists(file))
    }
    let huge = try scratch(head + Data("isom".utf8))
    let out = try FileHandle(forWritingTo: huge)
    try out.truncate(atOffset: UInt64(FeedVideoDraft.maximum + 1))
    try out.close()
    let large = try? FeedVideoDraft(temporaryFile:huge)
    precondition(large == nil && !exists(huge))
    let url = try scratch(head + Data("isom".utf8) + Data(repeating:91,count:650000))
    var clip: FeedVideoDraft? = try FeedVideoDraft(temporaryFile:url)
    let receipt = try await APIClient().uploadFeedVideo(clip!)
    precondition(receipt.id == "test-id" && exists(url))
    clip = nil
    precondition(!exists(url))
}
try testSelection()
try await testUpload()
print("PASS: ordered picks, duplicate send guard, cancellation cleanup, video type and size, streamed multipart, refresh and replay")
'''
calls = []
with HTTPServer(('127.0.0.1', 0), LocalUpload) as server, tempfile.TemporaryDirectory() as work:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        path = Path(work) / 'main.swift'
        path.write_text(swift.replace(':PORT', ':' + str(server.server_port)))
        subprocess.run([os.environ.get('SWIFT_FRONTEND', 'swift-frontend'), '-interpret', str(path)],
                       cwd=work, timeout=60, check=True)
        assert calls == ['Bearer first', 'Bearer second']
    finally:
        server.shutdown()
