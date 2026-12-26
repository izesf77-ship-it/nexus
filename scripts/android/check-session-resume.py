"""Exercise the Android startup path and real HTTP refresh code without a live account."""
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import json
import os
import subprocess
import tempfile
import threading

root = Path(__file__).resolve().parents[2]
src = root / 'Sources/NexusAndroid'
session = (src / 'Session.swift').read_text()
store = (src / 'AndroidSecureStore.swift').read_text()
api = (root / 'ios/Nexus/Core/API.swift').read_text()


def block(source, declaration, indent='    '):
    start = source.index(indent + declaration)
    return source[start:source.index('\n' + indent + '}', start)] + '\n' + indent + '}\n'


calls = []


class Backend(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, payload):
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(payload).encode())

    def do_GET(self):
        token = self.headers.get('Authorization')
        calls.append((self.path, token))
        if self.path != '/v1/users/me' or self.headers.get('X-Device-Id') != 'phone':
            return self.reply(403, {})
        if token == 'Bearer offline':
            return self.reply(503, {'code': 'unavailable'})
        if token == 'Bearer live':
            return self.reply(200, {'id': 'alice'})
        self.reply(401, {})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        token = body.get('refresh_token')
        calls.append((self.path, token))
        if self.path != '/v1/auth/refresh' or token != 'single-use':
            return self.reply(401, {})
        self.reply(200, dict(access_token='live', refresh_token='rotated',
                             access_expires_at='', refresh_expires_at='', session_id='sid'))


# Only the platform key store, account-key unsealing and post-auth UI are stand-ins.
swift = """
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
struct APIUser: Codable { let id: String }
struct Empty: Codable {}
struct APIError: Error, Codable { let code: String; let detail: String? }
struct EscrowPayload: Codable { var version = 1 }
struct RecoveryKey {
    var raw = Data()
    static func parse(_ text: String) -> Self? { Self() }
}
enum Escrow {
    static func open(_ item: EscrowPayload, username: String, key: Data, crypto: Int) throws -> Data { Data() }
}
final class Memory {
    var values: [String:String] = [:]
    func load(_ key: String) throws -> String? { values[key] }
    func save(_ key: String, _ value: String) throws -> Bool { values[key] = value; return true }
    func delete(_ key: String) throws -> Bool { values[key] = nil; return true }
}
enum AndroidSecureStore {
    static let store: Memory? = Memory()
    struct Credentials { let username = "tester"; let recoveryKey = "fixture" }
"""
swift += store[store.index('    struct Resume:'):store.index('    private static let registrationName')].replace('#if os(Android)', '#if true')
swift += '}\n' + block(api, 'struct TokenPair:', '') + block(api, 'struct SessionExpiredError:', '')
swift += api[api.index('actor APIClient {'):api.index('    // MARK: auth\n')]
swift += block(api, 'func me()')
swift += api[api.index('    private func url(_ path:'):api.index('    // MARK: - feed media')]
swift += """
}
struct AndroidCallTeardown { static let shared = Self(); func drain() async {} }
struct Epoch { func isCurrent(_ id: UInt64) -> Bool { true } }
@MainActor final class Harness {
    let remoteLogout: Task<Void, Never>? = nil
    let api: APIClient
    let authEpoch = Epoch()
    let primitives = 0
    enum Phase { case launching, signedIn }
    var phase = Phase.launching
    var error: String?
    let baseURL: URL
    let deviceId = "phone"
    init(_ url: URL) { baseURL = url; api = APIClient(baseURL: url) }
    func signOut() { fatalError("unexpected sign out") }
    func requireCurrentAttempt(_ attempt: UInt64) throws {}
    func activate(seed: Data, user: APIUser, attempt: UInt64) async throws {
        precondition(user.id == "alice")
        phase = .signedIn
    }
    struct MissingResumeRecord: Error {}
    func launch() async -> Bool {
        do { try await resumeSession(.init(), attempt: 1) } catch { return false }
        return phase == .signedIn
    }
"""
swift += block(session, 'private func installTokens') + block(session, 'private func resumeSession')
swift += """
}
let url = URL(string: CommandLine.arguments[1])!
func pair(_ access: String, _ refresh: String, _ sid: String = "sid") -> TokenPair {
    TokenPair(accessToken: access, refreshToken: refresh, accessExpiresAt: "", refreshExpiresAt: "", sessionId: sid)
}
func install(_ tokens: TokenPair, _ owner: String = "alice") {
    AndroidSecureStore.replaceResume(.init(origin: url.absoluteString, device: "phone",
        username: "tester", owner: owner, tokens: tokens, escrow: .init()))
}
func launch(_ expected: Bool) async {
    let ok = await Harness(url).launch()
    precondition(ok == expected)
}
await launch(false)
install(pair("live", "single-use"))
precondition(AndroidSecureStore.resume(username:"tester", origin:url.absoluteString, device:"other") == nil)
precondition(AndroidSecureStore.resume(username:"tester", origin:"other", device:"phone") == nil)
precondition(AndroidSecureStore.resume(username:"other", origin:url.absoluteString, device:"phone") == nil)
await launch(true)
await launch(true)
install(pair("expired", "single-use"))
await launch(true)
AndroidSecureStore.rotated(pair("stale", "stale", "older-session"))
let saved = AndroidSecureStore.resume(username:"tester", origin:url.absoluteString, device:"phone")
precondition(saved?.tokens.refreshToken == "rotated")
await launch(true)
install(pair("offline", "rotated"))
await launch(false)
install(pair("expired", "revoked"))
await launch(false)
install(pair("live", "rotated"), "bob")
await launch(false)
AndroidSecureStore.replaceResume(nil)
AndroidSecureStore.rotated(pair("live", "late"))
await launch(false)
"""
assert 'signIn(' not in block(session, 'private func restoreSavedSession')
assert 'AndroidSecureStore.replaceResume(nil)' in block(session, 'public func signOut()')
with HTTPServer(('127.0.0.1', 0), Backend) as server, tempfile.TemporaryDirectory() as tmp:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        path = Path(tmp) / 'main.swift'
        path.write_text(swift)
        subprocess.run([os.environ.get('SWIFT_FRONTEND', 'swift-frontend'), '-interpret',
                        str(path), '--', f'http://127.0.0.1:{server.server_port}'], check=True, timeout=30)
    finally:
        server.shutdown()
assert [item for item in calls if item[0] != '/v1/users/me'] == [
    ('/v1/auth/refresh', 'single-use'), ('/v1/auth/refresh', 'revoked')
], calls
assert len(calls) == 10, calls
print("PASS: cold starts, rotation, offline, revocation, account mismatch, logout, no recovery/login requests")
