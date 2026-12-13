//
//  MLSChat.swift
//  Nexus
//
//  Правила переписки поверх MLS: когда создавать группу, кого и как добавлять,
//  как упаковывать текст и как разбирать входящее. Всё это не зависит от UI и
//  от платформы, поэтому живёт в общем слое и используется обоими клиентами.
//
//  Ключевое свойство: порядок и содержимое конвертов здесь ровно те же, что
//  отправляет iOS. Сервер не знает о платформе ничего, а собеседник получает
//  обычный MLS-конверт — поэтому iPhone и Android читают друг друга.
//
//  Отдельный вид plaintext'а MLS-application — служебный call-key конверт NXEK
//  (docs/calls/E2EE.md §4/§5.1). Он не является сообщением чата: после
//  расшифровки распознаётся ДО JSON/UTF-8-ветки, уходит в слой звонка и в
//  историю не попадает никогда (см. MARK: Call-key (NXEK)).
//

import Foundation

/// Ошибки уровня переписки, а не криптоядра.
enum ChatCryptoError: LocalizedError {
    case cryptoUnavailable
    case noPeer
    case groupNotReady(String)
    case encryptFailed
    case decryptFailed

    var errorDescription: String? {
        switch self {
        case .cryptoUnavailable: return "Криптоядро недоступно"
        case .noPeer: return "У диалога нет собеседника"
        case .groupNotReady(let detail): return "Группа не готова: \(detail)"
        case .encryptFailed: return "Не удалось зашифровать сообщение"
        case .decryptFailed: return "Сообщение не расшифровывается этим устройством"
        }
    }
}

/// Шифрование и расшифровка переписки. Не хранит состояние UI: только
/// криптоядро и API.
final class MLSChat {
    private let api: APIClient
    private let crypto: CryptoBridge
    private let userId: String

    init(api: APIClient, crypto: CryptoBridge, userId: String) {
        self.api = api
        self.crypto = crypto
        self.userId = userId
    }

    // MARK: - Call-key (NXEK) control message

    // Подтверждение call-ключа едет как plaintext обычного MLS application
    // сообщения (docs/calls/E2EE.md §4/§5.1). Это служебный конверт, а не чат:
    // входящий путь распознаёт его после расшифровки и отдаёт слою звонка, не
    // добавляя в историю/UI. Хуки ниже — единственный мост между слоями; их
    // ставит общий сервис звонка (NXCallService.attach()), а не этот файл,
    // который остаётся без UI. Байты конверта и ключи здесь не логируются и не
    // сохраняются — только имена событий и эпохи.

    /// Входящий call-key конверт: (сырой `NXEK` plaintext, разобранный заголовок).
    ///
    /// Первый аргумент — ровно те байты, что `CryptoBridge.process` вернул как
    /// plaintext application-сообщения. Второй — заголовок из
    /// `CryptoBridge.parseCallKeyEnvelope` (`groupId`, `callId`, `epoch`).
    /// Заголовок нужен только для роутинга: проверка остаётся в слое звонка
    /// (`acceptCallKeyEnvelope`) и здесь не повторяется.
    ///
    /// Возвращённый Bool — сигнал слоя звонка «я это обработал»; на фильтрацию
    /// истории он не влияет: `NXEK` никогда не сообщение чата, поэтому не
    /// попадает в историю даже если обработчика нет, он вернул false (чужой/
    /// неактивный звонок) или конверт пришёл повторно/раньше звонка.
    static var callKeyEnvelopeHandler: (@MainActor (Data, NXCallKeyEnvelope) -> Bool)?

    /// Эпоха MLS для `chatId` сдвинулась из-за успешно созданного/принятого
    /// commit или welcome (исходящее добавление, вход по welcome, входящий
    /// commit). Вызывается только при реальном изменении эпохи, поэтому
    /// повторный `process` на той же эпохе молчит. Вызов — на main actor.
    static var mlsEpochChangedHandler: (@MainActor (String, UInt64) -> Void)?

