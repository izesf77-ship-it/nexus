import Foundation
// In the SwiftPM targets (iOS prebuild and Android) the C ABI arrives as a
// module. The Xcode app target instead sees the same header through its
// bridging header, where this module does not exist — hence the check.
#if canImport(NexusCryptoBridge)
import NexusCryptoBridge
#endif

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

/// One leaf of the MLS roster, parsed from the core's JSON.
///
/// `identity` is the device id the leaf was created from. It is validated as
/// UTF-8 exactly (never lossily repaired), so a malformed core response cannot
/// silently turn one device into another — or into an empty string.
struct MLSRosterEntry: Equatable {
    /// MLS leaf index. A removal commit addresses a leaf, not a person.
    let leafIndex: UInt32
    /// Raw MLS BasicCredential identity, strictly UTF-8 decoded (device id).
    let identity: String
    /// Ed25519 signature key bytes when the source carries them
    /// (`nexus_members_json` does; the legacy leaf endpoint does not).
    let signatureKey: Data?
}

/// Failure classes of a strict roster read.
///
/// The strict path never returns a partial roster and never returns an empty
/// array as an error substitute: one bad entry fails the whole read closed.
/// An actually empty MLS group is a valid state and does return `[]`.
enum MLSRosterError: LocalizedError, Equatable {
    /// The MLS core is not open on this device.
    case coreUnavailable
    /// The core reported an FFI error (unknown group, corrupt state, ...).
    case core(String)
    /// The core's JSON response could not be parsed or was truncated.
    case malformedJSON(String)
    /// A roster object is missing a required key or has a wrong-typed value.
    case invalidEntry(String)
    /// Identity bytes are not valid UTF-8; they must never be lossily repaired.
    case invalidUTF8(leafIndex: UInt32)

    var errorDescription: String? {
        switch self {
        case .coreUnavailable:
            return "Криптоядро MLS не открыто на этом устройстве"
        case .core(let detail):
            return "Ошибка MLS-ядра при чтении состава группы: \(detail)"
        case .malformedJSON(let detail):
            return "Ответ MLS-ядра о составе группы повреждён: \(detail)"
        case .invalidEntry(let detail):
            return "Некорректная запись состава MLS-группы: \(detail)"
        case .invalidUTF8(let leafIndex):
            return "Идентификатор устройства (лист MLS \(leafIndex)) не является корректной UTF-8 строкой"
        }
    }
}

/// Swift wrapper over the C ABI in include/nexus_crypto.h. MLS is never
/// reimplemented in Swift; all crypto state lives in the Rust core.
final class CryptoBridge {
    private var handle: OpaquePointer?
    let deviceId: String
    /// True only when this instance had to create a brand-new state file.
    /// A reinstall (or any other loss of the MLS store) creates a fresh
    /// identity with no groups and no private KeyPackages, even though the
    /// account's old public KeyPackages are still on the server; callers must
    /// republish a full one-time pool before anyone can add this device again.
    private(set) var didCreateFreshState = false
    /// Платформенный сейф для ключа хранилища. Инжектируется, чтобы один и тот
    /// же код MLS работал и на iOS (Keychain), и на Android (Keystore).
    private let keys: SecretStore

    /// Opens the persistent MLS client, creating it only when no state exists.
    /// Any other failure is thrown: a new client would silently discard the
    /// device's cryptographic identity and every group it belongs to.
    init(deviceId: String, keys: SecretStore) throws {
        self.deviceId = deviceId
        self.keys = keys

        let dir = try NexusPaths.appDirectory()
        let path = dir.appendingPathComponent("\(deviceId).state").path
        let key = try loadOrCreateStorageKey()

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
        self.didCreateFreshState = true
    }

    deinit {
        if let handle { nexus_client_free(handle) }
    }

    // MARK: - In-memory core (XCTest only)

    /// In-memory MLS core: no state file, no Keychain, nothing persisted. It
    /// lets the roster contract run through the real C ABI (empty group,
    /// two-member group, FFI error) without an app session. Never used by the
    /// app itself — a real device always opens its persistent state above.
    static func inMemoryForTests(deviceId: String) -> CryptoBridge? {
        let id = Array(deviceId.utf8)
        var out: OpaquePointer?
        guard nexus_client_new(id, id.count, &out) == 0, let handle = out else {
            NexusLog.error("inMemoryForTests: \(CryptoBridge.lastError())")
            return nil
        }
        return CryptoBridge(inMemoryHandle: handle, deviceId: deviceId)
    }

