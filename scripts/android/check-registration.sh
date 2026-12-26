#!/usr/bin/env bash
# Execute the Android registration transitions with offline substitutes for API and Keystore.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/main.swift" <<'SWIFT'
import Foundation
struct APIError: Error { let code: String }
struct SessionAuthError: Error {}
struct RecoveryKey {
    let raw = Data()
    let text = "offline"
    static func parse(_ value: String) -> Self? { value == "offline" ? Self() : nil }
}
enum Credential { case secret(Data) }
enum Escrow {
    static func authSecret(key: Data, username: String, crypto: Int) -> Data? { Data() }
}
enum AndroidSecureStore {
    static var writes = 0
    static var allowSave = true
    static var saved: String?
    static func discardRegistration() { saved = nil }
    static func saveRegistration(_ value: String) -> Bool {
        guard allowSave else { return false }
        saved = value
        return true
    }
    static func save(username: String, recoveryKey: String, autoLogin: Bool) -> Bool {
        precondition(username == "tester" && recoveryKey == "offline" && autoLogin)
        writes += 1
        return true
    }
}
final class Session {
    var api: Session { self }
    let baseURL = URL(string:"https://test.invalid")!
    var deviceId = "testDevice"
    struct Resent {
        let intentId: String
        let expiresIn = 600
        let resendAfter = 60
    }
    var sends = 0
    func resendRegistration(intentId: String) async throws -> Resent {
        sends += 1
        return Resent(intentId: intentId)
    }
    func restore() { if let value = AndroidSecureStore.saved { restoreRegistration(value) } }
    var authEpoch: Session { self }
    var primitives = 0, epoch = 0, logins = 0
    var isWorking = false, storedSessionAvailable = false
    var savedUsername: String?
    func begin() -> Int { epoch += 1; return epoch }
    func isCurrent(_ attempt: Int) -> Bool { epoch == attempt }
    func requireCurrentAttempt(_ attempt: Int) throws {
        if !isCurrent(attempt) { throw SessionAuthError() }
    }
    static func describe(_ error: Error) -> String { "failed" }
    struct Result { let username: String }
    func verifyRegistration(intentId: String, code: String) async throws -> Result {
        if code != "123456" { throw APIError(code: code == "000000" ? "code_expired" : "invalid_code") }
        return Result(username: "tester")
    }
    func establish(seed: Data, username: String, credential: Credential, key: RecoveryKey, attempt: Int) async throws {
        logins += 1
        if logins == 1 { throw APIError(code: "offline") }
    }
    func setup() {
        registrationKey = RecoveryKey()
        registrationSeed = Data(repeating:1, count:32)
        pendingRegistration = PendingRegistration(intentId: "test", email: "", emailMasked: "",
            username: "tester", keyText: "offline", expiresAt: Date().addingTimeInterval(600))
        persistRegistration(pendingRegistration!, verified: false)
    }
SWIFT
sed -n '/public struct PendingRegistration:/,/Шаг 1:/p; /public func verifyRegistration(code/,/MARK: - Идентификатор устройства/p' Sources/NexusAndroid/Session.swift >> "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
}
let first = Session()
first.setup()
let wrongDevice = Session()
wrongDevice.deviceId = "other"
wrongDevice.restore()
precondition(wrongDevice.pendingRegistration == nil && AndroidSecureStore.saved == nil)
AndroidSecureStore.allowSave = false
first.setup()
precondition(!first.registrationSaved && AndroidSecureStore.saved == nil)
AndroidSecureStore.allowSave = true
first.setup()
let session = Session()
session.restore()
precondition(session.pendingRegistration?.username == "tester")
let clipped = await session.verifyRegistration(code: "1234")
precondition(clipped != nil && session.epoch == 0)
let early = await session.finishRegistration()
precondition(early != nil && session.logins == 0)
let wrong = await session.verifyRegistration(code: "654321")
precondition(wrong != nil && session.pendingRegistration != nil)
let expired = await session.verifyRegistration(code: "000000")
precondition(expired != nil && session.pendingRegistration?.secondsLeft(at: Date()) == 0)
let resent = await session.resendRegistrationCode()
precondition(resent == nil && session.pendingRegistration!.secondsLeft(at: Date()) > 590)
let repeated = await session.resendRegistrationCode()
precondition(repeated != nil && session.sends == 1)
let restored = Session()
restored.restore()
precondition(restored.pendingRegistration!.resendWait(at: Date()) > 55)
precondition(restored.pendingRegistration!.resendWait(at: Date().addingTimeInterval(61)) == 0)
let ok = await session.verifyRegistration(code: "123456")
precondition(ok == nil && session.verifiedRegistration != nil && session.pendingRegistration == nil)
precondition(session.logins == 0 && AndroidSecureStore.writes == 0)
let verified = Session()
verified.restore()
precondition(verified.verifiedRegistration != nil && verified.pendingRegistration == nil && verified.logins == 0)
let failed = await session.finishRegistration()
precondition(failed != nil && session.verifiedRegistration != nil && !session.isWorking)
let success = await session.finishRegistration()
precondition(success == nil && session.verifiedRegistration == nil && session.storedSessionAvailable)
let replay = await session.finishRegistration()
precondition(replay != nil && session.logins == 2 && AndroidSecureStore.writes == 1)
precondition(AndroidSecureStore.saved == nil)
print("PASS: invalid code, resend after expiry, cooldown, restart, device binding, failed storage, explicit confirmation, retry and duplicate prevention")
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/main.swift"
cat > "$work/form.swift" <<'SWIFT'
import Foundation
SWIFT
sed -n '/^enum NXEmailAddress {/,/^}/p' Sources/NexusAndroid/Onboarding.swift >> "$work/form.swift"
cat >> "$work/form.swift" <<'SWIFT'
struct Form {
    var email: String, username: String
    var working = false
    var valid: Bool { canRequestCode }
SWIFT
sed -n '/private var usernameValid:/,/private var stepOne:/{/private var stepOne:/!p;}' Sources/NexusAndroid/Onboarding.swift >> "$work/form.swift"
cat >> "$work/form.swift" <<'SWIFT'
}
var form = Form(email: "test@example.org", username: "A_bc1")
precondition(form.valid)
for invalid in ["12345", "имяимя", "abcd", "_name", "a bc1", String(repeating: "a", count: 33)] {
    form.username = invalid
    precondition(!form.valid)
}
form.username = String(repeating: "a", count: 32)
precondition(form.valid)
for invalid in ["a@@example.org", "a@b", "a @b.org", "@example.org", "a@.example", "a@example.", "a@b..org", String(repeating: "t", count: 250) + "@b.org"] {
    form.email = invalid
    precondition(!form.valid)
}
form.email = "a@b.org"
form.working = true
precondition(!form.valid)
form.working = false
precondition(form.valid)
print("PASS: username alphabet and boundaries, malformed emails, two-field registration and busy form")
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/form.swift"
