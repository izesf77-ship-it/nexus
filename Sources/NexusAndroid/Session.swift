//
//  Session.swift
//  NexusAndroid
//
//  Состояние входа и переписки. Криптографии здесь нет: ключ аккаунта
//  распечатывается общим кодом (Core/Escrow.swift) теми же примитивами, что и
//  на iOS, а MLS целиком живёт в Rust-ядре. Android отличается только тем, как
//  он получает эти примитивы и где держит секреты.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
import NexusCore
import NexusCallCore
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
    public var serverNote: String?

    public var me: APIUser?
    public var chats: [APIChat] = []
    /// Устройства аккаунта для экрана настроек.
    public var devices: [APIDevice] = []

    /// Открытый чат и его сообщения. Пустой `openChat` означает список чатов.
    public var openChat: APIChat?
    public var messages: [ChatMessage] = []
    public var isLoadingMessages = false
    public var isSending = false
    public var composer = ""

    /// Сообщение, на которое отвечают. Полоса над композером и `reply_to`
    /// в конверте — единственное, что видит сервер: текст цитаты он не читает.
    public var replyTarget: ChatMessage?
    /// Сообщение, открытое в панели действий (тап по пузырю).
    public var actionTarget: ChatMessage?
    /// Правка: пока поле заполнено, кнопка отправки сохраняет, а не шлёт.
    public var editing: ChatMessage?

    /// Имена участников группы: без них цитата в ответе подписывалась бы
    /// «участник», а реакция — без автора. У диалога имени нет и не нужно:
    /// там собеседник один.
    public var memberNames: [String: String] = [:]
    /// Кто из участников подтверждён сервером. Отдельный набор, потому что
    /// имя нужно всегда, а галочка — только когда сервер её выдал.
    public var verifiedMembers: Set<String> = []

    /// Ссылка-приглашение, пришедшая до входа. Открывается сразу после него.
    public var pendingInvite: String?

    /// Официальный канал: тот же APIChat с type == "system", но читается
    /// отдельно от переписки — в нём нет MLS и нет композера.
    public var channel: APIChat?
    public var channelMessages: [ChatMessage] = []
    public var isLoadingChannel = false

    public let api: APIClient
    private let baseURL: URL
    private let primitives: CryptoPrimitives = RustPrimitives()

    /// Seed аккаунта. Живёт только в памяти: он появляется из escrow в момент
    /// входа и исчезает при выходе. На диск не попадает.
    private var accountSeed: Data?
    private var deviceId: String
    private var crypto: CryptoBridge?
    var chat: MLSChat?

    /// Поколение попытки входа: растёт на каждом входе/регистрации и на
    /// выходе. `establish` сверяет его после каждого сетевого шага, поэтому
    /// устаревшая попытка не коммитит сессию и не подключает call flow после
    /// выхода или нового входа (гонка «быстрый выход → вход»).
    private let authEpoch = SessionAuthEpoch()

    /// Сообщения, расшифрованные из live WS-потока во время звонка.
    /// Android читает переписку через REST, а MLS не позволяет расшифровать
    /// одно и то же сообщение повторно; без этого кэша следующая загрузка
    /// истории (после закрытия экрана звонка) не смогла бы восстановить
    /// сообщения, которые пришли, пока звонок перекрывал чат.
    /// chatId → messageId → сообщение. Живёт только в памяти.
    private var liveDecodedMessages: [String: [String: ChatMessage]] = [:]

    /// MLS-ядро текущего входа. Общему call flow (`NXCallService`) нужен
    /// CryptoBridge как источник E2EE-ключа звонка: ключ по-прежнему выводит
    /// только Rust-ядро. nil — вход не завершён; тогда звонки честно
    /// невозможны (fail closed), а не идут без E2EE.
    var callCryptoBridge: CryptoBridge? { crypto }

    public init(baseURL: URL) {
        self.baseURL = baseURL
        self.api = APIClient(baseURL: baseURL)
        self.deviceId = Session.loadOrCreateDeviceId()
    }

    // MARK: - Запуск

    public func start() async {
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

    /// Вход по имени и ключу восстановления. Ключ не отправляется на сервер:
    /// из него выводится `auth_secret`, сервер отдаёт запечатанный ключ
    /// аккаунта, и только этот ключ подписывает сертификат устройства.
    public func signIn(username rawUsername: String, recoveryKey input: String) async {
        let attempt = authEpoch.begin()
        error = nil
        isWorking = true
        // Устаревшая попытка не сбрасывает isWorking у более новой.
        defer { if authEpoch.isCurrent(attempt) { isWorking = false } }

        let username = rawUsername
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard username.count >= 4 else {
            error = "Имя пользователя короче 4 символов"
            return
        }
        guard let key = RecoveryKey.parse(input) else {
            error = RecoveryKeyError.malformedKey.errorDescription
            return
        }

        do {
            let secret = Escrow.authSecret(key: key.raw, username: username, crypto: primitives)
            guard let secret, secret.count == 32 else {
                throw ChatCryptoError.cryptoUnavailable
            }

            let fetched = try await api.fetchEscrow(username: username, authSecret: secret)
            let seed = try Escrow.open(fetched.escrow, username: username,
                                       key: key.raw, crypto: primitives)
            try await establish(seed: seed, username: username,
                                credential: .ticket(fetched.ticket),
                                attempt: attempt)
        } catch let apiError as APIError {
            if authEpoch.isCurrent(attempt) { self.error = Session.describe(apiError) }
        } catch is SessionAuthError {
            // Сессию отменил выход или более новый вход: новое состояние не
            // трогаем и ошибку не показываем — человек ничего не сломал.
        } catch {
            if authEpoch.isCurrent(attempt) { self.error = Session.describe(error) }
        }
    }

    /// Общая часть входа: сертификат устройства, токены, криптоядро, чаты.
    ///
    /// `attempt` — поколение попытки: после каждого await проверяем, что она
    /// всё ещё актуальна. Выход/новый вход, случившийся во время сетевых
    /// запросов, не должен оставить полу-вошедшую сессию или подключённый
    /// call flow. Состояние коммитится одной операцией на главном акторе
    /// только после того, как все сетевые шаги прошли.
    private func establish(seed: Data, username: String,
                           credential: APIClient.RecoveryCredential,
                           attempt: UInt64) async throws {
        // Teardown прошлого выхода завершаем до сетевых шагов нового входа:
        // detach дожимает end/reject старого звонка транспортом старой сессии,
        // и не должен увидеть credentials уже нового аккаунта. Повторный
        // drain в wiring — страховка на случай выхода во время этого входа.
        await AndroidCallTeardown.shared.drain()
        guard let publicKey = primitives.ed25519PublicKey(seed: seed) else {
            throw ChatCryptoError.cryptoUnavailable
        }
        let user = try await api.lookup(username: username)
        try requireCurrentAttempt(attempt)

        let issued = ISO8601DateFormatter().string(from: Date())
        let publicKeyB64 = publicKey.base64EncodedString()
        let message = ["nexus-device-v1", user.id, deviceId, publicKeyB64, issued]
            .joined(separator: "|")
        guard let signature = primitives.ed25519Sign(seed: seed, message: Data(message.utf8)) else {
            throw ChatCryptoError.cryptoUnavailable
        }

        let payload = DevicePayload(deviceId: deviceId,
                                    publicKey: publicKeyB64,
                                    certificate: signature.base64EncodedString(),
                                    issuedAt: issued,
                                    platform: "android",
                                    name: "NEXUS Android")
        let result = try await api.login(username: username,
                                         credential: credential,
                                         device: payload)
        try requireCurrentAttempt(attempt)
        await api.setCredentials(accessToken: result.tokens.accessToken, deviceId: deviceId)
        await api.setRefreshToken(result.tokens.refreshToken)
        try requireCurrentAttempt(attempt)

        let store = DerivedSecretStore(seed: seed, deviceId: deviceId)
        guard store.isUsable else { throw ChatCryptoError.cryptoUnavailable }
        let bridge = try CryptoBridge(deviceId: deviceId, keys: store)

        // Чаты читаем ДО коммита: сетевой сбой не должен оставлять сессию с
        // открытым MLS-ядром, но без signedIn (иначе следующий вход открывает
        // тот же state-файл параллельно с «полу-вошедшим» бриджем).
        let fetchedChats = try await api.chats()
        try requireCurrentAttempt(attempt)

        // Коммит состояния — одной операцией на главном акторе. После него UI
        // ещё не signedIn: права звонить у него не будет до attach call flow.
        // Проверка поколения — внутри замыкания: выход, случившийся между
        // проверкой выше и этим хопом, не должен получить закоммиченную сессию.
        let committed = await MainActor.run { () -> Bool in
            guard self.authEpoch.isCurrent(attempt) else { return false }
            self.accountSeed = seed
            self.crypto = bridge
            self.chat = MLSChat(api: self.api, crypto: bridge, userId: result.user.id)
            self.me = result.user
            self.chats = fetchedChats
            self.serverNote = nil
            self.error = nil
            AndroidMediaStore.shared.attach(self.api)
            return true
        }
        guard committed else { throw SessionAuthError.superseded }

        // Звонки подключаются после аутентификации и до `phase = .signedIn`:
        // экран профиля сразу читает историю звонков, а кнопки звонка не
        // должны быть доступны без attach. Wiring сам поднимает WS.
        let wired = await AndroidCallAppWiring.sessionDidSignIn(self)
        guard wired else {
            // Выход успел раньше attach: signedIn не выставляем и половину
            // сессии не оставляем (если выход её ещё не вычистил).
            await MainActor.run { self.rollbackUnfinishedSignIn(attempt: attempt) }
            throw SessionAuthError.superseded
        }
        try requireCurrentAttempt(attempt)
        let finished = await MainActor.run { () -> Bool in
            guard self.authEpoch.isCurrent(attempt) else { return false }
            self.phase = .signedIn
            return true
        }
        guard finished else { throw SessionAuthError.superseded }
    }

    /// Выход. Инвалидирует любую незавершённую попытку входа и синхронно
    /// регистрирует teardown call flow: следующий вход обязан дождаться его
    /// до attach (иначе поздняя уборка погасила бы новый transport).
    public func signOut() {
        // Незавершённая попытка входа больше не имеет права коммитить сессию
        // и подключать call flow.
        authEpoch.invalidate()
        isWorking = false
        accountSeed = nil
        crypto = nil
        chat = nil
        me = nil
        chats = []
        messages = []
        liveDecodedMessages = [:]
        openChat = nil
        composer = ""
        channel = nil
        channelMessages = []
        pendingInvite = nil
        phase = .signedOut
        // Общий call flow гасится вместе с сессией: WS-поток звонков — стоп,
        // активный звонок получает end/reject, медиа/аудио/хуки MLS/ключ и
        // sender/provider очищаются внутри detach.
        AndroidCallAppWiring.sessionDidSignOut()
    }

    public func reloadChats() async {
        guard phase == .signedIn else { return }
        do {
            chats = try await api.chats()
        } catch {
            self.error = Session.describe(error)
        }
    }

    // MARK: - Переписка

    public func open(_ chat: APIChat) async {
        openChat = chat
        messages = []
        composer = ""
        replyTarget = nil
        actionTarget = nil
        editing = nil
        memberNames = [:]
        verifiedMembers = []
        await loadMessages(for: chat)
        await loadMemberNames(for: chat)
    }

    public func closeChat() {
        openChat = nil
        messages = []
        composer = ""
        replyTarget = nil
        actionTarget = nil
        editing = nil
        memberNames = [:]
        verifiedMembers = []
    }

    /// Ростер нужен только группе. Ошибку здесь глотаем: без имён переписка
    /// читается, а падать из-за подписи под цитатой незачем.
    private func loadMemberNames(for chat: APIChat) async {
        guard chat.type == "group" else { return }
        guard let members = try? await api.chatMembers(chatId: chat.id) else { return }
        var names: [String: String] = [:]
        var verified: Set<String> = []
        for member in members {
            let name = member.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            names[member.userId] = name.isEmpty ? "@\(member.username)" : name
            if member.isVerified { verified.insert(member.userId) }
        }
        memberNames = names
        verifiedMembers = verified
    }

    public func loadMessages(for chat: APIChat) async {
        guard let chatCore = self.chat else { return }
        isLoadingMessages = true
        defer { isLoadingMessages = false }
        do {
            let page = try await api.messages(chatId: chat.id, limit: 50)
            // Официальный канал пишет сервер: сообщения не зашифрованы MLS и
            // приходят карточками system_event. Расшифровывать там нечего.
            if chat.type == "system" {
                messages = page.messages.compactMap(Self.systemMessage(chatId: chat.id))
            } else {
                let decoded = chatCore.decode(page.messages, chat: chat)
                messages = mergeLiveDecoded(decoded, chatId: chat.id, page: page.messages)
            }
        } catch {
            self.error = Session.describe(error)
        }
    }

    // MARK: - E2EE-ключ звонка (MLS-конверт)

    /// APIChat MLS-группы звонка по `groupId` (= chatId MLS-группы).
    ///
    /// Свежий direct-чат мог появиться на сервере уже после последнего
    /// `reloadChats` (звонок из профиля создаёт диалог), поэтому при промахе
    /// список чатов обновляется один раз. `nil` — отправить конверт некуда;
    /// вызывающий обязан бросить ошибку, а не продолжать звонок без E2EE.
    @MainActor
    func callKeyChat(groupId: String) async -> APIChat? {
        if let open = openChat, open.id == groupId { return open }
        if let known = chats.first(where: { $0.id == groupId }) { return known }
        guard phase == .signedIn else { return nil }
        await reloadChats()
        return chats.first(where: { $0.id == groupId })
    }

    /// `callKeySender` общего NXCallService: готовый NXEK-конверт уходит
    /// собеседнику только MLS-сообщением в чат звонка. Ключ и конверт не
    /// логируются и не сохраняются в сессии; ошибка отправки не глотается —
    /// без подтверждённого конверта звонок обязан завершиться fail-closed.
    @MainActor
    func sendCallKeyEnvelope(_ envelope: Data, groupId: String) async throws {
        guard let mls = chat else { throw ChatCryptoError.cryptoUnavailable }
        guard let target = await callKeyChat(groupId: groupId) else {
            throw ChatCryptoError.groupNotReady("чат звонка не найден в списке чатов")
        }
        _ = try await mls.sendCallKeyEnvelope(envelope, to: target)
    }

    /// Live-роутинг MLS-сообщений чата звонка: Android читает переписку через
    /// REST, поэтому во время звонка (экран звонка перекрывает чат) входящий
    /// NXEK-конверт иначе не дошёл бы до `NXCallService`.
    ///
    /// `MLSChat.decode` сам направляет NXEK-конверты в call-слой (статические
    /// хуки ставит `NXCallService.attach`), поэтому здесь нет второй логики
    /// ключей. Обычные сообщения, попутно расшифрованные здесь, сохраняются:
    /// MLS не расшифрует их повторно, и следующая загрузка истории не должна
    /// их потерять.
    ///
    /// Возврат: true — сообщение относилось к MLS-переписке чата звонка.
    @MainActor
    @discardableResult
    func ingestLiveCallMessage(_ item: APIMessage, chatId: String) async -> Bool {
        guard phase == .signedIn, let chatCore = chat else { return false }
        guard let target = await callKeyChat(groupId: chatId), target.type != "system" else {
            return false
        }
        let decoded = chatCore.decode([item], chat: target)
        guard !decoded.isEmpty else { return true }
        var cache = liveDecodedMessages[chatId] ?? [:]
        for message in decoded { cache[message.id] = message }
        // Кэш ограничен: живёт только чтобы пережить следующий REST-перечитыв.
        if cache.count > 100 {
            let keep = cache.values.sorted { $0.seq > $1.seq }.prefix(100)
            cache = Dictionary(uniqueKeysWithValues: keep.map { ($0.id, $0) })
        }
        liveDecodedMessages[chatId] = cache
        if openChat?.id == chatId {
            var merged = messages
            let known = Set(merged.map(\.id))
            for message in decoded where !known.contains(message.id) {
                merged.append(message)
            }
            merged.sort { $0.seq < $1.seq }
            messages = merged
        }
        return true
    }

    /// Дополняет историю из REST сообщениями, которые уже были расшифрованы в
    /// live-потоке: повторно MLS их не расшифрует, а REST отдаёт шифротекст.
    /// Сообщения, удалённые на сервере, не воскрешаются.
    private func mergeLiveDecoded(_ decoded: [ChatMessage], chatId: String,
                                  page: [APIMessage]) -> [ChatMessage] {
        guard let cache = liveDecodedMessages[chatId], !cache.isEmpty else { return decoded }
        let pageIDs = Set(page.map(\.id))
        let deletedIDs = Set(page.filter { $0.deletedAt != nil }.map(\.id))
        var result = decoded
        var seen = Set(result.map(\.id))
        for message in cache.values
        where pageIDs.contains(message.id) && !deletedIDs.contains(message.id)
                && !seen.contains(message.id) {
            result.append(message)
            seen.insert(message.id)
        }
        result.sort { $0.seq < $1.seq }
        return result
    }

    private static func systemMessage(chatId: String) -> (APIMessage) -> ChatMessage? {
        { item in
            guard let card = item.systemCard else { return nil }
            return ChatMessage(id: item.id,
                               chatId: chatId,
                               seq: item.chatSeq,
                               senderId: item.senderId,
                               text: card.title,
                               createdAt: DateParsing.date(from: item.createdAt) ?? Date(),
                               status: .sent,
                               system: card)
        }
    }

    // MARK: - Канал

    public func loadChannel() async {
        isLoadingChannel = true
        defer { isLoadingChannel = false }
        do {
            let system = try await api.systemChat()
            if let existing = chats.first(where: { $0.id == system.chatId }) {
                channel = existing
            } else {
                chats = try await api.chats()
                channel = chats.first(where: { $0.id == system.chatId })
            }
            guard let channel else { return }
            let page = try await api.messages(chatId: channel.id, limit: 50)
            channelMessages = page.messages.compactMap(Self.systemMessage(chatId: channel.id))
        } catch {
            self.error = Session.describe(error)
        }
    }

    // MARK: - Поиск и новые чаты

    public func searchUsers(_ query: String) async -> [APIUser] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "@", with: "")
        guard trimmed.count >= 3 else { return [] }
        return (try? await api.searchUsers(trimmed)) ?? []
    }

    public func startChat(with user: APIUser) async {
        do {
            let chat = try await api.createDirectChat(peerId: user.id)
            chats = try await api.chats()
            await open(chat)
        } catch {
            self.error = Session.describe(error)
        }
    }

    public func createGroup(title: String, members: [APIUser]) async -> APIChat? {
        do {
            let chat = try await api.createGroup(title: title, memberIds: members.map(\.id))
            chats = try await api.chats()
            return chat
        } catch {
            self.error = Session.describe(error)
            return nil
        }
    }

    // MARK: - Ссылки-приглашения

    /// nexus://u/<username> (здесь «u» — host) или https://…/u/<username>.
    public static func inviteUsername(from url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        let name: String
        if url.scheme?.lowercased() == "nexus", url.host?.lowercased() == "u" {
            guard let first = parts.first else { return nil }
            name = first.lowercased()
        } else {
            guard parts.count >= 2, parts[0].lowercased() == "u" else { return nil }
            name = parts[1].lowercased()
        }
        return name.count >= 2 ? name : nil
    }

    public func handleInvite(_ url: URL) async {
        guard let username = Session.inviteUsername(from: url) else { return }
        guard phase == .signedIn else {
            pendingInvite = username
            return
        }
        await openInvite(username: username)
    }

    /// Открывает диалог по username. Официальный аккаунт живёт в системном
    /// чате: сервер запрещает создавать с ним direct.
    public func openInvite(username: String) async {
        do {
            let user = try await api.lookup(username: username)
            if user.official == true {
                let system = try await api.systemChat()
                if !chats.contains(where: { $0.id == system.chatId }) {
                    chats = try await api.chats()
                }
                if let chat = chats.first(where: { $0.id == system.chatId }) {
                    await open(chat)
                }
                return
            }
            let chat = try await api.createDirectChat(peerId: user.id)
            chats = try await api.chats()
            await open(chat)
        } catch {
            self.error = "Не удалось открыть чат с @\(username)"
        }
    }

    public func consumePendingInvite() async {
        guard phase == .signedIn, let username = pendingInvite else { return }
        pendingInvite = nil
        await openInvite(username: username)
    }

    public func send() async {
        // Правка и отправка — одна кнопка: пока открыта правка, она сохраняет.
        if let editing {
            await commitEdit(editing)
            return
        }
        guard let chat = openChat, let chatCore = self.chat else { return }
        let text = composer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let replyId = replyTarget?.id
        composer = ""
        replyTarget = nil
        let pendingId = "local-\(UUID().uuidString)"
        messages.append(ChatMessage(id: pendingId,
                                    chatId: chat.id,
                                    seq: Int64.max,
                                    senderId: me?.id ?? "",
                                    text: text,
                                    createdAt: Date(),
                                    status: .sending,
                                    replyTo: replyId))

        do {
            let result = try await chatCore.send(text: text, to: chat, replyTo: replyId)
            if let index = messages.firstIndex(where: { $0.id == pendingId }) {
                messages[index] = ChatMessage(id: result.messageId,
                                              chatId: chat.id,
                                              seq: result.chatSeq,
                                              senderId: me?.id ?? "",
                                              text: text,
                                              createdAt: Date(),
                                              status: .sent,
                                              replyTo: replyId)
            }
            messages.sort { $0.seq < $1.seq }
            if let index = chats.firstIndex(where: { $0.id == chat.id }) {
                chats[index] = chat
            }
        } catch {
            if let index = messages.firstIndex(where: { $0.id == pendingId }) {
                messages[index] = ChatMessage(id: pendingId,
                                              chatId: chat.id,
                                              seq: Int64.max,
                                              senderId: me?.id ?? "",
                                              text: text,
                                              createdAt: Date(),
                                              status: .failed,
                                              replyTo: replyId)
            }
            self.error = Session.describe(error)
        }
    }

    // MARK: - Действия с сообщением

    public func beginReply(_ message: ChatMessage) {
        editing = nil
        actionTarget = nil
        replyTarget = message
    }

    public func cancelReply() {
        replyTarget = nil
    }

    /// Правка возможна только для своего текста: медиа и удалённое сообщение
    /// перешифровать нельзя — у первого нет текста, у второго нет строки.
    public func beginEdit(_ message: ChatMessage) {
        guard message.senderId == me?.id, message.media == nil, !message.isDeleted else { return }
        replyTarget = nil
        actionTarget = nil
        editing = message
        composer = message.text
    }

    public func cancelEdit() {
        editing = nil
        composer = ""
    }

    private func commitEdit(_ message: ChatMessage) async {
        guard let chat = openChat, let chatCore = self.chat else { return }
        let text = composer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let index = messages.firstIndex(where: { $0.id == message.id }) else {
            cancelEdit()
            return
        }
        let before = messages[index].text
        messages[index].text = text
        do {
            let updated = try await chatCore.edit(text: text, messageId: message.id, in: chat)
            if let index = messages.firstIndex(where: { $0.id == message.id }) {
                messages[index].editedAt = updated.editedAt.flatMap { DateParsing.date(from: $0) } ?? Date()
            }
            editing = nil
            composer = ""
        } catch {
            if let index = messages.firstIndex(where: { $0.id == message.id }) {
                messages[index].text = before
            }
            // Черновик правки не теряем: поле остаётся заполненным.
            self.error = Session.describe(error)
        }
    }

    /// Удаление убирает строку сразу, а ошибку откатывает снимком списка.
    /// Так пропавшая сеть не оставляет «полуудалённое» сообщение на экране.
    public func delete(_ message: ChatMessage) async {
        guard let chat = openChat else { return }
        actionTarget = nil
        let snapshot = messages
        messages.removeAll { $0.id == message.id }
        if editing?.id == message.id { cancelEdit() }
        if replyTarget?.id == message.id { replyTarget = nil }
        do {
            try await api.deleteMessage(chatId: chat.id, messageId: message.id)
        } catch {
            messages = snapshot
            self.error = Session.describe(error)
        }
    }

    /// Одна реакция на человека: повторный выбор того же эмодзи снимает её.
    /// Список берём из ответа сервера — он уже посчитал и `count`, и `me`.
    public func react(_ message: ChatMessage, emoji: String) async {
        guard let chat = openChat else { return }
        actionTarget = nil
        let mine = message.chips.first(where: { $0.me })?.emoji
        let removing = mine == emoji
        do {
            let updated = removing
                ? try await api.removeReaction(chatId: chat.id, messageId: message.id)
                : try await api.setReaction(chatId: chat.id, messageId: message.id, emoji: emoji)
            if let index = messages.firstIndex(where: { $0.id == message.id }) {
                messages[index].reactions = updated
            }
        } catch {
            self.error = Session.describe(error)
        }
    }

    /// Пересылка текста: копия уходит новым конвертом, подпись «Переслано от»
    /// лежит внутри шифротекста. Медиа пока не пересылается — его пришлось бы
    /// скачать и зашифровать заново.
    public func forward(_ message: ChatMessage, to chat: APIChat) async {
        guard let chatCore = self.chat, !message.isDeleted else { return }
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        do {
            _ = try await chatCore.send(text: text, to: chat,
                                        forwardedFrom: senderName(for: message),
                                        forwardedVerified: isVerifiedSender(message.senderId))
            chats = try await api.chats()
        } catch {
            self.error = Session.describe(error)
        }
    }

    /// Перечитать профиль: галочку могли выдать или отозвать, пока экран был
    /// закрыт. Полный вход не нужен — меняется только объект пользователя.
    public func refreshMe() async {
        if let user = try? await api.me() {
            me = user
        }
    }

    /// Правка профиля: имя, описание, @username. Сервер отвечает обновлённым
    /// пользователем, поэтому `me` подменяется целиком — иначе галочка или
    /// аватар остались бы от старого ответа.
    public func updateProfile(displayName: String, bio: String, username: String?) async -> Bool {
        error = nil
        isWorking = true
        defer { isWorking = false }
        do {
            me = try await api.updateMe(displayName: displayName, bio: bio, username: username)
            return true
        } catch let apiError as APIError {
            self.error = Session.describe(apiError)
            return false
        } catch {
            self.error = Session.describe(error)
            return false
        }
    }

    public func updateAvatar(data: Data) async -> Bool {
        error = nil
        isWorking = true
        defer { isWorking = false }
        do {
            me = try await api.uploadAvatar(data: data)
            return true
        } catch {
            self.error = Session.describe(error)
            return false
        }
    }

    public func removeAvatar() async -> Bool {
        error = nil
        do {
            me = try await api.deleteAvatar()
            return true
        } catch {
            self.error = Session.describe(error)
            return false
        }
    }

    /// Устройства аккаунта: список, а не управление. Отзыв требует подписи
    /// ключом аккаунта и отдельного экрана подтверждения — это следующий шаг.
    public func loadDevices() async {
        do {
            devices = try await api.devices()
        } catch {
            self.error = Session.describe(error)
        }
    }

    /// Имя автора для цитаты и подписи пересылки.
    public func senderName(for message: ChatMessage) -> String {
        if message.senderId == me?.id { return "Вы" }
        if let name = memberNames[message.senderId] { return name }
        if let peer = openChat?.peer, peer.id == message.senderId {
            let display = peer.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            return display.isEmpty ? "@\(peer.username)" : display
        }
        return "Участник"
    }

    /// Галочка у автора. «Вы» её не получают: в собственных сообщениях имя
    /// не подписывается, а в цитате это была бы витрина, а не авторство.
    public func isVerifiedSender(_ userId: String) -> Bool {
        if userId == me?.id { return false }
        if let peer = openChat?.peer, peer.id == userId { return peer.verified ?? false }
        return verifiedMembers.contains(userId)
    }

    // MARK: - Регистрация

    /// Что нужно помнить между отправкой письма и вводом кода. Ключ и seed
    /// живут только в памяти: если приложение закроют, регистрацию придётся
    /// начать заново — потерять ключ, который сервер уже запечатал, хуже,
    /// чем потерять минуту.
    public struct PendingRegistration {
        public let intentId: String
        public let email: String
        public let emailMasked: String
        public let username: String
        public let keyText: String
        public let expiresAt: Date
    }

    public var pendingRegistration: PendingRegistration?
    private var registrationKey: RecoveryKey?
    private var registrationSeed: Data?

    /// Шаг 1: создать ключ аккаунта, запечатать его ключом восстановления и
    /// попросить сервер отправить код. Аккаунта ещё нет.
    public func startRegistration(email rawEmail: String, username rawUsername: String,
                                  displayName rawName: String) async -> String? {
        error = nil
        isWorking = true
        defer { isWorking = false }

        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)

        guard email.contains("@"), email.count >= 5 else { return "Проверьте адрес почты" }
        guard username.count >= 5, username.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
            return "Username: латиница, цифры и _, от 5 символов"
        }
        guard !name.isEmpty else { return "Введите имя" }

        do {
            let key = try RecoveryKey.generate(using: RegistrationSecretStore())
            let seed = RegistrationSecretStore.randomData(32)
            guard let publicKey = primitives.ed25519PublicKey(seed: seed) else {
                throw ChatCryptoError.cryptoUnavailable
            }
            guard let secret = Escrow.authSecret(key: key.raw, username: username, crypto: primitives) else {
                throw ChatCryptoError.cryptoUnavailable
            }
            let escrow = try Escrow.seal(seed: seed, username: username, key: key.raw,
                                         salt: RegistrationSecretStore.randomData(32),
                                         nonce: RegistrationSecretStore.randomData(12),
                                         crypto: primitives)
            let start = try await api.startRegistration(
                email: email,
                username: username,
                displayName: name,
                accountKey: publicKey.base64EncodedString(),
                recovery: RecoveryRegistration(scheme: "hkdf-v1",
                                               authSecret: secret.base64EncodedString(),
                                               escrow: escrow),
                device: RegistrationDevice(deviceId: deviceId,
                                           platform: "android",
                                           name: "NEXUS Android",
                                           appVersion: NXBuildInfo.version),
                attestation: nil,
                captchaToken: nil)
            registrationKey = key
            registrationSeed = seed
            pendingRegistration = PendingRegistration(intentId: start.intentId,
                                                      email: email,
                                                      emailMasked: start.emailMasked,
                                                      username: username,
                                                      keyText: key.text,
                                                      expiresAt: Date().addingTimeInterval(Double(start.expiresIn)))
            return nil
        } catch let apiError as APIError {
            return Session.describe(apiError)
        } catch {
            return Session.describe(error)
        }
    }

    /// Шаг 2: подтвердить код и сразу войти под созданным аккаунтом.
    /// nil — успех; иначе текст, который показывается на месте.
    public func verifyRegistration(code rawCode: String) async -> String? {
        guard let pending = pendingRegistration,
              let key = registrationKey,
              let seed = registrationSeed else {
            return "Регистрация не найдена. Начните заново."
        }
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.count >= 4 else { return "Введите код из письма" }

        let attempt = authEpoch.begin()
        isWorking = true
        defer { if authEpoch.isCurrent(attempt) { isWorking = false } }
        do {
            let result = try await api.verifyRegistration(intentId: pending.intentId, code: code)
            try requireCurrentAttempt(attempt)
            guard let secret = Escrow.authSecret(key: key.raw, username: result.username, crypto: primitives) else {
                return "Не удалось вывести секрет входа"
            }
            try await establish(seed: seed, username: result.username,
                                credential: .secret(secret),
                                attempt: attempt)
            pendingRegistration = nil
            registrationKey = nil
            registrationSeed = nil
            return nil
        } catch is SessionAuthError {
            // Регистрацию отменил выход/новый вход: состояние не трогаем.
            pendingRegistration = nil
            registrationKey = nil
            registrationSeed = nil
            return nil
        } catch let apiError as APIError {
            switch apiError.code {
            case "invalid_code": return "Код не подошёл"
            case "code_expired", "already_used", "invalid_intent":
                pendingRegistration = nil
                return "Код истёк. Начните регистрацию заново."
            case "too_many_attempts": return "Слишком много попыток. Подождите немного."
            case "email_taken": return "У этого адреса уже есть аккаунт. Войдите в него."
            case "username_taken": return "Этот username только что заняли. Выберите другой."
            default: return Session.describe(apiError)
            }
        } catch {
            return Session.describe(error)
        }
    }

    public func resendRegistrationCode() async -> String? {
        guard let pending = pendingRegistration else { return "Регистрация не найдена" }
        do {
            _ = try await api.resendRegistration(intentId: pending.intentId)
            return nil
        } catch let apiError as APIError {
            return Session.describe(apiError)
        } catch {
            return Session.describe(error)
        }
    }

    // MARK: - Идентификатор устройства

    /// ULID-подобный идентификатор: 26 символов Crockford base32. Сервер
    /// проверяет формат, поэтому время в первых символах важно. Хранится в
    /// файле, потому что это не секрет, а имя устройства: без него каждая
    /// установка выглядела бы новым устройством на каждом запуске.
    private static func loadOrCreateDeviceId() -> String {
        guard let dir = try? NexusPaths.appDirectory() else { return newDeviceId() }
        let file = dir.appendingPathComponent("device_id")
        if let data = try? Data(contentsOf: file),
           let existing = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count == 26 {
            return existing
        }
        let fresh = newDeviceId()
        try? Data(fresh.utf8).write(to: file, options: [.atomic])
        return fresh
    }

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

    static func describe(_ error: Error) -> String {
        if let apiError = error as? APIError {
            switch apiError.code {
            case "invalid_credentials": return "Неверное имя или ключ восстановления"
            case "account_blocked": return "Аккаунт заблокирован"
            case "invalid_certificate": return "Сервер отклонил сертификат устройства"
            case "device_error": return "Это устройство уже привязано к другому аккаунту"
            default:
                let detail = apiError.detail ?? ""
                return detail.isEmpty ? apiError.code : detail
            }
        }
        return error.localizedDescription
    }

    // MARK: - Поколение попытки входа

    /// Бросает, если попытку отменил выход или более новый вход.
    private func requireCurrentAttempt(_ attempt: UInt64) throws {
        guard authEpoch.isCurrent(attempt) else { throw SessionAuthError.superseded }
    }

    /// Откат незавершённого входа, если он всё ещё актуален: состояние,
    /// закоммиченное до attach, не должно оставаться после выхода. Если выход
    /// (или новый вход) уже случился, чужие изменения не трогаем.
    private func rollbackUnfinishedSignIn(attempt: UInt64) {
        guard authEpoch.isCurrent(attempt) else { return }
        accountSeed = nil
        crypto = nil
        chat = nil
        me = nil
        chats = []
        phase = .signedOut
    }
}

// MARK: - Поколение попытки входа (потокобезопасный счётчик)

/// Счётчик попыток входа. `establish` — nonisolated async, а `signIn` и
/// `signOut` вызываются с UI-потока, поэтому поколение защищено блокировкой, а
/// не актором: проверка не требует await-хопа и не устаревает между await-ами.
private final class SessionAuthEpoch {
    private let lock = NSLock()
    private var value: UInt64 = 0

    /// Новая попытка. Всё, что старше, больше не актуально.
    func begin() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        value &+= 1
        return value
    }

    /// Выход из аккаунта: инвалидирует незавершённую попытку входа.
    func invalidate() { _ = begin() }

    func isCurrent(_ token: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value == token
    }
}

/// Сигнал «попытку входа отменил выход или более новый вход»: это не ошибка
/// человека, поэтому UI ничего не показывает.
private enum SessionAuthError: Error {
    case superseded
}
