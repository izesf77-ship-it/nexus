import Foundation
import Security

/// Failures that must never be resolved by silently minting a new MLS identity.
/// The Rust core only distinguishes success/failure through `nexus_last_error()`,
/// so the classification below is derived from the messages it emits in
/// `crates/nexus-crypto/src/lib.rs` and `storage.rs`. If those strings change,
/// this mapping has to change with them — the `core` case is the safe default.
enum CryptoError: LocalizedError, Equatable {
    /// The state file does not exist yet. The only case where creating a new
    /// client is correct.
    case stateAbsent
    /// The file exists but cannot be authenticated: corrupted, truncated, or
    /// encrypted under a key we no longer hold.
    case stateUnreadable(String)
    /// The state belongs to a different device identity.
    case stateForeignIdentity(String)
    /// Another process holds the state lock (usually a stale app instance).
    case stateBusy(String)
    /// The storage key could not be persisted in the Keychain.
    case keychain(String)
    /// Anything else the core reported.
    case core(String)

    var errorDescription: String? {
        switch self {
        case .stateAbsent:
            return "Локальное хранилище ключей ещё не создано"
        case .stateUnreadable:
            return "Локальное хранилище ключей повреждено или зашифровано другим ключом. Восстановить переписку на этом устройстве нельзя — можно только начать заново."
        case .stateForeignIdentity:
            return "Файл ключей принадлежит другому устройству. Это не должно происходить при обычном обновлении."
        case .stateBusy:
            return "Хранилище ключей занято другим экземпляром приложения. Закройте приложение полностью и откройте снова."
        case .keychain(let detail):
            return "Не удалось сохранить ключ шифрования в Keychain: \(detail)"
        case .core(let detail):
            return "Ошибка криптоядра: \(detail)"
        }
    }

    /// True only for the one state that a fresh install legitimately hits.
    var isFirstRun: Bool {
        if case .stateAbsent = self { return true }
        return false
    }
}

/// Swift wrapper over the C ABI in include/nexus_crypto.h. MLS is never
/// reimplemented in Swift; all crypto state lives in the Rust core.
final class CryptoBridge {
    private var handle: OpaquePointer?
    let deviceId: String

    /// Opens the persistent MLS client, creating it only when no state exists.
    /// Any other failure is thrown: a new client would silently discard the
    /// device's cryptographic identity and every group it belongs to.
    init(deviceId: String) throws {
        self.deviceId = deviceId

        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nexus", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("\(deviceId).state").path
        let key = try CryptoBridge.loadOrCreateStorageKey()

        var client: OpaquePointer?
        let rc = CryptoBridge.open(deviceId: deviceId, path: path, key: key, out: &client)
        if rc == 0 {
            self.handle = client
            return
        }

        let message = CryptoBridge.lastError()
        let failure = CryptoBridge.classify(message)

        // Create only when the core reports that no state exists. A corrupt or
        // foreign state must stop the app, not be overwritten.
        guard failure.isFirstRun else { throw failure }

        var created: OpaquePointer?
        let createRC = CryptoBridge.create(deviceId: deviceId, path: path, key: key, out: &created)
        if createRC != 0 {
            let createMessage = CryptoBridge.lastError()
            // A concurrent launch may have created the file between open and
            // create; in that case reopening is the correct recovery.
            if CryptoBridge.open(deviceId: deviceId, path: path, key: key, out: &created) == 0 {
                self.handle = created
                return
            }
            throw CryptoBridge.classify(createMessage)
        }
        self.handle = created
    }

    deinit {
        if let handle { nexus_client_free(handle) }
    }

    // MARK: - C ABI plumbing

    private static func open(deviceId: String, path: String, key: Data, out: inout OpaquePointer?) -> Int32 {
        path.withCString { p in
            key.withUnsafeBytes { kb in
                deviceId.withCString { id in
                    nexus_client_open(
                        UnsafeRawPointer(id).assumingMemoryBound(to: UInt8.self), deviceId.utf8.count,
                        UnsafeRawPointer(p).assumingMemoryBound(to: UInt8.self), path.utf8.count,
                        kb.bindMemory(to: UInt8.self).baseAddress, 32,
                        &out)
                }
            }
        }
    }

    private static func create(deviceId: String, path: String, key: Data, out: inout OpaquePointer?) -> Int32 {
        path.withCString { p in
            key.withUnsafeBytes { kb in
                deviceId.withCString { id in
                    nexus_client_create(
                        UnsafeRawPointer(id).assumingMemoryBound(to: UInt8.self), deviceId.utf8.count,
                        UnsafeRawPointer(p).assumingMemoryBound(to: UInt8.self), path.utf8.count,
                        kb.bindMemory(to: UInt8.self).baseAddress, 32,
                        &out)
                }
            }
        }
    }

