//
//  Session.swift
//  NexusAndroid
//
//  Состояние входа и данные чатов. Криптография здесь не своя: сертификат
//  устройства подписывает то же Rust-ядро, что и на iOS, а HKDF считает ту же
//  производную от ключа восстановления. Это принципиально: один и тот же ключ
//  должен открывать один и тот же аккаунт с любого устройства.
//

import Foundation
import Observation
import NexusCore
import NexusCryptoBridge

@Observable
public final class Session {
    public enum Phase {
        case launching
        case signedOut
        case signedIn
    }

    public var phase: Phase = .launching
    public var error: String?
    public var isWorking = false
    public var chats: [APIChat] = []
    public var me: APIUser?
    /// Заголовок последнего успешного запроса — по нему видно, что связь есть.
    public var serverNote: String?

    public let api: APIClient
    private let baseURL: URL

    /// Идентичность устройства. Пока живёт только в памяти: Keystore-адаптер
    /// ещё не подключён, а класть приватный ключ в открытый файл нельзя.
    private var seed: Data
    private let deviceId: String

    public init(baseURL: URL) {
        self.baseURL = baseURL
        self.api = APIClient(baseURL: baseURL)
        self.seed = Session.randomSeed()
        self.deviceId = Session.newDeviceId()
    }

    // MARK: - Запуск