    /// Классифицирует уже расшифрованный plaintext MLS-application (байты
    /// `processed.1` из `CryptoBridge.process`). Возвращает `true`, когда это
    /// служебный `NXEK`-конверт и его нельзя отдавать в историю/UI; `false` —
    /// обычный чат-payload (JSON-дескриптор или legacy UTF-8), обработка
    /// которого должна остаться прежней.
    ///
    /// Безопасно для дубликатов/реплеев/ранних и чужих конвертов: корректный
    /// `NXEK` фильтруется независимо от ответа обработчика (и даже без него), а
    /// plaintext с магией `NXEK`, но невалидным заголовком, отбрасывается как
    /// битый служебный конверт, а не рендерится как текст. `chatId` — группа, в
    /// которой расшифрован шифротекст; он намеренно не используется для
    /// принятия решения (несовпадающий заголовок — всё равно служебные данные,
    /// не чат) и оставлен, чтобы вызывающему не приходилось разбирать аргументы.
    @discardableResult
    static func routeDecryptedApplicationPlaintext(_ plaintext: Data,
                                                   chatId: String) -> Bool {
        if CryptoBridge.isCallKeyEnvelope(plaintext) {
            guard let envelope = CryptoBridge.parseCallKeyEnvelope(plaintext) else {
                // Защита от расхождения isCallKeyEnvelope/parseCallKeyEnvelope:
                // служебные байты всё равно не отдаём в чат.
                NexusLog.error("call-key: NXEK header parse inconsistency; dropped")
                return true
            }
            deliverCallKeyEnvelope(plaintext, envelope: envelope)
            return true
        }
        guard looksLikeCallKeyControl(plaintext) else { return false }
        // Известная версия/kind, но битые длины: это не текст пользователя, а
        // испорченный служебный конверт. В историю его отдавать нельзя.
        NexusLog.error("call-key: malformed NXEK plaintext dropped before chat")
        return true
    }

    /// Сообщает слою звонка о смене MLS-эпохи, вызывая хук только при реальном
    /// изменении (`current != previous`; `previous == nil` — «группы ещё не
    /// было»). Возвращает `true`, если изменение было (даже без обработчика).
    /// Для `current == nil` (группы больше нет) и той же эпохи — no-op.
    @discardableResult
    static func notifyEpochChanged(chatId: String, previous: UInt64?,
                                   current: UInt64?) -> Bool {
        guard let current, current != previous else { return false }
        guard let handler = mlsEpochChangedHandler else { return true }
        runOnMainActor { handler(chatId, current) }
        return true
    }

    /// Служебная часть отправки call-key конверта. Чистая (без сети и без
    /// изменения состава группы): `groupEpoch` — локальная эпоха MLS для
    /// `chatId`, `nil` означает «группы на устройстве нет» и отправка падает
    /// fail-closed. Группа здесь не создаётся и не догоняется: во время звонка
    /// менять membership нельзя.
    ///
    /// Отдана отдельно от сетевого метода, чтобы тесты проверяли проводной
    /// контракт (тип `mls_application` + шифротекст) без MLS-ядра и сети.
    static func callKeySendRequest(
        _ envelope: Data,
        chatId: String,
        groupEpoch: UInt64?,
        clientMsgId: String = UUID().uuidString.lowercased(),
        encrypt: (String, Data) -> Data?
    ) throws -> NXMLSCallKeySendRequest {
        guard groupEpoch != nil else {
            throw ChatCryptoError.groupNotReady("call-key: MLS-группа чата отсутствует")
        }
        guard let ciphertext = encrypt(chatId, envelope) else {
            throw ChatCryptoError.encryptFailed
        }
        return NXMLSCallKeySendRequest(chatId: chatId,
                                       clientMsgId: clientMsgId,
                                       type: "mls_application",
                                       payload: CiphertextPayload(ciphertextHex: ciphertext.hexString))
    }

