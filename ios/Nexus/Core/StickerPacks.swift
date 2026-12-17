//
//  StickerPacks.swift
//  NEXUS
//
//  Общий для iOS и Android протокол наборов стикеров (UserSavedPacks).
//
//  Зачем это здесь, а не в Stickers.swift: формат обязан совпадать на двух
//  платформах, иначе набор, отправленный с iPhone, не сохранится на Android.
//  Этот файл компилируется в NexusCore и на iOS, и на Android; здесь только
//  Foundation (криптопримитивы приходят через CryptoPrimitives, AES-GCM — из
//  общего MediaCipher).
//
//  Как устроена синхронизация:
//    * у пользовательского набора есть стабильный packID (UUID, создаётся один
//      раз), случайный 32-байтовый packKey и случайный capability-токен;
//    * в MLS-конверте рядом с картинкой стикера едет NXStickerPackRef:
//      packID, название, автор, состав (id стикеров), packKey и токен. Сервер
//      этого не видит;
//    * содержимое набора (название, автор, картинки) шифруется packKey-ом
//      (AES-256-GCM) в один bundle и лежит на сервере как непрозрачный блоб;
//      сервер хранит только SHA-256 токена. Забрать bundle может владелец,
//      пользователь с сохранённым набором (UserSavedPacks) или тот, кто
//      предъявил токен из MLS-сообщения; всегда при аутентификации;
//    * чтобы набор был доступен на другом устройстве того же аккаунта,
//      клиент кладёт в user_saved_packs ключ набора, запечатанный ключом,
//      выведенным из account seed (HKDF). Сервер этот ключ открыть не может;
//    * получатель сохраняет набор: POST .../save с токеном + запечатанным
//      ключом, затем импортирует расшифрованный manifest в личную коллекцию.
//
//  Ничего из этого не меняет старый путь отправки стикера: обычное
//  изображение с kind == .sticker и media-E2EE остаётся как было, новый
//  NXStickerPackRef — необязательное поле MLS-payload, старые клиенты и старые
//  сообщения просто его не видят.
//

import Foundation

// MARK: - Лимиты

enum NXStickerPackLimits {
    static let protocolVersion = 1
    static let maxPackIDLength = 64
    static let minPackIDLength = 8
    static let maxTitleLength = 80
    static let maxAuthorLength = 80
    static let maxAuthorIDLength = 64
    static let maxStickerIDLength = 96
    static let maxStickers = 100
    static let maxStickerBytes = 512 * 1024
    static let maxStickerTotalBytes = 5 * 1024 * 1024
    static let maxManifestBytes = 7 * 1024 * 1024
    static let maxBundleBytes = 8 * 1024 * 1024
    static let maxRefBytes = 24 * 1024
    static let packKeyLength = 32
    static let minTokenLength = 16
    static let maxTokenLength = 128
    static let maxRevision = 1_000_000
    static let maxKeyWrapLength = 256
}

// MARK: - Ссылка на набор внутри MLS-сообщения

/// Минимум, который нужен получателю, чтобы показать окно набора и получить
/// его содержимое: стабильный id, название, автор, состав, ключ и токен.
/// Картинки сюда не кладутся: MLS-payload ограничен 256 KiB, а полный набор
/// может быть в мегабайты. Получатель скачивает зашифрованный bundle по
/// токену (или из своей коллекции) и расшифровывает его packKey-ом.
struct NXStickerPackRef: Identifiable, Codable, Equatable, Sendable {
    /// Версия формата. Неизвестная версия — ссылка игнорируется, стикер
    /// показывается как раньше.
    var v: Int = NXStickerPackLimits.protocolVersion
    /// Стабильный id набора. На сервере он уникален и принадлежит создателю.
    var id: String
    var title: String
    /// Отображаемое имя автора/создателя, если известно.
    var author: String?
    /// Аккаунт создателя, чтобы можно было «перейти» к автору.
    var authorID: String?
    var revision: Int
    /// Встроенный набор: состав строится из StickerCatalog на устройстве.
    var builtIn: Bool
    /// id стикеров в порядке набора. Для пользовательского набора это
    /// исходные id с устройства автора; получатель сопоставляет их со своими
    /// детерминированными локальными id.
    var stickerIDs: [String]
    /// Ключ шифрования bundle. nil вместе с token — набор не опубликован
    /// (например, не было сети в момент отправки); окно покажет «недоступен».
    var key: Data?
    /// Capability-токен для POST .../save и для скачивания bundle.
    var token: String?

