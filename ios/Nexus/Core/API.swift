import Foundation

struct TokenPair: Codable {
    let accessToken: String
    let refreshToken: String
    let accessExpiresAt: String
    let refreshExpiresAt: String
    let sessionId: String

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case accessExpiresAt = "access_expires_at"
        case refreshExpiresAt = "refresh_expires_at"
        case sessionId = "session_id"
    }
}

struct APIUser: Codable, Identifiable {
    let id: String
    let username: String
    let displayName: String
    let bio: String?
    enum CodingKeys: String, CodingKey {
        case id, username
        case displayName = "display_name"
        case bio
    }
}

struct APIDevice: Codable, Identifiable {
    let id: String
    let name: String
    let platform: String
    let trusted: Bool?
}

struct DevicePayload: Codable {
    let deviceId: String
    let publicKey: String
    let certificate: String
    let issuedAt: String
    let platform: String
    let name: String
    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case publicKey = "public_key"
        case certificate
        case issuedAt = "issued_at"
        case platform, name
    }
}

struct LoginResult: Codable {
    let user: APIUser
    let device: APIDevice
    let tokens: TokenPair
}

struct APIChat: Codable, Identifiable {
    let id: String
    let type: String
    let title: String?
    let peer: APIUser?
    let unreadCount: Int
    let lastSeq: Int64
    enum CodingKeys: String, CodingKey {
        case id, type, title, peer
        case unreadCount = "unread_count"
        case lastSeq = "last_seq"
    }
}

struct APIMessage: Codable, Identifiable {
    let id: String
    let chatId: String
    let chatSeq: Int64
    let senderId: String
    let type: String
    let payload: [String: JSONValue]
    let createdAt: String
    enum CodingKeys: String, CodingKey {
        case id, type, payload
        case chatId = "chat_id"
        case chatSeq = "chat_seq"
        case senderId = "sender_id"
        case createdAt = "created_at"
    }
}

enum JSONValue: Codable {
    case string(String), number(Double), object([String: JSONValue]), array([JSONValue]), bool(Bool), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .null }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

struct APIError: Codable, Error, LocalizedError {
    let code: String
    let detail: String?
    var errorDescription: String? { detail ?? code }
}

actor APIClient {
    private let baseURL: URL
    private let urlSession: URLSession
    private var token: String?
    private var deviceId: String?

    init(baseURL: URL) {
        self.baseURL = baseURL
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.waitsForConnectivity = true
        self.urlSession = URLSession(configuration: cfg)
    }

    func setCredentials(accessToken: String, deviceId: String) {
        self.token = accessToken
        self.deviceId = deviceId
    }

    func clearCredentials() {
        self.token = nil
        self.deviceId = nil
    }

    func register(username: String, displayName: String, accountKey: String) async throws -> (user: APIUser, recoveryKey: String) {
        struct Body: Encodable {
            let username: String
            let displayName: String
            let accountPublicKey: String
            enum CodingKeys: String, CodingKey {
                case username
                case displayName = "display_name"
                case accountPublicKey = "account_public_key"
            }
        }
        struct Response: Decodable {
            let userId: String
            let username: String
            let recoveryKey: String
            enum CodingKeys: String, CodingKey {
                case userId = "user_id"
                case username
                case recoveryKey = "recovery_key"
            }
        }
        let r: Response = try await send("POST", "/v1/accounts", body: Body(username: username, displayName: displayName, accountPublicKey: accountKey))
        return (APIUser(id: r.userId, username: r.username, displayName: displayName, bio: nil), r.recoveryKey)
    }

    func login(username: String, recoveryKey: String, device: DevicePayload) async throws -> LoginResult {
        struct Body: Encodable {
            let username: String
            let recoveryKey: String
            let device: DevicePayload
            enum CodingKeys: String, CodingKey {
                case username
                case recoveryKey = "recovery_key"
                case device
            }
        }
        return try await send("POST", "/v1/auth/login", body: Body(username: username, recoveryKey: recoveryKey, device: device))
    }

    func chats() async throws -> [APIChat] {
        try await send("GET", "/v1/chats", body: Optional<Empty>.none)
    }

    func lookup(username: String) async throws -> APIUser {
        try await send("GET", "/v1/lookup/username/\(username)", body: Optional<Empty>.none)
    }

    func devices() async throws -> [APIDevice] {
        try await send("GET", "/v1/devices", body: Optional<Empty>.none)
    }

    func createDirectChat(peerId: String) async throws -> APIChat {
        struct Body: Encodable { let peerId: String
            enum CodingKeys: String, CodingKey { case peerId = "peer_id" } }
        return try await send("POST", "/v1/chats/direct", body: Body(peerId: peerId))
    }

    func messages(chatId: String, before: Int64? = nil) async throws -> [APIMessage] {
        var path = "/v1/chats/\(chatId)/messages?limit=50"
        if let before { path += "&before_seq=\(before)" }
        struct Response: Decodable { let messages: [APIMessage] }
        let r: Response = try await send("GET", path, body: Optional<Empty>.none)
        return r.messages
    }

    func send(chatId: String, ciphertext: Data) async throws {
        struct Body: Encodable {
            let clientMsgId: String
            let type: String
            let payload: Payload
            struct Payload: Encodable { let ciphertextHex: String
                enum CodingKeys: String, CodingKey { case ciphertextHex = "ciphertext_hex" } }
            enum CodingKeys: String, CodingKey {
                case clientMsgId = "client_msg_id"
                case type, payload
            }
        }
        let _: Empty = try await send("POST", "/v1/chats/\(chatId)/messages",
                                      body: Body(clientMsgId: UUID().uuidString, type: "mls_application",
                                                 payload: .init(ciphertextHex: ciphertext.hexString)))
    }

    private struct Empty: Codable {}

    private func send<T: Decodable, B: Encodable>(_ method: String, _ path: String, body: B?) async throws -> T {
        var req = URLRequest(url: baseURL.appending(path: path))
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let deviceId { req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id") }
        req.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")
        if let body { req.httpBody = try JSONEncoder().encode(body) }

        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            let err = (try? JSONDecoder().decode(APIError.self, from: data)) ?? APIError(code: "http_\(http.statusCode)", detail: nil)
            throw err
        }
        if T.self == Empty.self { return Empty() as! T }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
