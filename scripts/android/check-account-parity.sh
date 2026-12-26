#!/usr/bin/env bash
# Runs Android transitions against isolated state, fake prompt, API and key storage.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/main.swift" <<'SWIFT'
import Foundation
enum Phase { case signedIn, signedOut }
struct APIError: Error { let code: String }
enum ChatCryptoError: Error { case cryptoUnavailable }
struct User { let id = "u"; let username = "alice" }
struct Credentials { var username = "alice"; let recoveryKey = "old"; let autoLogin = true }
struct RecoveryKey {
    let text: String
    let raw = Data()
    static func parse(_ text: String) -> Self? { Self(text: text) }
    static func generate(using: RegistrationSecretStore) throws -> Self { Self(text: "new") }
}
enum AndroidBridge {
    static var answer = "verified"
    static func confirmRecovery(rotate: Bool, completion: (String) -> Void) { completion(answer) }
}
enum AndroidSecureStore {
    static func updateEscrow(_ value: Data, owner: String) {}
    static var record = Credentials()
    static var staged: String?
    static var writes = 0
    static var allowStage = true
    static func load() -> Credentials? { record }
    static func pending(username: String) -> String? { staged }
    static func stage(_ text: String, username: String) -> Bool {
        guard allowStage else { return false }
        staged = text
        return true
    }
    static func save(username: String, recoveryKey: String, autoLogin: Bool) -> Bool {
        precondition(staged == recoveryKey && autoLogin)
        writes += 1
        return true
    }
    static func discardPending() { staged = nil }
}
struct RegistrationSecretStore {
    static func randomData(_ n: Int) -> Data { Data(count: n) }
}
enum Escrow {
    static func authSecret(key: Data, username: String, crypto: Int) -> Data? { Data() }
    static func seal(seed: Data, username: String, key: Data, salt: Data, nonce: Data, crypto: Int) throws -> Data {
        precondition(salt.count == 32 && nonce.count == 12)
        return Data()
    }
}
final class Bridge { func keyPackage() -> Data? { Data() } }
final class Backend {
    var rotations = 0
    var offline = false
    var uploads = 0
    var available = 3
    func rotateRecovery(currentSecret: Data, newSecret: Data, escrow: Data) async throws {
        precondition(AndroidSecureStore.staged == "new")
        rotations += 1
        if offline { throw APIError(code: "timeout") }
    }
    func keyPackageStatus() async throws -> Int { available }
    func uploadKeyPackage(_ data: Data) async throws {
        if offline { throw APIError(code: "timeout") }
        uploads += 1
    }
}
final class Session {
    var phase = Phase.signedIn
    var recoveryOperation: UUID?
    var me: User? = User()
    var accountSeed: Data? = Data()
    let primitives = 0
    let api = Backend()
    let deviceId = UUID().uuidString
    var crypto: Bridge? = Bridge()
    static func describe(_ error: Error) -> String { "failure" }
SWIFT
sed -n '/    private var publishingPackages:/,/^    let presenceEvents/{ /let presenceEvents/!p; }; /MARK: - Восстановление/,/MARK: - Регистрация/p' Sources/NexusAndroid/Session.swift >> "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
    @MainActor func attempt(_ rotate: Bool) async -> String {
        await withCheckedContinuation { continuation in
            authorizeRecovery(rotate: rotate) { key, warning in
                continuation.resume(returning: key?.text ?? warning ?? "cancelled")
            }
        }
    }
}
let session = Session()
let api = session.api
AndroidBridge.answer = "cancelled"
let denied = await session.attempt(true)
precondition(denied == "cancelled" && api.rotations == 0)
AndroidBridge.answer = "verified"
AndroidSecureStore.record.username = "other"
let mismatch = await session.attempt(true)
precondition(mismatch != "new" && api.rotations == 0)
AndroidSecureStore.record.username = "alice"
let shown = await session.attempt(false)
precondition(shown == "old" && api.rotations == 0)
AndroidSecureStore.allowStage = false
let noStorage = await session.attempt(true)
precondition(noStorage != "new" && api.rotations == 0)
AndroidSecureStore.allowStage = true
let rotated = await session.attempt(true)
precondition(rotated == "new" && api.rotations == 1 && AndroidSecureStore.writes == 1)
api.offline = true
let uncertain = await session.attempt(true)
let retry = await session.attempt(true)
precondition(uncertain == "failure" && retry != "new" && api.rotations == 2 && AndroidSecureStore.staged == "new")
print("PASS: user cancellation, mismatch, read-only view, staging failure, rotation, uncertain response and duplicate prevention")
let marker = "nexus.mls.replace.u." + session.deviceId
UserDefaults.standard.set(true, forKey: marker)
await session.replenishKeyPackages()
precondition(UserDefaults.standard.bool(forKey: marker) && api.uploads == 0)
api.offline = false
await session.replenishKeyPackages()
precondition(!UserDefaults.standard.bool(forKey: marker) && api.uploads == 10)
await session.replenishKeyPackages()
precondition(api.uploads == 12)
api.available = 8
await session.replenishKeyPackages()
precondition(api.uploads == 12)
session.phase = .signedOut
api.available = 0
await session.replenishKeyPackages()
precondition(api.uploads == 12)
print("PASS: interrupted full pool, retry, partial top-up, full pool, logout")
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/main.swift"