    /// Проверка всего, что пришло из сети (или из старого кэша). Возвращает
    /// нормализованную копию либо nil: повреждённая/подменённая ссылка не
    /// должна ломать показ стикера, она просто не открывает окно набора.
    func validated() -> NXStickerPackRef? {
        guard v == NXStickerPackLimits.protocolVersion else { return nil }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, cleanTitle.count <= NXStickerPackLimits.maxTitleLength else { return nil }
        var cleanAuthor: String?
        if let author {
            let trimmed = author.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count <= NXStickerPackLimits.maxAuthorLength else { return nil }
            cleanAuthor = trimmed.isEmpty ? nil : trimmed
        }
        var cleanAuthorID: String?
        if let authorID {
            let trimmed = authorID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count <= NXStickerPackLimits.maxAuthorIDLength else { return nil }
            cleanAuthorID = trimmed.isEmpty ? nil : trimmed
        }
        guard revision >= 1, revision <= NXStickerPackLimits.maxRevision else { return nil }
        guard stickerIDs.count >= 1, stickerIDs.count <= NXStickerPackLimits.maxStickers else { return nil }
        var seen = Set<String>()
        for stickerID in stickerIDs {
            guard !stickerID.isEmpty,
                  stickerID.count <= NXStickerPackLimits.maxStickerIDLength,
                  seen.insert(stickerID).inserted else { return nil }
        }
        if builtIn {
            guard NXStickerPackRef.isBuiltInPackID(id), key == nil, token == nil else { return nil }
        } else {
            guard NXStickerPackRef.isValidCustomPackID(id) else { return nil }
            switch (key, token) {
            case (nil, nil):
                break
            case let (key?, token?):
                guard key.count == NXStickerPackLimits.packKeyLength,
                      token.count >= NXStickerPackLimits.minTokenLength,
                      token.count <= NXStickerPackLimits.maxTokenLength,
                      token.allSatisfy({ $0.isASCII && !$0.isWhitespace }) else { return nil }
            default:
                // Ключ без токена (или наоборот) — битая ссылка.
                return nil
            }
        }
        var clean = self
        clean.title = cleanTitle
        clean.author = cleanAuthor
        clean.authorID = cleanAuthorID
        return clean
    }

    static func isBuiltInPackID(_ id: String) -> Bool {
        id.hasPrefix("builtin-")
            && id.count > "builtin-".count
            && id.count <= NXStickerPackLimits.maxPackIDLength
    }

    /// Тот же формат, что проверяет сервер: [a-z0-9][a-z0-9-]{7,63}, без
    /// служебных id («custom-mine» и встроенных наборов).
    static func isValidCustomPackID(_ id: String) -> Bool {
        guard id.count >= NXStickerPackLimits.minPackIDLength,
              id.count <= NXStickerPackLimits.maxPackIDLength,
              !id.hasPrefix("builtin-"),
              id != "custom-mine",
              let first = id.first, first != "-" else { return false }
        return id.allSatisfy { character in
            character.isASCII
                && (character.isLowercase || character.isNumber || character == "-")
        }
    }

    /// Размер ссылки в JSON — защита от раздутого metadata-поля.
    var encodedByteCount: Int {
        (try? JSONEncoder().encode(self).count) ?? Int.max
    }
}

// MARK: - Содержимое набора (шифруется целиком)

struct NXStickerPackItem: Codable, Equatable, Sendable {
    /// Исходный id стикера у автора.
    var id: String
    /// image/jpeg или image/png.
    var mime: String
    var data: Data
}

/// Manifest — то, что лежит внутри зашифрованного bundle. Сервер не видит ни
/// названия, ни автора, ни одной картинки.
struct NXStickerPackManifest: Codable, Equatable, Sendable {
    var v: Int = NXStickerPackLimits.protocolVersion
    var id: String
    var title: String
    var author: String?
    var authorID: String?
    var revision: Int
    var createdAt: Double?
    var stickers: [NXStickerPackItem]
    /// Capability-токен хранится и внутри шифрованного manifest: так он
    /// переживает синхронизацию на другое устройство владельца, не попадая
    /// на сервер в открытом виде (сервер знает только SHA-256).
    var shareToken: String?

