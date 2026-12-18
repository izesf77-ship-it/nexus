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
struct RecoveryKey { let raw = Data(); let text = "offline" }
enum Credential { case secret(Data) }
enum Escrow {
    static func authSecret(key: Data, username: String, crypto: Int) -> Data? { Data() }
}
enum AndroidSecureStore {
    static var writes = 0
    static func save(username: String, recoveryKey: String, autoLogin: Bool) -> Bool {
        precondition(username == "tester" && recoveryKey == "offline" && autoLogin)
        writes += 1
        return true
    }
}
final class Session {
    var api: Session { self }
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
    func establish(seed: Data, username: String, credential: Credential, attempt: Int) async throws {
        logins += 1
        if logins == 1 { throw APIError(code: "offline") }
    }
    func setup() {
        registrationKey = RecoveryKey()
        registrationSeed = Data()
        pendingRegistration = PendingRegistration(intentId: "test", email: "", emailMasked: "",
            username: "tester", keyText: "offline", expiresAt: Date())
    }
SWIFT
sed -n '/public struct PendingRegistration {/,/Шаг 1:/p; /public func verifyRegistration(code/,/public func resendRegistrationCode/{ /public func resendRegistrationCode/!p; }' Sources/NexusAndroid/Session.swift >> "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
}
let session = Session()
session.setup()
let early = await session.finishRegistration()
precondition(early != nil && session.logins == 0)
let wrong = await session.verifyRegistration(code: "654321")
precondition(wrong != nil && session.pendingRegistration != nil)
let expired = await session.verifyRegistration(code: "000000")
precondition(expired != nil && session.pendingRegistration == nil)
session.setup()
let ok = await session.verifyRegistration(code: "123456")
precondition(ok == nil && session.verifiedRegistration != nil && session.pendingRegistration == nil)
precondition(session.logins == 0 && AndroidSecureStore.writes == 0)
let failed = await session.finishRegistration()
precondition(failed != nil && session.verifiedRegistration != nil && !session.isWorking)
let success = await session.finishRegistration()
precondition(success == nil && session.verifiedRegistration == nil && session.storedSessionAvailable)
let replay = await session.finishRegistration()
precondition(replay != nil && session.logins == 2 && AndroidSecureStore.writes == 1)
print("PASS: invalid and expired code, verification without login, explicit confirmation, retry and duplicate prevention")
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/main.swift"
cat > "$work/form.swift" <<'SWIFT'
import Foundation
struct Form {
    var email: String, username: String, name: String
    var working = false
    var valid: Bool { canRequestCode }
SWIFT
sed -n '/private var usernameValid:/,/private var stepOne:/{/private var stepOne:/!p;}' Sources/NexusAndroid/Onboarding.swift >> "$work/form.swift"
cat >> "$work/form.swift" <<'SWIFT'
}
var form = Form(email: "test@example.org", username: "A_bc1", name: "Анна")
precondition(form.valid)
for invalid in ["12345", "имяимя", "abcd", "_name", "a bc1", String(repeating: "a", count: 33)] {
    form.username = invalid
    precondition(!form.valid)
}
form.username = String(repeating: "a", count: 32)
precondition(form.valid)
for invalid in ["a@@example.org", "a@b", "a @b.org", "@example.org", "a@.example", "a@example."] {
    form.email = invalid
    precondition(!form.valid)
}
form.email = "a@b.org"
form.working = true
precondition(!form.valid)
form.working = false
form.name = " "
precondition(!form.valid)
print("PASS: username alphabet and boundaries, malformed emails, empty name and busy form")
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/form.swift"