    private init(inMemoryHandle: OpaquePointer, deviceId: String) {
        self.handle = inMemoryHandle
        self.deviceId = deviceId
        self.keys = EphemeralSecretStore()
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

        // Ядро сериализует `Vec<u8>` как JSON-массив байт (контракт зафиксирован
        // в crates/nexus-crypto/tests/call_keys.rs), а переносимые хосты/старые
        // сборки могут прислать те же поля строками base64. Принимаем обе формы:
        // успешный add_member уже сдвинул epoch в ядре, поэтому ошибка разбора
        // здесь — это потерянный Commit, а не «ничего не произошло».
        let json = Data(bytes: ptr, count: buf.len)
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let commit = CryptoBridge.decodePayloadBytes(object["commit"]),
              let welcome = CryptoBridge.decodePayloadBytes(object["welcome"])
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

    // MARK: - Per-call E2EE media keys (MLS exporter)
    //
    // Only the Rust core derives call keys; Swift never reimplements the KDF.
    // The contract (docs/calls/E2EE.md):
    //   1. exportCallKeyMaterial — derive locally before connecting media;
    //   2. callKeyEnvelope       — send the confirmation as the plaintext of an
    //                              MLS application message (never over REST/WS);
    //   3. acceptCallKeyEnvelope — verify the peer's envelope (fail closed);
    //   4. retireCallKey         — terminal call state, never derive again.
    //
    // Fail-closed rule: every failure throws NXCallKeyError. There is no
    // `nil`/empty-key "keep going" path — the call layer must end the call
    // instead of publishing unencrypted media.

    /// Derives the per-call media key from the current MLS epoch without the
    /// peer's confirmation. `expectedEpoch` pins the MLS epoch that was
    /// confirmed when the call was set up; an epoch mismatch rotates/fails
    /// instead of silently using another key (docs/calls/E2EE.md §3.7, §5.5).
    func exportCallKeyMaterial(groupId: String, callId: String,
                               expectedEpoch: UInt64?) throws -> NXCallKeyMaterial {
        guard let handle else { throw NXCallKeyError.core("Криптоядро не открыто") }
        let gid = Array(groupId.utf8)
        let cid = Array(callId.utf8)
        var out = NexusBuf(ptr: nil, len: 0)
        var epoch: UInt64 = 0
        let rc: Int32
        if var expected = expectedEpoch {
            rc = nexus_export_call_key(handle, gid, gid.count, cid, cid.count,
                                       &expected, &out, &epoch)
        } else {
            rc = nexus_export_call_key(handle, gid, gid.count, cid, cid.count,
                                       nil, &out, &epoch)
        }
        guard rc == 0 else {
            throw NXCallKeyError.classify(CryptoBridge.lastError())
        }
        return try CryptoBridge.takeCallKey(out, epoch: epoch, callId: callId)
    }

    /// Builds the v1 `NXEK` call-key envelope. The returned bytes MUST be sent
    /// as the plaintext of an MLS application message (`encrypt`), exactly like
    /// a chat payload, and the caller must let them go after sending: do not
    /// log, persist or put them in UI state. Failure throws (no partial state).
    func callKeyEnvelope(groupId: String, callId: String,
                         expectedEpoch: UInt64?) throws -> Data {
        guard let handle else { throw NXCallKeyError.core("Криптоядро не открыто") }
        let gid = Array(groupId.utf8)
        let cid = Array(callId.utf8)
        var out = NexusBuf(ptr: nil, len: 0)
        let rc: Int32
        if var expected = expectedEpoch {
            rc = nexus_call_key_envelope(handle, gid, gid.count, cid, cid.count,
                                         &expected, &out)
        } else {
            rc = nexus_call_key_envelope(handle, gid, gid.count, cid, cid.count,
                                         nil, &out)
        }
        guard rc == 0 else {
            throw NXCallKeyError.classify(CryptoBridge.lastError())
        }
        defer { nexus_secure_buf_free(out) }
        guard let ptr = out.ptr, out.len > 0 else {
            throw NXCallKeyError.core("call key: пустой конверт")
        }
        return Data(bytes: ptr, count: out.len)
    }

    /// Verifies a peer's envelope received as MLS application-message plaintext
    /// and returns the locally derived key. The embedded key is never adopted:
    /// epoch, roster digest, key bytes and confirmation tag must all match this
    /// device's own derivation, otherwise the call fails closed.
    func acceptCallKeyEnvelope(groupId: String, callId: String,
                               envelope: Data) throws -> NXCallKeyMaterial {
        guard let handle else { throw NXCallKeyError.core("Криптоядро не открыто") }
        let gid = Array(groupId.utf8)
        let cid = Array(callId.utf8)
        var out = NexusBuf(ptr: nil, len: 0)
        var epoch: UInt64 = 0
        let rc = envelope.withUnsafeBytes { env in
            nexus_accept_call_key_envelope(handle, gid, gid.count, cid, cid.count,
                                           env.bindMemory(to: UInt8.self).baseAddress,
                                           envelope.count, &out, &epoch)
        }
        guard rc == 0 else {
            throw NXCallKeyError.classify(CryptoBridge.lastError())
        }
        return try CryptoBridge.takeCallKey(out, epoch: epoch, callId: callId)
    }

    /// Marks the call as used on every terminal transition (hangup/reject/
    /// cancel/timeout/failed). Idempotent; afterwards deriving or accepting a
    /// key for this `call_id` is an error. Works even when the key was never
    /// derived in this process.
    func retireCallKey(callId: String) throws {
        guard let handle else { throw NXCallKeyError.core("Криптоядро не открыто") }
        let cid = Array(callId.utf8)
        guard nexus_retire_call_key(handle, cid, cid.count) == 0 else {
            throw NXCallKeyError.classify(CryptoBridge.lastError())
        }
    }

    /// Compatibility accessor used by `NXCallService`/`NexusApp` today: the raw
    /// 32-byte MLS key for the current epoch as `Data?`. Prefer
    /// `exportCallKeyMaterial` (epoch binding, throws, zeroizable). The
    /// returned `Data` is a copy the caller must zero (see CallService).
    func exportCallKey(groupId: String, callId: String) -> Data? {
        guard let key = try? exportCallKeyMaterial(groupId: groupId, callId: callId,
                                                   expectedEpoch: nil) else { return nil }
        return key.copyRawKeyAndZeroize()
    }

    /// Epoch-pinned variant of the compatibility accessor.
    func exportCallKey(groupId: String, callId: String,
                       expectedEpoch: UInt64?) -> Data? {
        guard let key = try? exportCallKeyMaterial(groupId: groupId, callId: callId,
                                                   expectedEpoch: expectedEpoch) else { return nil }
        return key.copyRawKeyAndZeroize()
    }

    // MARK: - Android key transport (base64url)

    /// Android transport encoding of the per-call key for the Kotlin bridge
    /// (`AndroidLiveKit.launchCall(e2eeKeyBase64URL:)` → `LiveKitBridge.launchCall`
    /// → `LiveKitE2EE`). The **SDK material is always the raw 32 bytes** on both
    /// platforms (iOS `BaseKeyProvider.setKey(keyData:)`); Android's stock
    /// `BaseKeyProvider.setSharedKey` only takes a `String` and would UTF-8 it
    /// into the frame cryptor, so the Kotlin bridge decodes this base64url (no
    /// padding) string back into raw bytes and installs them via
    /// `provider.rtcKeyProvider.setSharedKey`. The string is key material: hand
    /// it over immediately and never log/store it (a Swift `String` cannot be
    /// zeroized).
    func exportCallKeyBase64URL(groupId: String, callId: String) -> String? {
        guard let key = try? exportCallKeyMaterial(groupId: groupId, callId: callId,
                                                   expectedEpoch: nil) else { return nil }
        return key.base64URLKeyString
    }

    /// Epoch-pinned transport string (rotation/reconnect path).
    func exportCallKeyBase64URL(groupId: String, callId: String,
                                expectedEpoch: UInt64?) -> String? {
        guard let key = try? exportCallKeyMaterial(groupId: groupId, callId: callId,
                                                   expectedEpoch: expectedEpoch) else { return nil }
        return key.base64URLKeyString
    }

    /// Verified peer envelope as the Android transport string (receiving side of
    /// the handshake). Same raw-32-bytes contract once the Kotlin bridge decodes
    /// it.
    func acceptCallKeyEnvelopeBase64URL(groupId: String, callId: String,
                                        envelope: Data) -> String? {
        guard let key = try? acceptCallKeyEnvelope(groupId: groupId, callId: callId,
                                                   envelope: envelope) else { return nil }
        return key.base64URLKeyString
    }

    /// Copies a 32-byte FFI key buffer into an owned material object and wipes
    /// the C buffer zeroized (`nexus_secure_buf_free`), including on length
    /// errors.
    private static func takeCallKey(_ out: NexusBuf, epoch: UInt64,
                                    callId: String) throws -> NXCallKeyMaterial {
        defer { nexus_secure_buf_free(out) }
        guard out.ptr != nil, out.len == 32 else {
            throw NXCallKeyError.core("call key: FFI вернул \(out.len) байт вместо 32")
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        if let source = out.ptr {
            bytes.withUnsafeMutableBytes { destination in
                if let base = destination.baseAddress {
                    base.copyMemory(from: UnsafeRawPointer(source), byteCount: 32)
                }
            }
        }
        return NXCallKeyMaterial(rawKey: bytes, epoch: epoch, callId: callId)
    }

    /// Recognises and parses the header of a call-key control envelope among
    /// MLS application-message plaintexts. The chat/message path MUST route
    /// these to the call layer and never append them to history or render them
    /// (docs/calls/E2EE.md §5.1). `nil` means "not a call envelope / malformed".
    static func parseCallKeyEnvelope(_ plaintext: Data) -> NXCallKeyEnvelope? {
        guard plaintext.count >= 18 else { return nil }
        return plaintext.withUnsafeBytes { raw -> NXCallKeyEnvelope? in
            guard raw.count >= 18,
                  raw[0] == UInt8(ascii: "N"), raw[1] == UInt8(ascii: "X"),
                  raw[2] == UInt8(ascii: "E"), raw[3] == UInt8(ascii: "K"),
                  raw[4] == CryptoBridge.callKeyEnvelopeVersion,
                  raw[5] == CryptoBridge.callKeyEnvelopeKind else { return nil }
            let epoch = (6..<14).reduce(UInt64(0)) { ($0 << 8) | UInt64(raw[$1]) }
            let groupLength = (Int(raw[14]) << 8) | Int(raw[15])
            let callLength = (Int(raw[16]) << 8) | Int(raw[17])
            guard groupLength > 0,
                  groupLength <= CryptoBridge.maxCallKeyGroupIdLength,
                  callLength > 0,
                  callLength <= CryptoBridge.maxCallKeyCallIdLength else { return nil }
            // 18 header + ids + roster(32) + key(32) + confirmation(32).
            let total = 18 + groupLength + callLength + 96
            guard raw.count == total else { return nil }
            let groupStart = 18
            let callStart = groupStart + groupLength
            let groupId = String(decoding: raw[groupStart..<callStart], as: UTF8.self)
            let callId = String(decoding: raw[callStart..<(callStart + callLength)],
                                as: UTF8.self)
            return NXCallKeyEnvelope(groupId: groupId, callId: callId, epoch: epoch)
        }
    }

    /// `true` when an MLS application plaintext is a call-key control message
    /// and therefore not a chat message.
    static func isCallKeyEnvelope(_ plaintext: Data) -> Bool {
        parseCallKeyEnvelope(plaintext) != nil
    }

    /// Transport encoding of the per-call key: base64url with no padding of the
    /// raw 32 bytes. Key material itself is the raw 32 bytes on both platforms
    /// (iOS `setKey(keyData:)`, Android `rtcKeyProvider.setSharedKey`); base64url
    /// exists only because the Swift→Kotlin bridge carries strings
    /// (AnyDynamicObject/Intent extras) and cannot transport arbitrary binary
    /// safely. Never confuse the two: passing this string's UTF-8 bytes to a
    /// stock `BaseKeyProvider.setSharedKey` would give the SDK 43 wrong bytes on
    /// Android and break interop (docs/calls/E2EE.md §7.2).
    static func base64URLNoPadding(_ bytes: [UInt8]) -> String {
        let base64 = Data(bytes).base64EncodedString()
        return base64
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // Envelope v1 constants (docs/calls/E2EE.md §4.1).
    static let callKeyEnvelopeVersion: UInt8 = 1
    static let callKeyEnvelopeKind: UInt8 = 1
    static let maxCallKeyGroupIdLength = 1024
    static let maxCallKeyCallIdLength = 128

    // MARK: - Roster (strict contract)
    //
    // `nexus_members_json` is `[{leaf_index, identity, signature_key}]` where
    // `identity` is the RAW credential bytes as a JSON number array — lossless,
    // so this Swift layer can validate UTF-8 itself. `nexus_member_leaves_json`
    // emits the same leaves with `identity` as a string produced by Rust's
    // `from_utf8_lossy`, i.e. invalid bytes are already replaced by U+FFFD and
    // cannot be distinguished from a real id; that endpoint is therefore NOT
    // used by the strict path (the parser still accepts its shape so legacy
    // responses and tests go through identical validation).

    /// Strict roster read. Throws instead of returning a partial or empty
    /// roster; an actually empty MLS group returns `[]`, a failure never does.
    func rosterStrict(groupId: String) throws -> [MLSRosterEntry] {
        guard let handle else { throw MLSRosterError.coreUnavailable }
        let gid = Array(groupId.utf8)
        var buf = NexusBuf(ptr: nil, len: 0)
        guard nexus_members_json(handle, gid, gid.count, &buf) == 0 else {
            throw MLSRosterError.core(CryptoBridge.lastError())
        }
        guard let ptr = buf.ptr else {
            throw MLSRosterError.malformedJSON("ядро вернуло пустой буфер состава")
        }
        defer { nexus_buf_free(buf) }
        return try CryptoBridge.parseRosterJSON(Data(bytes: ptr, count: buf.len))
    }

    /// Device identities of the current group members, strictly parsed.
    /// Same set and order as `rosterStrict(...).map(\.identity)`.
    func memberIdentities(groupId: String) throws -> [String] {
        try rosterStrict(groupId: groupId).map(\.identity)
    }

    /// Roster with leaf indices, strictly parsed. A removal commit addresses a
    /// leaf, not a person, so the client has to map devices to leaves first.
    func memberLeavesStrict(groupId: String) throws -> [MLSMember] {
        try rosterStrict(groupId: groupId).map {
            MLSMember(leafIndex: $0.leafIndex, identity: $0.identity)
        }
    }

    /// Identities of the current group members. Used to verify that a group is
    /// actually usable before encrypting anything into it — an MLS group with
    /// only ourselves produces ciphertext nobody else can read.
    ///
    /// Non-throwing source-compatible wrapper kept for existing call sites. It
    /// runs the same strict parser as `memberIdentities`; a failure is logged
    /// with the raw core/JSON reason and returns `[]`. Callers treat an empty
    /// roster as "not usable", so this still fails closed — it just cannot
    /// propagate the reason. New security-critical code should use the
    /// throwing API above.
    func members(groupId: String) -> [String] {
        do {
            return try memberIdentities(groupId: groupId)
        } catch {
            NexusLog.error("members(\(groupId)): \(error.localizedDescription)")
            return []
        }
    }

    /// Roster with leaf indices, non-throwing source-compatible wrapper. Same
    /// strict parser: a bad entry fails the whole read (logged) instead of
    /// silently dropping that row, so a partial roster is never returned.
    func memberLeaves(groupId: String) -> [MLSMember] {
        do {
            return try memberLeavesStrict(groupId: groupId)
        } catch {
            NexusLog.error("memberLeaves(\(groupId)): \(error.localizedDescription)")
            return []
        }
    }

    // MARK: - Strict roster JSON parsing

    /// Parses roster JSON into validated entries. Accepted shapes:
    ///  * `nexus_members_json`: `identity` is a JSON number array of raw bytes
    ///    and `signature_key` is a byte array (the strict path);
    ///  * `nexus_member_leaves_json`: `identity` is a string and there is no
    ///    `signature_key`.
    ///
    /// One malformed row throws (`MLSRosterError`) — no row is ever dropped.
    /// Internal so XCTest can cover the parser without a live MLS group.
    static func parseRosterJSON(_ data: Data) throws -> [MLSRosterEntry] {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw MLSRosterError.malformedJSON("JSON не разобрался: \(error.localizedDescription)")
        }
        guard let rows = root as? [Any] else {
            throw MLSRosterError.malformedJSON("ожидался массив листьев MLS")
        }
        var entries: [MLSRosterEntry] = []
        entries.reserveCapacity(rows.count)
        for (position, element) in rows.enumerated() {
            guard let row = element as? [String: Any] else {
                throw MLSRosterError.invalidEntry("лист \(position): ожидался объект")
            }
            guard let rawLeaf = row["leaf_index"] else {
                throw MLSRosterError.invalidEntry("лист \(position): нет leaf_index")
            }
            guard let leafIndex = uint32Value(rawLeaf) else {
                throw MLSRosterError.invalidEntry(
                    "лист \(position): leaf_index не является 32-битным числом")
            }
            guard let rawIdentity = row["identity"] else {
                throw MLSRosterError.invalidEntry("лист \(leafIndex): нет identity")
            }
            let identity: String
            if let string = rawIdentity as? String {
                // Legacy `member_leaves_json` shape. Rust already replaced
                // invalid bytes with U+FFFD; a replacement character here means
                // the raw identity was not UTF-8, so this is not a device id.
                guard !string.contains("\u{FFFD}") else {
                    throw MLSRosterError.invalidUTF8(leafIndex: leafIndex)
                }
                identity = string
            } else {
                guard let bytes = decodeByteArray(rawIdentity) else {
                    throw MLSRosterError.invalidEntry(
                        "лист \(leafIndex): identity не массив байт и не строка")
                }
                guard let decoded = String(data: bytes, encoding: .utf8) else {
                    throw MLSRosterError.invalidUTF8(leafIndex: leafIndex)
                }
                identity = decoded
            }
            let signatureKey: Data?
            if let rawSignature = row["signature_key"] {
                guard let bytes = decodeByteArray(rawSignature) else {
                    throw MLSRosterError.invalidEntry(
                        "лист \(leafIndex): signature_key не массив байт")
                }
                signatureKey = bytes
            } else {
                signatureKey = nil
            }
            entries.append(MLSRosterEntry(leafIndex: leafIndex,
                                          identity: identity,
                                          signatureKey: signatureKey))
        }
        return entries
    }

    /// `nexus_add_member` payload field: current Rust ABI is a JSON number
    /// array, portable/older hosts may use base64 strings. Both map to the same
    /// bytes; anything else is a hard parse failure.
    private static func decodePayloadBytes(_ value: Any?) -> Data? {
        if let string = value as? String {
            return Data(base64Encoded: string)
        }
        return decodeByteArray(value)
    }

    /// JSON number array -> bytes. Strict: every element must be an integral
    /// value in `0...255`. Returns nil for anything else so callers pick their
    /// own error classification.
    private static func decodeByteArray(_ value: Any?) -> Data? {
        guard let array = value as? [Any] else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(array.count)
        for element in array {
            guard let byte = byteValue(element) else { return nil }
            bytes.append(byte)
        }
        return Data(bytes)
    }

    private static func byteValue(_ value: Any) -> UInt8? {
        if let int = value as? Int {
            guard int >= 0, int <= 255 else { return nil }
            return UInt8(int)
        }
        if let double = value as? Double {
            guard double == double.rounded(), double >= 0, double <= 255 else { return nil }
            return UInt8(double)
        }
        return nil
    }

    private static func uint32Value(_ value: Any) -> UInt32? {
        if let int = value as? Int {
            guard int >= 0, UInt64(int) <= UInt64(UInt32.max) else { return nil }
            return UInt32(int)
        }
        if let double = value as? Double {
            guard double == double.rounded(),
                  double >= 0,
                  double <= Double(UInt32.max) else { return nil }
            return UInt32(double)
        }
        return nil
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

    private func loadOrCreateStorageKey() throws -> Data {
        if let data = keys.load("mlsStorageKey") {
            guard data.count == 32 else {
                throw CryptoError.keychain("длина ключа \(data.count) вместо 32")
            }
            return data
        }
        let key = try keys.random(32)
        try keys.saveVerified(key, for: "mlsStorageKey")
        return key
    }

    /// Explicit, user-initiated reset. Never called automatically: it destroys
    /// the device's MLS identity and all local group state.
    static func destroyState(deviceId: String, keys: SecretStore) throws {
        let dir = try NexusPaths.appDirectory()
        for name in ["\(deviceId).state", "\(deviceId).lock"] {
            let url = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
        keys.delete("mlsStorageKey")
    }

    static func lastError() -> String {
        guard let c = nexus_last_error() else { return "unknown" }
        return String(cString: c)
    }

    /// Удаляет локальное MLS-состояние устройства. Вызывается только когда
    /// меняется ключ аккаунта: состояние принадлежит прежней личности, и
    /// открывать его новым ключом нельзя. Обычный вход и выход этого не
    /// касаются.
    static func discardState(deviceId: String, keys: SecretStore) {
        guard let dir = NexusPaths.appDirectoryIfExists() else { return }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(deviceId).state"))
        keys.delete("mlsStorageKey")
    }

    /// Wipes mutable `Data` that holds key material (Swift has no zeroize on
    /// release). Call it immediately after the platform SDK copied the key.
    static func zeroize(_ data: inout Data) {
        data.resetBytes(in: 0..<data.count)
    }
}

/// Secret store used only by `CryptoBridge.inMemoryForTests`. An in-memory core
/// never reads or writes the persistent state, so nothing stored here can leak
/// to disk; the type exists only to satisfy the initializer shape.
private struct EphemeralSecretStore: SecretStore {
    func load(_ name: String) -> Data? { nil }
    func saveVerified(_ data: Data, for name: String) throws {}
    func delete(_ name: String) {}

    func random(_ count: Int) throws -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }
}

// MARK: - Per-call E2EE key types

/// Failure classes of the call-key FFI. Every case maps 1:1 to a Rust error in
/// `crates/nexus-crypto/src/lib.rs`; anything unrecognised is `.core` and must
/// be treated as fatal for an E2EE call — never as "start media without E2EE".
enum NXCallKeyError: LocalizedError, Equatable {
    /// The device has no MLS state for the chat group (`unknown group`).
    case groupUnavailable
    /// The direct-chat group has fewer than two confirmed members.
    case noConfirmedPeer
    /// This device was removed (or is mid-commit) — no exporter for the epoch.
    case inactiveMember
    /// Group/call id out of bounds or empty.
    case invalidIdentifier
    /// The MLS epoch changed under the call (stale epoch / rotation needed).
    case epochMismatch(expected: UInt64, current: UInt64)
    /// The call key was retired (call ended) or the epoch was superseded.
    case alreadyUsed
    /// Envelope magic/version/kind or length is malformed.
    case envelopeMalformed
    /// Envelope is for another call/group/epoch/roster (fork/replay).
    case envelopeMismatch
    /// The embedded key/tag does not match the locally derived key.
    case confirmationFailed
    /// One derived key was used for two different calls (internal invariant).
    case keyReused
    /// Anything else the core reported. Fatal for an E2EE call.
    case core(String)

    var errorDescription: String? {
        switch self {
        case .groupUnavailable:
            return "MLS-группа чата недоступна на этом устройстве"
        case .noConfirmedPeer:
            return "В MLS-группе ещё нет подтверждённого собеседника"
        case .inactiveMember:
            return "Устройство больше не участник текущей эпохи MLS"
        case .invalidIdentifier:
            return "Некорректный идентификатор звонка или группы"
        case .epochMismatch(let expected, let current):
            return "Эпоха MLS изменилась: ключ для эпохи \(expected), устройство на \(current)"
        case .alreadyUsed:
            return "Ключ звонка уже использован: звонок завершён"
        case .envelopeMalformed:
            return "Повреждённый конверт ключа звонка"
        case .envelopeMismatch:
            return "Конверт ключа не совпадает с этим звонком, группой, эпохой или составом"
        case .confirmationFailed:
            return "Подтверждение ключа не совпало: собеседник вывел другой ключ"
        case .keyReused:
            return "Один ключ попытались использовать для двух звонков"
        case .core(let detail):
            return "Ошибка криптоядра: \(detail)"
        }
    }

    /// Maps the core's stable error strings onto the closed set above. The
    /// strings come from `crates/nexus-crypto/src/lib.rs`; if they change, this
    /// mapping changes with them. Unknown messages stay `.core` (fail closed).
    static func classify(_ message: String) -> NXCallKeyError {
        let lower = message.lowercased()
        if lower.contains("unknown group") { return .groupUnavailable }
        if lower.contains("no confirmed call peer") { return .noConfirmedPeer }
        if lower.contains("no longer an active member") { return .inactiveMember }
        if lower.contains("epoch mismatch") { return parseEpochMismatch(message) }
        if lower.contains("already used for this call") { return .alreadyUsed }
        if lower.contains("already used for another call") { return .keyReused }
        if lower.contains("envelope is malformed") { return .envelopeMalformed }
        if lower.contains("does not match this call, group, epoch or roster") {
            return .envelopeMismatch
        }
        if lower.contains("confirmation failed") { return .confirmationFailed }
        if lower.contains("call id must be") || lower.contains("group id must be") {
            return .invalidIdentifier
        }
        return .core(message)
    }

    /// `call key: epoch mismatch: requested {expected}, group is at {current}`.
    private static func parseEpochMismatch(_ message: String) -> NXCallKeyError {
        func number(after marker: String) -> UInt64? {
            guard let range = message.range(of: marker) else { return nil }
            let digits = message[range.upperBound...].prefix(while: { $0.isNumber })
            return UInt64(digits)
        }
        guard let expected = number(after: "requested "),
              let current = number(after: "group is at ") else {
            return .core(message)
        }
        return .epochMismatch(expected: expected, current: current)
    }
}

/// A derived and verified 32-byte per-call media key plus the MLS epoch it is
/// bound to. Owns the only copy the Swift layer keeps; `deinit` wipes it.
///
/// Do not print it (`CustomStringConvertible` is intentionally absent), do not
/// persist it, do not put it in `NXCallSession`/`@Published` state, and do not
/// copy it into long-lived objects. Hand `withRawKeyBytes` to the iOS
/// LiveKit `KeyProvider` (`setKey(keyData:)`), and `base64URLKeyString` to the
/// Android bridge as a transport encoding, then `zeroize()` as soon as the SDK
/// has copied it.
final class NXCallKeyMaterial {
    private var storage: [UInt8]
    /// MLS epoch this key was derived from. A newer epoch means a new key.
    let epoch: UInt64
    /// Opaque call id the key is bound to (not secret).
    let callId: String
    private(set) var isZeroized = false

    init(rawKey: [UInt8], epoch: UInt64, callId: String) {
        self.storage = rawKey
        self.epoch = epoch
        self.callId = callId
    }

    deinit { zeroize() }

    var isAvailable: Bool { !isZeroized && storage.count == 32 }

    /// Wipes the key bytes in place. Idempotent.
    func zeroize() {
        for index in storage.indices { storage[index] = 0 }
        isZeroized = true
    }

    /// Read-only access to the raw 32 MLS key bytes: the exact material the iOS
    /// LiveKit `KeyProvider` consumes (`setKey(keyData:)`, stored as provided).
    /// The pointer is valid only for the duration of `body`; copy nothing out of
    /// it except into the SDK.
    func withRawKeyBytes<T>(_ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
        try storage.withUnsafeBytes { try body($0) }
    }

    /// Android transport string: base64url (no padding) of the raw 32 bytes.
    /// This is NOT what a KeyProvider consumes — the Kotlin bridge decodes it
    /// back to the raw 32 bytes and installs them via
    /// `provider.rtcKeyProvider.setSharedKey` (Android's stock
    /// `setSharedKey(String)` would UTF-8 the string, i.e. wrong material).
    /// A Swift `String` cannot be zeroized: hand it over and drop the reference
    /// immediately; never log it.
    var base64URLKeyString: String { CryptoBridge.base64URLNoPadding(storage) }

    /// Copies the raw 32 bytes and wipes the material. The returned `Data` is
    /// still secret: pass it to the SDK and zero it right after (see
    /// `CryptoBridge.zeroize(_:)`).
    func copyRawKeyAndZeroize() -> Data {
        let copy = Data(storage)
        zeroize()
        return copy
    }
}

/// Header of a v1 call-key control envelope (docs/calls/E2EE.md §4.1). It is
/// used only to route/filter the control message; verification always happens
/// in `acceptCallKeyEnvelope`, never here.
struct NXCallKeyEnvelope: Equatable {
    let groupId: String
    let callId: String
    let epoch: UInt64
}

/// Fail-closed call-key provider contract for the platform call layers.
///
/// A conforming provider NEVER returns `nil`/empty for an E2EE-enabled call:
/// if the key cannot be derived or verified it throws `NXCallKeyError`, and the
/// call layer must end the call (visible error) instead of connecting without
/// E2EE. `CryptoBridge` is the real implementation; tests/mocks may implement
/// it, but a mock must not be shipped as the production provider.
///
/// Android/Kotlin mirrors this contract in docs/calls/E2EE.md §7.2 because the
/// Android media room lives in Kotlin; the Swift implementation is the only
/// component that talks to the MLS core on both platforms.
protocol NXCallKeyProviding: AnyObject {
    func exportCallKeyMaterial(groupId: String, callId: String,
                               expectedEpoch: UInt64?) throws -> NXCallKeyMaterial
    func callKeyEnvelope(groupId: String, callId: String,
                         expectedEpoch: UInt64?) throws -> Data
    func acceptCallKeyEnvelope(groupId: String, callId: String,
                               envelope: Data) throws -> NXCallKeyMaterial
    func retireCallKey(callId: String) throws
}

extension CryptoBridge: NXCallKeyProviding {}

extension Array where Element == UInt8 {
    var data: Data { Data(self) }
}