    func validated() -> NXStickerPackManifest? {
        guard v == NXStickerPackLimits.protocolVersion else { return nil }
        guard NXStickerPackRef.isValidCustomPackID(id) else { return nil }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, cleanTitle.count <= NXStickerPackLimits.maxTitleLength else { return nil }
        var cleanAuthor: String?
        if let author {
            let trimmed = author.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count <= NXStickerPackLimits.maxAuthorLength else { return nil }
            cleanAuthor = trimmed.isEmpty ? nil : trimmed
        }
        var cleanAuthorID: String?
        if let authorID {
            let trimmed = authorID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count <= NXStickerPackLimits.maxAuthorIDLength else { return nil }
            cleanAuthorID = trimmed.isEmpty ? nil : trimmed
        }
        guard revision >= 1, revision <= NXStickerPackLimits.maxRevision else { return nil }
        guard !stickers.isEmpty, stickers.count <= NXStickerPackLimits.maxStickers else { return nil }
        var seen = Set<String>()
        var totalBytes = 0
        for sticker in stickers {
            guard !sticker.id.isEmpty,
                  sticker.id.count <= NXStickerPackLimits.maxStickerIDLength,
                  seen.insert(sticker.id).inserted else { return nil }
            guard sticker.mime == "image/jpeg" || sticker.mime == "image/png" else { return nil }
            guard !sticker.data.isEmpty,
                  sticker.data.count <= NXStickerPackLimits.maxStickerBytes else { return nil }
            totalBytes += sticker.data.count
            guard totalBytes <= NXStickerPackLimits.maxStickerTotalBytes else { return nil }
        }
        var cleanToken: String?
        if let shareToken {
            guard shareToken.count >= NXStickerPackLimits.minTokenLength,
                  shareToken.count <= NXStickerPackLimits.maxTokenLength,
                  shareToken.allSatisfy({ $0.isASCII && !$0.isWhitespace }) else { return nil }
            cleanToken = shareToken
        }
        var clean = self
        clean.title = cleanTitle
        clean.author = cleanAuthor
        clean.authorID = cleanAuthorID
        clean.shareToken = cleanToken
        return clean
    }
}

// MARK: - Криптография набора

/// Примитивы, общие для iOS и Android. Сами примитивы платформенные
/// (`CryptoPrimitives`), формат — один.
enum NXStickerPackCrypto {
    static let bundleAADPrefix = "nexus-sticker-bundle-v1|"
    static let keyWrapAADPrefix = "nexus-pack-key-v1|"
    static let accountSyncInfoPrefix = "nexus.saved-packs.v1|"
    static let accountSyncSalt = Data("nexus-sticker-sync-v1".utf8)

    static func manifestAAD(packID: String) -> Data {
        Data((bundleAADPrefix + packID).utf8)
    }

    static func keyWrapAAD(userID: String, packID: String) -> Data {
        Data((keyWrapAADPrefix + userID + "|" + packID).utf8)
    }

    /// Ключ для `pack_key_wrap`: HKDF(account seed, salt, info|userID).
    /// Один и тот же аккаунт на другом устройстве выводит тот же ключ из
    /// восстановленного seed; сервер видит только запечатанный packKey.
    static func deriveAccountKey(seed: Data, userID: String, crypto: CryptoPrimitives) -> Data? {
        guard seed.count == 32, !userID.isEmpty else { return nil }
        return crypto.hkdfSHA256(ikm: seed,
                                 salt: accountSyncSalt,
                                 info: Data((accountSyncInfoPrefix + userID).utf8),
                                 count: 32)
    }

    /// Запечатывает packKey для конкретного пользователя и набора:
    /// `nonce(12) ‖ ChaCha20-Poly1305(key=accountKey, aad=|userID|packID|)`.
    static func wrapPackKey(_ packKey: Data,
                            accountKey: Data,
                            userID: String,
                            packID: String,
                            crypto: CryptoPrimitives) -> Data? {
        guard packKey.count == NXStickerPackLimits.packKeyLength,
              accountKey.count == 32 else { return nil }
        let nonce = NXMediaCipher.randomData(12)
        guard let sealed = crypto.chachaSeal(key: accountKey,
                                             nonce: nonce,
                                             aad: keyWrapAAD(userID: userID, packID: packID),
                                             plaintext: packKey) else { return nil }
        var wrapped = nonce
        wrapped.append(sealed)
        return wrapped
    }

