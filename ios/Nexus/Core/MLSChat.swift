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
/// Tracks which direct-chat group-creation commit currently owns the local MLS
/// group. Group-creation commits carry `rekey: true`; either participant may
/// create one, and the server's per-chat `chat_seq` order decides the winner
/// (newest reset wins). The mapping survives restarts; a reinstall removes both
/// this map and the MLS store, which is harmless because there is no local
/// group to protect then.
enum MLSDirectResetLog {
    private static let defaultsKey = "nexus.mls.directResetSeq"

    private static func all() -> [String: Int64] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let value = try? JSONDecoder().decode([String: Int64].self, from: data)
        else { return [:] }
        return value
    }

    static func seq(for chatID: String) -> Int64 {
        all()[chatID] ?? 0
    }

    static func record(_ seq: Int64, for chatID: String) {
        guard seq > 0 else { return }
        var map = all()
        guard seq > (map[chatID] ?? 0) else { return }
        map[chatID] = seq
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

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

// MARK: - Ленивый личный чат (локальный черновик)

/// Идентичность локального черновика личного диалога.
///
/// Открытие профиля или результата поиска — ещё не переписка: серверный чат
/// (строка `chats` + членство) и MLS-группа не должны создаваться, пока
/// человек не совершит первое реальное действие (отправит текст/медиа или
/// нажмёт звонок). До этого момента диалог живёт только на устройстве под
/// заведомо несерверным id `draft-<peerID>`. Серверные id — ULID, поэтому
/// такой префикс не может столкнуться с настоящим чатом.
///
/// Правила одинаковы для iOS и Android: оба слоя сессии используют эти
/// функции, а не собственную строковую арифметику.
enum NXDirectChatDraft {
    static let prefix = "draft-"

    static func localID(peerID: String) -> String { prefix + peerID }

    static func isDraft(_ chatID: String) -> Bool { chatID.hasPrefix(prefix) }

    /// peer_id, зашитый в локальный id черновика (`nil` для серверного чата).
    static func peerID(from chatID: String) -> String? {
        guard isDraft(chatID) else { return nil }
        let peer = String(chatID.dropFirst(prefix.count))
        return peer.isEmpty ? nil : peer
    }

    /// Модель диалога для UI до появления серверного чата: настоящий только
    /// профиль собеседника, всё остальное — пустое/нулевое. `id` — локальный,
    /// `unreadCount`/`lastSeq` нулевые, подтверждений второй стороны нет.
    static func chat(peer: APIUser) -> APIChat {
        APIChat(id: localID(peerID: peer.id),
                type: "direct",
                title: nil,
                peer: peer,
                unreadCount: 0,
                lastSeq: 0,
                lastMessage: nil,
                createdAt: nil,
                official: false,
                pinned: nil,
                mutedUntil: nil,
                memberCount: nil,
                myRole: nil,
                peerReadSeq: nil,
                peerDeliveredSeq: nil)
    }
}

// MARK: - Статусы отправленного сообщения

/// Чистые правила статусов «отправлено / доставлено / прочитано», общие для
/// iOS и Android. Галочки двигает только подтверждение сервера/устройства
/// собеседника: локальное «сервер принял» — одна галочка, своё прочтение на
/// другом устройстве не делает сообщение прочитанным собеседником, а
/// посторонний/устаревший receipt не двигает курсор личного диалога.
enum NXReceiptPolicy {
    enum Tick: Equatable {
        case none
        case sent
        case delivered
        case read
    }

    /// Можно ли применить чужое подтверждение (`chat.delivered`/`chat.read`)
    /// к галочкам. Своё событие (reader == я, другое устройство) сюда не
    /// проходит — оно гасит только мой счётчик непрочитанных. В личном
    /// диалоге reader обязан быть собеседником; нулевой seq игнорируется.
    static func acceptsPeerReceipt(viewerID: String?,
                                   chatType: String,
                                   peerID: String?,
                                   receiptUserID: String,
                                   seq: Int64) -> Bool {
        guard seq > 0, let viewerID, !viewerID.isEmpty else { return false }
        guard receiptUserID != viewerID else { return false }
        if chatType == "direct" {
            guard let peerID, !peerID.isEmpty, peerID == receiptUserID else { return false }
        }
        return true
    }

    /// Статус исходящего пузыря. Пока сообщение не подтверждено сервером
    /// (`seq == 0` / не `.sent`) — `none` (часики/ошибка рисует UI). «Прочитано»
    /// требует подтверждённого курсора чтения собеседника `>= seq`; до него —
    /// «доставлено» по курсору доставки; иначе одна галочка «отправлено».
    static func tick(seq: Int64, status: MessageStatus,
                     peerDeliveredSeq: Int64?, peerReadSeq: Int64?) -> Tick {
        guard status == .sent, seq > 0 else { return .none }
        if let read = peerReadSeq, read > 0, seq <= read { return .read }
        if let delivered = peerDeliveredSeq, delivered > 0, seq <= delivered { return .delivered }
        return .sent
    }
}

/// Результат разбора страницы MLS-истории.
///
/// `decode` отдаёт в UI только расшифрованные сообщения (его контракт не
/// меняется), но вызывающему слою нужен ещё и отчёт: какие application'ы не
/// открылись, какой commit остался без welcome, нужна ли догрузка более старой
/// истории и до какого `chat_seq` вообще можно двигать read receipt.
///
/// Отчёт намеренно не содержит байтов конвертов: ключи и шифротекст в UI и
/// логи не попадают.
struct MLSDecodeReport {
    /// Расшифрованные сообщения по `chat_seq` ASC.
    var messages: [ChatMessage] = []
    /// Идентификаторы элементов, которые уже обработаны: расшифрованы, отданы
    /// call-слою как NXEK, применены как commit или не подлежат расшифровке
    /// (надгробие). Повторная обработка тех же элементов расходовала бы
    /// одноразовые MLS-ключи заново и не должна считаться ошибкой.
    var handledItemIDs: Set<String> = []
    /// Application-сообщения, которые не расшифровались. Это кандидаты на
    /// догрузку более старой истории (пропущенный welcome/commit) и повторный
    /// проход после неё — но не повод показать пустой пузырь.
    var unresolvedApplications: [APIMessage] = []
    /// Commit без welcome для устройства без группы: нужен более старый
    /// welcome, иначе MLS-группа на этом устройстве не появится.
    var unresolvedCommits: [APIMessage] = []
    /// Сколько NXEK-конвертов ключа звонка отфильтровано из истории.
    var filteredCallKeyCount = 0
    var appliedCommitCount = 0
    var duplicateCommitCount = 0
    var failedCommitCount = 0
    /// Эпоха MLS после разбора (`nil` — группы на устройстве нет).
    var currentEpoch: UInt64? = nil

    /// Нужна догрузка более старой истории и повторный проход по неразобранным
    /// элементам: страница начинается не с welcome/commit'а, который открывает
    /// эти сообщения.
    var needsHistoryBackfill: Bool {
        !unresolvedApplications.isEmpty || !unresolvedCommits.isEmpty
    }

    /// Самый старый `chat_seq` неразобранного MLS-элемента. Read receipt не
    /// имеет права шагнуть за него: сервер считает unread по
    /// `chat_seq > last_read_seq`, и «прочитанным» стало бы сообщение, которое
    /// человек так и не увидел.
    var unresolvedMinSeq: Int64? {
        (unresolvedApplications + unresolvedCommits)
            .map(\.chatSeq)
            .filter { $0 > 0 }
            .min()
    }
}

/// Шифрование и расшифровка переписки. Не хранит состояние UI: только
/// криптоядро и API.
final class MLSChat {
    private let api: APIClient
    private let crypto: CryptoBridge
    private let userId: String

    /// Наибольший `chat_seq` уже применённого commit'а по каждому чату.
    ///
    /// Нужен, чтобы повторная страница истории (или реплей outbox) не гоняла
    /// старый commit через MLS повторно: ядро ответило бы ошибкой эпохи, а
    /// вызывающему слою пришлось бы гадать, дубликат это или сломанный commit.
    private var lastCommitSeq: [String: Int64] = [:]

    /// Итог последнего вызова `decodeText`. Возврат `ChatMessage?` не умеет
    /// отличить NXEK (отдан call-слою) от битой нагрузки и провала MLS, а
    /// менять сигнатуру `decodeText` нельзя: это единственный путь, куда
    /// приходит расшифрованный application. Вызовы строго синхронные и
    /// последовательные (один MLSChat на сессию), поэтому side-channel
    /// безопасен.
    private var lastApplicationOutcome: ApplicationOutcome?

    /// Шов для тестов: страницы истории для bootstrap личного диалога. В
    /// продакшне nil — страницы читаются из REST (`api.messages`). Тесты
    /// подставляют синтетические страницы, чтобы не ходить в сеть.
    var historyPageLoader: ((_ chatId: String, _ before: Int64?) async throws -> MessagesPage)?

    private let savedHistory: SavedHistory?

    private func sealApplication(_ plaintext: Data, for chat: APIChat) -> Data? {
        if chat.isSaved {
            guard chat.createdBy == userId, chat.memberCount == 1, chat.myRole == "owner" else { return nil }
            return savedHistory?.seal(plaintext, chatID: chat.id)
        }
        return crypto.encrypt(groupId: chat.id, plaintext: plaintext)
    }

    init(api: APIClient, crypto: CryptoBridge, userId: String, savedHistory: SavedHistory? = nil) {
        self.savedHistory = savedHistory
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
                NexusDiagnostics.record(.nxekDeliveryReceived, result: "malformed",
                                        fields: [.chatID: chatId,
                                                 .errorClass: "malformed_header"])
                NexusDiagnostics.record(.nxekParsed, result: "failed",
                                        fields: [.chatID: chatId,
                                                 .errorClass: "malformed_header"])
                NexusLog.error("call-key: NXEK header parse inconsistency; dropped")
                return true
            }
            // Диагностика handshake: оба события несут call_id/group_id/epoch,
            // чтобы слой звонка видел, что NXEK дошёл и разобран. Байты
            // конверта и ключи сюда не попадают.
            let nxekFields: [NexusDiagnosticField: String] = [
                .chatID: chatId,
                .groupID: envelope.groupId,
                .callID: envelope.callId,
                .epoch: String(envelope.epoch),
            ]
            NexusDiagnostics.record(.nxekDeliveryReceived, fields: nxekFields)
            NexusDiagnostics.record(.nxekParsed, fields: nxekFields)
            deliverCallKeyEnvelope(plaintext, envelope: envelope)
            return true
        }
        guard looksLikeCallKeyControl(plaintext) else { return false }
        // Известная версия/kind, но битые длины: это не текст пользователя, а
        // испорченный служебный конверт. В историю его отдавать нельзя.
        NexusDiagnostics.record(.nxekParsed, result: "failed",
                                fields: [.chatID: chatId,
                                         .errorClass: "malformed_header"])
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
        NexusDiagnostics.record(.mlsEpochChanged, fields: [
            .chatID: chatId,
            .epoch: String(current),
            .stage: previous == nil ? "group_created" : "epoch_advanced",
        ])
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

        // Своя MLS-группа в личном чате — это fork, если создатель уже
        // прислал свою. Поэтому до create_group ищем его Welcome в истории:
        // кто вошёл по Welcome создателя, тот и пишет в каноническую группу.
        // Если истории нет/сеть недоступна, группы по-прежнему нет — тогда
        // политика ниже решает, можно ли создавать свою.
        if chat.type == "direct", crypto.epoch(groupId: chat.id) == nil {
            await bootstrapDirectGroupFromHistory(chat)
        }

        var createdGroup = false
        if crypto.epoch(groupId: chat.id) == nil {
            // Не-создатель не имеет права создавать параллельную группу:
            // его Welcome уже мог быть отправлен создателем, и вторая группа
            // с другими ключами навсегда развела бы переписку. Пока своего
            // Welcome создателя нет, честно ждём его, а не форкаем.
            // Старый сервер (createdBy == nil) и сам создатель — как раньше.
            if chat.type == "direct" {
                guard Self.mayCreateDirectGroup(createdBy: chat.createdBy,
                                                localUserId: userId) else {
                    throw ChatCryptoError.groupNotReady(
                        "MLS-группа ещё не создана создателем чата")
                }
            }
            guard crypto.createGroup(chat.id) else {
                NexusDiagnostics.record(.mlsGroupCreated, result: "failed",
                                        fields: [.chatID: chat.id,
                                                 .errorClass: "create_group_failed"])
                throw ChatCryptoError.groupNotReady("create_group: \(CryptoBridge.lastError())")
            }
            createdGroup = true
            NexusDiagnostics.record(.mlsGroupCreated, fields: [
                .chatID: chat.id,
                .epoch: String(crypto.epoch(groupId: chat.id) ?? 0),
                .kind: "direct",
            ])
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
            NexusDiagnostics.record(.mlsCommitFailed, result: "failed",
                                    fields: [.chatID: chat.id,
                                             .chatSeq: String(chat.lastSeq),
                                             .errorClass: "add_member_failed"])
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
        let commitResult = try await api.sendEnvelope(
            chatId: chat.id,
            clientMsgId: UUID().uuidString.lowercased(),
            type: "mls_commit",
            payload: CommitPayload(commit: addition.commit.base64EncodedString(),
                                   welcome: addition.welcome.base64EncodedString(),
                                   rekey: createdGroup ? true : nil)
        )
        if createdGroup {
            MLSDirectResetLog.record(commitResult.chatSeq, for: chat.id)
        }
        NexusDiagnostics.record(.mlsCommitApplied, fields: [
            .chatID: chat.id,
            .chatSeq: String(commitResult.chatSeq),
            .epoch: String(crypto.epoch(groupId: chat.id) ?? 0),
            .direction: "out",
        ])
        guard try groupIsUsable(chat.id, peerDeviceId: peer.deviceId) else {
            throw ChatCryptoError.groupNotReady("собеседник не попал в группу")
        }
    }

    // MARK: - Личный чат: каноническая группа создателя

    /// Максимум страниц истории (по 50 сообщений), просматриваемых в поиске
    /// Welcome создателя перед созданием собственной MLS-группы.
    static let directGroupBootstrapMaxPages = 20

    /// Разрешено ли создать собственную MLS-группу личного диалога, если в
    /// истории не нашлось Welcome создателя. `createdBy == nil` — старый
    /// сервер, поведение прежнее; создатель создаёт; не-создатель ждёт.
    static func mayCreateDirectGroup(createdBy: String?, localUserId: String) -> Bool {
        // Group-creation commits now carry `rekey: true`, and the server lets
        // either participant send them; chat_seq (newest wins) resolves a
        // simultaneous creation. Anyone may therefore start or restart a
        // direct MLS group; the creator is no longer a gate.
        _ = createdBy
        _ = localUserId
        return true
    }

    /// Условия починки fork'а личного чата. Лечим только когда:
    ///  * это личный диалог;
    ///  * в конверте есть Welcome (без него войти некуда);
    ///  * отправитель commit'а — создатель чата, и он известен (created_by);
    ///  * локальный пользователь — не создатель.
    ///
    /// Последние два условия обязательны: без них создатель A, получив
    /// commit от B, ушёл бы в группу B (симметричный fork), а Welcome без
    /// created_by не доказывает, чья группа каноническая.
    static func canHealFork(chatType: String,
                            createdBy: String?,
                            senderId: String,
                            localUserId: String,
                            hasWelcome: Bool) -> Bool {
        guard chatType == "direct", hasWelcome else { return false }
        guard let createdBy, !createdBy.isEmpty else { return false }
        guard localUserId != createdBy, senderId == createdBy else { return false }
        return true
    }

    /// Поднимает каноническую MLS-группу личного диалога из серверной истории
    /// ДО создания своей. Читаются только `mls_commit` в `chat_seq` ASC:
    /// application/NXEK не декодируются, поэтому их одноразовые ключи не
    /// расходуются и последующий decode/приём расшифрует их штатно. Ошибки
    /// сети не бросаются наружу: политика в `ensureGroup` сама решит, можно
    /// ли создавать группу (не-создатель получит groupNotReady, а не
    /// параллельную группу).
    private func bootstrapDirectGroupFromHistory(_ chat: APIChat) async {
        guard chat.type == "direct", crypto.epoch(groupId: chat.id) == nil else { return }
        var commits: [APIMessage] = []
        var seen = Set<String>()
        var before: Int64?
        var pages = 0
        while pages < Self.directGroupBootstrapMaxPages {
            let page: MessagesPage
            do {
                page = try await loadHistoryPage(chatId: chat.id, before: before)
            } catch {
                NexusLog.error("mls bootstrap: history page failed: \(error.localizedDescription)")
                break
            }
            pages += 1
            for item in page.messages where item.type == "mls_commit" {
                if seen.insert(item.id).inserted { commits.append(item) }
            }
            // История от новых к старым; следующая страница — строго старше
            // самого старого seq этой. Нет has_more/курсора — листать нечего.
            guard page.hasMore,
                  let oldest = page.messages.map(\.chatSeq).filter({ $0 > 0 }).min(),
                  oldest > 0
            else { break }
            if let before, oldest >= before { break }
            before = oldest
        }
        // Только commit'ы и только в хронологическом порядке: Welcome
        // создателя должен примениться раньше его же последующих commit'ов.
        for item in Self.chronological(commits) {
            _ = applyCommit(item, chatId: chat.id, chat: chat, transport: "rest")
        }
    }

    private func loadHistoryPage(chatId: String, before: Int64?) async throws -> MessagesPage {
        if let historyPageLoader {
            return try await historyPageLoader(chatId, before)
        }
        return try await api.messages(chatId: chatId, before: before)
    }

    private func ensureGroupRoster(_ chat: APIChat) async throws {
        let manager = chat.myRole == "owner" || chat.myRole == "admin"
        if crypto.epoch(groupId: chat.id) == nil {
            guard manager else {
                throw ChatCryptoError.groupNotReady("ждём приглашения в группу")
            }
            guard crypto.createGroup(chat.id) else {
                NexusDiagnostics.record(.mlsGroupCreated, result: "failed",
                                        fields: [.chatID: chat.id,
                                                 .errorClass: "create_group_failed"])
                throw ChatCryptoError.groupNotReady("create_group: \(CryptoBridge.lastError())")
            }
            NexusDiagnostics.record(.mlsGroupCreated, fields: [
                .chatID: chat.id,
                .epoch: String(crypto.epoch(groupId: chat.id) ?? 0),
                .kind: "group",
            ])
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
            let commitResult = try await api.sendEnvelope(
                chatId: chat.id,
                clientMsgId: UUID().uuidString.lowercased(),
                type: "mls_commit",
                payload: CommitPayload(commit: addition.commit.base64EncodedString(),
                                       welcome: addition.welcome.base64EncodedString())
            )
            NexusDiagnostics.record(.mlsCommitApplied, fields: [
                .chatID: chat.id,
                .chatSeq: String(commitResult.chatSeq),
                .epoch: String(crypto.epoch(groupId: chat.id) ?? 0),
                .direction: "out",
            ])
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
        NexusDiagnostics.record(.mlsEncryptStarted, fields: [.chatID: chat.id,
                                                             .kind: "text"])
        guard let ciphertext = sealApplication(plaintext, for: chat) else {
            NexusDiagnostics.record(.mlsEncryptFailed, result: "failed",
                                    fields: [.chatID: chat.id, .kind: "text",
                                             .errorClass: "encrypt_failed"])
            throw ChatCryptoError.encryptFailed
        }
        NexusDiagnostics.record(.mlsEncryptSuccess, fields: [
            .chatID: chat.id,
            .kind: "text",
            .byteCount: String(ciphertext.count),
        ])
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
              replyTo: String? = nil, clientMsgId: String,
              forwardedFrom: String? = nil, forwardedVerified: Bool? = nil,
              stickerPack: NXStickerPackRef? = nil) async throws -> SendResult {
        try await ensureGroup(for: chat)
        let payload = NXMessagePayload(text: text.isEmpty ? nil : text, media: media.wire,
                                       forwardedFrom: forwardedFrom, forwardedVerified: forwardedVerified,
                                       stickerPack: stickerPack)
        let plaintext = try JSONEncoder().encode(payload)
        NexusDiagnostics.record(.mlsEncryptStarted, fields: [.chatID: chat.id,
                                                             .kind: "media"])
        guard let ciphertext = sealApplication(plaintext, for: chat) else {
            NexusDiagnostics.record(.mlsEncryptFailed, result: "failed",
                                    fields: [.chatID: chat.id, .kind: "media",
                                             .errorClass: "encrypt_failed"])
            throw ChatCryptoError.encryptFailed
        }
        NexusDiagnostics.record(.mlsEncryptSuccess, fields: [
            .chatID: chat.id,
            .kind: "media",
            .byteCount: String(ciphertext.count),
        ])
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
        let groupEpoch = crypto.epoch(groupId: chat.id)
        NexusDiagnostics.record(.nxekEncryptStarted, fields: [
            .chatID: chat.id,
            .groupID: chat.id,
            .epoch: groupEpoch.map(String.init) ?? "none",
        ])
        let request = try Self.callKeySendRequest(
            envelope,
            chatId: chat.id,
            groupEpoch: groupEpoch,
            encrypt: { groupId, plaintext in
                let ciphertext = self.crypto.encrypt(groupId: groupId, plaintext: plaintext)
                if let ciphertext {
                    NexusDiagnostics.record(.nxekCiphertextCreated, fields: [
                        .chatID: chat.id,
                        .groupID: chat.id,
                        .epoch: groupEpoch.map(String.init) ?? "none",
                        .byteCount: String(ciphertext.count),
                    ])
                } else {
                    NexusDiagnostics.record(.nxekCiphertextCreated, result: "failed",
                                            fields: [
                                                .chatID: chat.id,
                                                .groupID: chat.id,
                                                .epoch: groupEpoch.map(String.init) ?? "none",
                                                .errorClass: "encrypt_failed",
                                            ])
                }
                return ciphertext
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
        NexusDiagnostics.record(.mlsEncryptStarted, fields: [.chatID: chat.id,
                                                             .kind: "edit"])
        guard let ciphertext = sealApplication(plaintext, for: chat) else {
            NexusDiagnostics.record(.mlsEncryptFailed, result: "failed",
                                    fields: [.chatID: chat.id, .kind: "edit",
                                             .errorClass: "encrypt_failed"])
            throw ChatCryptoError.encryptFailed
        }
        NexusDiagnostics.record(.mlsEncryptSuccess, fields: [
            .chatID: chat.id,
            .kind: "edit",
            .byteCount: String(ciphertext.count),
        ])
        return try await api.editMessage(chatId: chat.id,
                                         messageId: messageId,
                                         payload: CiphertextPayload(ciphertextHex: ciphertext.hexString))
    }

    // MARK: - Приём

    /// Хронологический порядок MLS-элементов страницы.
    ///
    /// Сервер отдаёт историю от новых к старым, а MLS — строго
    /// последовательный протокол: commit, обработанный после более поздних
    /// application-сообщений, меняет эпоху задним числом, и эти сообщения
    /// навсегда остаются нерасшифрованными (прошлые эпохи ядро не хранит).
    /// Поэтому сортировка по `chat_seq` ASC — часть криптографического
    /// контракта, а не косметика UI.
    ///
    /// При равном `chat_seq` (сервер так не делает, но страницы могут
    /// склеиваться вызывающим слоем) порядок стабилизируется по `created_at`,
    /// затем по id: повторный разбор не должен зависеть от порядка словаря.
    static func chronological(_ items: [APIMessage]) -> [APIMessage] {
        items.sorted { lhs, rhs in
            if lhs.chatSeq != rhs.chatSeq { return lhs.chatSeq < rhs.chatSeq }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }
    }

    /// Максимальный `chat_seq`, который можно отправить в read receipt.
    ///
    /// Основа — только реально показанные сообщения (`displayedMaxSeq`).
    /// Неразобранный MLS-элемент (`unresolvedMinSeq`) — барьер: сервер считает
    /// unread по `chat_seq > last_read_seq`, поэтому «прочитанным» стало бы
    /// сообщение, которого человек не видел, и из счётчика оно исчезло бы
    /// навсегда. Commit и NXEK сами по себе в счётчик не входят и барьером не
    /// считаются: они либо применены, либо отфильтрованы, а не «показаны как
    /// текст».
    static func readThroughSeq(displayedMaxSeq: Int64?,
                               unresolvedMinSeq: Int64?) -> Int64? {
        guard let displayed = displayedMaxSeq, displayed > 0 else { return nil }
        guard let barrier = unresolvedMinSeq, barrier > 0 else { return displayed }
        let capped = min(displayed, barrier - 1)
        return capped > 0 ? capped : nil
    }

    /// Локальная MLS-эпоха чата (`nil` — группы на устройстве ещё нет).
    /// Вызывающему слою это нужно, чтобы решить, догружать ли историю до
    /// welcome, а не расшифровывать заведомо пустую страницу.
    func localEpoch(chatId: String) -> UInt64? {
        crypto.epoch(groupId: chatId)
    }

    /// Максимальный `chat_seq`, который клиент вправе считать обработанным.
    ///
    /// Сервер считает непрочитанным любой `mls_application` от собеседника,
    /// включая служебный NXEK (тип конверта сервер не знает — E2EE). Если
    /// рубеж прочтения ограничивать только показанными сообщениями, то после
    /// звонкового NXEK счётчик непрочитанных зависает навсегда: показывать
    /// такой конверт нельзя, а его seq выше последнего текста. Поэтому
    /// обработанные без показа элементы (NXEK, commit/welcome, надгробие,
    /// неисправимо битый plaintext) тоже двигают кандидата. Провал MLS
    /// (`cryptoFailure`) сюда не входит и остаётся барьером `unresolvedMinSeq`.
    static func readCursorCandidate(displayedMaxSeq: Int64?,
                                    handledMaxSeq: Int64?) -> Int64? {
        let displayed = (displayedMaxSeq ?? 0) > 0 ? (displayedMaxSeq ?? 0) : 0
        let handled = (handledMaxSeq ?? 0) > 0 ? (handledMaxSeq ?? 0) : 0
        let best = max(displayed, handled)
        return best > 0 ? best : nil
    }

    /// Разбирает страницу истории: сначала двигает epoch по commit/welcome,
    /// потом расшифровывает текст. Порядок — строго хронологический, см.
    /// `chronological`.
    ///
    /// Служебные NXEK-конверты call-ключа сюда не попадают: `decodeText`
    /// распознаёт их до JSON/UTF-8, а событие смены эпохи уходит в
    /// `mlsEpochChangedHandler`. Контракт возврата для UI не изменился —
    /// расшифрованные сообщения по seq ASC.
    func decode(_ items: [APIMessage], chat: APIChat) -> [ChatMessage] {
        decodeWithReport(items, chat: chat).messages
    }

    /// Полный разбор страницы: сообщения для UI + отчёт о неразобранном.
    ///
    /// Поведение по особым случаям:
    ///  * welcome применяется только когда группы ещё нет; повторный welcome
    ///    (и commit на уже применённой эпохе) — дубликат, а не ошибка;
    ///  * commit без welcome для устройства без группы — сигнал «нужна более
    ///    старая страница», элемент попадает в `unresolvedCommits`;
    ///  * application, который не открылся, попадает в
    ///    `unresolvedApplications` и НИКОГДА не превращается в пустое
    ///    сообщение: непрочитанное не должно выглядеть как пустой пузырь;
    ///  * NXEK и надгробия считаются обработанными и не блокируют read receipt.
    func decodeWithReport(_ items: [APIMessage], chat: APIChat,
                          transport: String = "rest") -> MLSDecodeReport {
        var report = MLSDecodeReport()
        for item in Self.chronological(items) {
            switch item.type {
            case "mls_commit":
                switch applyCommit(item, chatId: chat.id, chat: chat, transport: transport) {
                case .applied, .joined:
                    report.appliedCommitCount += 1
                    report.handledItemIDs.insert(item.id)
                case .duplicate:
                    report.duplicateCommitCount += 1
                    report.handledItemIDs.insert(item.id)
                case .missingWelcome:
                    report.unresolvedCommits.append(item)
                case .failed:
                    // Битая служебная нагрузка: это не сообщение чата и не
                    // повод для догрузки (старая страница её не починит).
                    // В историю/UI не попадает.
                    report.failedCommitCount += 1
                    report.handledItemIDs.insert(item.id)
                }
            case "mls_application":
                // Надгробие: расшифровывать нечего, ключ не расходуем.
                if item.deletedAt != nil {
                    report.handledItemIDs.insert(item.id)
                    continue
                }
                lastApplicationOutcome = nil
                if let message = decodeText(item, chatId: chat.id, saved: chat.isSaved && chat.createdBy == userId, transport: transport) {
                    report.messages.append(message)
                    report.handledItemIDs.insert(item.id)
                    NexusDiagnostics.record(.messageReceived, fields: [
                        .chatID: chat.id,
                        .messageID: item.id,
                        .senderID: item.senderId,
                        .chatSeq: String(item.chatSeq),
                        .transport: transport,
                    ])
                    continue
                }
                switch lastApplicationOutcome ?? .malformed {
                case .callKey:
                    report.filteredCallKeyCount += 1
                    report.handledItemIDs.insert(item.id)
                case .cryptoFailure:
                    if item.senderId == userId {
                        // Своё сообщение на этом устройстве не открывается
                        // повторно (ключ израсходован при шифровании), а сервер
                        // не считает свои сообщения непрочитанными: это не
                        // барьер read receipt и не повод для догрузки истории.
                        // Пустой пузырь всё равно не рисуем.
                        report.handledItemIDs.insert(item.id)
                        NexusDiagnostics.record(.messageDuplicateIgnored, fields: [
                            .chatID: chat.id,
                            .messageID: item.id,
                            .senderID: item.senderId,
                            .transport: transport,
                            .reason: "own_message_not_decryptable",
                        ])
                    } else {
                        report.unresolvedApplications.append(item)
                        NexusDiagnostics.record(.messageUnresolved, result: "crypto_failed",
                                                fields: [.chatID: chat.id,
                                                         .messageID: item.id,
                                                         .senderID: item.senderId,
                                                         .chatSeq: String(item.chatSeq),
                                                         .transport: transport,
                                                         .errorClass: "crypto_failed"])
                    }
                case .message, .malformed:
                    // Сообщения нет по неисправимой причине (не наш конверт,
                    // битый plaintext, пустой v2): пустой пузырь не рисуем.
                    // Ключ MLS уже израсходован, повтор не поможет.
                    report.handledItemIDs.insert(item.id)
                }
            default:
                continue
            }
        }
        report.messages.sort { $0.seq < $1.seq }
        report.currentEpoch = crypto.epoch(groupId: chat.id)
        return report
    }

    // MARK: - Commit / welcome

    private enum CommitOutcome {
        /// Commit применён: эпоха сдвинулась (или подтверждена).
        case applied
        /// Устройство вошло в группу по welcome.
        case joined
        /// Старый/повторный commit или повторный welcome: не ошибка страницы.
        case duplicate
        /// Устройство без группы, а welcome в конверте нет: нужна догрузка.
        case missingWelcome
        /// Испорченный конверт: в историю не попадает, чиниться нечем.
        case failed
    }

    private func applyCommit(_ item: APIMessage, chatId: String,
                             chat: APIChat? = nil,
                             transport: String = "rest") -> CommitOutcome {
        let commit = item.payload["commit"]?.stringValue.flatMap { Data(base64Encoded: $0) }
        let welcome = item.payload["welcome"]?.stringValue.flatMap { Data(base64Encoded: $0) }

        // Group-creation commits from the new protocol: either participant may
        // start a fresh MLS group after a reinstall, and the newest reset by
        // server chat_seq wins. Adopt a newer peer reset even when a local
        // group already exists; ignore older/own echoes.
        if chat?.type == "direct", item.isDirectRekeyCommit {
            if item.senderId == userId {
                MLSDirectResetLog.record(item.chatSeq, for: chatId)
                return .duplicate
            }
            if item.chatSeq > 0, let seen = lastCommitSeq[chatId], item.chatSeq <= seen {
                return .duplicate
            }
            if item.chatSeq <= MLSDirectResetLog.seq(for: chatId) {
                return .duplicate
            }
            guard let welcome else {
                NexusDiagnostics.record(.mlsCommitFailed, result: "missing_welcome",
                                        fields: [.chatID: chatId,
                                                 .chatSeq: String(item.chatSeq),
                                                 .transport: transport,
                                                 .errorClass: "missing_welcome",
                                                 .missing: "welcome"])
                return .missingWelcome
            }
            guard crypto.joinGroup(groupId: chatId, welcome: welcome) else {
                NexusDiagnostics.record(.mlsCommitFailed, result: "failed",
                                        fields: [.chatID: chatId,
                                                 .chatSeq: String(item.chatSeq),
                                                 .transport: transport,
                                                 .errorClass: "join_failed"])
                NexusLog.error("reset join_group: \(CryptoBridge.lastError())")
                return .failed
            }
            MLSDirectResetLog.record(item.chatSeq, for: chatId)
            lastCommitSeq[chatId] = max(lastCommitSeq[chatId] ?? 0, item.chatSeq)
            NexusDiagnostics.record(.mlsJoined, fields: [
                .chatID: chatId,
                .chatSeq: String(item.chatSeq),
                .epoch: String(crypto.epoch(groupId: chatId) ?? 0),
                .transport: transport,
            ])
            Self.notifyEpochChanged(chatId: chatId, previous: nil,
                                    current: crypto.epoch(groupId: chatId))
            return .joined
        }

        if crypto.epoch(groupId: chatId) == nil {
            guard let welcome else {
                NexusDiagnostics.record(.mlsCommitFailed, result: "missing_welcome",
                                        fields: [.chatID: chatId,
                                                 .chatSeq: String(item.chatSeq),
                                                 .transport: transport,
                                                 .errorClass: "missing_welcome",
                                                 .missing: "welcome"])
                NexusLog.error("mls_commit без welcome для устройства без группы")
                return .missingWelcome
            }
            guard crypto.joinGroup(groupId: chatId, welcome: welcome) else {
                NexusDiagnostics.record(.mlsCommitFailed, result: "failed",
                                        fields: [.chatID: chatId,
                                                 .chatSeq: String(item.chatSeq),
                                                 .transport: transport,
                                                 .errorClass: "join_failed"])
                NexusLog.error("join_group: \(CryptoBridge.lastError())")
                return .failed
            }
            lastCommitSeq[chatId] = max(lastCommitSeq[chatId] ?? 0, item.chatSeq)
            NexusDiagnostics.record(.mlsJoined, fields: [
                .chatID: chatId,
                .chatSeq: String(item.chatSeq),
                .epoch: String(crypto.epoch(groupId: chatId) ?? 0),
                .transport: transport,
            ])
            Self.notifyEpochChanged(chatId: chatId, previous: nil,
                                    current: crypto.epoch(groupId: chatId))
            return .joined
        }

        // Группа уже есть: welcome адресован другому устройству. Повторно
        // join_group не вызываем — это не ошибка и не повод пересоздать группу.
        guard let commit else { return .failed }
        if item.chatSeq > 0, let seen = lastCommitSeq[chatId], item.chatSeq <= seen {
            return .duplicate
        }
        let epochBefore = crypto.epoch(groupId: chatId)
        guard crypto.process(groupId: chatId, message: commit) != nil else {
            // Ошибка уже залогирована ядром. Для вызывающего это старый/чужой
            // commit: сообщения вокруг него читаются дальше, страницу не
            // ломаем. Настоящая потеря ключа проявится в unresolvedApplications.
            //
            // Исключение — fork личного диалога: своя группа уже есть, но
            // пришёл commit создателя чата с Welcome. Если не войти в его
            // группу сейчас, обе стороны навсегда останутся с разными
            // ключами. Условия (создатель, не я, есть Welcome) не дают
            // создателю уйти в чужую группу и не лечат по одному лишь
            // Welcome без created_by.
            if let chat, let welcome,
               Self.canHealFork(chatType: chat.type,
                                createdBy: chat.createdBy,
                                senderId: item.senderId,
                                localUserId: userId,
                                hasWelcome: true),
               healFork(item, chatId: chatId, welcome: welcome,
                        transport: transport) {
                return .joined
            }
            NexusDiagnostics.record(.mlsCommitFailed, result: "process_failed",
                                    fields: [.chatID: chatId,
                                             .chatSeq: String(item.chatSeq),
                                             .transport: transport,
                                             .errorClass: "process_failed"])
            return .duplicate
        }
        lastCommitSeq[chatId] = max(lastCommitSeq[chatId] ?? 0, item.chatSeq)
        NexusDiagnostics.record(.mlsCommitApplied, fields: [
            .chatID: chatId,
            .chatSeq: String(item.chatSeq),
            .epoch: String(crypto.epoch(groupId: chatId) ?? 0),
            .transport: transport,
            .direction: "in",
        ])
        Self.notifyEpochChanged(chatId: chatId, previous: epochBefore,
                                current: crypto.epoch(groupId: chatId))
        return .applied
    }

    /// Вход в каноническую группу создателя по Welcome из его commit'а.
    /// Вызывается только когда `crypto.process` уже не смог применить commit
    /// к локальной (форкнутой) группе. Успешный `join_group` заменяет группу
    /// в ядре; неудачный откатывается транзакцией ядра и оставляет старую
    /// группу нетронутой. Welcome/commit/ключи здесь не логируются и не
    /// сохраняются — только id/seq/эпоха/причина.
    private func healFork(_ item: APIMessage, chatId: String, welcome: Data,
                          transport: String) -> Bool {
        guard crypto.joinGroup(groupId: chatId, welcome: welcome) else {
            NexusDiagnostics.record(.mlsCommitFailed, result: "fork_repair_failed",
                                    fields: [.chatID: chatId,
                                             .chatSeq: String(item.chatSeq),
                                             .transport: transport,
                                             .errorClass: "join_failed",
                                             .reason: "fork_repair"])
            return false
        }
        lastCommitSeq[chatId] = max(lastCommitSeq[chatId] ?? 0, item.chatSeq)
        NexusDiagnostics.record(.mlsJoined, fields: [
            .chatID: chatId,
            .chatSeq: String(item.chatSeq),
            .epoch: String(crypto.epoch(groupId: chatId) ?? 0),
            .transport: transport,
            .reason: "fork_repair",
        ])
        // Эпоха форка и канонической группы часто совпадают (обе epoch 1),
        // поэтому числовой previous скрыл бы замену группы от слоя звонка.
        // Для него это вход в новую группу — сообщаем как previous == nil.
        Self.notifyEpochChanged(chatId: chatId, previous: nil,
                                current: crypto.epoch(groupId: chatId))
        return true
    }

    // MARK: - Application

    private enum ApplicationOutcome {
        /// Расшифрованное сообщение чата (сам `ChatMessage` возвращает
        /// `decodeText`).
        case message
        /// NXEK-конверт ключа звонка: отдан call-слою, в историю не попадает.
        case callKey
        /// Битая/чужая нагрузка: расшифрована, но сообщением не является.
        case malformed
        /// MLS не открыл байты: возможен пропущенный welcome/commit.
        case cryptoFailure
    }

    /// Расшифровывает application-сообщение. Возврат `nil` означает «не
    /// сообщение чата»; причина (NXEK / битые байты / MLS-провал) остаётся в
    /// `lastApplicationOutcome`, чтобы `decodeWithReport` отличил пропуск от
    /// ошибки, требующей догрузки истории.
    private func decodeText(_ item: APIMessage, chatId: String, saved: Bool,
                            transport: String = "rest") -> ChatMessage? {
        guard let hex = item.payload["ciphertext_hex"]?.stringValue,
              let data = Data(hexString: hex)
        else {
            lastApplicationOutcome = .malformed
            NexusDiagnostics.record(.mlsDecryptFailed, result: "malformed_payload",
                                    fields: [.chatID: chatId,
                                             .messageID: item.id,
                                             .transport: transport,
                                             .errorClass: "malformed_payload"])
            return nil
        }

        let epochBefore = crypto.epoch(groupId: chatId)
        NexusDiagnostics.record(.mlsDecryptStarted, fields: [
            .chatID: chatId,
            .messageID: item.id,
            .transport: transport,
            .byteCount: String(data.count),
        ])
        let result: (Int32, Data)?
        if SavedHistory.recognizes(data) {
            guard saved, item.chatId == chatId else { lastApplicationOutcome = .malformed; return nil }
            result = savedHistory?.open(data, chatID: chatId, sender: item.senderId).map { (0, $0) }
        } else {
            result = crypto.process(groupId: chatId, message: data)
        }
        guard let processed = result,
              processed.0 == 0
        else {
            lastApplicationOutcome = .cryptoFailure
            NexusDiagnostics.record(.mlsDecryptFailed, result: "crypto_failed",
                                    fields: [.chatID: chatId,
                                             .messageID: item.id,
                                             .transport: transport,
                                             .errorClass: "process_failed"])
            return nil
        }
        NexusDiagnostics.record(.mlsDecryptSuccess, fields: [
            .chatID: chatId,
            .messageID: item.id,
            .transport: transport,
            .byteCount: String(processed.1.count),
        ])
        // Application-сообщение обычно эпоху не меняет, но если plaintext
        // оказался встроенным commit'ом — слой звонка должен узнать и об этом.
        Self.notifyEpochChanged(chatId: chatId, previous: epochBefore,
                                current: crypto.epoch(groupId: chatId))

        // Call-key конверт — не чат. Проверяется ДО JSON/UTF-8: он никогда не
        // возвращается в историю/UI и не сохраняется как сообщение.
        if Self.routeDecryptedApplicationPlaintext(processed.1, chatId: chatId) {
            lastApplicationOutcome = .callKey
            return nil
        }

        // Версия 2 — JSON-конверт, версия 1 — голый UTF-8. Текст, случайно
        // начинающийся с "{", не должен исчезнуть: не разобрался как JSON —
        // читаем как строку.
        var text = ""
        var forwarded: String?
        var forwardedVerified: Bool?
        var media: NXMedia?
        var stickerPack: NXStickerPackRef?
        if let payload = try? JSONDecoder().decode(NXMessagePayload.self, from: processed.1),
           payload.v >= 2 {
            // JSON-конверт v2. Пустой конверт (без текста и без медиа) — не
            // сообщение: показывать пустой пузырь нельзя.
            let trimmed = payload.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard payload.media != nil || !trimmed.isEmpty else {
                NexusLog.error("mls: JSON-конверт без текста/медиа не отображается")
                lastApplicationOutcome = .malformed
                return nil
            }
            text = payload.text ?? ""
            forwarded = payload.forwardedFrom
            forwardedVerified = payload.forwardedVerified
            media = payload.media.map(NXMedia.init(wire:))
            // Повреждённая или неизвестной версии ссылка не должна ломать
            // показ стикера: сообщение остаётся, окно набора не открывается.
            stickerPack = payload.stickerPack?.validated()
        } else if let raw = String(data: processed.1, encoding: .utf8), !raw.isEmpty {
            // Legacy v1 (или v2-конверт, который не разобрался): весь plaintext
            // — текст сообщения. Текст, случайно начинающийся с фигурной
            // скобки, не должен исчезнуть.
            text = raw
        } else {
            // Не UTF-8 и не JSON: расшифровали служебные/битые байты. Пустой
            // текст вместо сообщения не показываем.
            lastApplicationOutcome = .malformed
            return nil
        }

        lastApplicationOutcome = .message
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
                           forwardedVerified: forwardedVerified,
                           stickerPack: stickerPack)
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