    /// Похоже ли plaintext на битый служебный конверт: магия `NXEK` плюс
    /// известная версия (v1) или известный kind (1). Только такие байты
    /// отбрасываются без заголовка — обычный текст, случайно начинающийся с
    /// «NXEK», остаётся сообщением (его 5-й/6-й байт не служебный).
    private static func looksLikeCallKeyControl(_ plaintext: Data) -> Bool {
        guard plaintext.count >= 4 else { return false }
        let magic: [UInt8] = [UInt8(ascii: "N"), UInt8(ascii: "X"),
                              UInt8(ascii: "E"), UInt8(ascii: "K")]
        let prefix = Array(plaintext.prefix(6))
        guard Array(prefix[0..<4]) == magic else { return false }
        if prefix.count >= 5, prefix[4] == CryptoBridge.callKeyEnvelopeVersion { return true }
        if prefix.count >= 6, prefix[5] == CryptoBridge.callKeyEnvelopeKind { return true }
        return false
    }

    /// Отдаёт расшифрованный конверт слою звонка на main actor. Чат/крипто-путь
    /// на iOS идёт с main actor, но Android `Session` не помечен `@MainActor`,
    /// поэтому вызов с другого потока не блокируется, а переносится. На
    /// фильтрацию истории это не влияет — конверт отбрасывается в любом случае.
    private static func deliverCallKeyEnvelope(_ plaintext: Data,
                                               envelope: NXCallKeyEnvelope) {
        guard let handler = callKeyEnvelopeHandler else { return }
        runOnMainActor { _ = handler(plaintext, envelope) }
    }

    /// Выполняет `body` на main actor. На Darwin вызывающий обычно уже там
    /// (нативный iOS-путь) и вызов синхронный; иначе — отложенный. На
    /// Android/Skip главный actor предоставляет рантайм, поэтому всегда
    /// планируется явно.
    private static func runOnMainActor(_ body: @escaping @MainActor () -> Void) {
        #if canImport(Darwin)
        if Thread.isMainThread {
            MainActor.assumeIsolated { body() }
            return
        }
        #endif
        Task { @MainActor in body() }
    }

    // MARK: - Группа

    /// Строгий фактический состав MLS-группы (device id из Rust-ядра).
    ///
    /// Ошибка чтения — это ошибка, а не пустой список. Раньше `members()`
    /// молча отдавал [] при несовпадении JSON, и следствием был повторный
    /// `addMember` уже добавленного собеседника (DuplicateSignatureKey) и
    /// «участники: » в ошибке. Теперь сбой FFI/JSON не подменяется пустотой:
    /// отправка не начинается, человек видит настоящую причину.
    private func groupMembers(_ chatId: String) throws -> [String] {
        do {
            return try crypto.memberIdentities(groupId: chatId)
        } catch {
            throw ChatCryptoError.groupNotReady(
                "не удалось прочитать состав MLS-группы: \(error.localizedDescription)")
        }
    }

    /// Наше устройство обязано быть в фактическом составе: без него шифровать
    /// в группу нечем (Welcome не принят или состав рассинхронизирован).
    private func requireOwnDevice(in members: [String], chatId: String) throws {
        guard members.contains(crypto.deviceId) else {
            throw ChatCryptoError.groupNotReady(
                "этого устройства нет в составе группы (устройство \(crypto.deviceId), участники: \(Self.rosterDescription(members)))")
        }
    }

    /// Группа пригодна к отправке, только если в фактическом составе есть наше
    /// устройство и собеседник. Пустой/непрочитанный состав — не «готово».
    private func groupIsUsable(_ chatId: String, peerDeviceId: String? = nil) throws -> Bool {
        guard crypto.epoch(groupId: chatId) != nil else { return false }
        let members = try groupMembers(chatId)
        guard members.contains(crypto.deviceId) else { return false }
        if let peerDeviceId { return members.contains(peerDeviceId) }
        return members.count >= 2
    }

    /// Человекочитаемый фактический состав. Пустой ростер — «пусто», а не
    /// пустая строка: «участники: » ничего не объясняет.
    private static func rosterDescription(_ members: [String]) -> String {
        members.isEmpty ? "пусто" : members.joined(separator: ", ")
    }