    static func unwrapPackKey(_ wrapped: Data,
                              accountKey: Data,
                              userID: String,
                              packID: String,
                              crypto: CryptoPrimitives) -> Data? {
        guard wrapped.count > 12, accountKey.count == 32 else { return nil }
        let nonce = wrapped.prefix(12)
        let sealed = wrapped.dropFirst(12)
        guard let key = crypto.chachaOpen(key: accountKey,
                                          nonce: Data(nonce),
                                          aad: keyWrapAAD(userID: userID, packID: packID),
                                          sealed: Data(sealed)),
              key.count == NXStickerPackLimits.packKeyLength else { return nil }
        return key
    }

    static func tokenHash(_ token: String, crypto: CryptoPrimitives) -> Data? {
        crypto.sha256(Data(token.utf8))
    }

    static func newPackKey() -> Data {
        NXMediaCipher.randomKey()
    }

    /// 32 случайных байта в base64url без padding. Токен — capability:
    /// кто получил его в MLS-сообщении, тот может сохранить набор.
    static func newToken() -> String {
        NXMediaCipher.randomData(32)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Локальный id стикера, полученного из сети. Детерминированный: тот же
    /// набор на любом устройстве получает те же id, поэтому повторная
    /// синхронизация обновляет состав, а не плодит дубликаты.
    static func importedStickerID(packID: String, sourceID: String) -> String {
        let seed = Data("nexus-sticker-v1|\(packID)|\(sourceID)".utf8)
        let digest = NXMediaCipher.sha256(data: seed) ?? Data()
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "pack-" + hex
    }

    /// Отпечаток локального состава: нужен, чтобы не перезаливать bundle на
    /// каждом тапе по стикеру, если набор не менялся.
    static func manifestDigest(_ manifest: NXStickerPackManifest) -> Data? {
        guard let data = try? JSONEncoder().encode(manifest) else { return nil }
        return NXMediaCipher.sha256(data: data)
    }

    /// Отпечаток состава без ревизии и времени создания: ревизию назначает
    /// сервер, поэтому сравнивать по ней «менялся ли набор» нельзя. Низко-
    /// уровневый отпечаток нужен, чтобы не перезаливать неизменённый bundle.
    static func contentDigest(_ manifest: NXStickerPackManifest) -> Data? {
        var copy = manifest
        copy.revision = 1
        copy.createdAt = nil
        return manifestDigest(copy)
    }

    /// Шифрует manifest в bundle. AAD привязывает шифротекст к packID.
    static func sealManifest(_ manifest: NXStickerPackManifest, packKey: Data) -> Data? {
        guard let clean = manifest.validated(),
              packKey.count == NXStickerPackLimits.packKeyLength,
              let data = try? JSONEncoder().encode(clean),
              data.count <= NXStickerPackLimits.maxManifestBytes else { return nil }
        return NXMediaCipher.sealData(data, key: packKey, aad: manifestAAD(packID: clean.id))
    }

    /// Расшифровывает и проверяет bundle. nil — подмена, чужой ключ,
    /// повреждённые байты, несовпадение packID или превышение лимитов.
    static func openManifest(_ bundle: Data,
                             packKey: Data,
                             expectedPackID: String) -> NXStickerPackManifest? {
        guard bundle.count > 28, bundle.count <= NXStickerPackLimits.maxBundleBytes,
              packKey.count == NXStickerPackLimits.packKeyLength,
              NXStickerPackRef.isValidCustomPackID(expectedPackID) else { return nil }
        guard let plain = NXMediaCipher.openData(bundle, key: packKey,
                                                 aad: manifestAAD(packID: expectedPackID)),
              plain.count <= NXStickerPackLimits.maxManifestBytes,
              let manifest = try? JSONDecoder().decode(NXStickerPackManifest.self, from: plain),
              let clean = manifest.validated(),
              clean.id == expectedPackID else { return nil }
        return clean
    }
}

// MARK: - Сетевые модели

struct NXStickerPackSavedEntry: Codable, Equatable, Sendable {
    var packID: String
    var ownerID: String
    /// "owner" — набор создан этим аккаунтом, "saved" — сохранён чужой.
    var role: String
    var revision: Int
    var savedAt: String?
    /// false — набор удалён/недоступен на сервере; локальная копия остаётся.
    var available: Bool
    /// Запечатанный packKey этого пользователя (base64 в JSON).
    var keyWrap: Data

    enum CodingKeys: String, CodingKey {
        case packID = "pack_id"
        case ownerID = "owner_id"
        case role, revision
        case savedAt = "saved_at"
        case available
        case keyWrap = "key_wrap"
    }
}

struct NXStickerPackSavedList: Codable, Equatable, Sendable {
    var packs: [NXStickerPackSavedEntry]
}

struct NXStickerPackUploadResult: Codable, Equatable, Sendable {
    var packID: String
    var revision: Int
    var bundleSize: Int?
    var bundleSHA256: String?