    public func start() async {
        // Проверяем, что сервер вообще отвечает: без этого экран входа
        // выглядит рабочим, но любая попытка входа падает сетевым таймаутом.
        do {
            let url = URL(string: "/healthz", relativeTo: baseURL)!.absoluteURL
            var request = URLRequest(url: url)
            request.timeoutInterval = 8
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                serverNote = "Сервер доступен"
            } else {
                serverNote = "Сервер ответил неожиданно"
            }
        } catch {
            serverNote = "Сервер недоступен: \(error.localizedDescription)"
        }
        try? await Task.sleep(nanoseconds: 900_000_000)
        if phase == .launching {
            phase = .signedOut
        }
    }

    // MARK: - Вход

    public func signIn(username rawUsername: String, recoveryKey input: String) async {
        error = nil
        isWorking = true
        defer { isWorking = false }

        let username = rawUsername
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard username.count >= 3 else {
            error = "Имя пользователя слишком короткое"
            return
        }
        guard let key = RecoveryKeyInput.parse(input) else {
            error = "Ключ состоит из 32 символов: латинские буквы и цифры 2–7"
            return
        }

        do {
            let secret = Self.authSecret(key: key, username: username)
            let user = try await api.lookup(username: username)

            let issued = ISO8601DateFormatter().string(from: Date())
            let publicKey = try Self.ed25519PublicKey(seed: seed).base64EncodedString()
            let message = ["nexus-device-v1", user.id, deviceId, publicKey, issued]
                .joined(separator: "|")
            let certificate = try Self.ed25519Sign(seed: seed, message: message)
                .base64EncodedString()

            let payload = DevicePayload(deviceId: deviceId,
                                        publicKey: publicKey,
                                        certificate: certificate,
                                        issuedAt: issued,
                                        platform: "android",
                                        name: "NEXUS Android")
            let result = try await api.login(username: username,
                                             credential: .secret(secret),
                                             device: payload)
            await api.setCredentials(accessToken: result.tokens.accessToken, deviceId: deviceId)
            await api.setRefreshToken(result.tokens.refreshToken)
            me = result.user
            chats = try await api.chats()
            serverNote = nil
            phase = .signedIn
        } catch {
            self.error = Session.describe(error)
        }
    }

    public func reloadChats() async {
        guard phase == .signedIn else { return }
        do {
            chats = try await api.chats()
        } catch {
            self.error = Session.describe(error)
        }
    }

    // MARK: - Криптография через Rust

    /// `auth_secret` из ключа восстановления: HKDF-SHA256 с солью, в которую
    /// входит имя пользователя. Ровно та же формула, что в RecoveryCrypto.swift.
    static func authSecret(key: Data, username: String) -> Data {
        let salt = Data(("nexus-recovery-auth-v1|" + username.lowercased()).utf8)
        let info = Data("nexus.auth.v1".utf8)
        var out = NexusBuf(ptr: nil, len: 0)
        let status = key.withUnsafeBytes { raw in
            salt.withUnsafeBytes { saltRaw in
                info.withUnsafeBytes { infoRaw in
                    nexus_hkdf_sha256(raw.bindMemory(to: UInt8.self).baseAddress, key.count,
                                      saltRaw.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                      infoRaw.bindMemory(to: UInt8.self).baseAddress, info.count,
                                      32, &out)
                }
            }
        }
        guard status == 0, let ptr = out.ptr else { return Data() }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
    }

    static func ed25519PublicKey(seed: Data) throws -> Data {
        var out = NexusBuf(ptr: nil, len: 0)
        let status = seed.withUnsafeBytes { raw in
            nexus_ed25519_public(raw.bindMemory(to: UInt8.self).baseAddress, seed.count, &out)
        }
        guard status == 0, let ptr = out.ptr else { throw SessionError.crypto }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
    }

    static func ed25519Sign(seed: Data, message: String) throws -> Data {
        let bytes = Data(message.utf8)
        var out = NexusBuf(ptr: nil, len: 0)
        let status = seed.withUnsafeBytes { seedRaw in
            bytes.withUnsafeBytes { msgRaw in
                nexus_ed25519_sign(seedRaw.bindMemory(to: UInt8.self).baseAddress, seed.count,
                                   msgRaw.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                                   &out)
            }
        }
        guard status == 0, let ptr = out.ptr else { throw SessionError.crypto }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
    }

    // MARK: - Служебное

    private static func randomSeed() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: 0...255)
        }
        return Data(bytes)
    }

    /// ULID-подобный идентификатор: 26 символов Crockford base32. Сервер
    /// проверяет именно формат ULID, поэтому время в первых символах важно.
    private static func newDeviceId() -> String {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        var value = now
        var time = [Character](repeating: "0", count: 10)
        for index in stride(from: 9, through: 0, by: -1) {
            time[index] = alphabet[Int(value & 31)]
            value >>= 5
        }
        let random = (0..<16).map { _ in alphabet[Int.random(in: 0..<32)] }
        return String(time + random)
    }

    private static func describe(_ error: Error) -> String {
        if let apiError = error as? APIError {
            switch apiError.code {
            case "invalid_credentials": return "Неверное имя или ключ восстановления"
            case "account_blocked": return "Аккаунт заблокирован"
            case "invalid_certificate": return "Сервер отклонил сертификат устройства"
            default: return apiError.detail.isEmpty ? apiError.code : apiError.detail
            }
        }
        return error.localizedDescription
    }
}

enum SessionError: LocalizedError {
    case crypto

    var errorDescription: String? {
        switch self {
        case .crypto: return "Криптоядро вернуло ошибку"
        }
    }
}

/// Разбор ключа восстановления: 32 символа base32 без padding, 20 байт.
enum RecoveryKeyInput {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    static func parse(_ input: String) -> Data? {
        var cleaned = ""
        for character in input.uppercased() {
            switch character {
            case " ", "-", "\n", "\t", "\u{00A0}": continue
            case "0": cleaned.append("O")
            case "1": cleaned.append("I")
            default: cleaned.append(character)
            }
        }
        guard cleaned.count == 32 else { return nil }

        var output = Data()
        var buffer: UInt32 = 0
        var bits = 0
        for character in cleaned {
            guard let index = alphabet.firstIndex(of: character) else { return nil }
            buffer = (buffer << 5) | UInt32(index)
            bits += 5
            if bits >= 8 {
                output.append(UInt8((buffer >> UInt32(bits - 8)) & 0xFF))
                bits -= 8
            }
        }
        return output.count == 20 ? output : nil
    }
}