    /// Проверка ДО отправки Commit/Welcome: успешный `add_member` ещё не
    /// доказательство членства, фактический состав должен содержать и наше
    /// устройство, и устройство собеседника. nil — всё на месте.
    private static func rosterProblem(members: [String],
                                      ownDeviceId: String,
                                      peerDeviceId: String) -> String? {
        guard members.contains(ownDeviceId) else {
            return "после add_member в составе нет этого устройства (участники: \(rosterDescription(members)))"
        }
        guard members.contains(peerDeviceId) else {
            return "после add_member устройство \(peerDeviceId) не подтверждено в составе (участники: \(rosterDescription(members)))"
        }
        return nil
    }

    /// Готовит группу к отправке. Для диалога это «создать и позвать
    /// собеседника», для группового чата — «догнать ростер». Создавать группу
    /// вправе только владелец или админ: параллельная группа с другими ключами
    /// сделала бы переписку нечитаемой у обеих сторон.
    ///
    /// Решение об add_member принимает только фактический ростер, а не
    /// локальный cache/маркер: уже существующая группа (в том числе после
    /// переустановки или принятого Welcome) не должна повторно добавлять
    /// участника — это и давало DuplicateSignatureKey.
    func ensureGroup(for chat: APIChat) async throws {
        if chat.type == "group" {
            try await ensureGroupRoster(chat)
            return
        }

        if crypto.epoch(groupId: chat.id) == nil {
            guard crypto.createGroup(chat.id) else {
                throw ChatCryptoError.groupNotReady("create_group: \(CryptoBridge.lastError())")
            }
            Self.notifyEpochChanged(chatId: chat.id, previous: nil,
                                    current: crypto.epoch(groupId: chat.id))
        }

        // Быстрый путь: в фактическом составе уже есть наше устройство и
        // кто-то кроме нас — группа жива, add_member не нужен. Пустой
        // состав — ошибка чтения, а не повод наоборот звать всех заново.
        let current = try groupMembers(chat.id)
        try requireOwnDevice(in: current, chatId: chat.id)
        if current.contains(where: { $0 != crypto.deviceId }) { return }

        // В группе только мы: нужен device id собеседника, чтобы проверить
        // фактический состав и добавить ровно его.
        guard let peerId = chat.peer?.id else { throw ChatCryptoError.noPeer }
        let peer = try await api.keyPackageWithDevice(userId: peerId)
        // Пока ходили в сеть, commit/Welcome мог доехать: перечитываем
        // ростер и при наличии собеседника ничего не добавляем.
        let before = try groupMembers(chat.id)
        try requireOwnDevice(in: before, chatId: chat.id)
        if before.contains(peer.deviceId) { return }

        let epochBeforeAdd = crypto.epoch(groupId: chat.id)
        guard let addition = crypto.addMember(groupId: chat.id, keyPackage: peer.package) else {
            // DuplicateSignatureKey и любая другая ошибка ядра сами по себе не
            // доказывают членство: смотрим фактический состав. Если оба уже
            // внутри — add был лишним, отправлять нечего.
            let after = try groupMembers(chat.id)
            if after.contains(crypto.deviceId), after.contains(peer.deviceId) { return }
            throw ChatCryptoError.groupNotReady("add_member: \(CryptoBridge.lastError())")
        }
        Self.notifyEpochChanged(chatId: chat.id, previous: epochBeforeAdd,
                                current: crypto.epoch(groupId: chat.id))
        // Проверка ДО отправки Commit/Welcome: членство доказывает только
        // фактический состав, а не возвращённый `add_member` addition.
        let after = try groupMembers(chat.id)
        if let problem = Self.rosterProblem(members: after,
                                            ownDeviceId: crypto.deviceId,
                                            peerDeviceId: peer.deviceId) {
            throw ChatCryptoError.groupNotReady(problem)
        }
        _ = try await api.sendEnvelope(
            chatId: chat.id,
            clientMsgId: UUID().uuidString.lowercased(),
            type: "mls_commit",
            payload: CommitPayload(commit: addition.commit.base64EncodedString(),
                                   welcome: addition.welcome.base64EncodedString())
        )
        guard try groupIsUsable(chat.id, peerDeviceId: peer.deviceId) else {
            throw ChatCryptoError.groupNotReady("собеседник не попал в группу")
        }
    }