    enum CodingKeys: String, CodingKey {
        case packID = "pack_id"
        case revision
        case bundleSize = "bundle_size"
        case bundleSHA256 = "bundle_sha256"
    }
}

struct NXStickerPackSavedResult: Codable, Equatable, Sendable {
    var packID: String
    var ownerID: String
    var role: String
    var revision: Int

    enum CodingKeys: String, CodingKey {
        case packID = "pack_id"
        case ownerID = "owner_id"
        case role, revision
    }
}

/// Скачанный bundle вместе с метаданными ответа сервера.
struct NXStickerPackBundle: Equatable, Sendable {
    var data: Data
    var revision: Int
    var ownerID: String?
}

// MARK: - API

extension APIClient {
    /// Коллекция пользователя (владельческие + сохранённые наборы).
    func stickerPacksSaved() async throws -> [NXStickerPackSavedEntry] {
        let (data, _) = try await rawRequest("GET", "/v1/sticker-packs/saved")
        return try JSONDecoder().decode(NXStickerPackSavedList.self, from: data).packs
    }

    /// Публикация или обновление набора. Тело — сырой шифротекст, поэтому
    /// не JSON (и не base64 поверх JSON): 8 MiB bundle не должны превращаться
    /// в 11 MiB. expectedRevision == 0 — создание.
    func stickerPackUpload(packID: String,
                           bundle: Data,
                           tokenHash: Data,
                           ownerKeyWrap: Data,
                           expectedRevision: Int) async throws -> NXStickerPackUploadResult {
        let headers: [String: String] = [
            "Content-Type": "application/octet-stream",
            "X-Nexus-Pack-Token-Hash": tokenHash.base64EncodedString(),
            "X-Nexus-Pack-Key-Wrap": ownerKeyWrap.base64EncodedString(),
            "X-Nexus-Pack-Expected-Revision": String(max(0, expectedRevision)),
        ]
        let (data, _) = try await rawRequest("PUT",
                                             "/v1/sticker-packs/\(packID)/bundle",
                                             body: bundle,
                                             headers: headers)
        return try JSONDecoder().decode(NXStickerPackUploadResult.self, from: data)
    }

    /// Скачивание шифротекста. `token` — capability из MLS-сообщения; для
    /// владельца и сохранённого набора он не нужен (авторизация по сессии).
    func stickerPackBundle(packID: String, token: String? = nil) async throws -> NXStickerPackBundle {
        var headers: [String: String] = [:]
        if let token, !token.isEmpty {
            headers["X-Nexus-Pack-Token"] = token
        }
        let (data, response) = try await rawRequest("GET",
                                                    "/v1/sticker-packs/\(packID)/bundle",
                                                    headers: headers)
        let revision = Int(response.value(forHTTPHeaderField: "X-Nexus-Pack-Revision") ?? "") ?? 0
        return NXStickerPackBundle(data: data,
                                   revision: revision,
                                   ownerID: response.value(forHTTPHeaderField: "X-Nexus-Pack-Owner"))
    }

    /// Добавить полученный набор в коллекцию. Идемпотентно.
    func stickerPackSave(packID: String,
                         token: String,
                         keyWrap: Data) async throws -> NXStickerPackSavedResult {
        struct Body: Encodable {
            let token: String
            let key_wrap: String
        }
        let (data, _) = try await rawRequest("POST",
                                             "/v1/sticker-packs/\(packID)/save",
                                             body: try JSONEncoder().encode(Body(token: token, key_wrap: keyWrap.base64EncodedString())),
                                             headers: ["Content-Type": "application/json"])
        return try JSONDecoder().decode(NXStickerPackSavedResult.self, from: data)
    }

    /// Убрать набор из своей коллекции. Для владельца это удаление общей
    /// копии на сервере (получатели сохраняют локальные копии).
    func stickerPackRemoveSaved(packID: String) async throws {
        _ = try await rawRequest("DELETE", "/v1/sticker-packs/\(packID)/save")
    }

    /// Удалить общую копию набора (только владелец).
    func stickerPackDelete(packID: String) async throws {
        _ = try await rawRequest("DELETE", "/v1/sticker-packs/\(packID)")
    }
}
