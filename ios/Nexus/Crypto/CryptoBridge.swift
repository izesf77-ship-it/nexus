import Foundation
import Security

/// Swift wrapper over the C ABI in include/nexus_crypto.h. MLS is never
/// reimplemented in Swift; all crypto state lives in the Rust core.
final class CryptoBridge {
    private var handle: OpaquePointer?
    let deviceId: String

    init(deviceId: String) {
        self.deviceId = deviceId
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nexus", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("\(deviceId).state").path
        let key = CryptoBridge.loadOrCreateStorageKey()
        var client: OpaquePointer?
        let rc = path.withCString { p in
            key.withUnsafeBytes { kb in
                deviceId.withCString { id in
                    nexus_client_open(
                        UnsafeRawPointer(id).assumingMemoryBound(to: UInt8.self), deviceId.utf8.count,
                        UnsafeRawPointer(p).assumingMemoryBound(to: UInt8.self), path.utf8.count,
                        kb.bindMemory(to: UInt8.self).baseAddress, 32,
                        &client)
                }
            }
        }
        if rc != 0 {
            var created: OpaquePointer?
            let rc2 = path.withCString { p in
                key.withUnsafeBytes { kb in
                    deviceId.withCString { id in
                        nexus_client_create(
                            UnsafeRawPointer(id).assumingMemoryBound(to: UInt8.self), deviceId.utf8.count,
                            UnsafeRawPointer(p).assumingMemoryBound(to: UInt8.self), path.utf8.count,
                            kb.bindMemory(to: UInt8.self).baseAddress, 32,
                            &created)
                    }
                }
            }
            if rc2 != 0 { NexusLog.error("crypto init: \(CryptoBridge.lastError())") }
            client = created
        }
        self.handle = client
    }

    deinit {
        if let handle { nexus_client_free(handle) }
    }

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

    func addMember(groupId: String, keyPackage: Data) -> Data? {
        guard let handle else { return nil }
        let gid = Array(groupId.utf8)
        var buf = NexusBuf(ptr: nil, len: 0)
        let rc = keyPackage.withUnsafeBytes { kp in
            nexus_add_member(handle, gid, gid.count,
                             kp.bindMemory(to: UInt8.self).baseAddress, keyPackage.count, &buf)
        }
        guard rc == 0, let ptr = buf.ptr else { return nil }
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
        guard rc == 0, let ptr = buf.ptr else { return nil }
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
        guard rc == 0 else { return nil }
        defer { nexus_buf_free(buf) }
        let data = buf.ptr.map { Data(bytes: $0, count: buf.len) } ?? Data()
        return (kind, data)
    }

    private static func loadOrCreateStorageKey() -> Data {
        if let data = KeychainStore.load("mlsStorageKey"), data.count == 32 { return data }
        var key = Data(count: 32)
        _ = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        try? KeychainStore.save(key, for: "mlsStorageKey")
        return key
    }

    static func lastError() -> String {
        guard let c = nexus_last_error() else { return "unknown" }
        return String(cString: c)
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