    private func ensureGroupRoster(_ chat: APIChat) async throws {
        let manager = chat.myRole == "owner" || chat.myRole == "admin"
        if crypto.epoch(groupId: chat.id) == nil {
            guard manager else {
                throw ChatCryptoError.groupNotReady("ждём приглашения в группу")
            }
            guard crypto.createGroup(chat.id) else {
                throw ChatCryptoError.groupNotReady("create_group: \(CryptoBridge.lastError())")
            }
            Self.notifyEpochChanged(chatId: chat.id, previous: nil,
                                    current: crypto.epoch(groupId: chat.id))
        }
        // Фактический состав, а не счётчик сервера: `memberCount` нужен только
        // как ожидание, доказательство членства — ростер.
        let members = try groupMembers(chat.id)
        try requireOwnDevice(in: members, chatId: chat.id)
        let expected = max(chat.memberCount ?? 0, 1)
        if members.count >= expected { return }
        guard manager else { return }

        let roster = try await api.chatMembers(chatId: chat.id)
        // Обновляется после каждого add: следующий проход не должен повторно
        // добавлять то, что уже попало в группу.
        var known = Set(members)
        for member in roster where member.userId != userId {
            let devices = Set(member.deviceIds ?? [])
            if !devices.isDisjoint(with: known) { continue }
            guard let kp = try? await api.keyPackageWithDevice(userId: member.userId),
                  !known.contains(kp.deviceId) else { continue }
            let epochBeforeAdd = crypto.epoch(groupId: chat.id)
            guard let addition = crypto.addMember(groupId: chat.id, keyPackage: kp.package) else {
                // Ошибка ядра (включая DuplicateSignatureKey) не доказывает
                // членство: перечитываем фактический состав и добавляем в
                // known только реально присутствующие устройства.
                known = Set(try groupMembers(chat.id))
                continue
            }
            Self.notifyEpochChanged(chatId: chat.id, previous: epochBeforeAdd,
                                    current: crypto.epoch(groupId: chat.id))
            // Проверка ДО отправки Commit: коммит без обоих устройств в
            // составе сделал бы переписку нечитаемой.
            let after = try groupMembers(chat.id)
            if let problem = Self.rosterProblem(members: after,
                                                ownDeviceId: crypto.deviceId,
                                                peerDeviceId: kp.deviceId) {
                throw ChatCryptoError.groupNotReady(problem)
            }
            known = Set(after)
            _ = try await api.sendEnvelope(
                chatId: chat.id,
                clientMsgId: UUID().uuidString.lowercased(),
                type: "mls_commit",
                payload: CommitPayload(commit: addition.commit.base64EncodedString(),
                                       welcome: addition.welcome.base64EncodedString())
            )
        }
    }

    // MARK: - Отправка

    /// Шифрует и отправляет текст. Возвращает подтверждённую строку, чтобы
    /// экран заменил ею «часики» даже если ответ сервера пришёл с опозданием.
    ///
    /// `forwardedFrom` едет внутри конверта: сервер не должен знать даже того,
    /// что сообщение переслано, поэтому подпись «Переслано от …» — это часть
    /// шифротекста, а не поле в запросе.
    func send(text: String, to chat: APIChat, replyTo: String? = nil,
              forwardedFrom: String? = nil,
              forwardedVerified: Bool? = nil) async throws -> SendResult {
        try await ensureGroup(for: chat)
        let payload = NXMessagePayload(text: text, media: nil,
                                       forwardedFrom: forwardedFrom,
                                       forwardedVerified: forwardedVerified)
        let plaintext = try JSONEncoder().encode(payload)
        guard let ciphertext = crypto.encrypt(groupId: chat.id, plaintext: plaintext) else {
            throw ChatCryptoError.encryptFailed
        }
        return try await api.sendEnvelope(
            chatId: chat.id,
            clientMsgId: UUID().uuidString.lowercased(),
            type: "mls_application",
            payload: CiphertextPayload(ciphertextHex: ciphertext.hexString),
            replyTo: replyTo
        )
    }