    /// Maps the core's error strings onto actionable cases.
    static func classify(_ message: String) -> CryptoError {
        let lower = message.lowercased()
        if lower.contains("state has no metadata") {
            return .stateAbsent
        }
        if lower.contains("another device identity") {
            return .stateForeignIdentity(message)
        }
        if lower.contains("already open by another writer") {
            return .stateBusy(message)
        }
        if lower.contains("authentication failed")
            || lower.contains("truncated")
            || lower.contains("bad state magic")
            || lower.contains("corrupted") {
            return .stateUnreadable(message)
        }
        return .core(message)
    }

    // MARK: - MLS operations

    func keyPackage() -> Data? {
        guard let handle else { return nil }
        var buf = NexusBuf(ptr: nil, len: 0)
        guard nexus_key_package(handle, &buf) == 0, let ptr = buf.ptr else { return nil }
        defer { nexus_buf_free(buf) }
        return Data(bytes: ptr, count: buf.len)
    }

    func createGroup(_ groupId: String) -> Bool {
        guard let handle else { return false }
        var epoch: UInt64 = 0
        let bytes = Array(groupId.utf8)
        return nexus_create_group(handle, bytes, bytes.count, &epoch) == 0
    }

    func addMember(groupId: String, keyPackage: Data) -> MemberAddition? {
        guard let handle else { return nil }
        let gid = Array(groupId.utf8)
        var buf = NexusBuf(ptr: nil, len: 0)
        let rc = keyPackage.withUnsafeBytes { kp in
            nexus_add_member(handle, gid, gid.count,
                             kp.bindMemory(to: UInt8.self).baseAddress, keyPackage.count, &buf)
        }
        guard rc == 0, let ptr = buf.ptr else {
            NexusLog.error("add_member: \(CryptoBridge.lastError())")
            return nil
        }
        defer { nexus_buf_free(buf) }

        // FFI отдаёт JSON {"commit": b64, "welcome": b64, "epoch": n}.
        let json = Data(bytes: ptr, count: buf.len)
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let commitB64 = object["commit"] as? String,
              let welcomeB64 = object["welcome"] as? String,
              let commit = Data(base64Encoded: commitB64),
              let welcome = Data(base64Encoded: welcomeB64)
        else {
            NexusLog.error("add_member: не удалось разобрать ответ")
            return nil
        }
        return MemberAddition(commit: commit, welcome: welcome)
    }

    /// Принять welcome и войти в группу (вторая сторона диалога).
    func joinGroup(groupId: String, welcome: Data) -> Bool {
        guard let handle else { return false }
        let gid = Array(groupId.utf8)
        var epoch: UInt64 = 0
        let rc = welcome.withUnsafeBytes { w in
            nexus_join_group(handle, gid, gid.count,
                             w.bindMemory(to: UInt8.self).baseAddress, welcome.count, &epoch)
        }
        if rc != 0 { NexusLog.error("join_group: \(CryptoBridge.lastError())") }
        return rc == 0
    }

    /// nil — группы на этом устройстве ещё нет.
    func epoch(groupId: String) -> UInt64? {
        guard let handle else { return nil }
        let gid = Array(groupId.utf8)
        var epoch: UInt64 = 0
        guard nexus_epoch(handle, gid, gid.count, &epoch) == 0 else { return nil }
        return epoch
    }

    /// Identities of the current group members. Used to verify that a group is
    /// actually usable before encrypting anything into it — an MLS group with
    /// only ourselves produces ciphertext nobody else can read.
    func members(groupId: String) -> [String] {
        guard let handle else { return [] }
        let gid = Array(groupId.utf8)
        var buf = NexusBuf(ptr: nil, len: 0)
        guard nexus_members_json(handle, gid, gid.count, &buf) == 0, let ptr = buf.ptr else { return [] }
        defer { nexus_buf_free(buf) }
        let json = Data(bytes: ptr, count: buf.len)
        guard let array = try? JSONSerialization.jsonObject(with: json) as? [String] else { return [] }
        return array
    }

