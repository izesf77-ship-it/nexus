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

    public private(set) var phase: Phase = .launching
    var phaseChanged: ((Phase) -> Void)?

    private func setPhase(_ next: Phase) {
        phase = next
        phaseChanged?(next)
    }
    public var error: String?
    public var isWorking = false
    public var serverNote: String?
    /// Username of the locally cached account, if any. The recovery key is
    /// held only in AndroidKeyStore-backed storage and never displayed.
    public var savedUsername: String?
    /// True while automatic sign-in with the cached account is available;
    /// used by LoginView to offer a retry after a network failure.
    public var storedSessionAvailable = false
    private var restoration: UUID?

    private(set) var appearance = AndroidAppearance()
    private(set) var pushStatus = "Проверка…"
    private var registeredPush = ""

    @MainActor func maintainPush() async {
        guard let owner = me?.id else { return }
        while phase == .signedIn && me?.id == owner && !Task.isCancelled {
            let value = AndroidBridge.pushToken()
            if value == "unconfigured" { pushStatus = "Нет конфигурации"; return }
            if value == "disabled" {
                pushStatus = "Выключены"
                if !registeredPush.isEmpty {
                    AndroidBridge.pushRegistered(false)
                    do { try await api.deletePushToken(for: deviceId); registeredPush = "" }
                    catch { pushStatus = "Отключены локально" }
                }
            } else if value.isEmpty {
                pushStatus = "Подключение…"
            } else if registeredPush != value {
                do {
                    try await api.putPushToken(provider: "fcm", token: value, environment: "production", voip: false)
                    guard !Task.isCancelled, phase == .signedIn, me?.id == owner else { return }
                    registeredPush = value
                    AndroidBridge.pushRegistered(true)
                    pushStatus = "Включены"
                } catch { pushStatus = "Повтор подключения" }
            }
            try? await Task.sleep(nanoseconds: value.isEmpty ? 3_000_000_000 : 30_000_000_000)
        }
    }

    @MainActor private func stopPush() {
        AndroidBridge.pushRegistered(false)
        registeredPush = ""
        pushStatus = "Проверка…"

    }
    private var publishingPackages: UUID?

    static func packageCount(fresh: Bool, available: Int) -> Int {
        fresh ? 10 : max(0, 5 - max(0, available))
    }

    // The marker survives an interrupted replacement. Without it a reinstall
    // could leave public packages whose private halves no longer exist.
    @MainActor func replenishKeyPackages() async {
        guard phase == .signedIn, let bridge = crypto, let owner = me?.id,
              publishingPackages == nil else { return }
        let id = UUID()
        publishingPackages = id
        defer { if publishingPackages == id { publishingPackages = nil } }
        let marker = "nexus.mls.replace." + owner + "." + deviceId
        let fresh = UserDefaults.standard.bool(forKey: marker)
        do {
            var available = 0
            if !fresh { available = try await api.keyPackageStatus() }
            for _ in 0..<Self.packageCount(fresh: fresh, available: available) {
                guard !Task.isCancelled, phase == .signedIn, crypto === bridge,
                      publishingPackages == id, let package = bridge.keyPackage() else { return }
                try await api.uploadKeyPackage(package)
            }
            if fresh && crypto === bridge && publishingPackages == id {
                UserDefaults.standard.removeObject(forKey: marker)
            }
        } catch {
            // Foreground activation retries a partial upload.
            return
        }
    }

    let presenceEvents = AndroidPresence()
    private(set) var recoveryOperation: UUID?
    private var cachedKeyRejected = false
    private(set) var confirmSavedLogin = false
    private var remoteLogout: Task<Void, Never>?

    let daily = NXDaily()
    @MainActor func runDaily(_ owner:String) async {
        await NXDownload.maintain(owner:owner) { self.receivedDownloads() }
        guard !Task.isCancelled else { return }
        await daily.run(owner:owner,canSend:{ [weak self] id in
            guard let self, self.phase == .signedIn, self.me?.id == owner, self.chat != nil,
                  let target = self.chats.first(where: { $0.id == id }) else { return false }
            return !target.isOfficial && !self.isDraftChat(id)
        },send:{ [weak self] entry in
            guard let self, self.me?.id == owner, let core = self.chat,
                  let target = self.chats.first(where: { $0.id == entry.chat }) else { return }
            let pending = ChatMessage(id:entry.id,chatId:target.id,seq:Int64.max,senderId:owner,
                                      text:entry.text,createdAt:Date(),status:.sending,replyTo:entry.reply)
            self.localOutbox.enqueue(pending,in:target.id)
            if self.openChat?.id == target.id { self.messages.append(pending) }
            await self.transmitText(pending,in:target,core:core,scheduled:entry)
        })
    }

    let readingMemory = NXReadingMemory()
    public var me: APIUser? {
        didSet { if oldValue?.id != me?.id { readingMemory.clear(); daily.bind(owner:nil,raw:"",persist:nil) } }
    }
    // Build the shared ordering once per snapshot rather than from each
    // tab badge, subtitle, search filter and list on every view update.
    public var chats: [APIChat] = [] {
        didSet {
            let ordered = NXInbox.ordered(chats.filter { $0.isInboxChat },
                                          pinned: { $0.pinned == true }, saved: { $0.isSaved })
            inbox = ordered
            let count = ordered.reduce(0) { $0 + $1.unreadCount }
            if unreadTotal != count { unreadTotal = count }
        }
    }
    private(set) var inbox: [APIChat] = []
    private(set) var unreadTotal = 0
    private(set) var chatListFailed = false
    /// Устройства аккаунта для экрана настроек.
    public var devices: [APIDevice] = []

    /// Открытый чат и его сообщения. Пустой `openChat` означает список чатов.
    @ObservationIgnored var chatChanged: ((APIChat?) -> Void)?
    public var openChat: APIChat? {
        didSet { chatChanged?(openChat) }
    }
    public var messages: [ChatMessage] = []
    let localOutbox = NXLocalOutbox<ChatMessage>()

    @MainActor
    func updateOutgoing(_ id: String, chatID: String, _ apply: (inout ChatMessage) -> Void) {
        guard let row = localOutbox.update(id, in: chatID, apply),
              openChat?.id == chatID,
              let index = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[index] = row
    }

    private var historyRequest: UUID?
    public var isLoadingMessages: Bool { historyRequest != nil }
    private(set) var historyFailed = false

    private func resetHistoryRequest() {
        historyRequest = nil
        historyFailed = false
    }
    private var pendingComposerAction: UUID?
    public var isSending: Bool { pendingComposerAction != nil }
    @ObservationIgnored var composerOwner: UUID?
    @ObservationIgnored var composerChanged: ((String) -> Void)?
    public var composer = "" {
        didSet { composerChanged?(composer) }
    }
    private(set) var draftTexts: [String: String] = [:]
    @ObservationIgnored private var lastDraftChange = Date.distantPast
    private var draftWrite: Task<Void, Never>?

    func style(for id: String) -> AndroidChatStyle {
        historyCache?.readStyle(id) ?? AndroidChatStyle()
    }

    func saveStyle(_ style: AndroidChatStyle, for id: String) throws {
        guard let cache = historyCache else { throw CocoaError(.fileWriteUnknown) }
        try cache.saveStyle(style, chatID: id)
    }

    // Restrict cleanup to downloaded media referenced by the signed-in account.
    func receivedDownloads() -> [NXDownload] {
        guard let owner = me?.id else { return [] }
        var files:[NXDownload] = []
        for (chat,history) in decodedHistory {
            for message in history {
                guard let media = message.media, media.isUploaded, message.senderId != owner else { continue }
                if let url = AndroidMediaStore.shared.downloadedURL(media) {
                    files.append(NXDownload(path:url,chat:chat,category:NXDownload.category(media)))
                }
            }
        }
        return files
    }

    func previewMessages(_ id: String) -> [ChatMessage] {
        Array((decodedHistory[id] ?? []).suffix(20))
    }

    func updateComposer(_ text: String) {
        guard composer != text else { return }
        composer = text
        guard editing == nil, let id = openChat?.id else { return }
        draftTexts[id] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        scheduleDraftWrite()
    }

    private static let postDraftKey = "feed/post"
    func postDraft() -> String { draftTexts[Self.postDraftKey] ?? "" }

    func updatePostDraft(_ text: String, owner: String?) {
        guard let owner, owner == me?.id, phase == .signedIn, text != postDraft() else { return }
        draftTexts[Self.postDraftKey] = text.isEmpty ? nil : text
        if text.isEmpty { flushDrafts() } else { scheduleDraftWrite() }
    }

    private func scheduleDraftWrite() {
        lastDraftChange = Date()
        guard draftWrite == nil else { return }
        draftWrite = Task { @MainActor [weak self] in
            repeat {
                do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            } while (self?.lastDraftChange.timeIntervalSinceNow ?? -1) > -0.35
            guard !Task.isCancelled else { return }
            self?.flushDrafts()
        }
    }

    func flushDrafts() {
        draftWrite?.cancel()
        draftWrite = nil
        historyCache?.saveDrafts(draftTexts)
    }

    private func restoredText() -> String {
        guard let id = openChat?.id else { return "" }
        return draftTexts[id] ?? ""
    }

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
    /// Seed аккаунта для стикерной синхронизации (запечатывание packKey).
    /// Только чтение; на диск не попадает — как и сам accountSeed.
    public var stickerAccountSeed: Data? { accountSeed }
    private(set) var stickerStore = AndroidStickerStore()
    var stickerLibrary: NXPublicLibrary? {
        guard let userID = me?.id else { return nil }
        return NXPublicLibrary(api: api, owner: userID, seed: stickerAccountSeed, crypto: RustPrimitives())
    }
    private var deviceId: String
    private var groupUpdates = AndroidGroupUpdates()
    private var notesHistory: SavedHistory?
    private var crypto: CryptoBridge?
    var chat: MLSChat?

    /// Поколение попытки входа: растёт на каждом входе/регистрации и на
    /// выходе. `establish` сверяет его после каждого сетевого шага, поэтому
    /// устаревшая попытка не коммитит сессию и не подключает call flow после
    /// выхода или нового входа (гонка «быстрый выход → вход»).
    private let authEpoch = SessionAuthEpoch()

    /// Расшифрованная история по чатам, переживающая закрытие и повторное
    /// открытие экрана в рамках процесса.
    ///
    /// MLS не расшифровывает одно и то же application-сообщение повторно
    /// (ключ одноразовый), а Android читает историю через REST на каждое
    /// открытие. Без этого кеша второй `loadMessages` не смог бы открыть уже
    /// полученные сообщения — чат выглядел бы пустым, то есть терял бы
    /// переписку. Сюда же попадают сообщения, расшифрованные live-потоком во
    /// время звонка (экран звонка перекрывает чат).
    /// chatId → сообщения по `seq` ASC (не больше 300 на чат). Только память.
    private(set) var searchRevision = 0
    private var decodedHistory: [String: [ChatMessage]] = [:] {
        didSet { searchRevision &+= 1 }
    }
    func localSearchChats() -> [NXSearchChat<ChatMessage>] {
        inbox.map { item in
            NXSearchChat(id: item.id, title: item.displayTitle, saved: item.isSaved,
                         rows: item.isOfficial ? [] : (decodedHistory[item.id] ?? []))
        }
    }

    /// Идентификаторы уже обработанных MLS-элементов: расшифрованные
    /// application'ы, применённые commit'ы, отфильтрованные NXEK и надгробия.
    ///
    /// Повторная страница (или повтор outbox-события) не должна заново
    /// расходовать одноразовые MLS-ключи и не должна считать эти элементы
    /// ошибкой расшифровки. chatId → множество message id. Только память.
    private var handledEnvelopeIDs: [String: Set<String>] = [:]

    /// Локальные черновики личных диалогов: draftID → собеседник. Серверного
    /// чата, строки в списке и MLS-группы до первого реального действия нет
    /// (POST /v1/chats/direct уходит только из отправки/звонка).
    private var draftPeers: [String: APIUser] = [:]
    /// draftID → id канонического серверного чата после первого действия.
    private var draftCanonical: [String: String] = [:]
    /// Single-flight материализации черновика на собеседника.
    private var draftCreates: [String: Task<APIChat?, Never>] = [:]
    /// In-flight media uploads, keyed by client message id, so the bubble can
    /// cancel and the failed state can be retried without duplicating rows.
    var uploadTasks: [String: Task<Void, Never>] = [:]
    /// Наибольший chat_seq полностью обработанного элемента по чату, включая
    /// NXEK/commit/надгробие: сервер считает NXEK непрочитанным, поэтому рубеж
    /// прочтения только по показанным сообщениям не погасил бы счётчик.
    private var handledMaxSeqByChat: [String: Int64] = [:]
    /// Самый старый неразобранный MLS-application по чату — барьер read receipt.
    private var unresolvedMinBarrier: [String: Int64] = [:]

    /// Последний подтверждённый серверу `read_seq` по чату. Read receipt
    /// идемпотентен: тот же рубеж не отправляем повторно (сервер дополнительно
    /// хранит GREATEST, так что и гонка двух устройств безопасна).
    private var readMarkers: [String: Int64] = [:]

    /// Зашифрованный на диске кэш расшифрованной истории. Ключ выводится из
    /// seed аккаунта; после перезапуска это единственный способ показать уже
    /// полученные MLS-сообщения (одноразовые ключи повторно не расшифруются).
    private var historyCache: AndroidHistoryCache?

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

    /// Opens the app without waiting for the network. A cached session is
    /// restored in the background with a hard timeout; a missing/unreachable
    /// session always falls back to the login screen with a retry.
    ///
    /// This method is main-actor isolated: Session is the source of truth for
    /// the splash/login switch, and the phase mutation must be visible to
    /// SwiftUI immediately after the network await.
    @MainActor
    public func start() async {
        guard phase == .launching, restoration == nil else { return }
        let request = UUID()
        restoration = request
        let cached = await Task.detached(priority: .userInitiated) { AndroidSecureStore.load() }.value
        guard phase == .launching, restoration == request else { return }
        savedUsername = cached?.username
        if let cached, cached.autoLogin {
            restoration = nil
            storedSessionAvailable = true
            logger.info("session.bootstrap.cached")
            await restoreSavedSession(cached)
            return
        }
        let checkpoint = await Task.detached(priority: .userInitiated) { AndroidSecureStore.registration() }.value
        guard phase == .launching, restoration == request else { return }
        restoration = nil
        if let checkpoint { restoreRegistration(checkpoint) }
        // Signed-out startup needs no network. Diagnostics probes on demand.
        self.setPhase(.signedOut)
        logger.info("session.phase=signedOut cached=\(cached != nil)")
    }

    /// Health check that never blocks the splash/login transition.
    @MainActor
    public func probeServer() async {
        do {
            let url = URL(string: "/healthz", relativeTo: baseURL)!.absoluteURL
            var request = URLRequest(url: url)
            request.timeoutInterval = 6
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                serverNote = "Сервер доступен"
                logger.info("session.probe=ok")
            } else {
                serverNote = "Сервер ответил неожиданно"
                logger.info("session.probe=unexpected")
            }
        } catch {
            serverNote = "Сервер недоступен: \(error.localizedDescription)"
            logger.info("session.probe=unreachable")
        }
    }

    /// Re-attempts the cached sign-in from LoginView after a timeout/offline
    /// launch. Does nothing when no cached account is present.
    @MainActor
    public func retrySavedSession() async {
        guard !isWorking, let cached = AndroidSecureStore.load(),
              !cached.username.isEmpty, !cached.recoveryKey.isEmpty else { return }
        guard cached.autoLogin, phase == .signedOut else { return }
        if confirmSavedLogin {
            // Only a deliberate tap can use a recovery key on pre-token builds.
            cachedKeyRejected = false
            await signIn(username: cached.username, recoveryKey: cached.recoveryKey)
            if phase == .signedOut, cachedKeyRejected,
               let staged = AndroidSecureStore.pending(username: cached.username),
               staged != cached.recoveryKey {
                await signIn(username: cached.username, recoveryKey: staged)
            }
            return
        }
        self.setPhase(.launching)
        storedSessionAvailable = true
        await restoreSavedSession(cached)
    }

    /// Auto sign-in with a hard deadline. The auth attempt is invalidated when
    /// the deadline fires, so a late response can never commit into a session
    /// the person already left.
    @MainActor
    private func restoreSavedSession(_ cached: AndroidSecureStore.Credentials) async {
        serverNote = "Восстанавливаем сессию…"
        error = nil
        isWorking = true
        let request = UUID()
        restoration = request
        let timeoutTask = Task {
            do { try await Task.sleep(nanoseconds: 9_000_000_000) } catch { return }
            guard self.restoration == request, self.phase == .launching else { return }
            self.restoration = nil
            self.authEpoch.invalidate()
            self.isWorking = false
            self.error = "Сервер не ответил. Проверьте подключение и повторите попытку."
            self.serverNote = "Сервер недоступен"
            self.setPhase(.signedOut)
            logger.info("session.bootstrap.timeout")
            logger.info("session.phase=signedOut reason=timeout")
        }
        let attempt = authEpoch.begin()
        confirmSavedLogin = false
        do {
            try await resumeSession(cached, attempt: attempt)
        } catch {
            if authEpoch.isCurrent(attempt) {
                if error is MissingResumeRecord {
                    confirmSavedLogin = true
                    self.error = "Подтвердите вход один раз. При входе по сохранённому ключу придёт уведомление о восстановлении."
                } else if error is SessionExpiredError {
                    self.error = "Не удалось продлить сеанс. Повторите попытку или введите ключ восстановления."
                } else {
                    self.error = Session.describe(error)
                }
            }
        }
        if authEpoch.isCurrent(attempt) { isWorking = false }
        timeoutTask.cancel()
        guard restoration == request else { return }
        restoration = nil
        if phase == .launching {
            self.setPhase(.signedOut)
            logger.info("session.phase=signedOut restored=false saved=\(self.storedSessionAvailable)")
            if error == nil {
                error = "Не удалось восстановить сессию. Войдите по ключу или повторите попытку."
            }
        }
    }

    private struct MissingResumeRecord: Error {}

    // A cold start is not a recovery. Reuse the access token; APIClient
    // refreshes it once on 401. Never fall back to login on a network error.
    @MainActor
    private func resumeSession(_ cached: AndroidSecureStore.Credentials, attempt: UInt64) async throws {
        await remoteLogout?.value
        await AndroidCallTeardown.shared.drain()
        try requireCurrentAttempt(attempt)
        guard let record = AndroidSecureStore.resume(username: cached.username,
                origin: baseURL.absoluteString, device: deviceId) else { throw MissingResumeRecord() }
        guard let key = RecoveryKey.parse(cached.recoveryKey),
              let seed = try? Escrow.open(record.escrow, username: cached.username,
                                          key: key.raw, crypto: primitives)
        else { throw MissingResumeRecord() }
        try await installTokens(record.tokens, attempt: attempt)
        let user = try await api.me()
        try requireCurrentAttempt(attempt)
        guard user.id == record.owner else { throw SessionExpiredError() }
        try await activate(seed: seed, user: user, attempt: attempt, resumed: true)
    }

    // MARK: - Вход

    /// Вход по имени и ключу восстановления. Ключ не отправляется на сервер:
    /// из него выводится `auth_secret`, сервер отдаёт запечатанный ключ
    /// аккаунта, и только этот ключ подписывает сертификат устройства.
    @MainActor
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
                                credential: .ticket(fetched.ticket), key: key,
                                attempt: attempt)
            // Login completed and authEpoch is still current. Remember the
            // account so the next launch can restore it; the key is encrypted
            // by AndroidKeyStore in SecureStore.kt.
            if authEpoch.isCurrent(attempt), phase == .signedIn {
                let saved = AndroidSecureStore.save(username: username,
                                                    recoveryKey: key.text,
                                                    autoLogin: true)
                if saved { AndroidSecureStore.discardPending() }
                storedSessionAvailable = saved
                savedUsername = username
                logger.info("session.phase=signedIn saved=\(saved)")
            }
        } catch let apiError as APIError {
            if authEpoch.isCurrent(attempt) {
                cachedKeyRejected = apiError.code == "invalid_credentials"
                self.error = Session.describe(apiError)
                logger.info("session.signin.failed api")
            }
        } catch is SessionAuthError {
            // Сессию отменил выход или более новый вход: новое состояние не
            // трогаем и ошибку не показываем — человек ничего не сломал.
        } catch {
            if authEpoch.isCurrent(attempt) {
                self.error = Session.describe(error)
                logger.info("session.signin.failed")
            }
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
                           credential: APIClient.RecoveryCredential, key: RecoveryKey,
                           attempt: UInt64) async throws {
        // Teardown прошлого выхода завершаем до сетевых шагов нового входа:
        // detach дожимает end/reject старого звонка транспортом старой сессии,
        // и не должен увидеть credentials уже нового аккаунта. Повторный
        // drain в wiring — страховка на случай выхода во время этого входа.
        await remoteLogout?.value
        await AndroidCallTeardown.shared.drain()
        try requireCurrentAttempt(attempt)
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
        let sealed = try Escrow.seal(seed: seed, username: username, key: key.raw,
            salt: RegistrationSecretStore.randomData(32),
            nonce: RegistrationSecretStore.randomData(12), crypto: primitives)
        try await MainActor.run {
            try self.requireCurrentAttempt(attempt)
            AndroidSecureStore.replaceResume(.init(origin: self.baseURL.absoluteString, device: self.deviceId,
                username: username, owner: result.user.id, tokens: result.tokens, escrow: sealed))
        }
        try await installTokens(result.tokens, attempt: attempt)
        try await activate(seed: seed, user: result.user, attempt: attempt)
    }

    private func installTokens(_ pair: TokenPair, attempt: UInt64) async throws {
        try requireCurrentAttempt(attempt)
        await api.setRefreshHandler { AndroidSecureStore.rotated($0) }
        await api.setCredentials(accessToken: pair.accessToken, deviceId: deviceId)
        await api.setRefreshToken(pair.refreshToken)
        await api.setSessionExpiredHandler { [weak self] in
            Task { @MainActor in
                guard let self, self.authEpoch.isCurrent(attempt), self.phase == .signedIn else { return }
                self.signOut()
                self.error = "Сессия истекла, войдите заново"
            }
        }
        try requireCurrentAttempt(attempt)
    }

    private func activate(seed: Data, user: APIUser, attempt: UInt64, resumed: Bool = false) async throws {
        try requireCurrentAttempt(attempt)
        let store = DerivedSecretStore(seed: seed, deviceId: deviceId)
        guard store.isUsable else { throw ChatCryptoError.cryptoUnavailable }
        let bridge = try CryptoBridge(deviceId: deviceId, keys: store)
        if bridge.didCreateFreshState {
            UserDefaults.standard.set(true, forKey: "nexus.mls.replace." + user.id + "." + deviceId)
        }

        // Чаты читаем ДО коммита: сетевой сбой не должен оставлять сессию с
        // открытым MLS-ядром, но без signedIn (иначе следующий вход открывает
        // тот же state-файл параллельно с «полу-вошедшим» бриджем). Список
        // чатов — авторитетный источник unread_count после перезапуска:
        // локальные отметки прочтения не переживают процесс, сервер считает
        // непрочитанное по своему read_state.
        let initialChats = try await api.chats()
        try requireCurrentAttempt(attempt)
        // Older accounts may predate the notifications chat. A transient
        // failure to provision it must not block a successful sign-in.
        let fetchedChats: [APIChat]
        if !initialChats.contains(where: { $0.type == "system" }),
           (try? await api.systemChat()) != nil, let refreshed = try? await api.chats() {
            fetchedChats = refreshed
        } else {
            fetchedChats = initialChats
        }
        try requireCurrentAttempt(attempt)

        // A full cache can contain 30,000 records. Read, authenticate
        // and decode it on a worker; publish only for this sign-in attempt.
        let cache = AndroidHistoryCache(seed: seed, deviceId: deviceId, userId: user.id)
        let (snapshot, restoredDrafts) = await Task.detached(priority: .userInitiated) {
            (cache?.load(), cache?.readDrafts() ?? [:])
        }.value
        try requireCurrentAttempt(attempt)

        // Коммит состояния — одной операцией на главном акторе. После него UI
        // ещё не signedIn: права звонить у него не будет до attach call flow.
        // Проверка поколения — внутри замыкания: выход, случившийся между
        // проверкой выше и этим хопом, не должен получить закоммиченную сессию.
        let committed = await MainActor.run { () -> Bool in
            guard self.authEpoch.isCurrent(attempt) else { return false }
            self.accountSeed = seed
            self.stickerStore = AndroidStickerStore(owner: user.id, seed: seed)
            self.groupUpdates = AndroidGroupUpdates()
            self.crypto = bridge
            self.notesHistory = SavedHistory(seed: seed, owner: user.id, primitives: RustPrimitives())
            self.chat = MLSChat(api: self.api, crypto: bridge, userId: user.id,
                                savedHistory: self.notesHistory)
            self.appearance.stop()
            self.appearance = AndroidAppearance(owner: user.id)
            self.me = user
            self.chats = fetchedChats
            self.historyCache = cache
            self.draftTexts = restoredDrafts
            self.daily.bind(owner:user.id,raw:restoredDrafts[NXDaily.key] ?? "") { [weak self] raw in
                guard let self, self.me?.id == user.id, let storage = self.historyCache else { return false }
                var next = self.draftTexts
                next[NXDaily.key] = raw
                guard storage.saveDrafts(next) else { return false }
                self.draftTexts = next
                return true
            }
            self.daily.adapter = NXSyncAdapter(owner:user.id,api:self.api,key:{ [weak self] in self?.notesHistory },
                read:{ [weak self] in self?.draftTexts ?? [:] },
                commit:{ [weak self] raw,items in
                    guard let self,self.me?.id == user.id,let storage = self.historyCache else { return false }
                    var next = self.draftTexts.filter { !NXWorkspace.allowed($0.key) }
                    next.merge(items) { _,new in new }
                    next[NXDaily.key] = raw
                    guard storage.saveDrafts(next) else { return false }
                    self.draftTexts = next
                    return true
                })
            if resumed, let cache, !UserDefaults.standard.bool(forKey: "feed.draft.upgraded"),
               let old = UserDefaults.standard.string(forKey: "feed.draft"), !old.isEmpty {
                if self.draftTexts[Self.postDraftKey] == nil { self.draftTexts[Self.postDraftKey] = old }
                if cache.saveDrafts(self.draftTexts) { UserDefaults.standard.removeObject(forKey: "feed.draft") }
            }
            if !resumed || UserDefaults.standard.string(forKey: "feed.draft") == nil {
                UserDefaults.standard.set(true, forKey: "feed.draft.upgraded")
            }
            if let snapshot, !snapshot.isEmpty {
                self.decodedHistory = snapshot.messages
                self.handledEnvelopeIDs = snapshot.handled
            }
            self.serverNote = nil
            self.error = nil
            AndroidMediaStore.shared.attach(self.api)
            return true
        }
        guard committed else { throw SessionAuthError.superseded }

        // Звонки подключаются после аутентификации и до `phase = .signedIn`:
        // экран профиля сразу читает историю звонков, а кнопки звонка не
        // должны быть доступны без attach. WS здесь ещё НЕ поднимается:
        // порядок — attach + bind, затем signedIn, затем sessionDidBecomeReady.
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
            self.confirmSavedLogin = false
            self.setPhase(.signedIn)
            NexusDiagnostics.record(.sessionSignedIn, fields: [
                .userID: self.me?.id ?? "",
                .transport: "rest",
            ])
            return true
        }
        guard finished else { throw SessionAuthError.superseded }
        // WS стартует только из готовой сессии: phase уже .signedIn, call flow
        // подключён (attach прошёл в sessionDidSignIn). Если между установкой
        // phase и этим шагом случился выход, sessionDidBecomeReady вернёт false
        // и не поднимет WS для вышедшего аккаунта. Выход после старта сам
        // синхронно остановит WS (signOut) — события вышедшего аккаунта не
        // могут попасть в новый вход.
        let ready = await AndroidCallAppWiring.sessionDidBecomeReady(self)
        guard ready else {
            // Выход/новый вход уже забрали сессию (rollback проверит поколение
            // и ничего не тронет). Если же сессия всё ещё наша, но call flow не
            // подключён — откатываем незавершённый вход, чтобы не оставить
            // signedIn без WS и без звонков.
            await MainActor.run { self.rollbackUnfinishedSignIn(attempt: attempt) }
            throw SessionAuthError.superseded
        }
    }

    /// Выход. Инвалидирует любую незавершённую попытку входа, синхронно
    /// останавливает WS и привязку call flow к сессии (до возврата из метода),
    /// затем регистрирует асинхронный teardown detach: следующий вход обязан
    /// дождаться его до attach (иначе поздняя уборка погасила бы новый
    /// transport).
    ///
    /// `@MainActor` обязателен: realtime-транспорт и его колбэки живут на
    /// главном акторе, и остановка должна произойти ДО возврата, а не в
    /// отложенной задаче — иначе первое событие вышедшего аккаунта успело бы
    /// прийти и примениться к уже signedOut-сессии.
    @MainActor
    public func signOut() {
        for task in uploadTasks.values { task.cancel() }
        uploadTasks.removeAll()
        for row in localOutbox.clear() {
            AndroidMediaStore.shared.removeOutbox(row.media?.localPath)
            AndroidMediaStore.shared.removeOutbox(row.media?.cipherPath)
        }
        AndroidMediaStore.shared.clear()
        AndroidBridge.cancelRecoveryDocument()
        publishingPackages = nil
        presenceEvents.stop()
        recoveryOperation = nil
        clearRegistration()
        stopPush()
        restoration = nil
        // Незавершённая попытка входа больше не имеет права коммитить сессию
        // и подключать call flow.
        authEpoch.invalidate()
        NexusDiagnostics.record(.sessionSignedOut, fields: [.userID: me?.id ?? ""])
        isWorking = false
        accountSeed = nil
        stickerStore = AndroidStickerStore()
        notesHistory = nil
        crypto = nil
        groupUpdates = AndroidGroupUpdates()
        chat = nil
        pendingComposerAction = nil
        appearance.stop()
        appearance = AndroidAppearance()
        devices = []
        deviceListFailed = false
        me = nil
        chats = []
        chatListFailed = false
        messages = []
        decodedHistory = [:]
        handledEnvelopeIDs = [:]
        draftPeers = [:]
        draftCanonical = [:]
        draftCreates = [:]
        handledMaxSeqByChat = [:]
        unresolvedMinBarrier = [:]
        readMarkers = [:]
        // Файл кэша не удаляем: тот же аккаунт после повторного входа снова
        // расшифрует его своим seed. Чужой аккаунт кэш не прочитает (AAD и
        // userId в payload) и перезапишет своим при первом сохранении.
        flushDrafts()
        draftTexts = [:]
        historyCache = nil
        resetHistoryRequest()
        openChat = nil
        composer = ""
        channel = nil
        channelMessages = []
        pendingInvite = nil
        // Explicit logout must not auto-sign-in on the next launch, but the
        // cached credential is kept (encrypted by AndroidKeyStore) until the
        // person signs in again or clears app data. It is not an MLS/account
        // key reset.
        confirmSavedLogin = false
        AndroidSecureStore.setAutoLogin(false)
        AndroidSecureStore.replaceResume(nil)
        storedSessionAvailable = false
        self.setPhase(.signedOut)
        // WS гасится синхронно (stopRealtime + unbind) ещё до регистрации
        // teardown; detach общего сервиса (end/reject активного звонка,
        // медиа/аудио/хуки MLS/ключ, sender/provider) выполняется асинхронно
        // и сериализуется со следующим входом через AndroidCallTeardown.drain.
        AndroidCallAppWiring.sessionDidSignOut()
        // Finish call teardown with the old credentials. Login waits for this
        // task before replacing them, including after offline logout.
        let previous = remoteLogout
        remoteLogout = Task { [api, deviceId] in
            await previous?.value
            await AndroidCallTeardown.shared.drain()
            await api.setSessionExpiredHandler(nil)
            await api.setRefreshHandler(nil)
            try? await api.deletePushToken(for: deviceId)
            try? await api.logout()
            await api.clearCredentials()
        }
    }

    @MainActor
    func leaveConversation(_ item: APIChat) async throws {
        guard !item.isSaved, !item.isOfficial, item.type == "direct" || item.type == "group",
              !isDraftChat(item.id), let owner = me?.id, phase == .signedIn else {
            throw GroupUpdateError.notAllowed
        }
        let updates = groupUpdates
        if item.type == "group" {
            guard let core = chat, let crypto else { throw GroupUpdateError.unavailable }
            try await updates.change(item, user: owner, adding: false, owner: owner,
                                     api: api, core: core, crypto: crypto, leaving: true) {
                self.phase == .signedIn && self.groupUpdates === updates
            }
        } else {
            try await api.deleteChat(chatId: item.id, commit: nil)
        }
        guard groupUpdates === updates, me?.id == owner else { return }
        if openChat?.id == item.id { closeChat() }
        for row in localOutbox.discard(chat: item.id) {
            uploadTasks.removeValue(forKey: row.id)?.cancel()
            AndroidMediaStore.shared.removeOutbox(row.media?.localPath)
            AndroidMediaStore.shared.removeOutbox(row.media?.cipherPath)
        }
        chats.removeAll { $0.id == item.id }
        decodedHistory[item.id] = nil
        handledEnvelopeIDs[item.id] = nil
        handledMaxSeqByChat[item.id] = nil
        unresolvedMinBarrier[item.id] = nil
        readMarkers[item.id] = nil
        try? historyCache?.saveStyle(AndroidChatStyle(), chatID: item.id)
        NXBackgroundStore.shared.set(nil, for: item.id)
        draftTexts[item.id] = nil
        flushDrafts()
        historyCache?.save(decodedHistory, handled: handledEnvelopeIDs)
        await reloadChats()
    }

    func cachedPreview(for message: APIMessage) -> String? {
        guard let cached = decodedHistory[message.chatId]?.last(where: { $0.id == message.id }),
              !cached.previewText.isEmpty else { return nil }
        return cached.previewText
    }

    @MainActor
    public func reloadChats() async {
        guard phase == .signedIn, let account = me?.id else { return }
        do {
            let fresh = try await api.chats()
            guard phase == .signedIn, me?.id == account else { return }
            chats = fresh
            chatListFailed = false
        } catch {
            guard !Task.isCancelled, phase == .signedIn, me?.id == account else { return }
            chatListFailed = true
        }
    }

    // MARK: - Переписка

    private(set) var earlierCursor: Int64?
    private(set) var earlierFailure: String?
    private var earlierLoad: UUID?
    var loadingEarlier: Bool { earlierLoad != nil }

    private func resetEarlier(_ cursor: Int64? = nil) {
        earlierLoad = nil
        earlierFailure = nil
        earlierCursor = cursor
    }

    /// The timeline requests one page. The library follows iOS and fetches at
    /// most eight. Only the server page advances the cursor, never a UI row.
    @MainActor func loadEarlier(_ target: APIChat, maxPages: Int = 1) async {
        guard phase == .signedIn, let core = chat, target.type != "system",
              openChat?.id == target.id, earlierCursor != nil, !loadingEarlier else { return }
        let request = UUID()
        earlierLoad = request
        earlierFailure = nil
        defer { if earlierLoad == request { earlierLoad = nil } }
        do {
            for _ in 0..<max(0, min(8, maxPages)) {
                guard let cursor = earlierCursor, cursor > 0, !Task.isCancelled else { break }
                let page = try await api.messages(chatId: target.id, before: cursor, limit: 50)
                guard !Task.isCancelled, phase == .signedIn, core === chat, earlierLoad == request,
                      openChat?.id == target.id, earlierCursor == cursor else { return }
                var seen = Set<String>()
                let rows = page.messages.filter {
                    $0.chatId == target.id && $0.chatSeq > 0 && $0.chatSeq < cursor && seen.insert($0.id).inserted
                }
                mergeEarlier(rows, into: target, core: core)
                earlierCursor = page.hasMore ? Self.oldestSeq(rows) : nil
            }
        } catch {
            if !Task.isCancelled, earlierLoad == request, core === chat, openChat?.id == target.id {
                earlierFailure = "Не удалось загрузить историю. Попробуйте ещё раз."
            }
        }
    }

    @MainActor private func mergeEarlier(_ rows: [APIMessage], into target: APIChat, core: MLSChat) {
        guard !rows.isEmpty else { return }
        let id = target.id
        let removed = Set(rows.filter { $0.deletedAt != nil }.map(\.id))
        if !removed.isEmpty {
            decodedHistory[id]?.removeAll { removed.contains($0.id) }
            messages.removeAll { removed.contains($0.id) }
        }
        let live = rows.filter { $0.deletedAt == nil }
        let liveIDs = Set(live.map(\.id))
        let cached = (decodedHistory[id] ?? []).filter { liveIDs.contains($0.id) }
        var known = Set(messages.map(\.id))
        let stored = known.union(cached.map(\.id))
        var handled = handledEnvelopeIDs[id] ?? []
        let candidates = live.filter { row in
            if target.isSaved {
                return row.type == "mls_application" && (row.editedAt != nil || !stored.contains(row.id))
            }
            return (row.type == "mls_application" || row.type == "mls_commit")
                && !stored.contains(row.id) && !handled.contains(row.id)
        }
        let report = core.decodeWithReport(candidates, chat: target)
        // Keep the new rows even when the 300-message disk cache trims an
        // older page. Never replay a handled envelope or advance read receipts.
        let decoded = report.messages.filter { $0.chatId == id && liveIDs.contains($0.id) }
        handled.formUnion(report.handledItemIDs)
        handledEnvelopeIDs[id] = handled.count > 20_000 ? Set(handled.sorted().suffix(10_000)) : handled
        if target.isSaved {
            let replaced = Set(decoded.map(\.id))
            decodedHistory[id]?.removeAll { replaced.contains($0.id) }
        }
        if decoded.isEmpty {
            historyCache?.save(decodedHistory, handled: handledEnvelopeIDs)
        } else {
            cacheDecoded(decoded, chatId: id)
        }
        let older = (decoded + cached).filter { !$0.isDeleted && known.insert($0.id).inserted }
        if !older.isEmpty {
            messages.insert(contentsOf: older.sorted { $0.seq < $1.seq }, at: 0)
        }
    }

    @MainActor
    public func open(_ chat: APIChat) async {
        resetHistoryRequest()
        resetEarlier()
        pendingComposerAction = nil
        openChat = chat
        // Сразу показываем уже расшифрованное: повторный decrypt тех же
        // MLS-байтов невозможен, и пустой экран до ответа REST выглядел бы как
        // потеря переписки.
        publishHistory(isDraftChat(chat.id) ? [] : (decodedHistory[chat.id] ?? []), chatID: chat.id)
        composer = restoredText()
        replyTarget = nil
        actionTarget = nil
        editing = nil
        memberNames = [:]
        verifiedMembers = []
        await loadMessages(for: chat)
        guard openChat?.id == chat.id else { return }
        await loadMemberNames(for: chat)
    }

    public func closeChat() {
        resetEarlier()
        // Don't re-encrypt an unchanged draft archive on every back gesture.
        if draftWrite != nil { flushDrafts() }
        // Закрытие черновика удаляет только локальное состояние (draft-
        // профиль/сообщения); серверных мутаций при этом нет. Материализованный
        // чат остаётся настоящим серверным чатом в списке.
        if let chat = openChat, isDraftChat(chat.id) {
            clearDraft(chatID: chat.id)
        }
        pendingComposerAction = nil
        resetHistoryRequest()
        openChat = nil
        messages = []
        composer = restoredText()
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
        guard openChat?.id == chat.id else { return }
        memberNames = names
        verifiedMembers = verified
    }

    // A REST page does not include local uploads and failed sends. Keep
    // them visible for retry without changing history cache or receipts.
    private func publishHistory(_ rows: [ChatMessage], chatID: String) {
        messages = localOutbox.merged(with: rows, in: chatID)
    }

    @MainActor public func loadMessages(for chat: APIChat) async {
        // Черновик не серверный чат: ни REST-истории, ни MLS-группы, ни
        // read receipt, ни unread.
        guard !isDraftChat(chat.id) else { return }
        guard openChat?.id == chat.id, let chatCore = self.chat else { return }
        let request = UUID()
        historyRequest = request
        historyFailed = false
        // A -> B -> A can reuse the same chat id while the first request is in flight.
        func current() -> Bool {
            historyRequest == request && openChat?.id == chat.id && self.chat === chatCore && !Task.isCancelled
        }
        defer { if historyRequest == request { historyRequest = nil } }
        do {
            // Официальный канал пишет сервер: сообщения не зашифрованы MLS и
            // приходят карточками system_event. Расшифровывать там нечего.
            if chat.type == "system" {
                let page = try await api.messages(chatId: chat.id, limit: 50)
                guard current() else { return }
                messages = page.messages.compactMap(Self.systemMessage(chatId: chat.id))
                if chat.unreadCount > 0, let last = messages.map(\.seq).max() {
                    await markRead(chat, displayedMaxSeq: last, unresolvedMinSeq: nil, handledMaxSeq: last)
                }
            } else {
                let loaded = try await loadHistory(for: chat, core: chatCore)
                guard current() else { return }
                resetEarlier(loaded.earlier)
                publishHistory(loaded.messages, chatID: chat.id)
                if let barrier = loaded.unresolvedMinSeq {
                    unresolvedMinBarrier[chat.id] = barrier
                } else {
                    unresolvedMinBarrier.removeValue(forKey: chat.id)
                }
                handledMaxSeqByChat[chat.id] = max(handledMaxSeqByChat[chat.id] ?? 0,
                                                   loaded.handledMaxSeq)
            }
        } catch {
            guard current(), !(error is CancellationError) else { return }
            historyFailed = true
        }
    }

    /// Итог сборки MLS-истории: что показывать и до какого seq безопасно
    /// двигать read receipt.
    private struct LoadedHistory {
        let messages: [ChatMessage]
        /// Самый старый неразобранный MLS-элемент (`nil` — всё открылось).
        let unresolvedMinSeq: Int64?
        let unresolvedCount: Int
        /// Наибольший seq полностью обработанного элемента (включая NXEK,
        /// commit, надгробие): по нему двигается read receipt поверх NXEK.
        let handledMaxSeq: Int64
        let earlier: Int64?
    }

    /// Собирает историю чата по страницам, расшифровывая MLS строго
    /// хронологически.
    ///
    /// Порядок принципиален: REST отдаёт от новых к старым, а MLS-ядро хранит
    /// только текущую эпоху. Commit, применённый после более поздних
    /// application'ов, делает их нерасшифровываемыми навсегда. Поэтому:
    ///  1. если группы на устройстве ещё нет, сначала догружаем страницы до
    ///     welcome/commit'а, который её создаёт;
    ///  2. все MLS-элементы отдаются `decodeWithReport` одним хронологическим
    ///     проходом;
    ///  3. если остались неразобранные application'ы, догружаем ещё более
    ///     старую историю и повторяем проход только по неразобранным/новым
    ///     элементам (не более 20 страниц — без бесконечного цикла).
    private func loadHistory(for chat: APIChat, core: MLSChat) async throws -> LoadedHistory {
        let page = try await api.messages(chatId: chat.id, limit: 50)
        var raw = page.messages
        var hasMore = page.hasMore

        // Без welcome в странице device без группы не откроет ни одного
        // application. Догружаем до welcome ДО первого decrypt-прохода.
        if !chat.isSaved, core.localEpoch(chatId: chat.id) == nil, Self.containsMLSTraffic(raw) {
            var guardCount = 0
            while hasMore, guardCount < 20, !Self.containsWelcome(raw) {
                guard let before = Self.oldestSeq(raw) else { break }
                guard let older = try? await api.messages(chatId: chat.id,
                                                          before: before, limit: 50),
                      !older.messages.isEmpty else {
                    hasMore = false
                    break
                }
                raw.append(contentsOf: older.messages)
                hasMore = older.hasMore
                guardCount += 1
            }
        }

        guard self.chat === core else { throw CancellationError() }
        var decoded: [ChatMessage] = []
        var handled = handledEnvelopeIDs[chat.id] ?? []
        var unresolved: [String: APIMessage] = [:]
        var passes = 0
        while true {
            let knownDecoded = Set(decodedHistory[chat.id]?.map(\.id) ?? [])
            let candidates = raw.filter { item in
                guard item.type == "mls_commit" || item.type == "mls_application" else {
                    return false
                }
                // Уже открытое/обработанное не гоняем через MLS повторно:
                // ключ одноразовый, а повторный вызов вернул бы ошибку и
                // ложный «нерасшифрованный» барьер для read receipt.
                if chat.isSaved && item.type == "mls_application" {
                    return item.deletedAt == nil && (item.editedAt != nil || !knownDecoded.contains(item.id))
                }
                return !handled.contains(item.id) && !knownDecoded.contains(item.id)
            }
            if candidates.isEmpty { break }

            let report = core.decodeWithReport(candidates, chat: chat, transport: "rest")
            decoded.append(contentsOf: report.messages)
            handled.formUnion(report.handledItemIDs)
            unresolved = Dictionary(uniqueKeysWithValues:
                (report.unresolvedApplications + report.unresolvedCommits)
                    .map { ($0.id, $0) })

            guard report.needsHistoryBackfill, hasMore, passes < 20,
                  let before = Self.oldestSeq(raw),
                  let older = try? await api.messages(chatId: chat.id,
                                                      before: before, limit: 50),
                  !older.messages.isEmpty else {
                if report.needsHistoryBackfill { hasMore = false }
                break
            }
            raw.append(contentsOf: older.messages)
            hasMore = older.hasMore
            passes += 1
        }

        // Надгробие: удалённое на сервере не должно воскресать из кеша.
        let tombstones = Set(raw.filter { $0.deletedAt != nil }.map(\.id))
        if !tombstones.isEmpty, var cached = decodedHistory[chat.id] {
            cached.removeAll { tombstones.contains($0.id) }
            decodedHistory[chat.id] = cached
        }

        let handledChanged = handled != (handledEnvelopeIDs[chat.id] ?? [])
        if handled.count > 20_000 {
            // Долгая сессия не должна копить id вечно: держим последние.
            handledEnvelopeIDs[chat.id] = Set(handled.sorted().suffix(10_000))
        } else {
            handledEnvelopeIDs[chat.id] = handled
        }
        // Кэш сохраняется вместе с обработанными конвертами: после перезапуска
        // NXEK/commit из страницы не должны снова идти в MLS (ключи уже
        // израсходованы) и превращаться в ложный барьер read receipt.
        if chat.isSaved {
            let replaced = Set(decoded.map(\.id))
            decodedHistory[chat.id]?.removeAll { replaced.contains($0.id) || tombstones.contains($0.id) }
            decoded.removeAll { tombstones.contains($0.id) }
        }
        // cacheDecoded persists the whole encrypted archive for new rows.
        // Revisiting an unchanged chat needs no disk write.
        if !decoded.isEmpty {
            cacheDecoded(decoded, chatId: chat.id)
        } else if handledChanged || !tombstones.isEmpty {
            historyCache?.save(decodedHistory, handled: handledEnvelopeIDs)
        }

        // Показываем только то, что пришло в текущей выборке: сообщения,
        // которых нет в запрошенных страницах, не воскрешаем из кеша.
        let rawIDs = Set(raw.map(\.id))
        let visible = (decodedHistory[chat.id] ?? []).filter { rawIDs.contains($0.id) }
        let unresolvedMin = unresolved.values.map(\.chatSeq).filter { $0 > 0 }.min()
        // Всё, что уже обработано (расшифровано, NXEK, commit, надгробие,
        // своё нерасшифровываемое), двигает рубеж прочтения; неразобранное —
        // нет и остаётся барьером unresolvedMin.
        let processedIDs = handled.union(Set(visible.map(\.id)))
            .union(Set(decodedHistory[chat.id]?.map(\.id) ?? []))
        var handledMax: Int64 = 0
        for item in raw where item.chatSeq > 0 && processedIDs.contains(item.id) {
            handledMax = max(handledMax, item.chatSeq)
        }
        NexusDiagnostics.record(.messageHistoryMerged, fields: [
            .chatID: chat.id,
            .count: String(visible.count),
            .transport: "rest",
        ])
        return LoadedHistory(messages: visible.sorted { $0.seq < $1.seq },
                             unresolvedMinSeq: unresolvedMin,
                             unresolvedCount: unresolved.count,
                             handledMaxSeq: handledMax,
                             earlier: hasMore ? Self.oldestSeq(raw) : nil)
    }

    /// Отправляет read receipt за фактически показанный рубеж.
    ///
    /// Рубеж — максимальный seq показанных сообщений, но не дальше самого
    /// старого неразобранного MLS-элемента (`MLSChat.readThroughSeq`). Сервер
    /// считает unread по `chat_seq > last_read_seq`, поэтому шаг за
    /// нерасшифрованное сообщение навсегда убрало бы его из счётчика.
    private func markRead(_ chat: APIChat, displayedMaxSeq: Int64?,
                          unresolvedMinSeq: Int64?, handledMaxSeq: Int64) async {
        guard phase == .signedIn, !isDraftChat(chat.id) else { return }
        let candidate = MLSChat.readCursorCandidate(displayedMaxSeq: displayedMaxSeq,
                                                    handledMaxSeq: handledMaxSeq)
        guard let seq = MLSChat.readThroughSeq(displayedMaxSeq: candidate,
                                                unresolvedMinSeq: unresolvedMinSeq)
        else { return }
        let already = readMarkers[chat.id] ?? 0
        // Идемпотентность: тот же рубеж не отправляем повторно. Сравнение — с
        // подтверждённым сервером значением этой сессии, а не с локальным
        // маркером «впереди сервера» (общая политика iOS/Android —
        // `NXReadReceiptPolicy.shouldSend`).
        guard NXReadReceiptPolicy.shouldSend(target: seq, serverConfirmed: already) else {
            return
        }
        do {
            // Общий с iOS клиент: сервер отвечает авторитетным
            // last_read_seq (GREATEST из запрошенного и прежнего), а не эхом.
            let serverSeq = try await api.sendReadReceipt(chatId: chat.id, seq: seq)
            readMarkers[chat.id] = max(already, serverSeq)
            NexusDiagnostics.record(.readReceiptSent, fields: [
                .chatID: chat.id,
                .chatSeq: String(seq),
                .seq: String(serverSeq),
                .transport: "rest",
            ])
            // Локальный unread считает сервер (read_state + чужие сообщения).
            // После подтверждённого POST перечитываем список, а не выдумываем
            // счётчик из одной страницы.
            await refreshChatsSilently()
        } catch {
            // Не отмечено — повторим при следующем открытии. Показанные
            // сообщения важнее ошибки отметки.
        }
    }

    /// Явная отметка из списка следует той же политике, что и на iOS.
    @MainActor
    func markFromList(_ item: APIChat) async throws {
        guard phase == .signedIn, let owner = me?.id, !isDraftChat(item.id) else { return }
        let highest = decodedHistory[item.id]?.filter { $0.seq < Int64.max }.map(\.seq).max()
        let processed = MLSChat.readCursorCandidate(displayedMaxSeq: highest,
                                                     handledMaxSeq: handledMaxSeqByChat[item.id]) ?? 0
        let confirmed = readMarkers[item.id] ?? 0
        guard let seq = NXReadReceiptPolicy.target(processedMaxSeq: processed,
                                                   chatLastSeq: item.lastSeq,
                                                   unresolvedMinSeq: unresolvedMinBarrier[item.id],
                                                   serverConfirmed: confirmed) else { return }
        if NXReadReceiptPolicy.shouldSend(target: seq, serverConfirmed: confirmed) {
            let receipt = try await api.sendReadReceipt(chatId: item.id, seq: seq)
            guard me?.id == owner else { return }
            readMarkers[item.id] = max(readMarkers[item.id] ?? 0, receipt)
        }
        await reloadChats()
    }

    var readRevision = 0
    @MainActor func markOpenChatRead(_ chatID: String) async {
        guard let chat = openChat, chat.id == chatID else { return }
        let displayedMax = messages
            .filter { $0.seq > 0 && $0.seq != Int64.max }
            .map(\.seq)
            .max()
        await markRead(chat,
                       displayedMaxSeq: displayedMax,
                       unresolvedMinSeq: unresolvedMinBarrier[chatID],
                       handledMaxSeq: handledMaxSeqByChat[chatID] ?? 0)
    }

    /// Перечитывает список чатов (непрочитанные/превью) без модальной ошибки:
    /// это фоновая сверка после read receipt/чужого chat.read.
    private func refreshChatsSilently() async {
        guard phase == .signedIn, let account = me?.id else { return }
        let fresh = try? await api.chats()
        if let fresh, phase == .signedIn, me?.id == account {
            chats = fresh
            chatListFailed = false
        }
    }

    /// Событие `chat.read`/`chat.delivered` из realtime, в том числе с другого
    /// устройства этого же аккаунта: чтение на телефоне обязано погасить
    /// счётчик на планшете. Чужое подтверждение двигает галочки собеседника.
    func applyReadReceipt(_ receipt: RealtimeReceipt, type: String) async {
        let isOwn = receipt.userId == me?.id
        NexusDiagnostics.record(type == "chat.read" ? .readReceiptReceived : .deliveryReceiptReceived,
                                fields: [.chatID: receipt.chatId,
                                         .userID: receipt.userId,
                                         .seq: String(receipt.seq),
                                         .direction: isOwn ? "own" : "peer",
                                         .transport: "ws"])
        if isOwn {
            guard type == "chat.read" else { return }
            readMarkers[receipt.chatId] = max(readMarkers[receipt.chatId] ?? 0, receipt.seq)
            // Точный unread знает только сервер: перечитываем список, а не
            // ставим ноль вслепую (после receipt.seq могли прийти сообщения).
            await refreshChatsSilently()
            return
        }
        guard receipt.seq > 0 else { return }
        guard let index = chats.firstIndex(where: { $0.id == receipt.chatId }) else { return }
        var chat = chats[index]
        if chat.type == "direct" {
            // В личном диалоге галочки двигает только курсор собеседника:
            // событие с чужим user_id или от самого себя — не «прочитано».
            guard NXReceiptPolicy.acceptsPeerReceipt(viewerID: me?.id,
                                                     chatType: chat.type,
                                                     peerID: chat.peer?.id,
                                                     receiptUserID: receipt.userId,
                                                     seq: receipt.seq) else { return }
            if type == "chat.read" {
                chat.peerReadSeq = max(chat.peerReadSeq ?? 0, receipt.seq)
                // Прочитано всегда означает и доставлено.
                chat.peerDeliveredSeq = max(chat.peerDeliveredSeq ?? 0, receipt.seq)
            } else {
                chat.peerDeliveredSeq = max(chat.peerDeliveredSeq ?? 0, receipt.seq)
            }
            chats[index] = chat
            if openChat?.id == chat.id { openChat = chat }
            return
        }
        // Группа: агрегированная галочка — минимум по участникам; одно
        // подтверждение не превращаем в «прочитали все», перечитываем сервер.
        await refreshChatsSilently()
        if openChat?.id == receipt.chatId,
           let refreshed = chats.first(where: { $0.id == receipt.chatId }) {
            openChat = refreshed
        }
    }

    /// Восстановление истории для realtime-контракта: догружает пропущенный
    /// welcome/commit и расшифровывает повторно. `true` — после прохода не
    /// осталось неразобранных MLS-элементов, событие можно применять снова.
    @discardableResult
    func resyncHistory(chatId: String) async -> Bool {
        guard phase == .signedIn, let chatCore = chat else { return false }
        guard let target = await callKeyChat(groupId: chatId), target.type != "system" else {
            return false
        }
        do {
            let loaded = try await loadHistory(for: target, core: chatCore)
            guard phase == .signedIn, self.chat === chatCore else { return false }
            if let barrier = loaded.unresolvedMinSeq {
                unresolvedMinBarrier[chatId] = barrier
            } else {
                unresolvedMinBarrier.removeValue(forKey: chatId)
            }
            handledMaxSeqByChat[chatId] = max(handledMaxSeqByChat[chatId] ?? 0,
                                              loaded.handledMaxSeq)
            if openChat?.id == chatId {
                resetEarlier(loaded.earlier)
                publishHistory(loaded.messages, chatID: chatId)
            }
            return loaded.unresolvedCount == 0
        } catch {
            return false
        }
    }

    /// Кладёт расшифрованное в кеш истории чата. Храним последние 300
    /// сообщений: этого достаточно для мгновенного повторного открытия и не
    /// даёт кешу расти бесконечно.
    private func cacheDecoded(_ decoded: [ChatMessage], chatId: String) {
        guard !decoded.isEmpty else { return }
        var cached = decodedHistory[chatId] ?? []
        var known = Set(cached.map(\.id))
        for message in decoded where !known.contains(message.id) {
            cached.append(message)
            known.insert(message.id)
        }
        cached.sort { $0.seq < $1.seq }
        if cached.count > 300 {
            cached = Array(cached.suffix(300))
        }
        decodedHistory[chatId] = cached
        // Своё сообщение уже расшифровано этим устройством (ключ израсходован
        // при отправке): помечаем конверт обработанным, чтобы REST-страница
        // после перезапуска не пыталась расшифровать его заново и не ставила
        // ложный барьер read receipt.
        var handled = handledEnvelopeIDs[chatId] ?? []
        handled.formUnion(decoded.map(\.id))
        handledEnvelopeIDs[chatId] = handled
        historyCache?.save(decodedHistory, handled: handledEnvelopeIDs)
    }

    /// Обновляет или добавляет сообщение в кэше и сохраняет файл. Нужно для
    /// действий, которые не проходят через REST-историю: отправка, правка,
    /// реакция. Иначе после перезапуска своё сообщение (его MLS-ключ уже
    /// израсходован) и правка исчезли бы из чата.
    func upsertCached(_ message: ChatMessage, chatId: String) {
        var cached = decodedHistory[chatId] ?? []
        if let index = cached.firstIndex(where: { $0.id == message.id }) {
            cached[index] = message
        } else {
            cached.append(message)
        }
        cached.sort { $0.seq < $1.seq }
        if cached.count > 300 {
            cached = Array(cached.suffix(300))
        }
        decodedHistory[chatId] = cached
        // Своё/подтверждённое сообщение уже обработано: после перезапуска его
        // не нужно снова гонять через одноразовый MLS-ключ (иначе оно станет
        // ложным «не разобрано» и барьером read receipt).
        var handled = handledEnvelopeIDs[chatId] ?? []
        handled.insert(message.id)
        handledEnvelopeIDs[chatId] = handled
        historyCache?.save(decodedHistory, handled: handledEnvelopeIDs)
    }

    /// Убирает сообщение из кэша после подтверждённого удаления: REST-страница
    /// может ещё не содержать надгробия, а показывать удалённое из кэша нельзя.
    @MainActor func applyDeletion(chatId: String, messageId: String) async {
        removeCached(messageId: messageId, chatId: chatId)
        if openChat?.id == chatId {
            messages.removeAll { $0.id == messageId }
            if replyTarget?.id == messageId { replyTarget = nil }
            if actionTarget?.id == messageId { actionTarget = nil }
            if editing?.id == messageId { editing = nil; composer = restoredText() }
        }
        await refreshChatsSilently()
    }

    private func removeCached(messageId: String, chatId: String) {
        guard var cached = decodedHistory[chatId] else { return }
        cached.removeAll { $0.id == messageId }
        decodedHistory[chatId] = cached
        historyCache?.save(decodedHistory, handled: handledEnvelopeIDs)
    }

    private static func containsMLSTraffic(_ items: [APIMessage]) -> Bool {
        items.contains { $0.type == "mls_commit" || $0.type == "mls_application" }
    }

    /// Welcome едет в payload commit'а; по нему устройство без группы входит
    /// в чат. Пока его нет, более старые страницы обязаны быть прочитаны.
    private static func containsWelcome(_ items: [APIMessage]) -> Bool {
        items.contains {
            $0.type == "mls_commit" && $0.payload["welcome"]?.stringValue != nil
        }
    }

    private static func oldestSeq(_ items: [APIMessage]) -> Int64? {
        items.map(\.chatSeq).filter { $0 > 0 }.min()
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
        let sent = try await mls.sendCallKeyEnvelope(envelope, to: target)
        // Свой NXEK в истории — служебный конверт, а не сообщение: помечаем
        // его обработанным сразу. Иначе следующая загрузка истории попробует
        // расшифровать собственный MLS-конверт (ключ уже израсходован),
        // получит «не открылось» и навсегда заблокирует read receipt.
        var handled = handledEnvelopeIDs[target.id] ?? []
        handled.insert(sent.messageId)
        handledEnvelopeIDs[target.id] = handled
        historyCache?.save(decodedHistory, handled: handledEnvelopeIDs)
    }

    /// Reopen only authenticated saved-note edits. Ordinary MLS applications
    /// must always pass through the one-shot replay guard in ingestLiveMessage.
    @MainActor func applySavedEdit(_ item: APIMessage) async -> Bool {
        guard let core = chat, item.editedAt != nil, item.deletedAt == nil,
              item.type == "mls_application", item.senderId == me?.id,
              let hex = item.payload["ciphertext_hex"]?.stringValue,
              let bytes = Data(hexString: hex), SavedHistory.recognizes(bytes),
              let target = await callKeyChat(groupId: item.chatId),
              core === chat, target.isSaved, target.id == item.chatId else { return false }
        let report = core.decodeWithReport([item], chat: target, transport: "ws")
        guard let updated = report.messages.first else { return false }
        upsertCached(updated, chatId: target.id)
        if openChat?.id == target.id, let index = messages.firstIndex(where: { $0.id == updated.id }) {
            messages[index] = updated
        }
        await refreshChatsSilently()
        return true
    }

    /// Результат live-роутинга MLS-сообщения в чат звонка. Realtime-слой
    /// использует его для ACK: подтверждать можно только `.applied`/`.drop`,
    /// `.retry` означает «не потеряй событие, восстанови историю».
    enum LiveIngestResult {
        /// Событие обработано: NXEK ушёл в call-слой, сообщение расшифровано,
        /// commit применён или событие к переписке не относится.
        case applied
        /// MLS-элемент не открылся: возможен пропущенный welcome/commit.
        case retry
        /// Не чат звонка / нет сессии: событие не для этого пути.
        case notApplicable
    }

    /// Live-роутинг любого MLS-сообщения (`message.new`) в переписку Android:
    /// не только во время звонка. Раньше Android подтверждал (ACK) и выбрасывал
    /// все обычные `message.new` вне активного звонка и читал переписку только
    /// через REST — открытый чат не обновлялся, а NXEK до звонка терялся.
    ///
    /// `MLSChat.decodeWithReport` сам направляет NXEK-конверты в call-слой
    /// (статические хуки ставит `NXCallService.attach`, включая раннюю
    /// очередь), применяет commit'ы строго по `chat_seq` и расшифровывает
    /// обычные сообщения. Расшифрованное сохраняется в кеш истории: MLS не
    /// расшифрует его повторно, и следующая загрузка не должна его потерять.
    /// `.retry` возвращается только при реальном crypto-провале, чтобы
    /// RealtimeClient догрузил историю (`resyncHistory`) и повторил событие.
    @MainActor
    func ingestLiveMessage(_ item: APIMessage, chatId: String) async -> LiveIngestResult {
        guard phase == .signedIn, let chatCore = chat else { return .notApplicable }
        guard !NXDirectChatDraft.isDraft(chatId) else { return .notApplicable }
        guard let target = await callKeyChat(groupId: chatId), target.type != "system" else {
            return .notApplicable
        }
        guard chatCore === chat, item.chatId == chatId else { return .retry }
        // Повтор outbox-события уже обработанного конверта — успех, а не
        // ошибка: ключ MLS одноразовый, второй decrypt вернул бы только провал.
        if handledEnvelopeIDs[chatId]?.contains(item.id) == true {
            NexusDiagnostics.record(.messageDuplicateIgnored, fields: [
                .chatID: chatId, .messageID: item.id, .transport: "ws",
                .reason: "already_handled",
            ])
            return .applied
        }
        NexusDiagnostics.record(.messageDeliveryReceived, fields: [
            .chatID: chatId,
            .messageID: item.id,
            .senderID: item.senderId,
            .chatSeq: String(item.chatSeq),
            .transport: "ws",
            .kind: item.type,
        ])
        let report = chatCore.decodeWithReport([item], chat: target, transport: "ws")
        if !report.handledItemIDs.isEmpty {
            var handled = handledEnvelopeIDs[chatId] ?? []
            handled.formUnion(report.handledItemIDs)
            if handled.count > 20_000 { handled = Set(handled.sorted().suffix(10_000)) }
            handledEnvelopeIDs[chatId] = handled
            historyCache?.save(decodedHistory, handled: handledEnvelopeIDs)
        }
        let unresolved = !report.unresolvedApplications.isEmpty || !report.unresolvedCommits.isEmpty
        if !unresolved, item.chatSeq > 0 {
            handledMaxSeqByChat[chatId] = max(handledMaxSeqByChat[chatId] ?? 0, item.chatSeq)
        }
        if !report.messages.isEmpty {
            cacheDecoded(report.messages, chatId: chatId)
            if openChat?.id == chatId {
                var merged = messages
                let known = Set(merged.map(\.id))
                for message in report.messages where !known.contains(message.id) {
                    merged.append(message)
                }
                merged.sort { $0.seq < $1.seq }
                messages = merged
                // Receipt follows the visible end of the transcript.
            } else {
                // Чат не открыт: обновляем превью/счётчик из серверного списка.
                await refreshChatsSilently()
            }
            return .applied
        }
        if report.filteredCallKeyCount > 0 {
            // NXEK уже отдан call-слою; в переписку он не попадает. Рубеж
            // прочтения учитывает обработанный NXEK, чтобы не висеть unread.
            if openChat?.id == chatId { readRevision &+= 1 } else {
                await refreshChatsSilently()
            }
            return .applied
        }
        if unresolved {
            if item.chatSeq > 0 {
                unresolvedMinBarrier[chatId] = min(unresolvedMinBarrier[chatId] ?? Int64.max,
                                                   item.chatSeq)
            }
            // Не ACK-им: RealtimeClient сначала догрузит историю
            // (`resyncHistory`) и повторит применение.
            return .retry
        }
        // Надгробие/битый payload/применённый commit: сообщением это не станет,
        // ждать нечего.
        if openChat?.id == chatId { readRevision &+= 1 }
        return .applied
    }

    /// Совместимый вход для call-слоя: то же самое, что `ingestLiveMessage`.
    @MainActor
    func ingestLiveCallMessage(_ item: APIMessage, chatId: String) async -> LiveIngestResult {
        await ingestLiveMessage(item, chatId: chatId)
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

    // MARK: - Ленивый личный чат

    /// Локальный черновик личного диалога (`draft-<peerID>`): серверного чата и
    /// MLS-группы ещё нет, POST /v1/chats/direct не отправлялся.
    public func isDraftChat(_ chatID: String) -> Bool {
        NXDirectChatDraft.isDraft(chatID) && draftPeers[chatID] != nil
    }

    /// Ключ для сообщений/UI: до материализации — локальный id черновика,
    /// после — id настоящего серверного чата.
    public func effectiveChatID(for chat: APIChat) -> String {
        draftCanonical[chat.id] ?? chat.id
    }

    public func canonicalChatID(for chatID: String) -> String? {
        if isDraftChat(chatID) { return draftCanonical[chatID] }
        return chatID
    }

    private func existingDirectChat(peerID: String) -> APIChat? {
        if let chat = openChat, chat.type == "direct", chat.peer?.id == peerID,
           !isDraftChat(chat.id) {
            return chat
        }
        return chats.first(where: {
            $0.type == "direct" && $0.peer?.id == peerID && !NXDirectChatDraft.isDraft($0.id)
        })
    }

    /// Удаляет локальное состояние черновика. Серверных мутаций нет.
    private func clearDraft(chatID: String) {
        draftCanonical.removeValue(forKey: chatID)
        draftPeers.removeValue(forKey: chatID)
        decodedHistory.removeValue(forKey: chatID)
        handledEnvelopeIDs.removeValue(forKey: chatID)
        handledMaxSeqByChat.removeValue(forKey: chatID)
        unresolvedMinBarrier.removeValue(forKey: chatID)
        draftCreates.removeValue(forKey: chatID)
    }

    private func openSystemChannelChat() async -> Bool {
        do {
            let system = try await api.systemChat()
            if !chats.contains(where: { $0.id == system.chatId }) {
                chats = try await api.chats()
            }
            guard let chat = chats.first(where: { $0.id == system.chatId }) else {
                self.error = "Официальный чат не найден"
                return false
            }
            await open(chat)
            return true
        } catch {
            self.error = Session.describe(error)
            return false
        }
    }

    /// Открытие человека из поиска/контактов/ссылки. Серверный чат не создаёт:
    /// при уже существующем диалоге открывает его, иначе — локальный черновик
    /// с профилем собеседника. GET /v1/chats только читает (найти чат,
    /// созданный на другом устройстве); при офлайне черновик всё равно открыт.
    public func startChat(with user: APIUser) async {
        guard phase == .signedIn else { return }
        if user.official == true || user.id == NXSystemIdentity.userID {
            _ = await openSystemChannelChat()
            return
        }
        if let existing = existingDirectChat(peerID: user.id) {
            await open(existing)
            return
        }
        if let fresh = try? await api.chats() {
            chats = fresh
            if let existing = existingDirectChat(peerID: user.id) {
                await open(existing)
                return
            }
        }
        let draft = NXDirectChatDraft.chat(peer: user)
        draftPeers[draft.id] = user
        draftCanonical.removeValue(forKey: draft.id)
        NexusDiagnostics.record(.chatDraftOpened, fields: [
            .peerID: user.id,
            .chatID: draft.id,
            .kind: "direct",
        ])
        await open(draft)
    }

    /// Материализует черновик в канонический серверный чат. Вызывается только
    /// из первого реального действия (отправка/медиа/звонок). Один in-flight
    /// запрос на собеседника: быстрые двойные нажатия получают один чат.
    /// Сначала ищем существующий чат (локально и GET), и только потом POST.
    public func canonicalChatForAction(_ chat: APIChat) async -> APIChat? {
        guard phase == .signedIn else { return nil }
        let localID = chat.id
        guard NXDirectChatDraft.isDraft(localID) else {
            if openChat?.id == chat.id { return openChat }
            return chats.first(where: { $0.id == chat.id }) ?? chat
        }
        if let canonicalID = draftCanonical[localID],
           let existing = chats.first(where: { $0.id == canonicalID })
                ?? (openChat?.id == canonicalID ? openChat : nil) {
            return existing
        }
        guard let peer = draftPeers[localID] ?? chat.peer else {
            self.error = "Не удалось определить собеседника"
            return nil
        }
        if let inFlight = draftCreates[peer.id] { return await inFlight.value }
        let task = Task<APIChat?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.materializeDraft(draftID: localID, peer: peer)
        }
        draftCreates[peer.id] = task
        let result = await task.value
        draftCreates[peer.id] = nil
        return result
    }

    private func materializeDraft(draftID: String, peer: APIUser) async -> APIChat? {
        if let existing = existingDirectChat(peerID: peer.id) {
            guard phase == .signedIn else { return nil }
            adoptCanonical(existing, draftID: draftID, created: false)
            await loadMessages(for: existing)
            return existing
        }
        if let fresh = try? await api.chats() {
            guard phase == .signedIn else { return nil }
            chats = fresh
            if let existing = existingDirectChat(peerID: peer.id) {
                adoptCanonical(existing, draftID: draftID, created: false)
                await loadMessages(for: existing)
                return existing
            }
        }
        do {
            let created = try await api.createDirectChat(peerId: peer.id)
            guard phase == .signedIn else { return nil }
            adoptCanonical(created, draftID: draftID, created: true)
            return created
        } catch {
            self.error = Session.describe(error)
            return nil
        }
    }

    private func adoptCanonical(_ chat: APIChat, draftID: String, created: Bool) {
        if created {
            NexusDiagnostics.record(.directChatCreated, fields: [
                .chatID: chat.id,
                .peerID: chat.peer?.id ?? draftPeers[draftID]?.id ?? "",
                .kind: "direct",
                .direction: "out",
            ])
        }
        if let index = chats.firstIndex(where: { $0.id == chat.id }) {
            chats[index] = chat
        } else {
            chats.insert(chat, at: 0)
        }
        if openChat?.id == draftID {
            let local = decodedHistory[draftID] ?? []
            if !local.isEmpty {
                var merged = decodedHistory[chat.id] ?? []
                let known = Set(merged.map(\.id))
                merged.append(contentsOf: local.filter { !known.contains($0.id) })
                merged.sort { $0.seq < $1.seq }
                decodedHistory[chat.id] = merged
            }
            if let text = draftTexts.removeValue(forKey: draftID) {
                draftTexts[chat.id] = text
                flushDrafts()
            }
            openChat = chat
            publishHistory(decodedHistory[chat.id] ?? [], chatID: chat.id)
        }
        // С этого момента экран и все операции работают с настоящим id чата;
        // локальный алиас черновика больше не нужен.
        draftCanonical.removeValue(forKey: draftID)
        draftPeers.removeValue(forKey: draftID)
        decodedHistory.removeValue(forKey: draftID)
        handledEnvelopeIDs.removeValue(forKey: draftID)
        handledMaxSeqByChat.removeValue(forKey: draftID)
        unresolvedMinBarrier.removeValue(forKey: draftID)
    }

    @MainActor
    func changeGroup(_ target: APIChat, userID: String, adding: Bool) async throws {
        guard let owner = me?.id, let core = chat, let crypto else { throw GroupUpdateError.unavailable }
        let updates = groupUpdates
        try await updates.change(target, user: userID, adding: adding, owner: owner,
                                 api: api, core: core, crypto: crypto) {
            self.phase == .signedIn && self.groupUpdates === updates
        }
        guard groupUpdates === updates else { return }
        await reloadChats()
        if openChat?.id == target.id, let fresh = chats.first(where: { $0.id == target.id }) {
            openChat = fresh
            await loadMemberNames(for: fresh)
        }
    }

    public func createGroup(title: String, members: [APIUser]) async -> APIChat? {
        do {
            let owner = me?.id
            let chat = try await api.createGroup(title: title, memberIds: members.map(\.id))
            guard owner == me?.id else { return nil }
            // Creation already succeeded. An unavailable list must not invite a second POST.
            chats.removeAll { $0.id == chat.id }
            chats.insert(chat, at: 0)
            NexusDiagnostics.record(.chatCreated, fields: [
                .chatID: chat.id,
                .kind: "group",
                .direction: "out",
            ])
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
            if user.official == true || user.id == NXSystemIdentity.userID {
                self.error = "Каналы временно недоступны."
                return
            }
            await startChat(with: user)
        } catch {
            self.error = "Не удалось открыть чат с @\(username)"
        }
    }

    public func consumePendingInvite() async {
        guard phase == .signedIn, let username = pendingInvite else { return }
        pendingInvite = nil
        await openInvite(username: username)
    }

    @MainActor
    public func send() async {
        guard !isSending else { return }
        // Правка и отправка — одна кнопка: пока открыта правка, она сохраняет.
        let action = UUID()
        if let editing {
            pendingComposerAction = action
            defer { if pendingComposerAction == action { pendingComposerAction = nil } }
            await commitEdit(editing, action: action)
            return
        }
        guard let open = openChat, let chatCore = self.chat else { return }
        let text = composer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // Первое реальное действие с черновиком — здесь появляется серверный
        // чат и MLS-группа. Не удалось — не рисуем «отправляется».
        let original = composer
        let replyId = replyTarget?.id
        pendingComposerAction = action
        let resolved = await canonicalChatForAction(open)
        guard pendingComposerAction == action else { return }
        pendingComposerAction = nil
        guard let chat = resolved, openChat?.id == chat.id, phase == .signedIn, self.chat === chatCore, me?.id != nil else { return }
        if composer == original && editing == nil {
            composer = ""
            draftTexts[chat.id] = nil
            flushDrafts()
        }
        if replyTarget?.id == replyId { replyTarget = nil }
        let pendingId = UUID().uuidString.lowercased()
        let pending = ChatMessage(id: pendingId,
                                    chatId: chat.id,
                                    seq: Int64.max,
                                    senderId: me?.id ?? "",
                                    text: text,
                                    createdAt: Date(),
                                    status: .sending,
                                    replyTo: replyId)
        localOutbox.enqueue(pending, in: chat.id)
        messages.append(pending)
        await transmitText(pending, in: chat, core: chatCore)
    }

    /// Keep a single bubble and client ID, including on an ambiguous network
    /// failure. The common send(text:) convenience method generates a fresh ID.
    @MainActor func retryMessage(_ message: ChatMessage) async {
        guard let target = openChat, let core = chat, phase == .signedIn,
              let index = NXMessageActions.retryIndex(message.id, in: messages, chatID: target.id, owner: me?.id)
        else { return }
        let current = messages[index]
        if current.media != nil { await retryMediaMessage(current); return }
        guard !current.text.isEmpty else { return }
        updateOutgoing(current.id, chatID: target.id) { $0.status = .sending }
        error = nil
        await transmitText(current, in: target, core: core)
    }

    @MainActor private func transmitText(_ pending: ChatMessage, in chat: APIChat, core: MLSChat, scheduled: NXEntry? = nil) async {
        let pendingId = pending.id
        let text = pending.text
        let replyId = pending.replyTo
        let owner = pending.senderId
        NexusDiagnostics.record(.messageSendStarted, fields: [
            .chatID: chat.id,
            .clientMessageID: pendingId,
            .kind: "text",
            .transport: "rest",
        ])

        do {
            try await core.ensureGroup(for: chat)
            guard self.chat === core, phase == .signedIn, me?.id == owner else { return }
            let payload = NXMessagePayload(text: text, media: nil, forwardedFrom: pending.forwardedFrom,
                                           forwardedVerified: pending.forwardedVerified)
            let data = try JSONEncoder().encode(payload)
            NexusDiagnostics.record(.mlsEncryptStarted, fields: [.chatID: chat.id, .kind: "text"])
            let bytes: Data?
            if chat.isSaved {
                guard chat.createdBy == owner, chat.memberCount == 1, chat.myRole == "owner" else {
                    throw ChatCryptoError.encryptFailed
                }
                bytes = notesHistory?.seal(data, chatID: chat.id)
            } else {
                bytes = crypto?.encrypt(groupId: chat.id, plaintext: data)
            }
            guard let bytes else { throw ChatCryptoError.encryptFailed }
            NexusDiagnostics.record(.mlsEncryptSuccess, fields: [.chatID: chat.id, .kind: "text",
                                                               .byteCount: String(bytes.count)])
            let result = try await api.sendEnvelope(chatId: chat.id, clientMsgId: pendingId,
                                                    type: "mls_application",
                                                    payload: CiphertextPayload(ciphertextHex: bytes.hexString),
                                                    replyTo: replyId)
            guard self.chat === core, phase == .signedIn, me?.id == owner else { return }
            guard localOutbox.remove(pendingId, in: chat.id) != nil else { return }
            var confirmed = pending
            confirmed.id = result.messageId
            confirmed.seq = result.chatSeq
            confirmed.status = .sent
            if openChat?.id == chat.id {
                NXMessageActions.confirm(confirmed, replacing: pendingId, in: &messages)
            }
            // Своё сообщение MLS повторно не расшифрует (ключ израсходован при
            // отправке), поэтому оно должно попасть в кэш истории сразу.
            if let scheduled { daily.remove(scheduled) }
            upsertCached(confirmed, chatId: chat.id)
            NexusDiagnostics.record(.messageServerAccepted, fields: [
                .chatID: chat.id,
                .messageID: result.messageId,
                .clientMessageID: pendingId,
                .chatSeq: String(result.chatSeq),
                .httpStatus: result.duplicate == true ? "200" : "201",
                .duplicate: result.duplicate == true ? "true" : "false",
                .kind: "text",
                .transport: "rest",
            ])
            await refreshChatsSilently()
        } catch {
            guard self.chat === core, me?.id == owner, phase == .signedIn else { return }
            updateOutgoing(pendingId, chatID: chat.id) { $0.status = .failed }
            if openChat?.id == chat.id { self.error = Session.describe(error) }
            NexusDiagnostics.error(.messageSendFailed, result: "failed", fields: [
                .chatID: chat.id,
                .clientMessageID: pendingId,
                .kind: "text",
                .transport: "rest",
                .errorClass: "send_failed",
            ])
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
        composer = restoredText()
    }

    @MainActor
    private func commitEdit(_ message: ChatMessage, action: UUID) async {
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
                upsertCached(messages[index], chatId: chat.id)
            }
            if pendingComposerAction == action, openChat?.id == chat.id, editing?.id == message.id,
               composer.trimmingCharacters(in: .whitespacesAndNewlines) == text {
                editing = nil
                composer = restoredText()
            }
        } catch {
            if let index = messages.firstIndex(where: { $0.id == message.id }) {
                messages[index].text = before
            }
            // Черновик правки не теряем: поле остаётся заполненным.
            self.error = Session.describe(error)
        }
    }

    private var deletingMessages = Set<String>()

    /// Await the server instead of rolling back an obsolete snapshot. Messages
    /// received during the request must survive both success and failure.
    @MainActor public func delete(_ message: ChatMessage) async {
        guard let target = openChat, let core = chat, let owner = me?.id,
              let current = messages.first(where: { $0.id == message.id }),
              NXMessageActions.canDelete(current, chatID: target.id, owner: owner),
              deletingMessages.insert(current.id).inserted else { return }
        defer { deletingMessages.remove(current.id) }
        actionTarget = nil
        if current.status == .failed {
            localOutbox.remove(current.id, in: target.id)
            if let media = current.media {
                AndroidMediaStore.shared.removeOutbox(media.localPath)
                AndroidMediaStore.shared.removeOutbox(media.cipherPath)
            }
            messages.removeAll { $0.id == current.id }
            if replyTarget?.id == current.id { replyTarget = nil }
            return
        }
        do {
            try await api.deleteMessage(chatId: target.id, messageId: current.id)
            guard chat === core, me?.id == owner else { return }
            await applyDeletion(chatId: target.id, messageId: current.id)
        } catch {
            if chat === core, openChat?.id == target.id { self.error = Session.describe(error) }
        }
    }

    /// Одна реакция на человека: повторный выбор того же эмодзи снимает её.
    /// Список берём из ответа сервера — он уже посчитал и `count`, и `me`.
    @MainActor public func react(_ message: ChatMessage, emoji: String) async {
        guard let chat = openChat, message.chatId == chat.id, !message.isDeleted, message.status == .sent else { return }
        actionTarget = nil
        let mine = message.chips.first(where: { $0.me })?.emoji
        let removing = mine == emoji
        do {
            let updated = removing
                ? try await api.removeReaction(chatId: chat.id, messageId: message.id)
                : try await api.setReaction(chatId: chat.id, messageId: message.id, emoji: emoji)
            if let index = messages.firstIndex(where: { $0.id == message.id }) {
                messages[index].reactions = updated
                upsertCached(messages[index], chatId: chat.id)
            }
        } catch {
            self.error = Session.describe(error)
        }
    }

    /// Пересылка создаёт новый конверт, а для медиа — отдельное вложение.
    public func forward(_ message: ChatMessage, to target: APIChat) async throws {
        guard let core = chat, let owner = me?.id, phase == .signedIn,
              !message.isDeleted, message.status != .failed, !message.isPending,
              !target.isOfficial, target.id != message.chatId else { throw CancellationError() }
        let author = senderName(for: message)
        let verified = isVerifiedSender(message.senderId)
        if let media = message.media {
            try await forwardMedia(media, message: message, to: target, author: author, verified: verified)
        } else {
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw CancellationError() }
            let result = try await core.send(text: text, to: target,
                                             forwardedFrom: author, forwardedVerified: verified)
            guard me?.id == owner else { return }
            let confirmed = ChatMessage(id: result.messageId, chatId: target.id, seq: result.chatSeq,
                                        senderId: owner, text: text, createdAt: Date(), status: .sent,
                                        forwardedFrom: author, forwardedVerified: verified)
            upsertCached(confirmed, chatId: target.id)
            if openChat?.id == target.id { messages.append(confirmed) }
        }
        // A failed refresh must not make an accepted send appear to have failed.
        await refreshChatsSilently()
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

    func applyProfilePhoto(_ user: APIUser) {
        guard me?.id == user.id else { return }
        me = user
    }

    public func updateAvatar(data: Data) async -> Bool {
        error = nil
        isWorking = true
        defer { isWorking = false }
        do {
            me = try await api.uploadAvatar(data: data, galleryOwner: me?.id)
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

    var currentDeviceID: String { deviceId }
    private(set) var deviceListFailed = false

    @MainActor
    public func loadDevices() async {
        guard let owner = me?.id else { return }
        do {
            let list = try await api.devices()
            guard me?.id == owner else { return }
            devices = list
            deviceListFailed = false
        } catch {
            if me?.id == owner && !Task.isCancelled { deviceListFailed = true }
        }
    }

    @MainActor
    func revokeOtherDevice(_ device: APIDevice) async throws {
        guard phase == .signedIn, let owner = me?.id,
              device.id != deviceId, devices.contains(where: { $0.id == device.id && !$0.isRevoked })
        else { throw CancellationError() }
        guard let seed = accountSeed else { throw ChatCryptoError.cryptoUnavailable }
        let issued = ISO8601DateFormatter().string(from: Date())
        let message = APIDevice.revocationMessage(userId: owner, deviceId: device.id, issuedAt: issued)
        guard let signature = primitives.ed25519Sign(seed: seed, message: Data(message.utf8)) else {
            throw ChatCryptoError.cryptoUnavailable
        }
        try await api.revokeDevice(id: device.id, issuedAt: issued, signature: signature.base64EncodedString())
        guard me?.id == owner else { return }
        devices.removeAll { $0.id == device.id }
        await loadDevices()
    }

    @MainActor
    func updatePreference(_ target: APIChat, pin: Bool) async throws {
        guard let owner = me?.id, phase == .signedIn, !isDraftChat(target.id) else { return }
        let current = chats.first(where: { $0.id == target.id }) ?? target
        let updated: APIChat
        if pin {
            updated = try await api.updateChat(chatId: current.id, pinned: current.pinned != true)
        } else {
            let until = ISO8601DateFormatter().string(from: Date().addingTimeInterval(8 * 3600))
            updated = try await api.updateChat(chatId: current.id, mutedUntil: current.isMuted ? .some(nil) : .some(until))
        }
        guard me?.id == owner else { return }
        if let index = chats.firstIndex(where: { $0.id == target.id }) {
            var row = chats[index]
            row.pinned = updated.pinned
            row.mutedUntil = updated.mutedUntil
            chats[index] = row
        }
        if openChat?.id == target.id {
            openChat?.pinned = updated.pinned
            openChat?.mutedUntil = updated.mutedUntil
        }
        await refreshChatsSilently()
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

    // MARK: - Восстановление

    @MainActor
    func authorizeRecovery(rotate: Bool, completion: @escaping (RecoveryKey?, String?) -> Void) {
        guard recoveryOperation == nil, phase == .signedIn, let owner = me else { return }
        let operation = UUID()
        recoveryOperation = operation
        AndroidBridge.confirmRecovery(rotate: rotate) { [weak self] result in
            Task { @MainActor in
                guard let self, self.recoveryOperation == operation,
                      self.phase == .signedIn, self.me?.id == owner.id else { return }
                defer {
                    if self.recoveryOperation == operation { self.recoveryOperation = nil }
                }
                guard result == "verified" else {
                    completion(nil, result == "cancelled" ? nil : "Настройте блокировку экрана для подтверждения личности.")
                    return
                }
                guard let stored = AndroidSecureStore.load(), stored.username == owner.username,
                      let current = RecoveryKey.parse(stored.recoveryKey) else {
                    completion(nil, "На этом устройстве ключ не сохранён.")
                    return
                }
                if AndroidSecureStore.pending(username: owner.username) != nil {
                    completion(nil, "Статус смены ключа неизвестен. Перезапустите приложение с доступом к сети для проверки.")
                    return
                }
                guard rotate else { completion(current, nil); return }
                do {
                    let fresh = try RecoveryKey.generate(using: RegistrationSecretStore())
                    let username = owner.username
                    guard let seed = self.accountSeed,
                          let previous = Escrow.authSecret(key: current.raw, username: username, crypto: self.primitives),
                          let next = Escrow.authSecret(key: fresh.raw, username: username, crypto: self.primitives)
                    else { throw ChatCryptoError.cryptoUnavailable }
                    let escrow = try Escrow.seal(seed: seed, username: username, key: fresh.raw,
                        salt: RegistrationSecretStore.randomData(32),
                        nonce: RegistrationSecretStore.randomData(12), crypto: self.primitives)
                    guard AndroidSecureStore.stage(fresh.text, username: username) else {
                        completion(nil, "Не удалось сохранить новый ключ на устройстве.")
                        return
                    }
                    try await self.api.rotateRecovery(currentSecret: previous, newSecret: next, escrow: escrow)
                    guard self.recoveryOperation == operation, self.me?.id == owner.id else { return }
                    AndroidSecureStore.updateEscrow(escrow, owner: owner.id)
                    let saved = AndroidSecureStore.save(username: username, recoveryKey: fresh.text,
                                                        autoLogin: stored.autoLogin)
                    if saved { AndroidSecureStore.discardPending() }
                    completion(fresh, saved ? nil : "Сохраните новый ключ вручную. Автовход может не работать.")
                } catch {
                    if self.recoveryOperation == operation {
                        if let failure = error as? APIError, failure.code == "invalid_credentials" {
                            AndroidSecureStore.discardPending()
                        }
                        completion(nil, Session.describe(error))
                    }
                }
            }
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            if self.recoveryOperation == operation && self.me?.id == owner.id {
                self.recoveryOperation = nil
                completion(nil, "Время подтверждения истекло.")
            }
        }
    }

    // MARK: - Регистрация

    /// Store the registration only in the Keystore-backed private store. Never persist the OTP.
    public struct PendingRegistration: Codable {
        public let intentId: String
        public let email: String
        public let emailMasked: String
        public let username: String
        public let keyText: String
        public var expiresAt: Date
        public var resendAvailableAt: Date = .distantPast

        func secondsLeft(at now: Date) -> Int {
            max(0, Int(ceil(expiresAt.timeIntervalSince(now))))
        }

        func resendWait(at now: Date) -> Int {
            max(0, Int(ceil(resendAvailableAt.timeIntervalSince(now))))
        }
    }

    private struct RegistrationCheckpoint: Codable {
        let registration: PendingRegistration
        let seed: Data
        let device: String
        let origin: String
        let verified: Bool
    }

    private func persistRegistration(_ pending: PendingRegistration, verified: Bool) {
        guard let seed = registrationSeed else { return }
        let record = RegistrationCheckpoint(registration: pending, seed: seed, device: deviceId,
                                            origin: baseURL.absoluteString, verified: verified)
        guard let data = try? JSONEncoder().encode(record),
              AndroidSecureStore.saveRegistration(data.base64EncodedString()) else {
            // A stale intent must not replace the current one on restart.
            AndroidSecureStore.discardRegistration()
            registrationSaved = false
            return
        }
        registrationSaved = true
    }

    private func restoreRegistration(_ value: String) {
        guard let data = Data(base64Encoded: value),
              let record = try? JSONDecoder().decode(RegistrationCheckpoint.self, from: data),
              record.device == deviceId, record.origin == baseURL.absoluteString,
              record.seed.count == 32, !record.registration.intentId.isEmpty,
              let key = RecoveryKey.parse(record.registration.keyText) else {
            AndroidSecureStore.discardRegistration()
            return
        }
        registrationKey = key
        registrationSeed = record.seed
        if record.verified {
            verifiedRegistration = record.registration
        } else {
            pendingRegistration = record.registration
        }
    }

    private(set) var registrationSaved = true
    public var pendingRegistration: PendingRegistration?
    private var registrationKey: RecoveryKey?
    private var registrationSeed: Data?
    private(set) var verifiedRegistration: PendingRegistration?

    func clearRegistration() {
        AndroidSecureStore.discardRegistration()
        registrationSaved = true
        pendingRegistration = nil
        verifiedRegistration = nil
        registrationSeed = nil
        registrationKey = nil
    }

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
            if let config = try? await api.clientConfig(), !config.email.configured {
                return "Отправка писем на сервере не настроена. Регистрация временно недоступна."
            }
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
            let pending = PendingRegistration(intentId: start.intentId, email: email,
                                              emailMasked: start.emailMasked, username: username,
                                              keyText: key.text, expiresAt: Date().addingTimeInterval(Double(start.expiresIn)),
                                              resendAvailableAt: Date().addingTimeInterval(Double(start.resendAfter)))
            persistRegistration(pending, verified: false)
            pendingRegistration = pending
            return nil
        } catch let apiError as APIError {
            return Session.describe(apiError)
        } catch {
            return Session.describe(error)
        }
    }

    /// Шаг 2: подтвердить код, оставаясь на экране регистрации.
    /// nil — успех; иначе текст, который показывается на месте.
    public func verifyRegistration(code rawCode: String) async -> String? {
        guard let pending = pendingRegistration,
              registrationKey != nil, registrationSeed != nil else {
            return "Регистрация не найдена. Начните заново."
        }
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isWorking, code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return "Введите шесть цифр из письма"
        }

        let attempt = authEpoch.begin()
        isWorking = true
        defer { if authEpoch.isCurrent(attempt) { isWorking = false } }
        do {
            let result = try await api.verifyRegistration(intentId: pending.intentId, code: code)
            try requireCurrentAttempt(attempt)
            guard result.username == pending.username else { return "Имя аккаунта не совпало" }
            persistRegistration(pending, verified: true)
            verifiedRegistration = pending
            pendingRegistration = nil
            return nil
        } catch is SessionAuthError {
            return "Регистрация прервана"
        } catch let apiError as APIError {
            switch apiError.code {
            case "invalid_code": return "Код не подошёл"
            case "code_expired":
                pendingRegistration?.expiresAt = Date()
                return "Срок действия кода истёк. Запросите новый код."
            case "already_used", "invalid_intent":
                clearRegistration()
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

    /// Шаг 3: открываем чаты только после подтверждения сохранения ключа.
    func finishRegistration() async -> String? {
        guard let verified = verifiedRegistration, let key = registrationKey,
              let seed = registrationSeed, !isWorking else { return "Вход недоступен" }
        let attempt = authEpoch.begin()
        isWorking = true
        defer { if authEpoch.isCurrent(attempt) { isWorking = false } }
        do {
            guard let secret = Escrow.authSecret(key: key.raw, username: verified.username, crypto: primitives) else {
                return "Не удалось вывести секрет входа"
            }
            try await establish(seed: seed, username: verified.username,
                                credential: .secret(secret), key: key, attempt: attempt)
            try requireCurrentAttempt(attempt)
            storedSessionAvailable = AndroidSecureStore.save(username: verified.username,
                                                            recoveryKey: key.text, autoLogin: true)
            savedUsername = verified.username
            clearRegistration()
            return nil
        } catch {
            return Session.describe(error)
        }
    }

    public func resendRegistrationCode() async -> String? {
        guard var pending = pendingRegistration, !isWorking else { return "Регистрация недоступна" }
        guard pending.resendWait(at: Date()) == 0 else { return "Подождите перед повторной отправкой" }
        isWorking = true
        defer { isWorking = false }
        do {
            let response = try await api.resendRegistration(intentId: pending.intentId)
            guard response.intentId == pending.intentId, pendingRegistration?.intentId == pending.intentId else {
                return "Регистрация изменилась"
            }
            pending.expiresAt = Date().addingTimeInterval(Double(response.expiresIn))
            pending.resendAvailableAt = Date().addingTimeInterval(Double(response.resendAfter))
            persistRegistration(pending, verified: false)
            pendingRegistration = pending
            return nil
        } catch let apiError as APIError {
            if apiError.code == "invalid_intent" || apiError.code == "already_used" { clearRegistration() }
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
        stickerStore = AndroidStickerStore()
        notesHistory = nil
        crypto = nil
        groupUpdates = AndroidGroupUpdates()
        chat = nil
        pendingComposerAction = nil
        appearance.stop()
        appearance = AndroidAppearance()
        devices = []
        deviceListFailed = false
        me = nil
        chats = []
        decodedHistory = [:]
        handledEnvelopeIDs = [:]
        draftPeers = [:]
        draftCanonical = [:]
        draftCreates = [:]
        handledMaxSeqByChat = [:]
        unresolvedMinBarrier = [:]
        readMarkers = [:]
        flushDrafts()
        draftTexts = [:]
        historyCache = nil
        self.setPhase(.signedOut)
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

// QA worktree only. Never published as a Nexus install or used with real credentials.
extension Session {
    @MainActor func seedNavigationFixture() {
        let owner = APIUser(id: "qa-owner", username: "qaowner", displayName: "Тест",
                            bio: nil, avatarURL: nil, official: nil, blocked: nil, createdAt: nil)
        let json = """
        [
          {"id":"qa-chat","type":"direct","title":"Орбита Orbit","peer":{"id":"qa-peer","username":"orbit","display_name":"Орбита Orbit"},"unread_count":0,"last_seq":80},
          {"id":"qa-group","type":"group","title":"Студия","unread_count":0,"last_seq":1},
          {"id":"qa-notes","type":"group","title":"Избранное","saved":true,"unread_count":0,"last_seq":1}
        ]
        """
        guard let list = try? JSONDecoder().decode([APIChat].self, from: Data(json.utf8)) else {
            logger.info("fixture: invalid test chat")
            return
        }
        let now=Date()
        var history:[ChatMessage] = []
        for i in 1...80 {
            let text = i == 31 ? "Orbit письмо 31" : "Сообщение " + String(i)
            history.append(ChatMessage(id:"row-" + String(i),chatId:"qa-chat",seq:Int64(i),senderId:"qa-peer",
                text:text,createdAt:now.addingTimeInterval(Double(i-80)*60),status:.sent))
        }
        let clip = Data(base64Encoded:"AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAABqhtZGF0AAACrgYF//+q3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE2NCByMzEwOCAzMWUxOWY5IC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyMyAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTQgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0zIGJfcHlyYW1pZD0yIGJfYWRhcHQ9MSBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTEgb3Blbl9nb3A9MCB3ZWlnaHRwPTIga2V5aW50PTI1MCBrZXlpbnRfbWluPTEyIHNjZW5lY3V0PTQwIGludHJhX3JlZnJlc2g9MCByY19sb29rYWhlYWQ9NDAgcmM9Y3JmIG1idHJlZT0xIGNyZj0yMy4wIHFjb21wPTAuNjAgcXBtaW49MCBxcG1heD02OSBxcHN0ZXA9NCBpcF9yYXRpbz0xLjQwIGFxPTE6MS4wMACAAAAA9WWIhAAR//7n4/wKZHTMPeZAOU9bXcqLo14dXGIU8gujMZH9gDil0s7+4Kt8AKHmwUQLvVZ6HxXHZKJfh5Q6KSBA6TVL/ZO7f3tFnR2yoxQPjhBElvHXnDAX6PoDfP7+CeeR14hEoJ9Z+i/l21gxN7euJv8K1FvRHU8m0o6w7lUYH7NRmCkwFBL6soBT808YL2rHdI9U+n7fq0cpIVI7k1LqojYuZT/Psd6tRmvo0yCD9waawi1Jvi4rXdRO9E9hm1Qe6kljS6mo4hxEhEq5CxuzbAqaudGsGPHF0VtTmd79owZeiWT2hs8ryzZmM1SHsT4o5HPBAAAADUGaJGxBH/61KoAALOAAAAAKQZ5CeIb/AAD0gQAAAAkBnmF0Qz8AAS8AAAAJAZ5jakM/AAEvAAAAE0GaaEmoQWiZTAgj//61KoAALOEAAAAMQZ6GRREsN/8AAPSBAAAACQGepXRDPwABLwAAAAkBnqdqQz8AAS8AAAATQZqsSahBbJlMCCP//rUqgAAs4AAAAAxBnspFFSw3/wAA9IEAAAAJAZ7pdEM/AAEvAAAACQGe62pDPwABLwAAABNBmvBJqEFsmUwII//+tSqAACzhAAAADEGfDkUVLDf/AAD0gQAAAAkBny10Qz8AAS8AAAAJAZ8vakM/AAEvAAAAE0GbNEmoQWyZTAgj//61KoAALOAAAAAMQZ9SRRUsN/8AAPSBAAAACQGfcXRDPwABLwAAAAkBn3NqQz8AAS8AAAATQZt4SahBbJlMCCP//rUqgAAs4QAAAAxBn5ZFFSw3/wAA9IAAAAAJAZ+1dEM/AAEvAAAACQGft2pDPwABLwAAABNBm7xJqEFsmUwIIf/+qlUAAFnAAAAADEGf2kUVLDf/AAD0gQAAAAkBn/l0Qz8AAS8AAAAJAZ/7akM/AAEvAAAAE0Gb4EmoQWyZTAgh//6qVQAAWcEAAAAMQZ4eRRUsN/8AAPSAAAAACQGePXRDPwABLwAAAAkBnj9qQz8AAS8AAAATQZokSahBbJlMCCH//qpVAABZwAAAAAxBnkJFFSw3/wAA9IEAAAAJAZ5hdEM/AAEvAAAACQGeY2pDPwABLwAAABNBmmhJqEFsmUwIIf/+qlUAAFnBAAAADEGehkUVLDf/AAD0gQAAAAkBnqV0Qz8AAS8AAAAJAZ6nakM/AAEvAAAAEkGarEmoQWyZTAh///6plgABXwAAAAxBnspFFSw3/wAA9IEAAAAJAZ7pdEM/AAEvAAAACQGe62pDPwABLwAAABJBmu9JqEFsmUwIZ//+nhAACpkAAAAMQZ8NRRUsN/8AAPSBAAAACQGfLmpDPwABLwAABXJtb292AAAAbG12aGQAAAAAAAAAAAAAAAAAAAPoAAAPoAABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAEnXRyYWsAAABcdGtoZAAAAAMAAAAAAAAAAAAAAAEAAAAAAAAPoAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAABAAAAAQAAAAAAACRlZHRzAAAAHGVsc3QAAAAAAAAAAQAAD6AAAAgAAAEAAAAABBVtZGlhAAAAIG1kaGQAAAAAAAAAAAAAAAAAADAAAADAAFXEAAAAAAAtaGRscgAAAAAAAAAAdmlkZQAAAAAAAAAAAAAAAFZpZGVvSGFuZGxlcgAAAAPAbWluZgAAABR2bWhkAAAAAQAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAADgHN0YmwAAADAc3RzZAAAAAAAAAABAAAAsGF2YzEAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAABAAEAAEgAAABIAAAAAAAAAAEVTGF2YzYxLjE5LjEwMSBsaWJ4MjY0AAAAAAAAAAAAAAAY//8AAAA2YXZjQwFkAAz/4QAZZ2QADKzZQQCGwEQAAAMABAAAAwBgPFCmWAEABmjr48siwP34+AAAAAAQcGFzcAAAAAEAAAABAAAAFGJ0cnQAAAAAAAANQAAAAAAAAAAYc3R0cwAAAAAAAAABAAAAMAAABAAAAAAUc3RzcwAAAAAAAAABAAAAAQAAAYhjdHRzAAAAAAAAAC8AAAABAAAIAAAAAAEAABQAAAAAAQAACAAAAAABAAAAAAAAAAEAAAQAAAAAAQAAFAAAAAABAAAIAAAAAAEAAAAAAAAAAQAABAAAAAABAAAUAAAAAAEAAAgAAAAAAQAAAAAAAAABAAAEAAAAAAEAABQAAAAAAQAACAAAAAABAAAAAAAAAAEAAAQAAAAAAQAAFAAAAAABAAAIAAAAAAEAAAAAAAAAAQAABAAAAAABAAAUAAAAAAEAAAgAAAAAAQAAAAAAAAABAAAEAAAAAAEAABQAAAAAAQAACAAAAAABAAAAAAAAAAEAAAQAAAAAAQAAFAAAAAABAAAIAAAAAAEAAAAAAAAAAQAABAAAAAABAAAUAAAAAAEAAAgAAAAAAQAAAAAAAAABAAAEAAAAAAEAABQAAAAAAQAACAAAAAABAAAAAAAAAAEAAAQAAAAAAQAAFAAAAAABAAAIAAAAAAEAAAAAAAAAAQAABAAAAAABAAAQAAAAAAIAAAQAAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAAwAAAAAQAAANRzdHN6AAAAAAAAAAAAAAAwAAADqwAAABEAAAAOAAAADQAAAA0AAAAXAAAAEAAAAA0AAAANAAAAFwAAABAAAAANAAAADQAAABcAAAAQAAAADQAAAA0AAAAXAAAAEAAAAA0AAAANAAAAFwAAABAAAAANAAAADQAAABcAAAAQAAAADQAAAA0AAAAXAAAAEAAAAA0AAAANAAAAFwAAABAAAAANAAAADQAAABcAAAAQAAAADQAAAA0AAAAWAAAAEAAAAA0AAAANAAAAFgAAABAAAAANAAAAFHN0Y28AAAAAAAAAAQAAADAAAABhdWR0YQAAAFltZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAACxpbHN0AAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2ZjYxLjcuMTAz")!
        let url = AndroidMediaStore.shared.outboxURL(name:"qa.mp4")
        try? clip.write(to:url)
        let movie = NXMedia(mediaId:"qa-round",kind:.videoNote,name:"qa.mp4",mime:"video/mp4",size:Int64(clip.count),width:256,height:256,duration:4,localPath:url.path)
        history.append(ChatMessage(id:"row-81",chatId:"qa-chat",seq:81,senderId:owner.id,text:"",createdAt:now,status:.sent,media:movie))
        me=owner
        chats=list
        decodedHistory["qa-chat"]=history
        decodedHistory["qa-group"]=[ChatMessage(id:"group-1",chatId:"qa-group",seq:1,senderId:owner.id,
            text:"Orbit заметка группы",createdAt:now.addingTimeInterval(-3600),status:.sent)]
        decodedHistory["qa-notes"]=[ChatMessage(id:"note-1",chatId:"qa-notes",seq:1,senderId:owner.id,
            text:"Orbit сохранено",createdAt:now.addingTimeInterval(-7200),status:.sent)]
        setPhase(.signedIn)
    }
}