    /// Медиа едет тем же MLS-конвертом, что и текст: сервер видит только
    /// шифротекст, а ключ файла лежит внутри дескриптора. `clientMsgId`
    /// приходит снаружи, чтобы оптимистичный пузырь и подтверждение сервера
    /// были одной строкой, а не двумя.
    func send(media: NXMedia, text: String, to chat: APIChat,
              replyTo: String? = nil, clientMsgId: String) async throws -> SendResult {
        try await ensureGroup(for: chat)
        let payload = NXMessagePayload(text: text.isEmpty ? nil : text, media: media.wire)
        let plaintext = try JSONEncoder().encode(payload)
        guard let ciphertext = crypto.encrypt(groupId: chat.id, plaintext: plaintext) else {
            throw ChatCryptoError.encryptFailed
        }
        return try await api.sendEnvelope(
            chatId: chat.id,
            clientMsgId: clientMsgId,
            type: "mls_application",
            payload: CiphertextPayload(ciphertextHex: ciphertext.hexString),
            replyTo: replyTo
        )
    }

    /// Call-key подтверждение тем же MLS-application конвертом, что и текст:
    /// сервер видит только шифротекст. Получатель отфильтрует его из истории и
    /// отдаст слою звонка (`routeDecryptedApplicationPlaintext`).
    ///
    /// `ensureGroup` намеренно НЕ вызывается: звонок не имеет права менять
    /// состав MLS-группы, а отсутствие готовой группы — ошибка, а не повод её
    /// создать. Байты конверта не логируются и не сохраняются; после `encrypt`
    /// вызывающий может занулить свою копию.
    func sendCallKeyEnvelope(_ envelope: Data, to chat: APIChat) async throws -> SendResult {
        let request = try Self.callKeySendRequest(
            envelope,
            chatId: chat.id,
            groupEpoch: crypto.epoch(groupId: chat.id),
            encrypt: { groupId, plaintext in
                self.crypto.encrypt(groupId: groupId, plaintext: plaintext)
            }
        )
        return try await api.sendEnvelope(chatId: request.chatId,
                                          clientMsgId: request.clientMsgId,
                                          type: request.type,
                                          payload: request.payload)
    }

    /// Правка перешифровывает текст и заменяет конверт той же строки. Сервер
    /// проверяет авторство, но содержимого не видит: новая версия — такой же
    /// MLS-конверт, как и первая.
    func edit(text: String, messageId: String, in chat: APIChat) async throws -> APIMessage {
        try await ensureGroup(for: chat)
        let payload = NXMessagePayload(text: text, media: nil)
        let plaintext = try JSONEncoder().encode(payload)
        guard let ciphertext = crypto.encrypt(groupId: chat.id, plaintext: plaintext) else {
            throw ChatCryptoError.encryptFailed
        }
        return try await api.editMessage(chatId: chat.id,
                                         messageId: messageId,
                                         payload: CiphertextPayload(ciphertextHex: ciphertext.hexString))
    }

    // MARK: - Приём

    /// Разбирает страницу истории: сначала двигает epoch по commit/welcome,
    /// потом расшифровывает текст. Порядок важен — сообщение до commit'а
    /// относится к прежней эпохе и не откроется.
    ///
    /// Служебные NXEK-конверты call-ключа сюда не попадают: `decodeText`
    /// распознаёт их до JSON/UTF-8 и возвращает nil, а событие смены эпохи
    /// уходит в `mlsEpochChangedHandler`.
    func decode(_ items: [APIMessage], chat: APIChat) -> [ChatMessage] {
        var output: [ChatMessage] = []
        for item in items {
            switch item.type {
            case "mls_commit":
                applyCommit(item, chatId: chat.id)
            case "mls_application":
                if let message = decodeText(item, chatId: chat.id) {
                    output.append(message)
                }
            default:
                continue
            }
        }
        return output.sorted { $0.seq < $1.seq }
    }

