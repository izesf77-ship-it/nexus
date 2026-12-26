//
//  AndroidSecureStore.swift
//  NexusAndroid
//
//  Keystore-backed storage for the Android session bootstrap. Registration and login
//  records are private. Kotlin (`SecureStore.kt`) encrypts it
//  with a non-exportable AndroidKeyStore AES-256-GCM key.
//

import Foundation
import NexusCore
#if os(Android)
import SkipFuse
#endif

enum AndroidSecureStore {
    struct Credentials: Sendable {
        let username: String
        let recoveryKey: String
        let autoLogin: Bool
    }

    #if os(Android)
    private static let store: AnyDynamicObject? =
        try? AnyDynamicObject(forStaticsOfClassName: "nexus.android.SecureStore")
    #endif

    private static let usernameKey = "session.username"
    private static let recoveryKeyName = "session.recoveryKey"
    private static let autoLoginKey = "session.autoLogin"

    static func load() -> Credentials? {
        #if os(Android)
        guard let store,
              let username: String = try? store.load(usernameKey),
              let recoveryKey: String = try? store.load(recoveryKeyName),
              !username.isEmpty, !recoveryKey.isEmpty else {
            return nil
        }
        let auto: String? = try? store.load(autoLoginKey)
        return Credentials(username: username, recoveryKey: recoveryKey,
                           autoLogin: auto == "1")
        #else
        return nil
        #endif
    }

    @discardableResult
    static func save(username: String, recoveryKey: String, autoLogin: Bool) -> Bool {
        #if os(Android)
        guard let store else { return false }
        let savedUser: Bool? = try? store.save(usernameKey, username)
        let savedKey: Bool? = try? store.save(recoveryKeyName, recoveryKey)
        let savedAuto: Bool? = try? store.save(autoLoginKey, autoLogin ? "1" : "0")
        return savedUser == true && savedKey == true && savedAuto == true
        #else
        return false
        #endif
    }

    // Keep only the sealed envelope, never the plaintext account seed.
    // The pair is replaced as a unit: a refresh token is single-use.
    struct Resume: Codable {
        let origin: String
        let device: String
        let username: String
        let owner: String
        var tokens: TokenPair
        var escrow: EscrowPayload
    }

    private static let resumeKey = "session.resume.v1"
    private static let resumeLock = NSLock()

    private static func readResume() -> Resume? {
        #if os(Android)
        guard let store, let value: String = try? store.load(resumeKey) else { return nil }
        return try? JSONDecoder().decode(Resume.self, from: Data(value.utf8))
        #else
        return nil
        #endif
    }

    private static func writeResume(_ record: Resume?) {
        #if os(Android)
        guard let store else { return }
        if let record, let data = try? JSONEncoder().encode(record),
           let value = String(data: data, encoding: .utf8),
           let saved: Bool = try? store.save(resumeKey, value), saved { return }
        // Never retry with an already consumed refresh token after a failed write.
        let _: Bool? = try? store.delete(resumeKey)
        #endif
    }

    static func resume(username: String, origin: String, device: String) -> Resume? {
        resumeLock.lock()
        defer { resumeLock.unlock() }
        guard let record = readResume(), record.username == username,
              record.origin == origin, record.device == device, !record.owner.isEmpty,
              !record.tokens.sessionId.isEmpty, !record.tokens.accessToken.isEmpty,
              !record.tokens.refreshToken.isEmpty else { return nil }
        return record
    }

    static func replaceResume(_ record: Resume?) {
        resumeLock.lock()
        defer { resumeLock.unlock() }
        writeResume(record)
    }

    static func rotated(_ pair: TokenPair) {
        resumeLock.lock()
        defer { resumeLock.unlock() }
        guard var record = readResume(), record.tokens.sessionId == pair.sessionId else { return }
        record.tokens = pair
        writeResume(record)
    }

    static func updateEscrow(_ escrow: EscrowPayload, owner: String) {
        resumeLock.lock()
        defer { resumeLock.unlock() }
        guard var record = readResume(), record.owner == owner else { return }
        record.escrow = escrow
        writeResume(record)
    }

    private static let registrationName = "session.registration.v1"

    static func registration() -> String? {
        #if os(Android)
        guard let store else { return nil }
        return try? store.load(registrationName)
        #else
        return nil
        #endif
    }

    static func saveRegistration(_ value: String) -> Bool {
        #if os(Android)
        guard let store else { return false }
        let ok: Bool? = try? store.save(registrationName, value)
        return ok == true
        #else
        return false
        #endif
    }

    static func discardRegistration() {
        #if os(Android)
        if let store { let _: Bool? = try? store.delete(registrationName) }
        #endif
    }

    private static let pendingName = "session.pendingRecovery"

    static func stage(_ key: String, username: String) -> Bool {
        #if os(Android)
        guard let store else { return false }
        let ok: Bool? = try? store.save(pendingName, username + ":" + key)
        return ok == true && pending(username: username) == key
        #else
        return false
        #endif
    }

    static func pending(username: String) -> String? {
        #if os(Android)
        guard let store, let value: String = try? store.load(pendingName),
              value.hasPrefix(username + ":") else { return nil }
        return String(value.dropFirst(username.count + 1))
        #else
        return nil
        #endif
    }

    static func discardPending() {
        #if os(Android)
        if let store { let _: Bool? = try? store.delete(pendingName) }
        #endif
    }

    static func setAutoLogin(_ enabled: Bool) {
        #if os(Android)
        if let store { let _: Bool? = try? store.save(autoLoginKey, enabled ? "1" : "0") }
        #endif
    }

    static func clear() {
        replaceResume(nil)
        discardRegistration()
        discardPending()
        #if os(Android)
        if let store {
            let _: Bool? = try? store.delete(usernameKey)
            let _: Bool? = try? store.delete(recoveryKeyName)
            let _: Bool? = try? store.delete(autoLoginKey)
        }
        #endif
    }
}