    /// Roster with leaf indices. A removal commit addresses a leaf, not a
    /// person, so the client has to map a user's devices to leaves first.
    func memberLeaves(groupId: String) -> [MLSMember] {
        guard let handle else { return [] }
        let gid = Array(groupId.utf8)
        var buf = NexusBuf(ptr: nil, len: 0)
        guard nexus_member_leaves_json(handle, gid, gid.count, &buf) == 0, let ptr = buf.ptr else {
            return []
        }
        defer { nexus_buf_free(buf) }
        let json = Data(bytes: ptr, count: buf.len)
        guard let rows = try? JSONSerialization.jsonObject(with: json) as? [[String: Any]] else {
            return []
        }
        return rows.compactMap { row in
            guard let leaf = row["leaf_index"] as? Int,
                  let identity = row["identity"] as? String else { return nil }
            return MLSMember(leafIndex: UInt32(leaf), identity: identity)
        }
    }

    /// Produces the commit that drops a leaf and merges it locally. Returns nil
    /// when this device is not in the group or the leaf is unknown.
    func removeMember(groupId: String, leafIndex: UInt32) -> Data? {
        guard let handle else { return nil }
        let gid = Array(groupId.utf8)
        var buf = NexusBuf(ptr: nil, len: 0)
        guard nexus_remove_member(handle, gid, gid.count, leafIndex, &buf) == 0,
              let ptr = buf.ptr else {
            NexusLog.error("remove_member: \(CryptoBridge.lastError())")
            return nil
        }
        defer { nexus_buf_free(buf) }
        return Data(bytes: ptr, count: buf.len)
    }

    func encrypt(groupId: String, plaintext: Data) -> Data? {
        guard let handle else { return nil }
        let gid = Array(groupId.utf8)
        var buf = NexusBuf(ptr: nil, len: 0)
        let rc = plaintext.withUnsafeBytes { pt in
            nexus_encrypt(handle, gid, gid.count,
                          pt.bindMemory(to: UInt8.self).baseAddress, plaintext.count, &buf)
        }
        guard rc == 0, let ptr = buf.ptr else {
            NexusLog.error("encrypt: \(CryptoBridge.lastError())")
            return nil
        }
        defer { nexus_buf_free(buf) }
        return Data(bytes: ptr, count: buf.len)
    }

    /// Returns (kind, plaintext). kind 0 = application, 1 = proposal, 2 = commit.
    func process(groupId: String, message: Data) -> (Int32, Data)? {
        guard let handle else { return nil }
        let gid = Array(groupId.utf8)
        var kind: Int32 = -1
        var buf = NexusBuf(ptr: nil, len: 0)
        let rc = message.withUnsafeBytes { msg in
            nexus_process(handle, gid, gid.count,
                          msg.bindMemory(to: UInt8.self).baseAddress, message.count, &kind, &buf)
        }
        guard rc == 0 else {
            NexusLog.error("process: \(CryptoBridge.lastError())")
            return nil
        }
        defer { nexus_buf_free(buf) }
        let data = buf.ptr.map { Data(bytes: $0, count: buf.len) } ?? Data()
        return (kind, data)
    }

    // MARK: - Storage key

    private static func loadOrCreateStorageKey() throws -> Data {
        if let data = KeychainStore.load("mlsStorageKey") {
            guard data.count == 32 else {
                throw CryptoError.keychain("длина ключа \(data.count) вместо 32")
            }
            return data
        }
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, 32, base)
        }
        guard status == errSecSuccess else {
            throw CryptoError.keychain("SecRandomCopyBytes OSStatus \(status)")
        }
        do {
            try KeychainStore.saveVerified(key, for: "mlsStorageKey")
        } catch {
            throw CryptoError.keychain(error.localizedDescription)
        }
        return key
    }

    /// Explicit, user-initiated reset. Never called automatically: it destroys
    /// the device's MLS identity and all local group state.
    static func destroyState(deviceId: String) throws {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nexus", isDirectory: true)
        for name in ["\(deviceId).state", "\(deviceId).lock"] {
            let url = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
        KeychainStore.delete("mlsStorageKey")
    }

    static func lastError() -> String {
        guard let c = nexus_last_error() else { return "unknown" }
        return String(cString: c)
    }

    /// Удаляет локальное MLS-состояние устройства. Вызывается только когда
    /// меняется ключ аккаунта: состояние принадлежит прежней личности, и
    /// открывать его новым ключом нельзя. Обычный вход и выход этого не
    /// касаются.
    static func discardState(deviceId: String) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nexus", isDirectory: true)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(deviceId).state"))
        KeychainStore.delete("mlsStorageKey")
    }
}

enum NexusLog {
    static func error(_ message: String) {
        // Never log ciphertext or keys.
        NSLog("[NEXUS] %@", message)
    }
}

extension Array where Element == UInt8 {
    var data: Data { Data(self) }
}