    private func applyCommit(_ item: APIMessage, chatId: String) {
        let commit = item.payload["commit"]?.stringValue.flatMap { Data(base64Encoded: $0) }
        let welcome = item.payload["welcome"]?.stringValue.flatMap { Data(base64Encoded: $0) }

        if crypto.epoch(groupId: chatId) == nil {
            guard let welcome else {
                NexusLog.error("mls_commit без welcome для устройства без группы")
                return
            }
            guard crypto.joinGroup(groupId: chatId, welcome: welcome) else {
                NexusLog.error("join_group: \(CryptoBridge.lastError())")
                return
            }
            Self.notifyEpochChanged(chatId: chatId, previous: nil,
                                    current: crypto.epoch(groupId: chatId))
            return
        }
        if let commit {
            let epochBefore = crypto.epoch(groupId: chatId)
            if crypto.process(groupId: chatId, message: commit) != nil {
                Self.notifyEpochChanged(chatId: chatId, previous: epochBefore,
                                        current: crypto.epoch(groupId: chatId))
            }
        }
    }

    private func decodeText(_ item: APIMessage, chatId: String) -> ChatMessage? {
        guard let hex = item.payload["ciphertext_hex"]?.stringValue,
              let data = Data(hexString: hex)
        else { return nil }

        let epochBefore = crypto.epoch(groupId: chatId)
        guard let processed = crypto.process(groupId: chatId, message: data),
              processed.0 == 0
        else { return nil }
        // Application-сообщение обычно эпоху не меняет, но если plaintext
        // оказался встроенным commit'ом — слой звонка должен узнать и об этом.
        Self.notifyEpochChanged(chatId: chatId, previous: epochBefore,
                                current: crypto.epoch(groupId: chatId))

        // Call-key конверт — не чат. Проверяется ДО JSON/UTF-8: он никогда не
        // возвращается в историю/UI и не сохраняется как сообщение.
        if Self.routeDecryptedApplicationPlaintext(processed.1, chatId: chatId) {
            return nil
        }

        // Версия 2 — JSON-конверт, версия 1 — голый UTF-8. Текст, случайно
        // начинающийся с "{", не должен исчезнуть: не разобрался как JSON —
        // читаем как строку.
        var text = ""
        var forwarded: String?
        var forwardedVerified: Bool?
        var media: NXMedia?
        if let payload = try? JSONDecoder().decode(NXMessagePayload.self, from: processed.1),
           payload.v >= 2, payload.text != nil || payload.media != nil {
            text = payload.text ?? ""
            forwarded = payload.forwardedFrom
            forwardedVerified = payload.forwardedVerified
            media = payload.media.map(NXMedia.init(wire:))
        } else if let raw = String(data: processed.1, encoding: .utf8) {
            text = raw
        } else {
            return nil
        }

        return ChatMessage(id: item.id,
                           chatId: chatId,
                           seq: item.chatSeq,
                           senderId: item.senderId,
                           text: text,
                           createdAt: DateParsing.date(from: item.createdAt) ?? Date(),
                           status: .sent,
                           media: media,
                           replyTo: item.replyTo,
                           editedAt: item.editedAt.flatMap { DateParsing.date(from: $0) },
                           reactions: item.reactions,
                           forwardedFrom: forwarded,
                           forwardedVerified: forwardedVerified)
    }
}

/// Подготовленная MLS-application отправка одного call-key конверта `NXEK`.
/// Существует, чтобы проводной контракт отправки (`type: "mls_application"` +
/// шифротекст) проверялся тестами без сети и MLS-ядра, а слой звонка не знал,
/// как кодируются чат-конверты.
struct NXMLSCallKeySendRequest {
    let chatId: String
    let clientMsgId: String
    let type: String
    let payload: CiphertextPayload
}
