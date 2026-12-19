//
//  AndroidSecureStore.swift
//  NexusAndroid
//
//  Keystore-backed storage for the Android session bootstrap. Registration and login
//  records are private. Kotlin (`SecureStore.kt`) encrypts it
//  with a non-exportable AndroidKeyStore AES-256-GCM key.
//

import Foundation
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
