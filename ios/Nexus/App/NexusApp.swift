import SwiftUI
import UIKit

@main
struct NexusApp: App {
    @StateObject private var session = AppSession()
    @ObservedObject private var appearance = NXAppearance.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            #if targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["NEXUS_TEST_LOCAL_SWIPE"] == "1" {
                ChatsTab().environmentObject(session).environmentObject(appearance)
            } else {
                mainScreen
            }
            #else
            mainScreen
            #endif
        }
    }

    private var mainScreen: some View {
            NXScreenGate()
                .background(NXAppPrivacyCover(active: NXScreenLock.shared.enabled && scenePhase != .active))
                .environmentObject(session)
                .environmentObject(appearance)
                .tint(NXColor.accent)
                .overlay {
                    if !NXScreenLock.shared.locked && session.phase == .signedIn && scenePhase == .active { NXDailyNotice(store:session.daily) }
                }
                .task(id: !NXScreenLock.shared.locked && scenePhase == .active && session.phase == .signedIn ? session.userId : nil) {
                    if !NXScreenLock.shared.locked, scenePhase == .active, session.phase == .signedIn, let owner = session.userId {
                        await session.runDaily(owner)
                    }
                }
                .preferredColorScheme(preferredScheme)
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        Task { await session.sceneBecameActive() }
                    case .background:
                        NXScreenLock.shared.background()
                        // Эфемерные индикаторы не должны переживать уход в
                        // фон: к возврату они уже неактуальны, а сокет мог
                        // умереть незаметно.
                        session.drafts.flush()
                        session.applicationDidEnterBackground()
                    default:
                        break
                    }
                }
    }

    private var preferredScheme: ColorScheme? {
        switch NXSettings.appearance {
        case "dark": return .dark
        case "system": return nil
        default: return .light
        }
    }
}

/// Cover the whole application window, including presented sheets, before
/// the switcher takes its snapshot. Inactivity alone must not trigger a new
/// authentication challenge (Face ID and Control Center both cause it).
private struct NXAppPrivacyCover: UIViewRepresentable {
    let active: Bool

    final class Anchor: UIView {
        private let curtain = UIView()
        var active = false { didSet { update() } }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            update()
        }

        func update() {
            guard active, let window else {
                curtain.removeFromSuperview()
                return
            }
            curtain.backgroundColor = .systemBackground
            curtain.frame = window.bounds
            curtain.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            curtain.accessibilityViewIsModal = true
            if curtain.superview !== window { window.addSubview(curtain) }
            window.bringSubviewToFront(curtain)
        }
    }

    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) { view.active = active }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.active = false }
}

enum NXError: LocalizedError {
    case crypto
    case mls(String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .crypto:
            return "Не удалось зашифровать сообщение"
        case .mls(let detail):
            return "Шифрование недоступно: \(detail)"
        case .network(let detail):
            return "Нет связи с сервером: \(detail)"
        }
    }
}

/// Что показать поверх приложения: ключ после регистрации или повторно из
/// настроек. Отдельная модель нужна, чтобы `fullScreenCover(item:)` сам
/// управлял жизненным циклом экрана.
struct RecoveryPresentation: Identifiable {
    let id = UUID()
    let key: String
    let username: String
    var readOnly: Bool = false
}

@MainActor
final class AppSession: ObservableObject {
    enum Phase: Equatable {
        case launching
        /// Криптоядро не открылось. Приложение не должно притворяться
        /// рабочим: без MLS-состояния нельзя ни читать, ни отправлять.
        case blocked(String)
        case signedOut
        case signedIn
    }

    @Published private(set) var phase: Phase = .launching
    @Published private(set) var me: APIUser? {
        didSet { drafts.bind(me?.id); if oldValue?.id != me?.id { readingMemory.clear(); bindDaily(); StickerStore.bind(me?.id) } }
    }
    let daily = NXDaily()

    func runDaily(_ owner: String) async {
        await NXDownload.maintain(owner:owner) { self.receivedDownloads() }
        guard !Task.isCancelled else { return }
        await daily.run(owner:owner,canSend:{ [weak self] id in
            guard let self, self.phase == .signedIn, self.userId == owner,
                  let target = self.chatModels[id] else { return false }
            return !target.isOfficial && !self.isDraftChat(id)
        },send:{ [weak self] entry in
            guard let self, self.userId == owner, let target = self.chatModels[entry.chat ?? ""] else { return }
            await self.send(entry.text, to:target, replyTo:entry.reply, reusingId:entry.id, scheduled:entry)
        })
    }

    private func bindDaily() {
        let id = userId
        daily.bind(owner:id,raw:drafts.text(for:NXDaily.key)) { [weak self] raw in
            guard let self, let id, self.userId == id else { return false }
            let old = self.drafts.text(for:NXDaily.key)
            self.drafts.save(raw,for:NXDaily.key)
            if self.drafts.flush() { return true }
            self.drafts.save(old,for:NXDaily.key)
            return false
        }
        if let id {
            daily.adapter = NXSyncAdapter(owner:id,api:api,key:{ [weak self] in self?.savedHistory },
                read:{ [weak self] in self?.drafts.snapshot() ?? [:] },
                commit:{ [weak self] raw,items in
                    guard let self, self.userId == id else { return false }
                    return self.drafts.replaceWorkspace(raw,drafts:items)
                })
        }
    }

    let readingMemory = NXReadingMemory()
    var drafts: Drafts { cache.drafts }
    @Published private(set) var chats: [ChatItem] = []
    var inbox: [ChatItem] {
        let visible = chats.filter { chatModels[$0.id]?.isInboxChat ?? !$0.official }
        return NXInbox.ordered(visible, pinned: { $0.pinned }, saved: { chatModels[$0.id]?.isSaved == true })
    }
    @Published private(set) var chatModels: [String: APIChat] = [:]
    private(set) var searchRevision = 0
    @Published private(set) var messages: [String: [ChatMessage]] = [:] {
        didSet { searchRevision &+= 1 }
    }
    func localSearchChats() -> [NXSearchChat<ChatMessage>] {
        inbox.compactMap { item in
            guard let model = chatModels[item.id] else { return nil }
            return NXSearchChat(id: item.id, title: item.title, saved: model.isSaved,
                                rows: model.isOfficial ? [] : (messages[item.id] ?? cache.cachedMessages(for: item.id)))
        }
    }
    @Published private(set) var isLoadingChats = false
    @Published private(set) var isWorking = false
    @Published var error: String?
    /// Сеть недоступна, но сессия и кэш живы. Это состояние показывается
    /// тонкой плашкой, а не модальной ошибкой при каждом запуске.
    @Published var isOffline = false
    @Published var recoveryPresentation: RecoveryPresentation?
    /// Что сервер знает про escrow. nil — ещё не спрашивали или нет сети.
    @Published private(set) var recoveryEscrow: APIClient.RecoveryStatus?
    /// Начатая и не подтверждённая регистрация. Живёт в Keychain, чтобы
    /// закрытие приложения не отменяло уже отправленный код.
    @Published private(set) var pendingRegistration: PendingRegistration?
    /// Email владельца аккаунта. Другим людям он не показывается.
    @Published private(set) var emailStatus: APIEmailStatus?
    /// Уровень доверия и лимиты. Читается при входе и на экране ограничений.
    @Published private(set) var restrictions: APIRestrictions?
    @Published private(set) var clientConfig: APIClientConfig?

    /// Присутствие собеседников, подтверждённое сервером (REST или WebSocket).
    /// Ключ — user_id. Эфемерные данные: в кэш не пишутся, после перезапуска
    /// исчезают, и до первого подтверждения индикатора «в сети» нет.
    @Published private(set) var presence: [String: NXPresence] = [:]
    /// Кто печатает в чате. Ключ — chat_id; запись снимается по expires_at.
    @Published private(set) var typing: [String: NXTyping] = [:]
    /// Задачи, гасящие индикаторы по сроку: иначе экран не узнал бы, что
    /// «печатает…» истекло, потому что новых событий может не быть.
    private var typingExpiry: [String: Task<Void, Never>] = [:]
    private var presenceExpiry: [String: Task<Void, Never>] = [:]
    /// Какие профили уже запрошены, чтобы повторный вход в чат не долбил
    /// сервер, пока ответ ещё в пути.
    private var presenceFetches: Set<String> = []
    /// Последние открытые диалоги. После переподключения эфемерного сокета их
    /// присутствие перечитывается: сервер присылает только переходы, а не
    /// текущее состояние.
    private var presenceWatchlist: [String] = []
    /// Жив ли сейчас эфемерный сокет присутствия. Пока он не подключён,
    /// REST-ответ «онлайн» считается свежим ограниченное время.
    private var presenceSocketConnected = false

    /// Настройки приватности присутствия с сервера. nil — ещё не загружены
    /// или нет сети; прятать статус только на этом устройстве нельзя, поэтому
    /// экран показывает только то, что реально сохранено на сервере.
    @Published private(set) var presencePrivacy: APIPresencePrivacy?

    /// Исходящее эфемерное состояние: «печатает…», «записывает голосовое…»,
    /// «отправляет фото…». Принадлежит открытому диалогу, но живёт в сессии:
    /// сокет один на приложение, а закрытие экрана и уход в фон обязаны
    /// погасить намерение, иначе следующий чат унаследует чужой индикатор.
    private struct OutgoingTyping {
        var chatID: String
        var kind: String
        var lastActivity: Date
    }
    private var outgoingTyping: OutgoingTyping?
    /// Задача, гасящая текстовый набор после паузы или продлевающая
    /// голос/фото, пока длится запись/загрузка.
    private var outgoingTypingTask: Task<Void, Never>?
    private var lastTypingFrameAt: Date = .distantPast
    /// Ограничение частоты кадров: сервер считает их в скользящем окне, а
    /// индикатор живёт секунды — чаще двух секунд отправлять нечего.
    private let typingFrameInterval: TimeInterval = 2
    /// После четырёх секунд без ввода набор текста прекращается, и уходит
    /// явная остановка (`kind: "none"`) — ждать серверного expires_at не нужно.
    private let typingIdleWindow: TimeInterval = 4
    /// Пока идёт запись голосового или загрузка фото, состояние известно
    /// точно, поэтому продлеваем его раз в четыре секунды без паузы.
    private let typingRenewInterval: TimeInterval = 4
    /// Сколько независимых источников объявляют «отправляю фото»: пикер и
    /// загрузка пакета могут пересекаться, а остановка должна уйти только
    /// когда закончился последний.
    private var photoActivityDepth = 0

    let api: APIClient
    private(set) var crypto: CryptoBridge?
    private(set) var identity: DeviceIdentity?

    private let cache: ChatCache
    /// `last_read_seq`, подтверждённые сервером в ЭТОЙ сессии
    /// (chat_id → seq). Персистентный локальный счётчик сюда не входит: если
    /// он окажется впереди сервера, он заблокировал бы синхронизацию.
    private var serverReadSeq: [String: Int64] = [:]
    /// Неразобранные MLS-application по чатам (message_id → chat_seq).
    /// Самый старый из них — барьер read receipt: шаг за нерасшифрованное
    /// сообщение сервер счёл бы прочитанным навсегда.
    private var unresolvedMLS: [String: [String: Int64]] = [:]
    /// Уже обработанные MLS-элементы (message_id): расшифрованные сообщения,
    /// отфильтрованные NXEK, применённые commit'ы, надгробия и неисправимо
    /// битые конверты. Набор переживает перезапуск (ChatCache): MLS-ключ
    /// одноразовый, и после рестарта повторный `crypto.process` по уже
    /// обработанному элементу вернул бы ошибку — это дало бы ложный «не
    /// разобрано», вечный барьер read receipt и непроходящий unread после NXEK.
    private var handledEnvelopeIDs: Set<String> = []
    /// Наибольший chat_seq полностью обработанного MLS-элемента по чату
    /// (включая NXEK/commit/надгробие/битый plaintext, но НЕ crypto-провал).
    /// Read receipt двигается по нему: сервер считает NXEK (mls_application
    /// от собеседника) непрочитанным, поэтому рубеж по одним показанным
    /// сообщениям навсегда оставлял бы счётчик «1» после звонка.
    private var processedMaxSeq: [String: Int64] = [:]
    /// Локальные черновики личных диалогов: draftID → собеседник. Серверного
    /// чата, строки в списке и MLS-группы до первого реального действия нет.
    private var draftPeers: [String: APIUser] = [:]
    /// draftID → id канонического серверного чата после первого действия.
    private var draftCanonical: [String: String] = [:]
    /// Single-flight материализации черновика на собеседника: быстрые двойные
    /// нажатия ждут один и тот же запрос и получают один канонический чат.
    private var draftCreates: [String: Task<APIChat?, Never>] = [:]
    /// Наибольший chat_seq применённого MLS-commit по чату. Повторная
    /// доставка того же commit (реплей outbox/повторная страница истории) —
    /// идемпотентный успех: гонять commit через MLS заново нельзя (эпоха уже
    /// сдвинута), но ACK-нуть событие можно.
    private var appliedCommitSeq: [String: Int64] = [:]
    private var realtime: RealtimeClient?
    /// Эфемерный канал присутствия: presence/typing, без seq и без ACK.
    private var presenceSocket: PresenceClient?
    /// Uploads run as tasks so the composer stays usable and the bubble can
    /// show progress. The key is the client message id, which is also the id of
    /// the pending bubble.
    private var uploadTasks: [String: Task<Void, Never>] = [:]
    /// Вход, начатый после подтверждения кода. Экран ключа ждёт его перед
    /// закрытием, иначе при медленной сети человек возвращается на OTP.
    private var entryTask: Task<Void, Error>?

    /// MLSChat для служебных MLS-конвертов звонка (NXEK). Переписка на этом
    /// экране исторически шифруется inline, но конверт ключа звонка обязан
    /// идти тем же MLS-путём, что и текст. Экземпляр принадлежит app-слою:
    /// общий сервис звонка (iOS+Android) MLS-состоянием не владеет и получает
    /// только замыкание отправки (`callKeySender`). Привязка к api+crypto+user
    /// проверяется при выдаче, поэтому после recovery/смены device id конверт
    /// не уйдёт старым MLS-состоянием.
    private var callKeyMLSChat: MLSChat?
    private var callKeyMLSChatUserID: String?
    private var callKeyMLSChatCrypto: CryptoBridge?

    var userId: String? { me?.id }
    var myName: String { me?.displayName ?? "Вы" }

    /// Keychain keeps the account/device identity across an app reinstall, but
    /// the MLS state file lives in the app container and is deleted with the
    /// app. In that case the server still holds the old public one-time
    /// KeyPackages, while this device no longer has their private halves.
    /// Persist the repair flag so it survives login and failed uploads.
    private static let keyPackagePoolResetKey = "nexus.mls.keyPackagePoolNeedsReset"
    private var keyPackagePoolNeedsReset: Bool {
        get { UserDefaults.standard.bool(forKey: Self.keyPackagePoolResetKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.keyPackagePoolResetKey) }
    }
    private var keyPackageResetInFlight = false

    private func noteFreshCryptoState(_ bridge: CryptoBridge) {
        if bridge.didCreateFreshState {
            keyPackagePoolNeedsReset = true
        }
    }

    init() {
        let config = AppConfig.current
        self.api = APIClient(baseURL: config.baseURL)
        self.cache = ChatCache.shared
        self.handledEnvelopeIDs = ChatCache.shared.cachedHandledIDs()
        self.pendingRegistration = PendingRegistrationStore.load()
        AppearanceSync.shared.attach(self.api)

        do {
            let identity = try DeviceIdentity.loadOrCreate()
            self.identity = identity
            let bridge = try CryptoBridge(deviceId: identity.deviceId, keys: KeychainSecretStore())
            self.crypto = bridge
            if bridge.didCreateFreshState { self.keyPackagePoolNeedsReset = true }
        } catch {
            // Идентичность не восстановилась. Показываем причину и не даём
            // приложению работать вполсилы: молчаливая замена ключей означала
            // бы потерю всех групп на этом устройстве.
            self.identity = nil
            self.crypto = nil
            self.phase = .blocked(error.localizedDescription)
        }
        MediaStore.shared.attach(self.api)
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["NEXUS_TEST_LOCAL_SWIPE"] == "1" {
            let chat = APIChat(id: "local-swipe-qa", type: "direct", title: "Тест свайпа", peer: nil,
                               unreadCount: 0, lastSeq: 80, lastMessage: nil, createdAt: nil, official: false)
            applyChats([chat])
            let now = Date()
            messages[chat.id] = (1...80).map { i in
                ChatMessage(id: "row-\(i)", chatId: chat.id, seq: Int64(i), senderId: "test",
                            text: "Сообщение \(i)", createdAt: now.addingTimeInterval(Double(i-80)), status: .sent)
            }
        }
        #endif
    }

    // MARK: - Запуск

    func bootstrap() async {
        if case .blocked = phase { return }
        cleanOutbox()

        await api.setRefreshHandler { [weak self] pair in
            Task { @MainActor in self?.persist(pair) }
        }
        await api.setSessionExpiredHandler { [weak self] in
            Task { @MainActor in await self?.handleSessionExpired() }
        }

        guard let refreshData = KeychainStore.load("refresh"),
              let refresh = String(data: refreshData, encoding: .utf8) else {
            restoreCachedShell()
            phase = .signedOut
            return
        }

        do {
            let pair = try await refreshWithRetry(refresh)
            isOffline = false
            await apply(pair)
            await loadProfile()
            await refreshChats()
            phase = .signedIn
            NexusDiagnostics.record(.sessionRestored, fields: [
                .userID: me?.id ?? "",
                .transport: "bootstrap",
            ])
            AppearanceSync.shared.isSignedIn = true
            startRealtime()
            // Звонки подключаются к уже готовой сессии: до этого кнопки
            // звонка честно отвечают, что сессия не готова. E2EE-провайдер —
            // полноценный MLS (epoch/envelope/retire), не легаси-замыкание.
            attachCalls(me: me)
            Task { await AppearanceSync.shared.pull() }
        } catch is SessionExpiredError {
            // Сервер отказал: токен отозван или истёк. Это единственный случай,
            // когда его нужно удалить.
            try? KeychainStore.delete("refresh")
            restoreCachedShell()
            phase = .signedOut
        } catch {
            // Сеть недоступна. Токен остаётся: он ещё может быть валиден.
            // При наличии кэша не показываем модальную ошибку: приложение
            // открывается в сохранённой переписке и повторяет refresh само.
            restoreCachedShell()
            isOffline = true
            NexusDiagnostics.record(.sessionOffline, result: "offline_cache",
                                    fields: [.reason: "refresh_unreachable"])
            if let profile = CachedProfile.load() {
                me = profile
                applyChats(cache.cachedChats())
                phase = .signedIn
                NexusDiagnostics.record(.sessionRestored, result: "offline",
                                        fields: [.userID: profile.id,
                                                 .transport: "cache"])
                attachCalls(me: profile)
            } else {
                phase = .signedOut
            }
        }
    }

    // MARK: - Подключение звонков (E2EE-проводка)

    /// Подключает звонки к готовой сессии. Оба пути bootstrap (онлайн и
    /// офлайн-кэш) обязаны передать один и тот же E2EE-контракт:
    ///
    ///   * `NXCallKeyProviderAdapter` — полный MLS-провайдер общего ядра
    ///     (epoch, NXEK-envelope, retire). Легаси-замыкание `(APICall) -> Data?`
    ///     больше не используется: у него нет эпохи, peer-confirmed handshake
    ///     с ним невозможен и звонок завершится fail-closed;
    ///   * `callKeySender` — отправка NXEK-конверта MLS-сообщением чата.
    ///     В байтах конверта лежит key material: sender их не логирует и не
    ///     кладёт в состояние/кэш, а сразу отдаёт MLSChat.
    ///
    /// Статические хуки (`MLSChat.callKeyEnvelopeHandler` /
    /// `mlsEpochChangedHandler`) регистрирует сам NXCallService в attach();
    /// app их не трогает, чтобы Android и iOS шли одним путём.
    ///
    /// Вызывать можно повторно: attach() декларативно заменяет транспорт,
    /// провайдера и sender, идемпотентен по побочным эффектам и не сбрасывает
    /// уже активный звонок. Поэтому сценарии восстановления сессии и возврата
    /// из фона тоже зовут этот метод.
    private func attachCalls(me: APIUser?) {
        // Личность звонящего настраивается ДО attach: сервис может отчитать
        // входящий в CallKit синхронно уже внутри attach (отложенный accept
        // после VoIP-push), и к этому моменту gate обязан знать, кто «я».
        NXCallIdentityGate.shared.configure(api: api,
                                            me: me,
                                            service: NXCallService.shared)
        var keyProvider: (any NXCallE2EEKeyProviding)?
        if let crypto {
            keyProvider = NXCallKeyProviderAdapter(crypto)
        }
        NXCallService.shared.attach(
            api: api,
            me: me,
            keyProvider: keyProvider,
            callKeySender: { [weak self] envelope, chatId in
                guard let self else {
                    throw NXError.mls("Отправка ключа звонка: сессия недоступна")
                }
                try await self.sendCallKeyEnvelope(envelope, chatId: chatId)
            })
    }

    /// Резолвит APIChat по chatId для MLSChat. Общий сервис звонка передаёт
    /// только groupId/chatId: в терминальных переходах и VoIP-push APIChat
    /// может не быть, а MLS-группа адресуется именно chatId. Порядок: живое
    /// состояние → кэш → сеть; выдумывать чат нельзя — без MLS-группы конверт
    /// не отправить, и звонок обязан завершиться fail-closed.
    private func resolveChat(chatId: String) async -> APIChat? {
        if let chat = chatModels[chatId] { return chat }
        if let cached = cache.cachedChats().first(where: { $0.id == chatId }) {
            return cached
        }
        return (try? await api.chats())?.first(where: { $0.id == chatId })
    }

    /// Отправляет NXEK-конверт в MLS-группу чата. Ошибка означает, что
    /// handshake не состоится: сервис завершает звонок fail-closed, а не
    /// продолжает без подтверждённого E2EE.
    private func sendCallKeyEnvelope(_ envelope: Data, chatId: String) async throws {
        guard let chat = await resolveChat(chatId: chatId) else {
            throw NXError.mls("E2EE-конверт ключа: чат \(chatId) не найден")
        }
        guard let mlsChat = sharedCallKeyMLSChat() else {
            throw NXError.mls("E2EE-конверт ключа: MLS-слой сессии не готов")
        }
        // Байты конверта — key material: не логируем и не сохраняем.
        let result = try await mlsChat.sendCallKeyEnvelope(envelope, to: chat)
        // Свой исходящий NXEK на этом устройстве повторно не расшифруется:
        // MLS-ключ израсходован при шифровании. Запоминаем id, чтобы merge()
        // не гонял его через MLS и не записывал в «неразобранные» (иначе
        // барьер read receipt встал бы на собственном служебном конверте).
        // Свой исходящий NXEK не должен после перезапуска снова идти в MLS
        // (ключ израсходован) и превращаться в барьер read receipt.
        noteHandledEnvelope(result.messageId)
        persistHandledEnvelopes()
    }

    /// Один MLSChat на текущую связку api+crypto+userId. Именно app владеет
    /// экземпляром: общий сервис звонка MLS-состоянием не владеет и на
    /// Android тоже не может — там экземпляр создаёт Android-слой. Смена
    /// идентичности устройства (recovery/rotate) даёт новый CryptoBridge, и
    /// экземпляр пересоздаётся, чтобы конверт не ушёл старым MLS-состоянием.
    private func sharedCallKeyMLSChat() -> MLSChat? {
        guard let crypto, let userId else { return nil }
        if let callKeyMLSChat,
           callKeyMLSChatUserID == userId,
           callKeyMLSChatCrypto === crypto {
            return callKeyMLSChat
        }
        let created = MLSChat(api: api, crypto: crypto, userId: userId)
        callKeyMLSChat = created
        callKeyMLSChatUserID = userId
        callKeyMLSChatCrypto = crypto
        return created
    }

    /// Единственная точка уведомления слоя звонка о смене MLS-эпохи чата:
    /// активный звонок обязан ротировать NXEK-ключ, иначе он продолжил бы со
    /// старым ключом (в сервисе это fail-closed). `previous == nil` — группы
    /// не было (welcome), `current == nil` — группы/эпохи больше нет.
    /// `mlsEpochChangedHandler` регистрирует NXCallService.attach; app только
    /// сообщает факт смены эпохи и никогда не трогает key material.
    private func notifyMLSEpochChanged(chatId: String, previous: UInt64?) {
        let current = crypto?.epoch(groupId: chatId)
        guard previous != current else { return }
        MLSChat.notifyEpochChanged(chatId: chatId, previous: previous, current: current)
    }

    /// Первый refresh после запуска часто попадает в момент, когда сеть ещё
    /// не поднялась. Три попытки с короткой паузой убирают ложное «нет связи».
    private func refreshWithRetry(_ token: String) async throws -> TokenPair {
        var lastError: Error = NXError.network("таймаут")
        for attempt in 0..<3 {
            do {
                return try await api.refresh(refreshToken: token)
            } catch is SessionExpiredError {
                throw SessionExpiredError()
            } catch {
                lastError = error
                let delay = UInt64(300_000_000) * UInt64(attempt + 1)
                try? await Task.sleep(nanoseconds: delay)
            }
        }
        throw lastError
    }

    private func restoreCachedShell() {
        me = CachedProfile.load()
        applyChats(cache.cachedChats())
    }

    /// Файлы, на которые больше не ссылается ни одно сообщение, удаляются при
    /// запуске: иначе отменённая или упавшая отправка оставляла бы копии на
    /// диске навсегда.
    private func cleanOutbox() {
        var keep = Set<String>()
        for message in cache.allMessages() {
            if let path = message.media?.localPath { keep.insert(path) }
            if let path = message.media?.cipherPath { keep.insert(path) }
        }
        MediaOutbox.clean(keeping: keep)
    }

    private func apply(_ pair: TokenPair) async {
        await api.setCredentials(accessToken: pair.accessToken, deviceId: identity?.deviceId ?? "")
        await api.setRefreshToken(pair.refreshToken)
        persist(pair)
    }

    private func persist(_ pair: TokenPair) {
        // Сбой записи refresh-токена не должен проходить незамеченным: иначе
        // следующий запуск молча выкинет пользователя на экран входа.
        do {
            try KeychainStore.save(Data(pair.refreshToken.utf8), for: "refresh")
        } catch {
            NexusLog.error("refresh token not persisted: \(error.localizedDescription)")
        }
    }

    private func loadProfile() async {
        if let user = try? await api.me() {
            me = user
            CachedProfile.save(user)
        }
        await openSystemChat()
        await refreshRestrictions()
        await replenishKeyPackages()
    }

    /// Официальный канал есть у каждого аккаунта, включая созданные до его
    /// появления: сервер создаёт чат по первому запросу. Сбой здесь не должен
    /// мешать входу — канал всё равно появится вместе с первым уведомлением,
    /// потому что доставка события создаёт его сама.
    private func openSystemChat() async {
        do {
            let system = try await api.systemChat()
            if chatModels[system.chatId] == nil { await refreshChats() }
        } catch {
            NexusLog.error("system chat: \(error.localizedDescription)")
        }
    }

    /// Возврат из фона — лучший момент добрать KeyPackage: приложение уже
    /// авторизовано, сеть поднялась, а собеседник мог израсходовать запас.
    func sceneBecameActive() async {
        guard phase == .signedIn else { return }
        // Приложение могло подняться из offline-кэша или VoIP-push раньше
        // восстановления сессии: если какой-то путь не подключил звонки,
        // догоняем здесь. attach() идемпотентен и не сбрасывает активный звонок.
        if !NXCallService.shared.isAttached {
            attachCalls(me: me)
        }
        // Эфемерный сокет присутствия мог умереть во сне: receive() не узнает
        // об этом, пока сеть не вернёт ошибку. Переподключаемся сразу.
        presenceSocket?.reconnectNow()
        await replenishKeyPackages()
    }

    /// Публикуем пул KeyPackage, а не одну штуку: сервер выдаёт их по одному
    /// и помечает использованный. Когда запас заканчивался, следующий диалог
    /// падал с «устройство собеседника не готово», хотя приложение работало.
    private func replenishKeyPackages() async {
        guard let crypto else { return }
        if keyPackagePoolNeedsReset {
            // Reinstall/wipe: the server still has one-time packages whose
            // private halves were in the deleted MLS store. Publishing the
            // normal top-up is not enough because those stale rows may still
            // fill the pool. Upload the server maximum (10): the server keeps
            // the newest 10, so this replaces the whole pool with packages
            // whose private keys exist in the new local state.
            guard !keyPackageResetInFlight else { return }
            keyPackageResetInFlight = true
            defer { keyPackageResetInFlight = false }
            for _ in 0..<10 {
                guard let keyPackage = crypto.keyPackage() else {
                    NexusLog.error("key_package: \(CryptoBridge.lastError())")
                    return
                }
                do {
                    try await api.uploadKeyPackage(keyPackage)
                } catch {
                    NexusLog.error("keypackage upload: \(error.localizedDescription)")
                    return
                }
            }
            keyPackagePoolNeedsReset = false
            return
        }
        let available = (try? await api.keyPackageStatus()) ?? 0
        let target = 5
        guard available < target else { return }
        for _ in available..<target {
            guard let keyPackage = crypto.keyPackage() else {
                NexusLog.error("key_package: \(CryptoBridge.lastError())")
                return
            }
            do {
                try await api.uploadKeyPackage(keyPackage)
            } catch {
                NexusLog.error("keypackage upload: \(error.localizedDescription)")
                return
            }
        }
    }

    // MARK: - Вход

    /// Первый шаг регистрации. Аккаунт ещё не создан: сервер отправил код и
    /// ждёт подтверждения. Ключ восстановления уже родился здесь и лежит в
    /// Keychain вместе с intent id — иначе закрытое приложение потеряло бы
    /// ключ, который сервер уже запечатал.
    func startRegistration(email: String, username: String) async {
        error = nil
        isWorking = true
        defer { isWorking = false }
        guard let identity else {
            error = "Устройство не инициализировано"
            return
        }
        do {
            if clientConfig == nil {
                clientConfig = try? await api.clientConfig()
            }
            if let config = clientConfig, !config.email.configured {
                error = "Отправка писем на сервере не настроена. Регистрация временно недоступна."
                return
            }
            let key = try RecoveryKey.generate(using: KeychainSecretStore())
            let secret = RecoveryCrypto.authSecret(for: key, username: username)
            let escrow = try RecoveryCrypto.seal(seed: identity.accountKey.rawRepresentation,
                                                 username: username, key: key)
            let attestation = await DeviceAttestation.obtain(
                api: api, enabled: clientConfig?.attestation.ios ?? false)
            let start = try await api.startRegistration(
                email: email,
                username: username,
                displayName: username,
                accountKey: identity.publicKeyBase64,
                recovery: RecoveryRegistration(scheme: RecoveryCrypto.scheme,
                                               authSecret: secret.base64EncodedString(),
                                               escrow: escrow),
                device: RegistrationDevice(deviceId: identity.deviceId,
                                           platform: "ios",
                                           name: UIDevice.current.name,
                                           appVersion: Bundle.main
                                               .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"),
                attestation: attestation,
                captchaToken: nil)
            let pending = PendingRegistration(
                intentId: start.intentId,
                email: email,
                emailMasked: start.emailMasked,
                username: username,
                recoveryKey: key.text,
                expiresAt: Date().addingTimeInterval(Double(start.expiresIn)),
                resendAvailableAt: Date().addingTimeInterval(Double(start.resendAfter)))
            try PendingRegistrationStore.save(pending)
            pendingRegistration = pending
            Haptics.success()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// What the verification screen needs to know, so it can show the right
    /// message instead of a generic banner. The account is created on the
    /// server before login, so a network failure after that point is not a
    /// wrong code — it is an account that already exists.
    enum VerifyOutcome: Equatable {
        case verified
        case invalidCode
        case expired
        case locked
        case network
        case failed(String)
    }

    /// Подтверждает код и только затем входит.
    func verifyRegistration(code: String) async -> VerifyOutcome {
        guard let pending = pendingRegistration else {
            return .failed("Регистрация не найдена. Начните заново.")
        }
        guard let key = RecoveryKey.parse(pending.recoveryKey) else {
            return .failed(RecoveryKeyError.malformedKey.errorDescription ?? "Ключ повреждён")
        }
        isWorking = true
        defer { isWorking = false }
        var accountCreated = false
        do {
            let result = try await api.verifyRegistration(intentId: pending.intentId, code: code)
            accountCreated = true
            DeviceIdentity.markBound()
            RecoveryKeyStore.save(pending.recoveryKey, username: result.username)
            NXSettings.recoveryConfirmed = false
            recoveryPresentation = RecoveryPresentation(key: pending.recoveryKey,
                                                        username: result.username)
            clearPendingRegistration()
            let secret = RecoveryCrypto.authSecret(for: key, username: result.username)
            // Ключ уже на экране: вход идёт под ним, а «Продолжить» ждёт
            // именно этот task. Иначе неудачный вход возвращал на OTP.
            let entry = Task { try await login(username: result.username, credential: .secret(secret)) }
            entryTask = entry
            try await entry.value
            return .verified
        } catch let apiError as APIError {
            switch apiError.code {
            case "invalid_code":
                return .invalidCode
            case "code_expired", "already_used", "invalid_intent":
                clearPendingRegistration()
                return .expired
            case "too_many_attempts":
                return .locked
            case "email_taken":
                clearPendingRegistration()
                return .failed("У этого адреса уже есть аккаунт. Войдите в него.")
            case "username_taken":
                clearPendingRegistration()
                return .failed("Этот username только что заняли. Выберите другой.")
            default:
                return .failed(apiError.errorDescription ?? "Не удалось подтвердить код")
            }
        } catch {
            if error is URLError {
                return accountCreated
                    ? .failed("Аккаунт создан, но войти не удалось: нет связи. Войдите по ключу восстановления.")
                    : .network
            }
            return .failed(error.localizedDescription)
        }
    }

    /// Ждёт вход, начатый после подтверждения кода. Экран ключа вызывает это
    /// перед закрытием: если сеть ещё отвечает, человек остаётся на экране
    /// ключа, а не возвращается на ввод OTP. nil — вход прошёл.
    func awaitEntry() async -> String? {
        guard let entryTask else {
            return phase == .signedIn ? nil : "Вход ещё не завершён. Попробуйте войти по ключу."
        }
        do {
            try await entryTask.value
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Отправляет код повторно. Возвращает текст ошибки или nil: экран
    /// показывает причину на месте, не поднимая общий алерт.
    func resendRegistrationCode() async -> String? {
        guard var pending = pendingRegistration else { return "Регистрация не найдена. Начните заново." }
        isWorking = true
        defer { isWorking = false }
        do {
            let response = try await api.resendRegistration(intentId: pending.intentId)
            pending.resendAvailableAt = Date().addingTimeInterval(Double(response.resendAfter))
            pending.expiresAt = Date().addingTimeInterval(Double(response.expiresIn))
            try PendingRegistrationStore.save(pending)
            pendingRegistration = pending
            return nil
        } catch let apiError as APIError {
            return apiError.errorDescription ?? "Не удалось отправить код"
        } catch {
            return error is URLError
                ? "Нет связи с сервером. Проверьте интернет и попробуйте снова."
                : error.localizedDescription
        }
    }

    func cancelRegistration() {
        clearPendingRegistration()
        error = nil
    }

    private func clearPendingRegistration() {
        PendingRegistrationStore.delete()
        pendingRegistration = nil
    }

    // MARK: - Email аккаунта

    /// Перечитать только профиль. Нужен экрану профиля: галочку могли выдать
    /// или отозвать, пока приложение было открыто, и знак должен появиться без
    /// перезапуска. Полный `loadProfile` здесь избыточен: он трогает системный
    /// чат и ключевые пакеты.
    func refreshMe() async {
        if let user = try? await api.me() {
            me = user
            CachedProfile.save(user)
        }
    }

    func refreshEmailStatus() async {
        emailStatus = try? await api.emailStatus()
    }

    var emailSummary: String {
        guard let status = emailStatus else { return "Проверить" }
        if status.email.isEmpty { return "Не привязан" }
        return status.verified ? status.email : "\(status.email) · не подтверждён"
    }

    func startEmailChange(email: String) async -> APIEmailChangeStart? {
        error = nil
        isWorking = true
        defer { isWorking = false }
        do {
            return try await api.startEmailChange(email: email)
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    func confirmEmailChange(changeId: String, code: String) async -> Bool {
        error = nil
        isWorking = true
        defer { isWorking = false }
        do {
            emailStatus = try await api.confirmEmailChange(changeId: changeId, code: code)
            Haptics.success()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func resendEmailChange(changeId: String) async -> APIEmailChangeStart? {
        error = nil
        do {
            return try await api.resendEmailChange(changeId: changeId)
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    // MARK: - Ограничения и жалобы

    func refreshRestrictions() async {
        restrictions = try? await api.restrictions()
    }

    var restrictionsSummary: String {
        guard let restrictions else { return "Проверить" }
        switch restrictions.level {
        case "blocked": return "Аккаунт заблокирован"
        case "restricted": return "Временные ограничения"
        case "new": return "Стартовые лимиты"
        default: return "Без ограничений"
        }
    }

    func submitAppeal(text: String) async -> Bool {
        error = nil
        isWorking = true
        defer { isWorking = false }
        do {
            _ = try await api.createAppeal(text: text)
            await refreshRestrictions()
            Haptics.success()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Жалоба не должна ломать чтение чата: ошибка показывается баннером, а
    /// сообщение остаётся на месте.
    func report(messageId: String, category: String) async -> Bool {
        error = nil
        do {
            try await api.report(messageId: messageId, category: category)
            Haptics.success()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func signIn(username: String, recoveryKey input: String) async {
        error = nil
        isWorking = true
        defer { isWorking = false }
        guard let key = RecoveryKey.parse(input) else {
            error = RecoveryKeyError.malformedKey.errorDescription
            return
        }
        do {
            try await recover(username: username, key: key)
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Восстановление на устройстве, где ключа аккаунта нет: берём escrow,
    /// расшифровываем его ключом восстановления, ставим ключ себе и только
    /// потом подписываем сертификат устройства. До этой ветки recovery key
    /// умел только «подтвердить личность» — вернуть аккаунт он не мог.
    private func recover(username: String, key: RecoveryKey) async throws {
        guard let current = identity else { throw NXError.mls("нет ключа устройства") }
        let secret = RecoveryCrypto.authSecret(for: key, username: username)

        let ticket: String
        let seed: Data
        do {
            let fetched = try await api.fetchEscrow(username: username, authSecret: secret)
            seed = try RecoveryCrypto.open(fetched.escrow, username: username, key: key)
            ticket = fetched.ticket
        } catch let apiError as APIError where apiError.code == "invalid_credentials" {
            // Аккаунт создан до escrow: его ключ придумал сервер, блоба нет.
            // Такой аккаунт открывается сырым ключом — и сразу перевыпускает
            // ключ, чтобы следующий раз проходил по нормальному пути.
            try await login(username: username, credential: .legacyKey(key.text))
            RecoveryKeyStore.save(key.text, username: username)
            await rotateRecoveryKey(current: key)
            return
        }

        // Ключ доказан: блоб открылся именно им и именно для этого username
        // (AAD). Сохраняем до входа, чтобы сетевой сбой не заставил вводить
        // 32 символа заново.
        RecoveryKeyStore.save(key.text, username: username)
        let recovered = try DeviceIdentity.installRecoveredKey(seed: seed)
        if recovered.deviceId != current.deviceId {
            // Личность другая, значит и локальное MLS-состояние принадлежит
            // прежнему аккаунту. Открыть его новым ключом нельзя — стираем,
            // иначе приложение будет падать на каждом запуске.
            crypto = nil
            CryptoBridge.discardState(deviceId: current.deviceId, keys: KeychainSecretStore())
            let recoveredBridge = try CryptoBridge(deviceId: recovered.deviceId, keys: KeychainSecretStore())
            crypto = recoveredBridge
            noteFreshCryptoState(recoveredBridge)
            stopMediaTransfers()
            cache.clear()
            messages = [:]
            chats = []
            chatModels = [:]
            draftPeers = [:]
            draftCanonical = [:]
            draftCreates = [:]
            handledEnvelopeIDs = []
            processedMaxSeq = [:]
        }
        identity = recovered

        try await login(username: username, credential: .ticket(ticket))
        NXSettings.recoveryConfirmed = true
    }

    private func login(username: String, credential: APIClient.RecoveryCredential) async throws {
        do {
            try await loginOnce(username: username, credential: credential)
        } catch let apiError as APIError where apiError.code == "device_error"
            && (apiError.detail ?? "").contains("belongs to another account") {
            // Эта установка уже была привязана к другому аккаунту. Device id
            // на сервере принадлежит ровно одному аккаунту, поэтому берём
            // новый и повторяем один раз. Ключ аккаунта не меняется.
            let fresh = try DeviceIdentity.rotateDeviceId()
            try adopt(fresh)
            try await loginOnce(username: username, credential: credential)
        }
    }

    private func loginOnce(username: String, credential: APIClient.RecoveryCredential) async throws {
        guard let identity else { throw NXError.mls("нет ключа устройства") }
        let user = try await api.lookup(username: username)
        let issued = ISO8601DateFormatter().string(from: Date())
        let message = DeviceIdentity.certificateMessage(userId: user.id,
                                                        deviceId: identity.deviceId,
                                                        publicKey: identity.publicKeyBase64,
                                                        issuedAt: issued)
        let payload = DevicePayload(deviceId: identity.deviceId,
                                    publicKey: identity.publicKeyBase64,
                                    certificate: try identity.sign(message),
                                    issuedAt: issued,
                                    platform: "ios",
                                    name: UIDevice.current.name)
        let result = try await api.login(username: username, credential: credential, device: payload)
        DeviceIdentity.markBound()
        await apply(result.tokens)
        await loadProfile()
        await refreshChats()
        await refreshRecoveryStatus()
        await refreshEmailStatus()
        phase = .signedIn
        NexusDiagnostics.record(.sessionSignedIn, fields: [
            .userID: me?.id ?? "",
            .transport: "rest",
        ])
        AppearanceSync.shared.isSignedIn = true
        startRealtime()
        // Повторный вход/восстановление в том же процессе — это не bootstrap:
        // без attach() сервис звонков остался бы без транспорта, и startCall()
        // видел бы «сессия не готова». attach() идемпотентен.
        attachCalls(me: me)
        Task { await AppearanceSync.shared.pull() }
    }

    /// Ставит новую личность устройства, не трогая ключ аккаунта. Старое
    /// MLS-состояние остаётся на диске: оно относится к прошлому аккаунту и
    /// новому не подходит.
    private func adopt(_ fresh: DeviceIdentity) throws {
        guard fresh.deviceId != identity?.deviceId else { return }
        let bridge = try CryptoBridge(deviceId: fresh.deviceId, keys: KeychainSecretStore())
        crypto = nil
        identity = fresh
        crypto = bridge
        noteFreshCryptoState(bridge)
        stopMediaTransfers()
        cache.clear()
        messages = [:]
        chats = []
        chatModels = [:]
        draftPeers = [:]
        draftCanonical = [:]
        draftCreates = [:]
        handledEnvelopeIDs = []
        processedMaxSeq = [:]
        me = nil
    }

    // MARK: - Перевыпуск ключа

    /// Меняет ключ восстановления на новый. Старый перестаёт работать сразу,
    /// поэтому вызывается только после подтверждения личности.
    @discardableResult
    func rotateRecoveryKey(current: RecoveryKey) async -> Bool {
        guard let identity, let username = me?.username else {
            error = "Профиль ещё не загружен"
            return false
        }
        do {
            let fresh = try RecoveryKey.generate(using: KeychainSecretStore())
            let escrow = try RecoveryCrypto.seal(seed: identity.accountKey.rawRepresentation,
                                                 username: username, key: fresh)
            try await api.rotateRecovery(
                currentSecret: RecoveryCrypto.authSecret(for: current, username: username),
                newSecret: RecoveryCrypto.authSecret(for: fresh, username: username),
                escrow: escrow)
            RecoveryKeyStore.save(fresh.text, username: username)
            NXSettings.recoveryConfirmed = false
            recoveryPresentation = RecoveryPresentation(key: fresh.text, username: username)
            Haptics.success()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Кнопка в настройках. Без ключа на этом устройстве перевыпуск невозможен:
    /// сервер требует доказать владение текущим ключом.
    func rotateRecoveryKeyFromSettings() async {
        guard let username = me?.username, let stored = RecoveryKeyStore.load(username: username),
              let key = RecoveryKey.parse(stored) else {
            error = "На этом устройстве ключ не сохранён. Перевыпустить его можно только там, где он есть."
            return
        }
        let allowed = await NXBiometrics.authenticate(reason: "Перевыпустить ключ восстановления")
        guard allowed else { return }
        await rotateRecoveryKey(current: key)
    }

    /// Статус escrow с сервера: экран настроек не должен утверждать, что
    /// восстановление настроено, если блоба на сервере нет.
    func refreshRecoveryStatus() async {
        if let status = try? await api.recoveryStatus() {
            recoveryEscrow = status
        }
    }

    func signOut() async {
        NexusDiagnostics.record(.sessionSignedOut, fields: [.userID: me?.id ?? ""])
        try? await api.logout()
        await clearLocalSession()
    }

    /// Сессия умерла на сервере (refresh отклонён). Локальные данные чистим,
    /// ключи устройства — нет: они не принадлежат сессии.
    private func handleSessionExpired() async {
        guard phase == .signedIn else { return }
        NexusDiagnostics.record(.sessionExpired, result: "expired",
                                fields: [.userID: me?.id ?? "",
                                         .reason: "refresh_rejected"])
        await clearLocalSession()
        error = "Сессия истекла, войдите заново"
    }

    private func stopMediaTransfers() {
        for task in uploadTasks.values { task.cancel() }
        uploadTasks.removeAll()
        MediaStore.shared.clear()
    }

    private func clearLocalSession() async {
        stopMediaTransfers()
        AppearanceSync.shared.isSignedIn = false
        realtime?.stop()
        realtime = nil
        presenceSocket?.stop()
        presenceSocket = nil
        // Присутствие и набор текста привязаны к активной сессии: после
        // выхода они не должны пережить даже мгновение.
        for task in typingExpiry.values { task.cancel() }
        typingExpiry = [:]
        for task in presenceExpiry.values { task.cancel() }
        presenceExpiry = [:]
        presenceFetches = []
        presenceWatchlist = []
        presenceSocketConnected = false
        presence = [:]
        typing = [:]
        outgoingTyping = nil
        outgoingTypingTask?.cancel()
        outgoingTypingTask = nil
        lastTypingFrameAt = .distantPast
        photoActivityDepth = 0
        presencePrivacy = nil
        // Активный звонок не должен пережить выход из аккаунта: сервис
        // завершает его на сервере, гасит медиа и снимает CallKit-отчёт.
        await NXCallService.shared.detach()
        // Идентичность звонящего прошлой сессии не имеет права перейти в
        // следующую: gate забывает подтверждённые профили и отложенные пуши.
        NXCallIdentityGate.shared.reset()
        serverReadSeq = [:]
        unresolvedMLS = [:]
        appliedCommitSeq = [:]
        processedMaxSeq = [:]
        draftPeers = [:]
        draftCanonical = [:]
        draftCreates = [:]
        handledEnvelopeIDs = []
        await api.clearCredentials()
        try? KeychainStore.delete("refresh")
        CachedProfile.clear()
        cache.clear()
        messages = [:]
        chats = []
        chatModels = [:]
        me = nil
        recoveryPresentation = nil
        emailStatus = nil
        clearPendingRegistration()
        phase = .signedOut
    }

    // MARK: - Профиль

    /// Возвращает true, если сервер принял изменения. UI не должен показывать
    /// «сохранено», пока это не подтверждено.
    func updateProfile(displayName: String, bio: String, username: String? = nil) async -> Bool {
        error = nil
        do {
            let updated = try await api.updateMe(displayName: displayName, bio: bio, username: username)
            me = updated
            CachedProfile.save(updated)
            Haptics.success()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Фото уже обрезано и сжато на клиенте: сервер хранит ровно те байты,
    /// которые увидит собеседник, и ничего не перерисовывает.
    func applyProfilePhoto(_ user: APIUser) {
        guard me?.id == user.id else { return }
        me = user
        CachedProfile.save(user)
    }

    func uploadAvatar(_ data: Data) async -> Bool {
        error = nil
        do {
            let updated = try await api.uploadAvatar(data: data, galleryOwner: me?.id)
            me = updated
            CachedProfile.save(updated)
            if let path = updated.avatarURL,
               let url = NXMediaURL.resolve(path),
               let image = UIImage(data: data) {
                // Сразу кладём в кеш, чтобы шапка не мигала старыми инициалами.
                AvatarImageCache.shared.store(image, for: url)
            }
            Haptics.success()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func removeAvatar() async -> Bool {
        error = nil
        do {
            let updated = try await api.deleteAvatar()
            me = updated
            CachedProfile.save(updated)
            Haptics.tap()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Ключ, сохранённый на этом устройстве. nil, если пользователь вошёл на
    /// другом устройстве и ключ здесь никогда не вводился.
    func storedRecoveryKey() -> String? {
        guard let username = me?.username else { return nil }
        return RecoveryKeyStore.load(username: username)
    }

    /// Честный статус для настроек: ключ в Keychain — это не то же самое, что
    /// подтверждённая пользователем копия.
    var recoveryStatus: String {
        guard storedRecoveryKey() != nil else { return "На этом устройстве не сохранён" }
        guard let escrow = recoveryEscrow else { return "Копия не подтверждена" }
        if escrow.hasEscrow {
            return NXSettings.recoveryConfirmed ? "Сохранён · показать" : "Копия не подтверждена"
        }
        return "Восстановление не настроено"
    }

    func presentStoredRecoveryKey() async {
        guard let key = storedRecoveryKey(), let username = me?.username else {
            error = "На этом устройстве ключ не сохранён. Он есть только там, где вы его сохранили."
            return
        }
        let allowed = await NXBiometrics.authenticate(reason: "Показать ключ восстановления")
        guard allowed else { return }
        recoveryPresentation = RecoveryPresentation(key: key, username: username, readOnly: true)
    }

    // MARK: - Список чатов

    func refreshChats() async {
        guard phase != .signedOut else { return }
        isLoadingChats = true
        defer { isLoadingChats = false }
        do {
            let list = try await api.chats()
            cache.saveChats(list)
            applyChats(list)
        } catch {
            // Нет сети — показываем то, что уже лежит на устройстве.
            if chats.isEmpty { applyChats(cache.cachedChats()) }
        }
    }

    private func applyChats(_ list: [APIChat]) {
        var models: [String: APIChat] = [:]
        for chat in list { models[chat.id] = chat }
        // Черновики — локальные и в серверный список не входят; их модели
        // сохраняем, чтобы открытый диалог-черновик не терял шапку при
        // обновлении списка чатов.
        for (draftID, peer) in draftPeers where models[draftID] == nil {
            models[draftID] = chatModels[draftID] ?? NXDirectChatDraft.chat(peer: peer)
        }
        chatModels = models

        chats = list.map { chat in
            let last = cache.cachedMessages(for: chat.id).last
            let official = chat.isOfficial
            let preview: String
            if let last {
                preview = last.previewText.isEmpty ? "Нет сообщений" : last.previewText
            } else if let card = chat.lastMessage?.systemCard {
                preview = card.title
            } else if chat.lastMessage != nil {
                preview = official ? "Официальный канал" : "Новое сообщение"
            } else {
                preview = official ? "Уведомления безопасности" : "Нет сообщений"
            }
            return ChatItem(
                id: chat.id,
                title: chat.displayTitle,
                preview: preview,
                date: last?.createdAt ?? DateParsing.date(from: chat.lastMessage?.createdAt ?? chat.createdAt),
                unread: chat.unreadCount,
                peerId: chat.peer?.id,
                peerUsername: chat.peer?.username,
                peerAvatar: chat.peer?.avatarURL,
                pinned: chat.pinned ?? false,
                muted: chat.isMuted,
                official: official,
                verified: chat.peer?.verified ?? false
            )
        }
        .sorted { lhs, rhs in
            let leftSaved = models[lhs.id]?.isSaved == true
            let rightSaved = models[rhs.id]?.isSaved == true
            if leftSaved != rightSaved { return leftSaved }
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            return (lhs.date ?? .distantPast) > (rhs.date ?? .distantPast)
        }
    }

    func searchUsers(_ query: String) async -> [APIUser] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 3 else { return [] }
        // Channels are temporarily hidden, so the official channel account
        // must not appear in people search either.
        return ((try? await api.searchUsers(trimmed)) ?? []).filter { $0.official != true }
    }

    // MARK: - Ленивый личный чат

    /// Локальный черновик личного диалога (id `draft-<peerID>`): серверный чат
    /// ещё не создан. Открытие профиля/поиска/ссылки не должно порождать
    /// пустой чат у собеседника — POST /v1/chats/direct уходит только из
    /// первого реального действия (`canonicalChatForAction`).
    func isDraftChat(_ chatID: String) -> Bool {
        NXDirectChatDraft.isDraft(chatID) && draftPeers[chatID] != nil
    }

    /// Ключ для сообщений/чата в UI: до материализации — локальный id
    /// черновика, после — id настоящего серверного чата.
    func effectiveChatID(for chat: APIChat) -> String {
        draftCanonical[chat.id] ?? chat.id
    }

    /// Серверный id для операций с чатом. nil — черновик ещё не материализован
    /// (нельзя читать/отправлять/слать read receipt/typing).
    func canonicalChatID(for chatID: String) -> String? {
        if isDraftChat(chatID) { return draftCanonical[chatID] }
        return chatID
    }

    /// Чат для операции над уже существующим сообщением: экран может держать
    /// снимок черновика после материализации, а серверный id — канонический.
    private func actionChat(_ chat: APIChat) -> APIChat {
        let id = effectiveChatID(for: chat)
        return chatModels[id] ?? chat
    }

    /// Известный серверный личный чат с человеком. Только direct, не черновик;
    /// сначала актуальный список (порядок «свежие сверху»), потом кэш.
    private func existingDirectChat(peerID: String) -> APIChat? {
        if let item = chats.first(where: { $0.peerId == peerID && !isDraftChat($0.id) }),
           let chat = chatModels[item.id], chat.type == "direct" {
            return chat
        }
        if let chat = chatModels.values.first(where: {
            $0.type == "direct" && !NXDirectChatDraft.isDraft($0.id) && $0.peer?.id == peerID
        }) {
            return chat
        }
        if let cached = cache.cachedChats().first(where: {
            $0.type == "direct" && $0.peer?.id == peerID && !NXDirectChatDraft.isDraft($0.id)
        }) {
            return chatModels[cached.id] ?? cached
        }
        return nil
    }

    /// Официальный аккаунт живёт в системном чате; direct с ним сервер
    /// запрещает. Открытие официального профиля не создаёт черновик.
    private func systemChatModel() async -> APIChat? {
        do {
            let system = try await api.systemChat()
            if chatModels[system.chatId] == nil { await refreshChats() }
            if let chat = chatModels[system.chatId] { return chat }
            let list = try await api.chats()
            cache.saveChats(list)
            applyChats(list)
            if let chat = chatModels[system.chatId] { return chat }
            self.error = "Официальный чат не найден"
            return nil
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// Открытие человека из поиска/контактов/ссылки. Реального чата не
    /// создаёт: при уже существующем серверном диалоге возвращает его, иначе —
    /// локальный черновик с профилем собеседника. GET /v1/chats только читает,
    /// чтобы найти чат, созданный на другом устройстве; при офлайне черновик
    /// всё равно открывается.
    func startChat(with user: APIUser) async -> APIChat? {
        guard phase == .signedIn else { return nil }
        if user.official == true || user.id == NXSystemIdentity.userID {
            return await systemChatModel()
        }
        if let existing = existingDirectChat(peerID: user.id) { return existing }
        if let fresh = try? await api.chats() {
            cache.saveChats(fresh)
            applyChats(fresh)
            if let existing = existingDirectChat(peerID: user.id) { return existing }
        }
        let draft = NXDirectChatDraft.chat(peer: user)
        draftPeers[draft.id] = user
        draftCanonical.removeValue(forKey: draft.id)
        chatModels[draft.id] = draft
        messages[draft.id] = []
        NexusDiagnostics.record(.chatDraftOpened, fields: [
            .peerID: user.id,
            .chatID: draft.id,
            .kind: "direct",
        ])
        return draft
    }

    /// Материализует черновик в канонический серверный чат. Вызывается ТОЛЬКО
    /// из первого реального действия: отправка текста/медиа или звонок.
    /// Один in-flight запрос на собеседника (single-flight): быстрые двойные
    /// нажатия получают один и тот же чат, а не два POST. Сначала ищем
    /// существующий чат (локально и GET), и только потом POST /v1/chats/direct.
    func canonicalChatForAction(_ chat: APIChat) async -> APIChat? {
        guard phase == .signedIn else { return nil }
        let localID = chat.id
        guard NXDirectChatDraft.isDraft(localID) else {
            return chatModels[chat.id] ?? chat
        }
        if let canonicalID = draftCanonical[localID], let existing = chatModels[canonicalID] {
            return existing
        }
        guard let peer = draftPeers[localID] ?? chat.peer else {
            self.error = "Не удалось определить собеседника"
            return nil
        }
        if let inFlight = draftCreates[peer.id] {
            return await inFlight.value
        }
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
            return chatModels[existing.id] ?? existing
        }
        // Уже существующий серверный чат мог быть создан на другом устройстве
        // и ещё не попасть в локальный список. Читаем список (без мутаций).
        if let fresh = try? await api.chats() {
            guard phase == .signedIn else { return nil }
            cache.saveChats(fresh)
            applyChats(fresh)
            if let existing = existingDirectChat(peerID: peer.id) {
                adoptCanonical(existing, draftID: draftID, created: false)
                await loadMessages(for: existing)
                return chatModels[existing.id] ?? existing
            }
        }
        do {
            let chat = try await api.createDirectChat(peerId: peer.id)
            guard phase == .signedIn else { return nil }
            adoptCanonical(chat, draftID: draftID, created: true)
            return chat
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// Переносит локальный черновик на канонический чат: обновляет id для
    /// дальнейших действий, добавляет строку в список, сохраняет локальные
    /// сообщения (если были) и эмитит DIRECT_CHAT_CREATED только когда сервер
    /// действительно создал новый чат (не при переиспользовании существующего).
    private func adoptCanonical(_ chat: APIChat, draftID: String, created: Bool) {
        let canonical = chatModels[chat.id] ?? chat
        draftCanonical[draftID] = canonical.id
        chatModels[canonical.id] = canonical
        if created {
            NexusDiagnostics.record(.directChatCreated, fields: [
                .chatID: canonical.id,
                .peerID: canonical.peer?.id ?? draftPeers[draftID]?.id ?? "",
                .kind: "direct",
                .direction: "out",
            ])
        }
        let local = messages[draftID] ?? []
        var merged = messages[canonical.id] ?? []
        let known = Set(merged.map(\.id))
        merged.append(contentsOf: local.filter { !known.contains($0.id) })
        merged.sort { $0.seq < $1.seq }
        messages[canonical.id] = merged
        if !chats.contains(where: { $0.id == canonical.id }) {
            let last = cache.cachedMessages(for: canonical.id).last
            chats.insert(ChatItem(id: canonical.id,
                                  title: canonical.displayTitle,
                                  preview: last?.previewText ?? (canonical.isOfficial ? "Официальный канал" : "Нет сообщений"),
                                  date: last?.createdAt ?? Date(),
                                  unread: canonical.unreadCount,
                                  peerId: canonical.peer?.id,
                                  peerUsername: canonical.peer?.username,
                                  peerAvatar: canonical.peer?.avatarURL,
                                  pinned: canonical.pinned ?? false,
                                  muted: canonical.isMuted,
                                  official: canonical.isOfficial,
                                  verified: canonical.peer?.verified ?? false),
                         at: 0)
        }
    }

    /// Закрытие диалога-черновика: удаляем только локальное состояние. Если
    /// первый реальный action уже материализовал чат, серверный чат остаётся
    /// (он в списке и на сервере), удаляется лишь локальный алиас. Никаких
    /// серверных мутаций при закрытии нет.
    func closeDraft(chatID: String) {
        guard NXDirectChatDraft.isDraft(chatID) else { return }
        draftCanonical.removeValue(forKey: chatID)
        draftPeers.removeValue(forKey: chatID)
        chatModels.removeValue(forKey: chatID)
        messages.removeValue(forKey: chatID)
        unresolvedMLS.removeValue(forKey: chatID)
        processedMaxSeq.removeValue(forKey: chatID)
        serverReadSeq.removeValue(forKey: chatID)
        typing.removeValue(forKey: chatID)
        typingExpiry[chatID]?.cancel()
        typingExpiry.removeValue(forKey: chatID)
        if outgoingTyping?.chatID == chatID {
            outgoingTyping = nil
            outgoingTypingTask?.cancel()
            outgoingTypingTask = nil
        }
        drafts.clear(chatID)
    }

    // MARK: - Ссылки-приглашения

    /// Чат, который нужно открыть по внешней ссылке. Оболочка переключается
    /// на вкладку чатов и показывает его; сама сессия навигацией не владеет.
    @Published var pendingChat: APIChat?
    /// Ссылка пришла до входа. Ждёт, пока человек войдёт, и открывается сама.
    @Published private(set) var pendingInvite: String?

    /// nexus://u/<username> или https://…/u/<username>.
    func handleInvite(_ url: URL) async {
        guard let username = NexusProfileLink.username(from: url) else { return }
        guard phase == .signedIn else {
            pendingInvite = username
            return
        }
        await openInvite(username: username)
    }

    /// Открывает диалог с человеком по его username. Официальный аккаунт
    /// живёт в системном чате: сервер запрещает создавать с ним direct.
    func openInvite(username: String) async {
        do {
            let user = try await api.lookup(username: username)
            if let chat = await startChat(with: user) {
                pendingChat = chat
            }
        } catch {
            self.error = "Не удалось открыть чат с @\(username)"
        }
    }

    /// Вызывается оболочкой после входа: ссылка, пришедшая до авторизации,
    /// не должна потеряться.
    func consumePendingInvite() async {
        guard phase == .signedIn, let username = pendingInvite else { return }
        pendingInvite = nil
        await openInvite(username: username)
    }

    // MARK: - Сообщения

    /// Read only the current account's local history. Opening the preview
    /// must never run the chat loader or advance read receipts.
    func previewMessages(for chatID: String) -> [ChatMessage] {
        ChatPreviewHistory.latest(chatID: chatID, live: messages[chatID],
                                  cached: cache.cachedMessages(for: chatID))
    }

    func loadMessages(for chat: APIChat) async {
        #if targetEnvironment(simulator)
        if chat.id == "local-swipe-qa", ProcessInfo.processInfo.environment["NEXUS_TEST_LOCAL_SWIPE"] == "1" { return }
        #endif
        // Черновик — не серверный чат: ни REST-истории, ни MLS-группы, ни
        // read receipt. Он существует только на экране до первого действия.
        if isDraftChat(chat.id) { return }
        if messages[chat.id] == nil {
            messages[chat.id] = cache.cachedMessages(for: chat.id)
        }
        do {
            let page = try await api.messages(chatId: chat.id)
            merge(page.messages, into: chat)

            // Группы нет (welcome уехал дальше первой страницы) ИЛИ остались
            // неразобранные application'ы (пропущен commit): догружаем более
            // старую историю и повторяем проход. Иначе чат навсегда остался бы
            // нечитаемым набором шифротекста без единого события realtime.
            if chat.type != "system", needsHistoryRecovery(for: chat) {
                await recoverHistory(for: chat,
                                     before: page.messages.map(\.chatSeq).filter { $0 > 0 }.min())
            }
            if chat.type == "system" { await markRead(chat) }
        } catch {
            if messages[chat.id]?.isEmpty ?? true {
                self.error = error.localizedDescription
            }
        }
    }

    /// Нужна ли догрузка более старой истории: группы на устройстве ещё нет
    /// либо есть application, который не открылся (пропущен welcome/commit).
    private func needsHistoryRecovery(for chat: APIChat) -> Bool {
        if chat.type == "system" { return false }
        if crypto?.epoch(groupId: chat.id) == nil { return true }
        return unresolvedMinSeq(chatId: chat.id) != nil
    }

    /// Ограниченное восстановление истории: догружаем старые страницы, пока не
    /// найдём welcome/пропущенный commit (до 20 страниц), затем повторяем
    /// свежую страницу — уже применённый commit позволяет расшифровать те же
    /// конверты. Read receipt при этом не двигается.
    private func recoverHistory(for chat: APIChat, before initialCursor: Int64? = nil) async {
        let hadUnresolved = unresolvedMinSeq(chatId: chat.id) != nil
        await backfillHistory(for: chat, before: initialCursor)
        if hadUnresolved || unresolvedMinSeq(chatId: chat.id) != nil {
            if let page = try? await api.messages(chatId: chat.id) {
                merge(page.messages, into: chat)
            }
        }
        if let minSeq = unresolvedMinSeq(chatId: chat.id) {
            NexusDiagnostics.record(.messageUnresolved, result: "awaiting_history",
                                    fields: [.chatID: chat.id,
                                             .chatSeq: String(minSeq),
                                             .transport: "rest",
                                             .errorClass: "history_recovery_incomplete"])
        }
    }

    private func backfillHistory(for chat: APIChat, before initialCursor: Int64? = nil) async {
        var cursor = initialCursor ?? messages[chat.id]?.first(where: { $0.seq > 0 })?.seq
        var guardCount = 0
        let epochAtStart = crypto?.epoch(groupId: chat.id)
        while let before = cursor, before > 0, guardCount < 20 {
            guardCount += 1
            guard let page = try? await api.messages(chatId: chat.id, before: before) else { break }
            if page.messages.isEmpty { break }
            let pageOldest = page.messages.map(\.chatSeq).filter { $0 > 0 }.min()
            merge(page.messages, into: chat)
            guard let next = pageOldest, next < before else { break }
            cursor = next
            if !page.hasMore { break }
            // Группа появилась (welcome) или эпоха сдвинулась (пропущенный
            // commit) и неразобранного больше нет — дальше листать незачем.
            let epochNow = crypto?.epoch(groupId: chat.id)
            if epochNow != epochAtStart, unresolvedMinSeq(chatId: chat.id) == nil { break }
        }
    }

    func loadOlder(for chat: APIChat) async {
        guard !isDraftChat(chat.id) else { return }
        guard let oldest = messages[chat.id]?.first(where: { $0.seq > 0 }) else { return }
        do {
            let page = try await api.messages(chatId: chat.id, before: oldest.seq)
            guard !page.messages.isEmpty else { return }
            merge(page.messages, into: chat)
            // Старая страница могла принести пропущенный commit; повторяем
            // свежую страницу, чтобы уже загруженные, но не открывшиеся
            // application'ы расшифровались (read receipt не двигаем).
            if chat.type != "system", unresolvedMinSeq(chatId: chat.id) != nil,
               let latest = try? await api.messages(chatId: chat.id) {
                merge(latest.messages, into: chat)
            }
        } catch {
            // тихо: это фоновое действие, пользователь его не запрашивал
        }
    }

    /// Догружает историю для экрана «Медиа и файлы»: старые фото и видео
    /// лежат дальше первой страницы, и без этого галерея показывала бы только
    /// то, что уже открывали в ленте. Сервер отдаёт страницы по before_seq и
    /// флаг has_more; глубина ограничена, чтобы открытие галереи не
    /// превращалось в выкачивание всей переписки.
    /// Возвращает true, если более ранняя история ещё есть.
    @discardableResult
    func loadMediaHistory(for chat: APIChat, maxPages: Int = 8) async -> Bool {
        guard phase == .signedIn, chat.type != "system" else { return false }
        var pages = 0
        // Без seq нечего передать в before_seq: если в памяти пусто, сначала
        // берём последнюю страницу.
        if messages[chat.id]?.isEmpty ?? true {
            guard let page = try? await api.messages(chatId: chat.id) else { return false }
            merge(page.messages, into: chat)
            pages += 1
            if !page.hasMore { return false }
        }
        // Курсор двигаем по ответу сервера, даже если какие-то сообщения не
        // расшифровались: иначе одна битая страница зациклила бы запросы.
        var cursor = messages[chat.id]?.first(where: { $0.seq > 0 })?.seq
        var hasMore = true
        while pages < maxPages, hasMore, !Task.isCancelled {
            guard let before = cursor, before > 0 else { break }
            guard let page = try? await api.messages(chatId: chat.id, before: before) else { break }
            guard !page.messages.isEmpty else {
                hasMore = false
                break
            }
            merge(page.messages, into: chat)
            pages += 1
            hasMore = page.hasMore
            guard let next = page.messages.map(\.chatSeq).min(), next < before else { break }
            cursor = next
        }
        return hasMore
    }

    private func merge(_ incoming: [APIMessage], into chat: APIChat) {
        let chatID = chat.id
        var confirmed = (messages[chatID] ?? []).filter { $0.seq > 0 }
        var pending = (messages[chatID] ?? []).filter { $0.seq == 0 }
        var known = Set(confirmed.map { $0.id })
        var newMessages = 0

        for item in incoming.sorted(by: { $0.chatSeq < $1.chatSeq }) {
            // A message this device sent may arrive before the send response
            // did. Matching by client id removes the pending bubble instead of
            // showing the same photo twice.
            if let clientMsgId = item.clientMsgId, !clientMsgId.isEmpty {
                pending.removeAll { $0.id == clientMsgId }
            }
            if item.type == "mls_commit" {
                // Уже обработанный commit (память или прошлый запуск) не гоняем
                // через MLS повторно: ключ/эпоха уже сдвинуты, process вернул
                // бы ошибку, а вызывающий принял бы дубликат за «не применено».
                if handledEnvelopeIDs.contains(item.id) {
                    noteProcessed(item, chatId: chatID)
                    continue
                }
                // Уже применённый commit не гоняем через MLS повторно: при
                // реплее истории ядро ответило бы ошибкой эпохи, и вызывающий
                // слой принял бы дубликат за «не применено».
                if item.chatSeq <= 0 || item.chatSeq > (appliedCommitSeq[chat.id] ?? 0) {
                    if applyCommit(item, chatId: chatID, chat: chat, transport: "rest") {
                        if item.chatSeq > 0 {
                            appliedCommitSeq[chatID] = item.chatSeq
                        }
                        noteHandledEnvelope(item.id)
                        noteProcessed(item, chatId: chatID)
                    }
                } else {
                    noteHandledEnvelope(item.id)
                    noteProcessed(item, chatId: chatID)
                }
                continue
            }
            if item.type == "system_event" {
                guard !known.contains(item.id), let card = item.systemCard else { continue }
                confirmed.append(ChatMessage(
                    id: item.id,
                    chatId: chatID,
                    seq: item.chatSeq,
                    senderId: item.senderId,
                    text: card.title,
                    createdAt: DateParsing.date(from: item.createdAt) ?? Date(),
                    status: .sent,
                    system: card
                ))
                known.insert(item.id)
                newMessages += 1
                noteProcessed(item, chatId: chatID)
                continue
            }
            if item.type == "mls_application" {
                // Надгробие: сообщение удалили, пока устройство было офлайн.
                if item.deletedAt != nil {
                    confirmed.removeAll { $0.id == item.id }
                    known.remove(item.id)
                    noteResolved(item.id, chatId: chatID)
                    noteHandledEnvelope(item.id)
                    noteProcessed(item, chatId: chatID)
                    continue
                }
                // Известное сообщение не расшифровываем повторно: MLS-рачет
                // уже прошёл, а реакции и отметка «изменено» приходят
                // открытым текстом и обновляются без криптографии.
                if let index = confirmed.firstIndex(where: { $0.id == item.id }) {
                    confirmed[index].reactions = item.reactions
                    if let edited = item.editedAt.flatMap({ DateParsing.date(from: $0) }) {
                        if chat.isSaved, let payload = decrypt(item, chatId: chatID), let text = payload.text {
                            confirmed[index].text = text
                        }
                        confirmed[index].editedAt = edited
                    }
                    noteResolved(item.id, chatId: chatID)
                    noteHandledEnvelope(item.id)
                    noteProcessed(item, chatId: chatID)
                    NexusDiagnostics.record(.messageDuplicateIgnored, fields: [
                        .chatID: chatID,
                        .messageID: item.id,
                        .senderID: item.senderId,
                        .transport: "rest",
                        .reason: "already_known",
                    ])
                    continue
                }
            }
            guard item.type == "mls_application", !known.contains(item.id) else { continue }
            // Уже обработанный элемент (NXEK, расшифрованное сообщение вне
            // кэша, надгробие) в историю не попадает и повторно через MLS не
            // идёт: ключ этого устройства израсходован. Иначе история записала
            // бы его в «неразобранные» и навсегда остановила read receipt.
            if !chat.isSaved && handledEnvelopeIDs.contains(item.id) {
                noteResolved(item.id, chatId: chatID)
                noteProcessed(item, chatId: chatID)
                NexusDiagnostics.record(.messageDuplicateIgnored, fields: [
                    .chatID: chatID,
                    .messageID: item.id,
                    .senderID: item.senderId,
                    .transport: "rest",
                    .reason: "already_handled",
                ])
                continue
            }
            switch decryptResult(item, chatId: chatID, transport: "rest") {
            case .message(let payload):
                confirmed.append(ChatMessage(
                    id: item.id,
                    chatId: chatID,
                    seq: item.chatSeq,
                    senderId: item.senderId,
                    text: payload.text ?? "",
                    createdAt: DateParsing.date(from: item.createdAt) ?? Date(),
                    status: .sent,
                    media: payload.media.map(NXMedia.init(wire:)),
                    replyTo: item.replyTo,
                    editedAt: item.editedAt.flatMap { DateParsing.date(from: $0) },
                    reactions: item.reactions,
                    forwardedFrom: payload.forwardedFrom,
                    forwardedVerified: payload.forwardedVerified
                ))
                known.insert(item.id)
                newMessages += 1
                noteResolved(item.id, chatId: chatID)
                noteHandledEnvelope(item.id)
                noteProcessed(item, chatId: chatID)
            case .callKeyEnvelope:
                noteHandledEnvelope(item.id)
                noteResolved(item.id, chatId: chatID)
                noteProcessed(item, chatId: chatID)
            case .failed:
                if item.senderId == userId {
                    // Своё исходящее сообщение на устройстве-отправителе не
                    // расшифровывается повторно (ключ израсходован при
                    // шифровании), а сервер не считает свои сообщения
                    // непрочитанными: барьером оно быть не должно.
                    noteResolved(item.id, chatId: chatID)
                    noteHandledEnvelope(item.id)
                    noteProcessed(item, chatId: chatID)
                } else {
                    // Не открылось: не показываем пустой пузырь, но и не
                    // двигаем через него read receipt — барьер снимется после
                    // догрузки commit/welcome и повторного прохода.
                    noteUnresolved(item, chatId: chatID)
                    NexusDiagnostics.record(.messageUnresolved, result: "crypto_failed",
                                            fields: [.chatID: chatID,
                                                     .messageID: item.id,
                                                     .senderID: item.senderId,
                                                     .chatSeq: String(item.chatSeq),
                                                     .transport: "rest",
                                                     .errorClass: "crypto_failed"])
                }
            }
        }

        // Неподтверждённые отправки всегда внизу, подтверждённые — по seq.
        confirmed.sort { $0.seq < $1.seq }
        pending.sort { $0.createdAt < $1.createdAt }
        let result = confirmed + pending
        messages[chatID] = result
        cache.saveMessages(result, for: chatID, handled: handledEnvelopeIDs)
        NexusDiagnostics.record(.messageHistoryMerged, fields: [
            .chatID: chatID,
            .count: String(newMessages),
            .transport: "rest",
        ])
    }

    /// Результат разбора MLS-конверта. `failed` и «это был NXEK» — разные
    /// вещи: первое означает, что realtime-событие нельзя подтверждать (иначе
    /// шифротекст потеряется), второе — что нагрузка уже обработана слоем
    /// звонка и в ленту не попадает.
    private enum NXDecryptedPayload {
        case message(NXMessagePayload)
        /// NXEK-конверт ключа звонка: обработан MLSChat-хуком, ACK допустим.
        case callKeyEnvelope
        /// Расшифровать не удалось (нет группы/пропущен commit/битые байты).
        case failed
    }

    /// Итог последнего `decrypt`: realtime-слой обязан отличить NXEK
    /// (конверт уже обработан слоем звонка) от настоящего провала MLS. Без
    /// этого `nil` означает и то, и другое, а ACK-контракт требует разницы:
    /// неприменённый application нельзя подтверждать.
    ///
    /// Side-channel, а не второй возврат, по той же причине, что и в MLSChat
    /// (`lastApplicationOutcome`): `decrypt` вызывается синхронно и
    /// последовательно на главном акторе, а сигнатура `ChatMessage?`
    /// используется остальными путями истории.
    private var lastDecryptOutcome: NXDecryptedPayload = .failed

    /// Разбирает конверт ровно один раз: MLS-ключи одноразовые, повторный
    /// `crypto.process` того же шифротекста уже не сработает.
    private var savedHistory: SavedHistory? {
        guard let identity, let userId else { return nil }
        return SavedHistory(seed: identity.accountKey.rawRepresentation, owner: userId,
                            primitives: CryptoKitPrimitives())
    }

    private func sealApplication(_ data: Data, for chat: APIChat, crypto: CryptoBridge) -> Data? {
        if chat.isSaved {
            guard chat.createdBy == userId, chat.memberCount == 1, chat.myRole == "owner" else { return nil }
            return savedHistory?.seal(data, chatID: chat.id)
        }
        return crypto.encrypt(groupId: chat.id, plaintext: data)
    }

    private func decrypt(_ item: APIMessage, chatId: String,
                         transport: String = "rest") -> NXMessagePayload? {
        lastDecryptOutcome = .failed
        guard let hex = item.payload["ciphertext_hex"]?.stringValue,
              let data = Data(hexString: hex),
              data.count > 0
        else {
            NexusDiagnostics.record(.mlsDecryptFailed, result: "malformed_payload",
                                    fields: [.chatID: chatId, .messageID: item.id,
                                             .transport: transport,
                                             .errorClass: "malformed_payload"])
            return nil
        }
        NexusDiagnostics.record(.mlsDecryptStarted, fields: [
            .chatID: chatId,
            .messageID: item.id,
            .transport: transport,
            .byteCount: String(data.count),
        ])
        let result: (Int32, Data)?
        if SavedHistory.recognizes(data) {
            guard item.chatId == chatId, chatModels[chatId]?.isSaved == true,
                  chatModels[chatId]?.createdBy == userId else { return nil }
            result = savedHistory?.open(data, chatID: chatId, sender: item.senderId).map { (0, $0) }
        } else {
            result = crypto?.process(groupId: chatId, message: data)
        }
        guard let processed = result,
              processed.0 == 0
        else {
            NexusDiagnostics.record(.mlsDecryptFailed, result: "crypto_failed",
                                    fields: [.chatID: chatId, .messageID: item.id,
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
        // NXEK-конверт E2EE звонка — служебная нагрузка MLS, а не сообщение
        // чата: уходит в слой звонка через static-хук, который регистрирует
        // NXCallService.attach, и НИКОГДА не попадает в историю/UI/кэш (в
        // конверте key material, docs/calls/E2EE.md §5.1).
        lastDecryptOutcome = .callKeyEnvelope
        if MLSChat.routeDecryptedApplicationPlaintext(processed.1, chatId: chatId) {
            return nil
        }
        lastDecryptOutcome = .failed
        // Version 2 is a JSON descriptor; version 1 was the bare UTF-8 text.
        // A plain message that happens to start with "{" fails to decode and
        // falls through to the text branch instead of disappearing.
        if let payload = try? JSONDecoder().decode(NXMessagePayload.self, from: processed.1),
           payload.v >= 2, payload.media != nil || payload.text != nil {
            lastDecryptOutcome = .message(payload)
            return payload
        }
        guard let text = String(data: processed.1, encoding: .utf8) else { return nil }
        let payload = NXMessagePayload(v: 1, text: text, media: nil)
        lastDecryptOutcome = .message(payload)
        return payload
    }

    /// Результат разбора для realtime-пути: конверт уже разобран `decrypt`,
    /// здесь только читается side-channel (без повторного `crypto.process`).
    private func decryptResult(_ item: APIMessage, chatId: String,
                               transport: String = "rest") -> NXDecryptedPayload {
        _ = decrypt(item, chatId: chatId, transport: transport)
        return lastDecryptOutcome
    }

    /// Commit и welcome — разные сообщения. Устройство без группы входит по
    /// welcome; устройство с группой двигает epoch по commit.
    /// Возвращает true, только если commit/welcome действительно применён.
    /// `false` — не ACK-ить: событие нельзя терять, RealtimeClient сначала
    /// восстановит историю (REST) и повторит применение.
    @discardableResult
    private func applyCommit(_ item: APIMessage, chatId: String,
                             chat: APIChat? = nil,
                             transport: String = "rest") -> Bool {
        guard let crypto else { return false }
        let commit = item.payload["commit"]?.stringValue.flatMap { Data(base64Encoded: $0) }
        let welcome = item.payload["welcome"]?.stringValue.flatMap { Data(base64Encoded: $0) }

        // Group-creation commits of the current protocol: after a reinstall
        // either side may start a fresh direct MLS group; the newest reset by
        // server chat_seq wins. A peer reset replaces our local group, so the
        // former "only the chat creator may bootstrap" gate is gone.
        if chat?.type == "direct", item.isDirectRekeyCommit {
            let ownUserId = userId ?? ""
            if item.senderId == ownUserId {
                MLSDirectResetLog.record(item.chatSeq, for: chatId)
                return true
            }
            if item.chatSeq <= MLSDirectResetLog.seq(for: chatId) {
                return true
            }
            guard let welcome else {
                NexusDiagnostics.record(.mlsCommitFailed, result: "missing_welcome",
                                        fields: [.chatID: chatId,
                                                 .chatSeq: String(item.chatSeq),
                                                 .transport: transport,
                                                 .errorClass: "missing_welcome",
                                                 .missing: "welcome"])
                return false
            }
            guard crypto.joinGroup(groupId: chatId, welcome: welcome) else {
                NexusDiagnostics.record(.mlsCommitFailed, result: "failed",
                                        fields: [.chatID: chatId,
                                                 .chatSeq: String(item.chatSeq),
                                                 .transport: transport,
                                                 .errorClass: "join_failed"])
                NexusLog.error("reset join_group: \(CryptoBridge.lastError())")
                return false
            }
            MLSDirectResetLog.record(item.chatSeq, for: chatId)
            NexusDiagnostics.record(.mlsJoined, fields: [
                .chatID: chatId,
                .chatSeq: String(item.chatSeq),
                .epoch: String(crypto.epoch(groupId: chatId) ?? 0),
                .transport: transport,
            ])
            notifyMLSEpochChanged(chatId: chatId, previous: nil)
            rememberPeerFromMembers(chatId)
            return true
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
                return false
            }
            if !crypto.joinGroup(groupId: chatId, welcome: welcome) {
                NexusDiagnostics.record(.mlsCommitFailed, result: "failed",
                                        fields: [.chatID: chatId,
                                                 .chatSeq: String(item.chatSeq),
                                                 .transport: transport,
                                                 .errorClass: "join_failed"])
                NexusLog.error("join_group: \(CryptoBridge.lastError())")
                return false
            } else {
                // Welcome создал группу: появился epoch, а с ним и новый
                // MLS-ключ звонка — идущий звонок обязан ротироваться.
                NexusDiagnostics.record(.mlsJoined, fields: [
                    .chatID: chatId,
                    .chatSeq: String(item.chatSeq),
                    .epoch: String(crypto.epoch(groupId: chatId) ?? 0),
                    .transport: transport,
                ])
                notifyMLSEpochChanged(chatId: chatId, previous: nil)
                rememberPeerFromMembers(chatId)
            }
            return true
        }
        guard let commit else { return false }
        let previousEpoch = crypto.epoch(groupId: chatId)
        guard let processed = crypto.process(groupId: chatId, message: commit),
              processed.0 == 2 else {
            // Повторный commit после восстановления истории может уже не
            // примениться: epoch сдвинут, ключ использован. Применённым
            // считаем только реальный сдвиг epoch.
            if crypto.epoch(groupId: chatId) != previousEpoch {
                NexusDiagnostics.record(.mlsCommitApplied, result: "ok",
                                        fields: [.chatID: chatId,
                                                 .chatSeq: String(item.chatSeq),
                                                 .epoch: String(crypto.epoch(groupId: chatId) ?? 0),
                                                 .transport: transport,
                                                 .reason: "epoch_changed_during_process"])
                notifyMLSEpochChanged(chatId: chatId, previous: previousEpoch)
                rememberPeerFromMembers(chatId)
                return true
            }
            // Fork личного диалога: локальная группа уже есть, но commit
            // создателя чата не применился, а в конверте есть его Welcome.
            // Входим в каноническую группу создателя, иначе обе стороны
            // навсегда останутся с разными ключами. Условия те же, что в
            // общем слое: только личный чат, только создатель-отправитель,
            // только не-создатель локально и только при наличии Welcome —
            // создатель A не покидает свою группу из-за commit'а B.
            if let chat, let welcome, let localUserId = userId,
               MLSChat.canHealFork(chatType: chat.type,
                                   createdBy: chat.createdBy,
                                   senderId: item.senderId,
                                   localUserId: localUserId,
                                   hasWelcome: true) {
                if crypto.joinGroup(groupId: chatId, welcome: welcome) {
                    NexusDiagnostics.record(.mlsJoined, fields: [
                        .chatID: chatId,
                        .chatSeq: String(item.chatSeq),
                        .epoch: String(crypto.epoch(groupId: chatId) ?? 0),
                        .transport: transport,
                        .reason: "fork_repair",
                    ])
                    // Эпоха форка и канонической группы часто совпадают (обе
                    // epoch 1): числовой previous скрыл бы замену группы от
                    // слоя звонка. Для него это вход в новую группу.
                    notifyMLSEpochChanged(chatId: chatId, previous: nil)
                    rememberPeerFromMembers(chatId)
                    return true
                }
                NexusDiagnostics.record(.mlsCommitFailed, result: "fork_repair_failed",
                                        fields: [.chatID: chatId,
                                                 .chatSeq: String(item.chatSeq),
                                                 .transport: transport,
                                                 .errorClass: "join_failed",
                                                 .reason: "fork_repair"])
            }
            NexusDiagnostics.record(.mlsCommitFailed, result: "process_failed",
                                    fields: [.chatID: chatId,
                                             .chatSeq: String(item.chatSeq),
                                             .transport: transport,
                                             .errorClass: "process_failed"])
            return false
        }
        NexusDiagnostics.record(.mlsCommitApplied, fields: [
            .chatID: chatId,
            .chatSeq: String(item.chatSeq),
            .epoch: String(crypto.epoch(groupId: chatId) ?? 0),
            .transport: transport,
            .direction: "in",
        ])
        notifyMLSEpochChanged(chatId: chatId, previous: previousEpoch)
        rememberPeerFromMembers(chatId)
        return true
    }

    // MARK: - Отправка

    func send(_ text: String, to chat: APIChat,
              replyTo: String? = nil, forwardedFrom: String? = nil,
              forwardedVerified: Bool? = nil, reusingId: String? = nil, scheduled: NXEntry? = nil) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Первое реальное действие с черновиком — здесь и только здесь
        // появляется серверный чат и MLS-группа. Не удалось — не рисуем
        // «отправляется»: черновик остаётся локальным.
        guard let target = await canonicalChatForAction(chat) else { return }
        let chatID = target.id

        // client_msg_id — колонка типа uuid. Строка вида "local-<uuid>"
        // отвергается Postgres, поэтому локальный идентификатор и ключ
        // идемпотентности — один и тот же валидный UUID.
        let clientMsgId = reusingId ?? UUID().uuidString.lowercased()
        let pending = ChatMessage(id: clientMsgId,
                                  chatId: chatID,
                                  seq: 0,
                                  senderId: me?.id ?? "",
                                  text: trimmed,
                                  createdAt: Date(),
                                  status: .sending,
                                  replyTo: replyTo,
                                  forwardedFrom: forwardedFrom,
                                  forwardedVerified: forwardedVerified)
        messages[chatID, default: []].append(pending)
        // The composer clears its own draft synchronously. A delayed send or
        // forward must never erase the next message being typed.
        Haptics.tap()
        NexusDiagnostics.record(.messageSendStarted, fields: [
            .chatID: chatID,
            .clientMessageID: clientMsgId,
            .kind: "text",
            .transport: "rest",
        ])

        do {
            try await ensureGroup(for: target)
            // v2 — JSON-конверт: он несёт подпись «переслано», не превращая
            // текст в отдельный формат. Старые сообщения (v1) декодер читает
            // как обычный UTF-8.
            let payload = NXMessagePayload(text: trimmed, media: nil,
                                           forwardedFrom: forwardedFrom,
                                           forwardedVerified: forwardedVerified)
            let plaintext = try JSONEncoder().encode(payload)
            NexusDiagnostics.record(.mlsEncryptStarted, fields: [.chatID: chatID,
                                                                 .kind: "text"])
            guard let crypto,
                  let ciphertext = sealApplication(plaintext, for: target, crypto: crypto) else {
                NexusDiagnostics.record(.mlsEncryptFailed, result: "failed",
                                        fields: [.chatID: chatID, .kind: "text",
                                                 .errorClass: "encrypt_failed"])
                throw NXError.mls(CryptoBridge.lastError())
            }
            NexusDiagnostics.record(.mlsEncryptSuccess, fields: [
                .chatID: chatID,
                .kind: "text",
                .byteCount: String(ciphertext.count),
            ])
            let result = try await api.sendEnvelope(chatId: chatID,
                                                    clientMsgId: clientMsgId,
                                                    type: "mls_application",
                                                    payload: CiphertextPayload(ciphertextHex: ciphertext.hexString),
                                                    replyTo: replyTo)
            update(clientMsgId, in: chatID) { message in
                message.id = result.messageId
                message.seq = result.chatSeq
                message.status = .sent
            }
            if let scheduled { daily.remove(scheduled) }
            updatePreview(for: chatID, text: trimmed)
            NexusDiagnostics.record(.messageServerAccepted, fields: [
                .chatID: chatID,
                .messageID: result.messageId,
                .clientMessageID: clientMsgId,
                .chatSeq: String(result.chatSeq),
                .httpStatus: result.duplicate == true ? "200" : "201",
                .duplicate: result.duplicate == true ? "true" : "false",
                .kind: "text",
                .transport: "rest",
            ])
        } catch {
            update(clientMsgId, in: chatID) { $0.status = .failed }
            self.error = error.localizedDescription
            Haptics.error()
            NexusDiagnostics.error(.messageSendFailed, result: "failed", fields: [
                .chatID: chatID,
                .clientMessageID: clientMsgId,
                .kind: "text",
                .transport: "rest",
                .errorClass: "send_failed",
            ])
        }

        cache.saveMessages(messages[chatID] ?? [], for: chatID)
    }

    // MARK: - Действия с сообщением

    /// Правка перешифровывает текст и заменяет конверт той же строки. Сервер
    /// проверяет авторство, но не читает содержимое.
    func edit(_ message: ChatMessage, text: String, in chat: APIChat) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, message.media == nil else { return false }
        let target = actionChat(chat)
        let chatID = target.id
        do {
            try await ensureGroup(for: target)
            let payload = NXMessagePayload(text: trimmed, media: nil)
            let plaintext = try JSONEncoder().encode(payload)
            NexusDiagnostics.record(.mlsEncryptStarted, fields: [.chatID: chatID,
                                                                 .kind: "edit"])
            guard let crypto,
                  let ciphertext = sealApplication(plaintext, for: target, crypto: crypto) else {
                NexusDiagnostics.record(.mlsEncryptFailed, result: "failed",
                                        fields: [.chatID: chatID, .kind: "edit",
                                                 .errorClass: "encrypt_failed"])
                throw NXError.mls(CryptoBridge.lastError())
            }
            NexusDiagnostics.record(.mlsEncryptSuccess, fields: [
                .chatID: chatID,
                .kind: "edit",
                .byteCount: String(ciphertext.count),
            ])
            let updated = try await api.editMessage(chatId: chatID,
                                                    messageId: message.id,
                                                    payload: CiphertextPayload(ciphertextHex: ciphertext.hexString))
            update(message.id, in: chatID) { item in
                item.text = trimmed
                item.editedAt = updated.editedAt.flatMap { DateParsing.date(from: $0) } ?? Date()
            }
            cache.saveMessages(messages[chatID] ?? [], for: chatID)
            await refreshChats()
            Haptics.success()
            return true
        } catch {
            self.error = error.localizedDescription
            Haptics.error()
            return false
        }
    }

    func delete(_ message: ChatMessage, in chat: APIChat) async {
        let chatID = actionChat(chat).id
        do {
            try await api.deleteMessage(chatId: chatID, messageId: message.id)
            if var list = messages[chatID] {
                list.removeAll { $0.id == message.id }
                messages[chatID] = list
                cache.saveMessages(list, for: chatID)
            }
            await refreshChats()
            Haptics.tap()
        } catch {
            self.error = error.localizedDescription
            Haptics.error()
        }
    }

    /// Одна реакция на человека: повторный тап по тому же эмодзи снимает её.
    /// Сначала обновляем чип локально, затем подтверждаем сервером; ошибка
    /// возвращает список к серверной правде.
    func react(_ message: ChatMessage, emoji: String, in chat: APIChat) async {
        let chatID = actionChat(chat).id
        let mine = message.chips.first(where: { $0.me })?.emoji
        let removing = mine == emoji
        update(message.id, in: chatID) { item in
            var chips = item.reactions ?? []
            applyReactionChips(&chips, userId: userId ?? "", emoji: emoji,
                               previous: mine ?? "", action: removing ? "remove" : "set")
            item.reactions = chips
        }
        do {
            let updated = removing
                ? try await api.removeReaction(chatId: chatID, messageId: message.id)
                : try await api.setReaction(chatId: chatID, messageId: message.id, emoji: emoji)
            update(message.id, in: chatID) { $0.reactions = updated }
            cache.saveMessages(messages[chatID] ?? [], for: chatID)
        } catch {
            self.error = error.localizedDescription
            update(message.id, in: chatID) { $0.reactions = message.reactions }
        }
    }

    /// Пересылка: медиа скачивается, расшифровывается и загружается заново.
    /// Отдать чужой ключ в другой чат нельзя — blob авторизован по участникам
    /// исходного чата, поэтому «переслать ссылку» здесь не работает.
    func forward(_ message: ChatMessage, from sourceTitle: String,
                 fromVerified: Bool, to chat: APIChat) async {
        guard !message.isDeleted else { return }
        if let media = message.media {
            do {
                let file = try await MediaStore.shared.file(for: media)
                var draft: NXMediaDraft?
                switch media.kind {
                // Стикер пересылается стикером: та же квадратная обрезка,
                // иначе он приедет в чужой чат обычной фотографией.
                case .photo, .sticker:
                    if let image = UIImage(contentsOfFile: file.path) {
                        draft = media.kind == .sticker ? MediaImport.sticker(image)
                                                       : MediaImport.image(image)
                    }
                case .video, .videoNote:
                    draft = await MediaImport.video(from: file, name: media.name,
                                                    kind: media.kind == .videoNote ? .videoNote : .video)
                case .document, .audio, .voice:
                    // Имя и MIME берём из вложения, а не из кэш-пути: на
                    // диске файл лежит как <media_id>.<ext>, и без этого
                    // получатель видел бы вместо названия идентификатор.
                    draft = MediaImport.document(from: file,
                                                 name: media.name,
                                                 mime: media.mime)
                }
                if let draft {
                    await sendMedia([draft], caption: message.text, to: chat)
                    return
                }
            } catch {
                self.error = "Не удалось подготовить вложение к пересылке"
                return
            }
        }
        guard !message.text.isEmpty else { return }
        await send(message.text, to: chat, forwardedFrom: sourceTitle,
                   forwardedVerified: fromVerified)
    }

    func togglePin(_ chat: APIChat) async {
        let target = actionChat(chat)
        guard !isDraftChat(target.id) || draftCanonical[target.id] != nil else { return }
        let chatID = effectiveChatID(for: target)
        let pinned = !(chatModels[chatID]?.pinned ?? false)
        do {
            let updated = try await api.updateChat(chatId: chatID, pinned: pinned)
            chatModels[chatID] = updated
            if let index = chats.firstIndex(where: { $0.id == chatID }) {
                chats[index].pinned = updated.pinned ?? pinned
            }
            await refreshChats()
            Haptics.tap()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func toggleMute(_ chat: APIChat) async {
        let target = actionChat(chat)
        guard !isDraftChat(target.id) || draftCanonical[target.id] != nil else { return }
        let chatID = effectiveChatID(for: target)
        let muted = chatModels[chatID]?.isMuted ?? false
        do {
            let updated = try await api.updateChat(chatId: chatID,
                                                   mutedUntil: muted ? .some(nil)
                                                                     : .some(Self.muteUntil()))
            chatModels[chatID] = updated
            await refreshChats()
            Haptics.tap()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private static func muteUntil() -> String {
        let date = Calendar.current.date(byAdding: .hour, value: 8, to: Date()) ?? Date()
        return ISO8601DateFormatter().string(from: date)
    }

    // MARK: - Группы

    /// Коммиты, которые уже собраны, но ещё не доехали до сервера. Повторный
    /// add_member добавил бы второму листу того же человека ещё один, поэтому
    /// недоехавший коммит запоминается и переотправляется, а не пересобирается.
    private var pendingAdds: [String: (commit: String, welcome: String)] = [:]

    func createGroup(title: String, memberIds: [String]) async -> APIChat? {
        do {
            let chat = try await api.createGroup(title: title, memberIds: memberIds)
            chatModels[chat.id] = chat
            NexusDiagnostics.record(.chatCreated, fields: [
                .chatID: chat.id,
                .kind: "group",
                .direction: "out",
            ])
            await refreshChats()
            Haptics.success()
            return chat
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    func chatMembers(_ chat: APIChat) async -> [APIChatMember] {
        ((try? await api.chatMembers(chatId: chat.id)) ?? [])
            .sorted { lhs, rhs in
                if lhs.isOwner != rhs.isOwner { return lhs.isOwner }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
    }

    /// Создаёт MLS-группу, если её ещё нет, и догоняет ростер: у каждого
    /// участника должен быть лист, иначе он получит шифротекст, который не
    /// сможет прочитать.
    func prepareGroup(_ chat: APIChat) async {
        guard chat.type == "group" else { return }
        // Рядовой участник входит по welcome от того, кто его добавил. Пока
        // welcome не доехал, группы на устройстве нет — но это не ошибка,
        // и пугать человека алертом при открытии чата не за что.
        let manager = chat.myRole == "owner" || chat.myRole == "admin"
        if !manager, crypto?.epoch(groupId: chat.id) == nil { return }
        do {
            try await ensureGroup(for: chat)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func addMember(userId: String, to chat: APIChat) async -> Bool {
        guard !chat.isSaved else { return false }
        guard let crypto else { return false }
        do {
            try await ensureGroup(for: chat)
            let key = chat.id + ":" + userId
            if let pending = pendingAdds[key] {
                _ = try await api.addChatMember(chatId: chat.id, userId: userId,
                                                commit: pending.commit, welcome: pending.welcome)
                pendingAdds[key] = nil
                await refreshChats()
                return true
            }

            let previousEpoch = crypto.epoch(groupId: chat.id)
            // Строгий ростер: ошибка чтения — это ошибка, а не «листов нет».
            let leaves = try crypto.memberLeavesStrict(groupId: chat.id)
            let known = Set(leaves.map(\.identity))
            var addition: (commit: String, welcome: String)?
            // Один лист на устройство. Сервер выдаёт keypackage по одному и
            // помечает его использованным, поэтому цикл конечен.
            for _ in 0..<6 {
                guard let kp = try? await api.keyPackageWithDevice(userId: userId) else { break }
                if known.contains(kp.deviceId) { continue }
                guard let added = crypto.addMember(groupId: chat.id, keyPackage: kp.package) else { break }
                addition = (added.commit.base64EncodedString(), added.welcome.base64EncodedString())
                break
            }
            guard let addition else {
                self.error = "У собеседника нет свободного ключа устройства"
                return false
            }
            // add_member двигает epoch: активный звонок обязан ротировать ключ.
            notifyMLSEpochChanged(chatId: chat.id, previous: previousEpoch)
            pendingAdds[key] = addition
            _ = try await api.addChatMember(chatId: chat.id, userId: userId,
                                            commit: addition.commit, welcome: addition.welcome)
            pendingAdds[key] = nil
            await refreshChats()
            Haptics.success()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Удаление участника: сначала коммиты на каждый его лист, потом ростер.
    /// Пока ростер открыт, отправитель ещё имеет право писать в чат.
    func removeMember(_ member: APIChatMember, from chat: APIChat) async -> Bool {
        guard !chat.isSaved else { return false }
        guard let crypto else { return false }
        do {
            let ids = Set(member.deviceIds ?? [])
            // Строгий ростер: ошибка чтения не должна выглядеть как «листов нет».
            let leaves = try crypto.memberLeavesStrict(groupId: chat.id)
            for leaf in leaves where ids.contains(leaf.identity) {
                let epochBeforeRemove = crypto.epoch(groupId: chat.id)
                guard let commit = crypto.removeMember(groupId: chat.id, leafIndex: leaf.leafIndex) else { continue }
                // remove_member двигает локальную epoch ещё до отправки commit:
                // ключ звонка обязан ротироваться до продолжения разговора.
                notifyMLSEpochChanged(chatId: chat.id, previous: epochBeforeRemove)
                _ = try await api.sendEnvelope(chatId: chat.id,
                                               clientMsgId: UUID().uuidString.lowercased(),
                                               type: "mls_commit",
                                               payload: CommitPayload(commit: commit.base64EncodedString(),
                                                                      welcome: ""))
            }
            try await api.removeChatMember(chatId: chat.id, userId: member.userId, commit: nil)
            await refreshChats()
            Haptics.tap()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Выход из группы и удаление диалога — одна операция для пользователя:
    /// чат исчезает из списка, история на этом устройстве стирается.
    func leave(_ chat: APIChat) async -> Bool {
        guard !chat.isSaved else { return false }
        do {
            if chat.type == "group", let crypto, let myId = userId {
                let roster = (try? await api.chatMembers(chatId: chat.id)) ?? []
                let ids = Set(roster.first(where: { $0.userId == myId })?.deviceIds ?? [])
                if !ids.isEmpty {
                    // Строгий ростер: ошибка чтения — ошибка, а не «выходить не из чего».
                    let leaves = try crypto.memberLeavesStrict(groupId: chat.id)
                    for leaf in leaves where ids.contains(leaf.identity) {
                        let epochBeforeRemove = crypto.epoch(groupId: chat.id)
                        guard let commit = crypto.removeMember(groupId: chat.id, leafIndex: leaf.leafIndex) else { continue }
                        // Свой лист удалён: epoch сменилась, ключ звонка на этом
                        // устройстве больше не действителен.
                        notifyMLSEpochChanged(chatId: chat.id, previous: epochBeforeRemove)
                        _ = try await api.sendEnvelope(chatId: chat.id,
                                                       clientMsgId: UUID().uuidString.lowercased(),
                                                       type: "mls_commit",
                                                       payload: CommitPayload(commit: commit.base64EncodedString(),
                                                                              welcome: ""))
                    }
                }
            }
            try await api.deleteChat(chatId: chat.id, commit: nil)
            chatModels[chat.id] = nil
            messages[chat.id] = nil
            cache.removeMessages(for: chat.id)
            await refreshChats()
            Haptics.tap()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func rename(_ chat: APIChat, to title: String) async -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            let updated = try await api.renameChat(chatId: chat.id, title: trimmed)
            chatModels[chat.id] = updated
            await refreshChats()
            Haptics.success()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    // MARK: - Наборы стикеров (UserSavedPacks)

    /// Seed аккаунта для запечатывания packKey. На iOS он лежит в Keychain;
    /// nil — аккаунт ещё не привязан или ключ недоступен.
    var stickerLibrary: NXPublicLibrary? {
        guard let userId else { return nil }
        return NXPublicLibrary(api:api,owner:userId,seed:stickerAccountSeed,crypto:CryptoKitPrimitives())
    }
    private var stickerAccountSeed: Data? {
        DeviceIdentity.storedAccountKey()?.rawRepresentation
    }

    /// Синхронизирует личную коллекцию наборов с аккаунтом. Вызывается при
    /// открытии панели стикеров: на новом устройстве сохранённые наборы
    /// подтягиваются из UserSavedPacks.
    func syncStickerPacks() async {
        guard let userId else { return }
        _ = await StickerStore.shared.syncSavedPacks(api: api,
                                                     accountSeed: stickerAccountSeed,
                                                     userID: userId,
                                                     crypto: CryptoKitPrimitives())
    }

    /// Удаление набора из коллекции: сохранённый чужой набор убирается из
    /// аккаунта, свой — вместе с серверной копией. Локальная копия удаляется
    /// только после успеха (или если сервер уже не знает набор).
    func removeStickerPack(_ pack: StickerPack) async -> Bool {
        let store = StickerStore.shared
        guard !pack.builtIn else { return false }
        do {
            if pack.isSavedCollectionPack {
                try await api.stickerPackRemoveSaved(packID: pack.id)
            } else if pack.packKey != nil {
                try await api.stickerPackDelete(packID: pack.id)
            }
            _ = store.deletePack(pack.id)
            return true
        } catch let error as APIError where error.code == "not_found" {
            _ = store.deletePack(pack.id)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Метаданные набора для MLS-сообщения. Свой набор сначала публикуется
    /// (или обновляется) на сервере; встроенный — без сети. Ошибка публикации
    /// не отменяет отправку стикера: сообщение уйдёт с тем, что уже известно
    /// локально, а окно набора честно покажет недоступность.
    private func stickerPackRef(for pack: StickerPack?) async -> NXStickerPackRef? {
        guard let pack else { return nil }
        let store = StickerStore.shared
        if pack.isOwnedCustomPack, let userId {
            let name = me?.displayName ?? me?.username
            if let published = try? await store.publishPack(pack.id,
                                                            api: api,
                                                            accountSeed: stickerAccountSeed,
                                                            userID: userId,
                                                            author: name,
                                                            crypto: CryptoKitPrimitives()) {
                return store.packRef(for: published)
            }
        }
        return store.packRef(for: pack)
    }

    func sendSticker(_ url: URL, to chat: APIChat, pack: StickerPack? = nil) async {
        guard let data = try? Data(contentsOf: url),
              let image = UIImage(data: data),
              let draft = MediaImport.sticker(image) else { return }
        let ref = await stickerPackRef(for: pack)
        await sendMedia([draft], caption: "", to: chat, stickerPack: ref)
    }

    /// Общий расчёт чипов: его используют и оптимистичный тап, и событие с
    /// сервера, поэтому счётчики не расходятся между устройствами.
    private func applyReactionChips(_ chips: inout [APIReaction], userId: String,
                                    emoji: String, previous: String, action: String) {
        if !previous.isEmpty {
            adjustChip(&chips, emoji: previous, delta: -1, mine: userId == self.userId ? false : nil)
        }
        if action == "set", !emoji.isEmpty {
            adjustChip(&chips, emoji: emoji, delta: 1, mine: userId == self.userId ? true : nil)
        }
    }

    private func adjustChip(_ chips: inout [APIReaction], emoji: String, delta: Int, mine: Bool?) {
        guard let index = chips.firstIndex(where: { $0.emoji == emoji }) else {
            if delta > 0 {
                chips.append(APIReaction(emoji: emoji, count: 1, me: mine ?? false))
            }
            return
        }
        let count = chips[index].count + delta
        if count <= 0 {
            chips.remove(at: index)
            return
        }
        chips[index] = APIReaction(emoji: emoji, count: count, me: mine ?? chips[index].me)
    }

    // MARK: - Медиа

    /// Each draft becomes its own message, in the order it was picked. A caption
    /// belongs to the first one, which is how a multi-photo send reads in a
    /// chat: one line of text, then the rest of the frames.
    func sendMedia(_ drafts: [NXMediaDraft], caption: String, to chat: APIChat,
                   stickerPack: NXStickerPackRef? = nil, onQueued: (() -> Void)? = nil) async {
        guard !drafts.isEmpty else { return }
        // Медиа — такое же первое реальное действие, как текст: только здесь
        // черновик превращается в серверный чат и MLS-группу.
        guard let target = await canonicalChatForAction(chat) else { return }
        let chatID = target.id
        let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        // Фото — единственный вид, для которого сервер понимает отдельное
        // «отправляет фото…». Индикатор живёт, пока идут все загрузки пакета,
        // и снимается после последней; для видео/файлов его не выдумываем.
        let includesPhoto = drafts.contains { $0.kind == .photo }
        if includesPhoto { beginSendingPhoto(chatID: chatID) }
        defer {
            if includesPhoto { endSendingPhoto(chatID: chatID) }
        }
        for (index, draft) in drafts.enumerated() {
            let clientMsgId = UUID().uuidString.lowercased()
            let media = NXMedia(mediaId: UUID().uuidString.lowercased(),
                                kind: draft.kind,
                                name: draft.name,
                                mime: draft.mime,
                                size: draft.size,
                                width: draft.width,
                                height: draft.height,
                                duration: draft.duration,
                                waveform: draft.waveform,
                                thumbnail: draft.thumbnail,
                                localPath: draft.localURL.path)
            let pending = ChatMessage(id: clientMsgId,
                                      chatId: chatID,
                                      seq: 0,
                                      senderId: me?.id ?? "",
                                      text: index == 0 ? trimmed : "",
                                      createdAt: Date(),
                                      status: .sending,
                                      media: media,
                                      uploadProgress: 0,
                                      stickerPack: stickerPack)
            messages[chatID, default: []].append(pending)
            if index == 0 { onQueued?() }
            cache.saveMessages(messages[chatID] ?? [], for: chatID)
            updatePreview(for: chatID, text: index == 0 && !trimmed.isEmpty
                          ? trimmed : media.kind.title)
            Haptics.tap()
            NexusDiagnostics.record(.messageSendStarted, fields: [
                .chatID: chatID,
                .clientMessageID: clientMsgId,
                .kind: "media",
                .transport: "rest",
            ])

            let task = Task { await self.uploadAndSend(clientMsgId: clientMsgId,
                                                       media: media,
                                                       text: pending.text,
                                                       chat: target,
                                                       stickerPack: stickerPack) }
            uploadTasks[clientMsgId] = task
            await task.value
        }
    }

    private func uploadAndSend(clientMsgId: String, media initial: NXMedia,
                               text: String, chat: APIChat,
                               stickerPack: NXStickerPackRef? = nil) async {
        defer { uploadTasks[clientMsgId] = nil }
        do {
            try Task.checkCancellation()
            try await ensureGroup(for: chat)
            var media = initial
            if media.attachmentId == nil {
                media = try await upload(media, chat: chat, clientMsgId: clientMsgId)
            }
            try Task.checkCancellation()

            let payload = NXMessagePayload(v: 2,
                                           text: text.isEmpty ? nil : text,
                                           media: media.wire,
                                           stickerPack: stickerPack)
            let data = try JSONEncoder().encode(payload)
            NexusDiagnostics.record(.mlsEncryptStarted, fields: [.chatID: chat.id,
                                                                 .kind: "media"])
            guard let crypto,
                  let ciphertext = sealApplication(data, for: chat, crypto: crypto) else {
                NexusDiagnostics.record(.mlsEncryptFailed, result: "failed",
                                        fields: [.chatID: chat.id, .kind: "media",
                                                 .errorClass: "encrypt_failed"])
                throw NXError.mls(CryptoBridge.lastError())
            }
            NexusDiagnostics.record(.mlsEncryptSuccess, fields: [
                .chatID: chat.id,
                .kind: "media",
                .byteCount: String(ciphertext.count),
            ])
            let result = try await api.sendEnvelope(
                chatId: chat.id,
                clientMsgId: clientMsgId,
                type: "mls_application",
                payload: CiphertextPayload(ciphertextHex: ciphertext.hexString))
            try Task.checkCancellation()
            update(clientMsgId, in: chat.id) { message in
                message.id = result.messageId
                message.seq = result.chatSeq
                message.status = .sent
                message.uploadProgress = nil
                message.media = media
            }
            updatePreview(for: chat.id, text: text.isEmpty ? media.kind.title : text)
            NexusDiagnostics.record(.messageServerAccepted, fields: [
                .chatID: chat.id,
                .messageID: result.messageId,
                .clientMessageID: clientMsgId,
                .chatSeq: String(result.chatSeq),
                .httpStatus: result.duplicate == true ? "200" : "201",
                .duplicate: result.duplicate == true ? "true" : "false",
                .kind: "media",
                .transport: "rest",
            ])

            // The file this device sent is already plaintext on disk; keep it
            // in the media cache so tapping the bubble does not download it
            // back. The encrypted intermediate has no further use.
            if let path = media.localPath {
                MediaStore.shared.adopt(URL(fileURLWithPath: path), for: media)
            }
            MediaOutbox.remove(media.cipherPath)
            if var list = messages[chat.id],
               let index = list.firstIndex(where: { $0.id == result.messageId }) {
                list[index].media?.localPath = nil
                list[index].media?.cipherPath = nil
                list[index].media?.uploadId = nil
                messages[chat.id] = list
            }
        } catch is CancellationError {
            // cancel() has already removed the bubble and aborted the upload.
        } catch {
            update(clientMsgId, in: chat.id) {
                $0.status = .failed
                $0.uploadProgress = nil
            }
            self.error = error.localizedDescription
            Haptics.error()
            NexusDiagnostics.error(.messageSendFailed, result: "failed", fields: [
                .chatID: chat.id,
                .clientMessageID: clientMsgId,
                .kind: "media",
                .transport: "rest",
                .errorClass: "send_failed",
            ])
        }
        cache.saveMessages(messages[chat.id] ?? [], for: chat.id)
    }

    private func upload(_ initial: NXMedia, chat: APIChat, clientMsgId: String) async throws -> NXMedia {
        var media = initial
        guard let localPath = media.localPath,
              FileManager.default.fileExists(atPath: localPath) else {
            throw NXMediaError.missingFile
        }
        var key = media.key
        var prefix = media.noncePrefix
        if key.count != 32 || prefix.count != 4 {
            key = NXMediaCipher.randomKey()
            prefix = NXMediaCipher.randomNoncePrefix()
            media.key = key
            media.noncePrefix = prefix
        }

        // The key and nonce are chosen once. Re-encrypting after a restart
        // therefore produces byte-identical ciphertext, and chunks the server
        // already has stay valid.
        let cipherURL = MediaOutbox.cipherURL(mediaId: media.mediaId)
        if !FileManager.default.fileExists(atPath: cipherURL.path) || media.cipherSHA256.isEmpty {
            updateProgress(clientMsgId, in: chat.id, 0.02)
            let plain = URL(fileURLWithPath: localPath)
            let mediaId = media.mediaId
            let chatId = chat.id
            let result = try await Task.detached(priority: .userInitiated) {
                try NXMediaCipher.encrypt(fileAt: plain, mediaId: mediaId, to: cipherURL,
                                          key: key, noncePrefix: prefix) { value in
                    Task { @MainActor [weak self] in
                        self?.updateProgress(clientMsgId, in: chatId, value * 0.15)
                    }
                }
            }.value
            media.key = result.key
            media.noncePrefix = result.noncePrefix
            media.cipherSHA256 = result.sha256
            media.size = result.plaintextSize
            media.cipherPath = cipherURL.path
            update(clientMsgId, in: chat.id) { $0.media = media }
            cache.saveMessages(messages[chat.id] ?? [], for: chat.id)
        }

        let cipherSize = Self.fileSize(cipherURL)
        guard cipherSize > 0 else { throw NXMediaError.emptyFile }
        let chunkSize = NXMediaLimits.chunkSize
        let total = Int((cipherSize + Int64(chunkSize) - 1) / Int64(chunkSize))
        var uploadId = media.uploadId
        var received = Set<Int>()

        if let existing = uploadId {
            let state = try await UploadState.resumable(id: existing, bytes: cipherSize,
                                                        chunkSize: chunkSize, count: total) {
                try await self.api.uploadStatus(uploadId: existing)
            }
            switch state?.status {
            case "open":
                received = Set(state?.receivedChunks ?? [])
            case "complete":
                // The blob was assembled before the connection broke. Complete
                // again to recover its attachment id without re-uploading.
                let receipt = try await api.completeUpload(uploadId: existing)
                try media.completeAttachment(id: receipt.attachmentId, storedBytes: receipt.size,
                                             storedDigest: receipt.sha256, encryptedBytes: cipherSize)
                update(clientMsgId, in: chat.id) { $0.media = media; $0.uploadProgress = 1 }
                return media
            default:
                uploadId = nil
            }
        }

        if uploadId == nil {
            let started = try await api.initUpload(chatId: chat.id,
                                                   size: cipherSize,
                                                   chunkSize: chunkSize,
                                                   totalChunks: total,
                                                   sha256: media.cipherSHA256,
                                                   kind: media.kind.uploadKind)
            uploadId = started.uploadId
            media.uploadId = uploadId
            update(clientMsgId, in: chat.id) { $0.media = media }
            cache.saveMessages(messages[chat.id] ?? [], for: chat.id)
        }
        guard let uploadId else { throw NXMediaError.corrupt("сервер не выдал upload id") }

        for index in 1...total where !received.contains(index) {
            try Task.checkCancellation()
            let data = try Self.readChunk(cipherURL, index: index, chunkSize: chunkSize)
            try await api.uploadChunk(uploadId: uploadId, index: index, data: data)
            updateProgress(clientMsgId, in: chat.id,
                           0.15 + 0.8 * Double(index) / Double(total))
        }

        let receipt = try await api.completeUpload(uploadId: uploadId)
        try media.completeAttachment(id: receipt.attachmentId, storedBytes: receipt.size,
                                     storedDigest: receipt.sha256, encryptedBytes: cipherSize)
        update(clientMsgId, in: chat.id) { $0.media = media; $0.uploadProgress = 1 }
        return media
    }

    func cancel(_ message: ChatMessage, in chat: APIChat) async {
        guard message.status == .sending, let media = message.media else { return }
        uploadTasks[message.id]?.cancel()
        uploadTasks[message.id] = nil
        if let uploadId = media.uploadId {
            try? await api.abortUpload(uploadId: uploadId)
        }
        MediaOutbox.remove(media.localPath)
        MediaOutbox.remove(media.cipherPath)
        let chatID = actionChat(chat).id
        messages[chatID]?.removeAll { $0.id == message.id }
        cache.saveMessages(messages[chatID] ?? [], for: chatID)
        Haptics.tap()
    }

    private func updateProgress(_ clientMsgId: String, in chatId: String, _ value: Double) {
        guard var list = messages[chatId],
              let index = list.firstIndex(where: { $0.id == clientMsgId }) else { return }
        list[index].uploadProgress = min(1, max(0, value))
        messages[chatId] = list
    }

    private static func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private static func readChunk(_ url: URL, index: Int, chunkSize: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64((index - 1) * chunkSize))
        guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else {
            throw NXMediaError.corrupt("блок \(index) не читается")
        }
        return data
    }

    func retry(_ message: ChatMessage, in chat: APIChat) async {
        guard message.status == .failed else { return }
        guard let target = await canonicalChatForAction(chat) else { return }
        let chatID = target.id
        if let media = message.media {
            update(message.id, in: chatID) {
                $0.status = .sending
                $0.uploadProgress = 0
            }
            cache.saveMessages(messages[chatID] ?? [], for: chatID)
            let task = Task { await self.uploadAndSend(clientMsgId: message.id,
                                                       media: media,
                                                       text: message.text,
                                                       chat: target,
                                                       stickerPack: message.stickerPack) }
            uploadTasks[message.id] = task
            return
        }
        messages[chatID]?.removeAll { $0.id == message.id }
        await send(message.text, to: target,
                   replyTo: message.replyTo,
                   forwardedFrom: message.forwardedFrom,
                   forwardedVerified: message.forwardedVerified,
                   reusingId: message.id)
    }

    private func update(_ id: String, in chatId: String, _ transform: (inout ChatMessage) -> Void) {
        guard var list = messages[chatId],
              let index = list.firstIndex(where: { $0.id == id })
        else { return }
        transform(&list[index])
        messages[chatId] = list
    }

    private func updatePreview(for chatId: String, text: String) {
        guard let index = chats.firstIndex(where: { $0.id == chatId }) else { return }
        chats[index].preview = text
        chats[index].date = Date()
        guard !chats[index].pinned else { return }
        let item = chats.remove(at: index)
        chats.insert(item, at: chats.firstIndex(where: { !$0.pinned }) ?? chats.endIndex)
    }

    /// Готовность группы доказывается фактическим ростером: в ней должны
    /// быть наше устройство и конкретное устройство собеседника, полученное
    /// из KeyPackage. UserDefaults-маркер — только подсказка: при его потере
    /// состав группы всё равно доказывает собеседника, а ошибка чтения
    /// ростера остаётся ошибкой, а не «пустым составом».
    private func peerDeviceKey(_ chatId: String) -> String { "mls-peer-device-\(chatId)" }

    private func peerMarker(_ chatId: String) -> String? {
        UserDefaults.standard.string(forKey: peerDeviceKey(chatId))
    }

    /// Фактический ростер из строгого API. Ошибку чтения пробрасываем: пустить
    /// её как «участников нет» значило бы снова добавлять уже добавленного
    /// собеседника и получать DuplicateSignatureKey от криптоядра.
    private func rosterIdentities(_ chatId: String) throws -> [String] {
        guard let crypto else { throw NXError.mls("криптоядро недоступно") }
        return try MLSGroupRoster.read(chatId: chatId) { try crypto.memberIdentities(groupId: $0) }
    }

    private func groupIsUsable(_ chatId: String) throws -> Bool {
        guard let crypto,
              let own = identity?.deviceId,
              crypto.epoch(groupId: chatId) != nil
        else { return false }
        let members = try rosterIdentities(chatId)
        switch MLSGroupRoster.readiness(members: members,
                                        ownDeviceId: own,
                                        peerMarker: peerMarker(chatId)) {
        case .ready(let peer, let remember):
            // Маркер потерян (обновление/переустановка): собеседника вывели
            // из фактического состава, запомним его, чтобы не проверять заново
            // каждый раз.
            if remember { rememberPeerDevice(chatId, peer) }
            return true
        case .ownDeviceMissing, .peerNotConfirmed:
            return false
        }
    }

    private func rememberPeerDevice(_ chatId: String, _ deviceId: String) {
        UserDefaults.standard.set(deviceId, forKey: peerDeviceKey(chatId))
    }

    /// После Welcome/Commit состав уже известен: запоминаем второе устройство,
    /// чтобы следующая отправка не пыталась добавить его повторно. Ошибка
    /// чтения не выдумывает состав — входящее сообщение уже расшифровано, а
    /// готовность к отправке перепроверяется по ростеру при следующем send.
    private func rememberPeerFromMembers(_ chatId: String) {
        guard let crypto,
              let own = identity?.deviceId,
              peerMarker(chatId) == nil
        else { return }
        let members: [String]
        do {
            members = try crypto.memberIdentities(groupId: chatId)
        } catch {
            NexusLog.error("memberIdentities(\(chatId)): \(error.localizedDescription)")
            return
        }
        guard let peer = members.first(where: { $0 != own }) else { return }
        rememberPeerDevice(chatId, peer)
    }

    /// Одна установка MLS-группы на чат. Параллельные отправки (текст + фото,
    /// повтор после ошибки) иначе одновременно вызывают create_group и
    /// add_member: второй Commit получает DuplicateSignatureKey, а сообщение
    /// помечается ошибкой, хотя группа уже собрана.
    private var groupSetupTasks: [String: Task<Void, Error>] = [:]

    private func ensureGroup(for chat: APIChat) async throws {
        // Notes use the account key, even when the first device is offline.
        if chat.isSaved { return }
        // Групповые чаты собирает ensureGroupRoster: у них другая логика
        // готовности (менеджер догоняет состав), и ранний «готово» пропустил
        // бы её.
        if chat.type != "group", try groupIsUsable(chat.id) { return }
        if let running = groupSetupTasks[chat.id] {
            try await running.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            try await self.establishGroup(for: chat)
        }
        groupSetupTasks[chat.id] = task
        defer { groupSetupTasks[chat.id] = nil }
        try await task.value
    }

    /// Ensures a direct chat has a usable MLS group before a call. With the
    /// rekey-reset protocol either participant may create a fresh group; the
    /// peer adopts the newer reset commit.
    func prepareCallGroup(for chat: APIChat) async {
        guard chat.type == "direct" else { return }
        do {
            try await ensureGroup(for: chat)
        } catch {
            NexusLog.error("call mls group: \(error.localizedDescription)")
        }
    }

    private func establishGroup(for chat: APIChat) async throws {
        guard let crypto else { throw NXError.mls("криптоядро недоступно") }
        if chat.type == "group" {
            try await ensureGroupRoster(chat)
            return
        }
        guard let own = identity?.deviceId else {
            throw NXError.mls("нет идентичности этого устройства")
        }

        // Группа могла остаться с прошлой попытки, когда у собеседника ещё не
        // было KeyPackage. Тогда её нужно дополнить, а не создавать заново:
        // create_group для существующей группы вернёт ошибку. Параллельного
        // создания нет: ensureGroup сериализует установку по чату.
        if crypto.epoch(groupId: chat.id) == nil, chat.type == "direct" {
            // Своя MLS-группа в личном чате — fork, если создатель уже
            // прислал свою. Сначала ищем его Welcome в истории (только
            // mls_commit; application/NXEK не тратим) и входим, если он есть.
            await bootstrapDirectGroupFromHistory(chat)
        }

        var createdGroup = false
        if crypto.epoch(groupId: chat.id) == nil {
            // Не-создатель не создаёт параллельную группу: пока Welcome
            // создателя не пришёл/не найден, честно ждём его. Старый сервер
            // (created_by == nil) и сам создатель — как раньше.
            if chat.type == "direct",
               !MLSChat.mayCreateDirectGroup(createdBy: chat.createdBy,
                                             localUserId: userId ?? "") {
                throw NXError.mls("MLS-группа ещё не создана создателем чата")
            }
            let previousEpoch = crypto.epoch(groupId: chat.id)
            guard crypto.createGroup(chat.id) else {
                throw NXError.mls("create_group: \(CryptoBridge.lastError())")
            }
            createdGroup = true
            notifyMLSEpochChanged(chatId: chat.id, previous: previousEpoch)
        }

        // Фактический ростер читается ДО add_member. Если собеседник уже
        // внутри (например, маркер `mls-peer-device-*` потерян при обновлении),
        // группа готова: повторный add_member даёт DuplicateSignatureKey и
        // раньше приводил к ложному «собеседник не подтверждён (участники: )».
        let roster = try rosterIdentities(chat.id)
        switch MLSGroupRoster.readiness(members: roster,
                                        ownDeviceId: own,
                                        peerMarker: peerMarker(chat.id)) {
        case .ready(let peer, let remember):
            if remember { rememberPeerDevice(chat.id, peer) }
            return
        case .ownDeviceMissing:
            throw NXError.mls(MLSGroupRoster.ownDeviceMissingProblem(ownDeviceId: own,
                                                                     members: roster))
        case .peerNotConfirmed:
            break
        }

        guard let peerId = chat.peer?.id else {
            throw NXError.mls("у диалога нет собеседника")
        }
        let keyPackage = try await api.keyPackageWithDevice(userId: peerId)
        // Собеседник мог быть уже добавлен, а маркер — потерян или указывать
        // на прежнее устройство. Тогда add/commit не нужны: доказывает это
        // фактический ростер, а не ошибка add_member.
        if MLSGroupRoster.alreadyPresent(members: roster, deviceId: keyPackage.deviceId) {
            rememberPeerDevice(chat.id, keyPackage.deviceId)
            return
        }

        // Пока запрашивался KeyPackage, в группу мог прийти Commit: ростер
        // перечитывается прямо перед add_member, иначе добавляли бы устройство,
        // которое уже внутри.
        let freshRoster = try rosterIdentities(chat.id)
        if MLSGroupRoster.alreadyPresent(members: freshRoster, deviceId: keyPackage.deviceId) {
            rememberPeerDevice(chat.id, keyPackage.deviceId)
            return
        }

        let previousAddEpoch = crypto.epoch(groupId: chat.id)
        var addition = crypto.addMember(groupId: chat.id, keyPackage: keyPackage.package)
        if addition != nil {
            // add_member двигает epoch сразу, ещё до отправки commit.
            notifyMLSEpochChanged(chatId: chat.id, previous: previousAddEpoch)
        } else {
            let failure = CryptoBridge.lastError()
            // Группа потерялась между create_group и add_member (сбой записи
            // состояния). Пересоздаём и добавляем ещё раз — только если
            // группы действительно нет. Ключи и состояние не удаляем.
            if failure.contains("unknown group"), crypto.epoch(groupId: chat.id) == nil {
                let beforeRetryCreate = crypto.epoch(groupId: chat.id)
                guard crypto.createGroup(chat.id) else {
                    throw NXError.mls("create_group: \(CryptoBridge.lastError())")
                }
                createdGroup = true
                notifyMLSEpochChanged(chatId: chat.id, previous: beforeRetryCreate)
                let beforeRetryAdd = crypto.epoch(groupId: chat.id)
                addition = crypto.addMember(groupId: chat.id, keyPackage: keyPackage.package)
                if addition != nil {
                    notifyMLSEpochChanged(chatId: chat.id, previous: beforeRetryAdd)
                }
            }
            if addition == nil {
                // DuplicateSignatureKey сам по себе ничего не доказывает —
                // доказывает только фактический ростер. Ошибка его чтения
                // тоже пробрасывается наружу, а не выдаётся за пустой состав.
                let actual = try rosterIdentities(chat.id)
                if MLSGroupRoster.alreadyPresent(members: actual, deviceId: keyPackage.deviceId),
                   actual.contains(own) {
                    rememberPeerDevice(chat.id, keyPackage.deviceId)
                    return
                }
                let reason = failure.isEmpty ? "неизвестная ошибка" : failure
                throw NXError.mls("add_member: \(reason) (участники: \(MLSGroupRoster.description(actual)))")
            }
        }

        guard let addition else {
            throw NXError.mls("add_member: \(CryptoBridge.lastError())")
        }

        // Commit отправляется только после того, как фактический ростер
        // подтвердил и собеседника, и наше устройство: успешный вызов
        // add_member доказательством не является.
        let verified = try rosterIdentities(chat.id)
        if let problem = MLSGroupRoster.postAddProblem(members: verified,
                                                       ownDeviceId: own,
                                                       peerDeviceId: keyPackage.deviceId) {
            throw NXError.mls(problem)
        }
        rememberPeerDevice(chat.id, keyPackage.deviceId)

        // Сервер принимает только MLS-типы, поэтому commit и welcome едут
        // одним конвертом: commit — участникам, welcome — новому устройству.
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

        guard try groupIsUsable(chat.id) else {
            throw NXError.mls("после add_member в группе всё ещё нет собеседника")
        }
    }

    /// Сколько страниц истории (по 50 сообщений) просматривается в поиске
    /// Welcome создателя перед созданием своей MLS-группы личного диалога.
    private static let directGroupBootstrapMaxPages = 20

    /// Поднимает каноническую MLS-группу личного диалога из серверной истории
    /// ДО create_group. Читаются только `mls_commit` в `chat_seq` ASC:
    /// application/NXEK не расшифровываются, их одноразовые ключи не
    /// расходуются. Ошибка сети/страницы не валит отправку: после попытки
    /// политика в establishGroup сама решит, можно ли создавать группу.
    /// Успешно применённые элементы помечаются штатно (handled/appliedCommitSeq),
    /// чтобы последующий merge истории не гонял их через MLS повторно.
    private func bootstrapDirectGroupFromHistory(_ chat: APIChat) async {
        guard chat.type == "direct", crypto?.epoch(groupId: chat.id) == nil else { return }
        var commits: [APIMessage] = []
        var seen = Set<String>()
        var before: Int64?
        var pages = 0
        while pages < Self.directGroupBootstrapMaxPages {
            let page: MessagesPage
            do {
                page = try await api.messages(chatId: chat.id, before: before)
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
        // Локальной группы нет, поэтому кэш обработанных id не должен мешать:
        // применяем заново, а неудачные/чужие commit'ы просто оставляем до
        // обычного merge истории.
        for item in MLSChat.chronological(commits) {
            if applyCommit(item, chatId: chat.id, chat: chat, transport: "rest") {
                if item.chatSeq > 0 {
                    appliedCommitSeq[chat.id] = max(appliedCommitSeq[chat.id] ?? 0,
                                                    item.chatSeq)
                }
                noteHandledEnvelope(item.id)
                noteProcessed(item, chatId: chat.id)
            }
        }
        persistHandledEnvelopes()
    }

    /// Группа собирается по ростеру: создатель добавляет каждого участника
    /// отдельным коммитом, потому что add_member двигает epoch и коммиты
    /// должны доехать по порядку. Догоняем только тех, кого в группе нет.
    private func ensureGroupRoster(_ chat: APIChat) async throws {
        guard let crypto else { throw NXError.mls("криптоядро недоступно") }
        let manager = chat.myRole == "owner" || chat.myRole == "admin"
        if crypto.epoch(groupId: chat.id) == nil {
            // Своя группа вместо той, в которую звали, — это вторая,
            // параллельная: ключи у неё другие, и переписка перестанет
            // читаться у обеих сторон. Поэтому создаёт группу только тот,
            // кто вправе звать, остальные входят по welcome.
            guard manager else { throw NXError.mls("ждём приглашения в группу") }
            let previousEpoch = crypto.epoch(groupId: chat.id)
            guard crypto.createGroup(chat.id) else {
                throw NXError.mls("create_group: \(CryptoBridge.lastError())")
            }
            notifyMLSEpochChanged(chatId: chat.id, previous: previousEpoch)
        }
        let expected = max(chat.memberCount ?? 0, 1)
        // Строгий состав: ошибка чтения — это ошибка, а не «группа пуста» и не
        // повод звать всех заново. Этот же состав — известный ростер для
        // догоняющих add_member.
        let current = try rosterIdentities(chat.id)
        if current.count >= expected { return }
        // Догоняет ростер только владелец или админ: у остальных нет права
        // звать людей, а лишний коммит развёл бы epoch.
        guard manager else { return }

        let roster = try await api.chatMembers(chatId: chat.id)
        let known = Set(current)
        for member in roster where member.userId != userId {
            let devices = Set(member.deviceIds ?? [])
            if !devices.isDisjoint(with: known) { continue }
            guard let kp = try? await api.keyPackageWithDevice(userId: member.userId),
                  !known.contains(kp.deviceId) else { continue }
            let epochBeforeAdd = crypto.epoch(groupId: chat.id)
            guard let addition = crypto.addMember(groupId: chat.id, keyPackage: kp.package) else {
                // Ошибка add_member (включая DuplicateSignatureKey) сама по себе
                // ничего не доказывает: решение принимает фактический ростер,
                // а ошибка его чтения пробрасывается наружу.
                let actual = try rosterIdentities(chat.id)
                if MLSGroupRoster.alreadyPresent(members: actual, deviceId: kp.deviceId) {
                    continue
                }
                throw NXError.mls("add_member: \(CryptoBridge.lastError()) (участники: \(MLSGroupRoster.description(actual)))")
            }
            // Каждый add_member двигает epoch: активный звонок обязан
            // ротировать NXEK-ключ сразу, не дожидаясь остального ростера.
            notifyMLSEpochChanged(chatId: chat.id, previous: epochBeforeAdd)
            _ = try await api.sendEnvelope(chatId: chat.id,
                                           clientMsgId: UUID().uuidString.lowercased(),
                                           type: "mls_commit",
                                           payload: CommitPayload(commit: addition.commit.base64EncodedString(),
                                                                  welcome: addition.welcome.base64EncodedString()))
        }
    }

    // MARK: - Прочитанность

    /// Отмечает чат прочитанным. Вызывается только когда лента реально
    /// показана (Chat) или человек явно нажал «прочитано» в списке.
    ///
    /// Что именно можно отправить:
    ///   * максимум seq сообщений, которые клиент уже расшифровал и показал;
    ///   * если истории на устройстве ещё нет (явное действие из списка) —
    ///     серверный `last_seq` чата, то есть метаданные, а не непрочитанный
    ///     контент.
    ///
    /// Подавить запрос может только `last_read_seq`, подтверждённый сервером
    /// в этой сессии. Персистентный локальный маркер не используется: маркер
    /// впереди сервера навсегда заблокировал бы синхронизацию прочитанности.
    func markRead(_ chat: APIChat) async {
        guard phase == .signedIn else { return }
        // Черновик без серверного чата не имеет ни read receipt, ни unread.
        // После материализации экран ещё держит draft-снимок — операции идут
        // по каноническому id.
        let chatID = effectiveChatID(for: chat)
        guard !isDraftChat(chatID) else { return }
        let displayedMax = messages[chatID]?.map(\.seq).max() ?? 0
        // Рубеж — не только показанные сообщения, но и обработанные без
        // показа элементы (NXEK/commit/надгробие): сервер считает NXEK
        // непрочитанным, и без этого счётчик после звонка не гас бы никогда.
        let processedMax = MLSChat.readCursorCandidate(displayedMaxSeq: displayedMax,
                                                       handledMaxSeq: processedMaxSeq[chatID]) ?? 0
        let confirmed = serverReadSeq[chatID] ?? 0
        let chatLastSeq = chatModels[chatID]?.lastSeq ?? chat.lastSeq
        guard let target = NXReadReceiptPolicy.target(processedMaxSeq: processedMax,
                                                      chatLastSeq: chatLastSeq,
                                                      unresolvedMinSeq: unresolvedMinSeq(chatId: chatID),
                                                      serverConfirmed: confirmed) else {
            return
        }
        guard NXReadReceiptPolicy.shouldSend(target: target, serverConfirmed: confirmed) else {
            // Запрос не нужен. Счётчик гасим, только если сервер подтвердил
            // все обработанные сообщения: неразобранный MLS-элемент не должен
            // выглядеть прочитанным.
            if NXReadReceiptPolicy.unreadCanClear(serverLastRead: confirmed,
                                                  target: target,
                                                  processedMaxSeq: processedMax) {
                clearUnreadLocally(chatID: chatID)
            }
            return
        }
        do {
            let authoritative = try await api.sendReadReceipt(chatId: chatID, seq: target)
            serverReadSeq[chatID] = max(confirmed, authoritative)
            NexusDiagnostics.record(.readReceiptSent, fields: [
                .chatID: chatID,
                .chatSeq: String(target),
                .seq: String(authoritative),
                .transport: "rest",
            ])
            guard NXReadReceiptPolicy.clearsUnread(serverLastRead: authoritative,
                                                   target: target) else {
                // Сервер подтвердил не весь диапазон (не должно случаться:
                // он хранит GREATEST). Не рисуем «прочитано всё»: счётчик
                // поправит список чатов с сервера.
                await refreshChats()
                return
            }
            if NXReadReceiptPolicy.unreadCanClear(serverLastRead: authoritative,
                                                  target: target,
                                                  processedMaxSeq: processedMax) {
                clearUnreadLocally(chatID: chatID)
            }
        } catch {
            // Непрочитанные остаются: локальный маркер не двигаем, повтор
            // произойдёт при следующем показе чата.
        }
    }

    private func clearUnreadLocally(chatID: String) {
        if let index = chats.firstIndex(where: { $0.id == chatID }) {
            chats[index].unread = 0
        }
    }

    // MARK: Неразобранные MLS и барьер прочитанности

    /// Запоминает application, который не открылся. Такие сообщения не
    /// показываются пустым пузырём и не считаются прочитанными: самый старый
    /// из них ограничивает read receipt, пока commit/welcome не догрузится.
    private func noteUnresolved(_ item: APIMessage, chatId: String) {
        guard item.chatSeq > 0 else { return }
        unresolvedMLS[chatId, default: [:]][item.id] = item.chatSeq
    }

    /// Элемент разобран (расшифрован, отфильтрован как NXEK или уже известен).
    private func noteResolved(_ itemID: String, chatId: String) {
        unresolvedMLS[chatId]?.removeValue(forKey: itemID)
        if unresolvedMLS[chatId]?.isEmpty == true {
            unresolvedMLS[chatId] = nil
        }
    }

    /// MLS-элемент обработан (расшифрован, отфильтрован как NXEK, commit,
    /// надгробие, битый plaintext, своё нерасшифровываемое): в историю он
    /// больше не идёт и не должен повторно расходовать одноразовый ключ MLS.
    /// Набор ограничен и переживает перезапуск (ChatCache).
    private func noteHandledEnvelope(_ messageID: String) {
        guard !messageID.isEmpty else { return }
        handledEnvelopeIDs.insert(messageID)
        if handledEnvelopeIDs.count > 20_000 {
            handledEnvelopeIDs = Set(handledEnvelopeIDs.sorted().suffix(10_000))
        }
    }

    private func persistHandledEnvelopes() {
        cache.saveHandledIDs(handledEnvelopeIDs)
    }

    /// Элемент полностью обработан на этом устройстве (включая NXEK/commit/
    /// надгробие): его seq можно считать прочитанным. Crypto-провал сюда не
    /// попадает — он остаётся барьером `unresolvedMinSeq`.
    private func noteProcessed(_ item: APIMessage, chatId: String) {
        guard item.chatSeq > 0 else { return }
        processedMaxSeq[chatId] = max(processedMaxSeq[chatId] ?? 0, item.chatSeq)
    }

    private func unresolvedMinSeq(chatId: String) -> Int64? {
        unresolvedMLS[chatId]?.values.filter { $0 > 0 }.min()
    }

    // MARK: - Реалтайм

    /// Поднимает WebSocket-поток событий. Транспорт деградирует сам: если
    /// соединение не поднялось, чат всё равно работает через REST, а
    /// неподтверждённые события придут при следующем подключении.
    private func startRealtime() {
        guard realtime == nil, phase == .signedIn else { return }
        let client = RealtimeClient(api: api)
        realtime = client
        // Новый ACK-контракт: транспорт подтверждает событие только после
        // того, как приложение реально его применило. Неприменённый
        // MLS-конверт (пропущен commit/нет группы) не ACK-ится: клиент
        // восстановит историю REST-ом и повторит применение, иначе сообщение
        // потерялось бы навсегда.
        client.start(apply: { [weak self] event in
            guard let self else { return .drop }
            return await self.applyRealtimeResult(event)
        }, recover: { [weak self] event in
            guard let self else { return false }
            return await self.recoverRealtimeEvent(event)
        }, onConnectionChange: { _ in })

        // Присутствие и «печатает…» идут отдельным эфемерным сокетом: у них
        // нет seq и подтверждений, в последовательный outbox-поток они не
        // попадают. Ошибка этого канала не влияет на переписку — индикатор
        // под именем просто не появится.
        let presence = PresenceClient(api: api)
        presenceSocket = presence
        presence.start { [weak self] frame in
            guard let self else { return }
            await self.applyPresenceFrame(frame)
        } onTyping: { [weak self] frame in
            guard let self else { return }
            await self.applyTypingFrame(frame)
        } onConnectionChange: { [weak self] connected in
            guard let self else { return }
            Task { await self.handlePresenceConnection(connected) }
        }
    }

    /// Эфемерный сокет пропал — статусы под именами больше не подтверждены.
    /// Сокет поднялся снова — текущее состояние собеседников неизвестно:
    /// сервер присылает только переходы, поэтому перечитываем открытые
    /// диалоги через REST, а не ждём события, которого может не быть.
    private func handlePresenceConnection(_ connected: Bool) async {
        presenceSocketConnected = connected
        guard connected else {
            for task in presenceExpiry.values { task.cancel() }
            presenceExpiry = [:]
            presence = [:]
            return
        }
        // Сокет переподключился: если человек всё ещё печатает или пишет
        // голосовое, восстанавливаем индикатор, который не ушёл из-за
        // разрыва. Устаревшее намерение не отправляем — оно уже соврёт.
        if let current = outgoingTyping,
           Date().timeIntervalSince(current.lastActivity) <= typingIdleWindow * 2 {
            lastTypingFrameAt = Date()
            presenceSocket?.sendTyping(chatID: current.chatID, kind: current.kind)
        }
        // Не больше последних двадцати открытых диалогов: переподключение не
        // должно превращаться в веер запросов на весь список чатов.
        for userID in Array(presenceWatchlist.suffix(20)).reversed() {
            await loadPresence(for: userID)
        }
    }

    private func rememberPresenceWatch(_ userID: String) {
        presenceWatchlist.removeAll { $0 == userID }
        presenceWatchlist.append(userID)
        if presenceWatchlist.count > 30 {
            presenceWatchlist.removeFirst(presenceWatchlist.count - 30)
        }
    }

    // MARK: - Присутствие и набор текста

    /// Куда отправлять эфемерные кадры (typing/photo/voice): черновик без
    /// серверного чата не шлёт их вовсе (view-only не мутирует сервер), а после
    /// материализации — по каноническому id.
    private func ephemeralChatID(_ chatID: String) -> String? {
        if isDraftChat(chatID) { return draftCanonical[chatID] }
        return chatID
    }

    /// Исходящее «печатает…». Вызывается из композера на каждое изменение
    /// черновика; кадры уходят не чаще двух секунд, а через четыре секунды
    /// тишины состояние снимается и сервер гасит индикатор по своему сроку.
    func noteTyping(chatID: String) {
        guard phase == .signedIn, let targetID = ephemeralChatID(chatID) else { return }
        let now = Date()
        if var current = outgoingTyping, current.chatID == targetID, current.kind == "text" {
            current.lastActivity = now
            outgoingTyping = current
        } else {
            startOutgoingTyping(chatID: targetID, kind: "text", now: now)
        }
        if now.timeIntervalSince(lastTypingFrameAt) >= typingFrameInterval {
            lastTypingFrameAt = now
            presenceSocket?.sendTyping(chatID: targetID, kind: "text")
        }
        scheduleTypingIdle()
    }

    /// Началась запись голосового. Отправляем «записывает голосовое…» и
    /// продлеваем его, пока запись идёт; при остановке продление снимается.
    func beginRecording(chatID: String) {
        guard phase == .signedIn, let targetID = ephemeralChatID(chatID) else { return }
        let now = Date()
        startOutgoingTyping(chatID: targetID, kind: "voice", now: now)
        lastTypingFrameAt = now
        presenceSocket?.sendTyping(chatID: targetID, kind: "voice")
        startTypingRenewal(chatID: targetID)
    }

    /// Начался выбор/загрузка фото. Индикатор «отправляет фото…» живёт, пока
    /// человек выбирает и файл едет на сервер, и снимается после отправки.
    /// Источников может быть несколько (пикер + загрузка пакета) — считаем их.
    func beginSendingPhoto(chatID: String) {
        guard phase == .signedIn, let targetID = ephemeralChatID(chatID) else { return }
        photoActivityDepth += 1
        let now = Date()
        startOutgoingTyping(chatID: targetID, kind: "photo", now: now)
        lastTypingFrameAt = now
        presenceSocket?.sendTyping(chatID: targetID, kind: "photo")
        startTypingRenewal(chatID: targetID)
    }

    /// Снимает одно объявление фото-состояния. Индикатор гаснет только когда
    /// не осталось ни одного источника: загрузка следующего фото не должна
    /// обрывать «отправляет фото…» на середине пакета.
    func endSendingPhoto(chatID: String) {
        photoActivityDepth = max(0, photoActivityDepth - 1)
        guard photoActivityDepth == 0 else { return }
        guard let targetID = ephemeralChatID(chatID) else { return }
        guard let current = outgoingTyping,
              current.chatID == targetID,
              current.kind == "photo" else { return }
        endOutgoingTyping(chatID: targetID)
    }

    /// Явно завершает голос/фото/набор текста. Сервер понимает кадр
    /// `kind: "none"` как остановку и сразу убирает пузырь у собеседника —
    /// не нужно ждать expires_at. Если сокет сейчас не подключён, остановка
    /// останется в очереди и уйдёт после переподключения.
    func endOutgoingTyping(chatID: String? = nil) {
        guard let current = outgoingTyping else { return }
        if let chatID {
            guard let targetID = ephemeralChatID(chatID), current.chatID == targetID else { return }
        }
        outgoingTyping = nil
        outgoingTypingTask?.cancel()
        outgoingTypingTask = nil
        presenceSocket?.stopTyping(chatID: current.chatID)
    }

    /// Экран диалога закрылся: его эфемерное состояние не должно пережить
    /// сам экран. Входящий «печатает…» тоже убираем, не дожидаясь expires_at.
    func typingScreenClosed(chatID: String) {
        photoActivityDepth = 0
        endOutgoingTyping(chatID: chatID)
        clearTyping(chatID: chatID)
    }

    /// Приложение ушло в фон. Сокет может умереть незаметно, а эфемерные
    /// индикаторы к моменту возврата уже неактуальны: чистим их, чтобы шапка
    /// не показывала вчерашнее «печатает…».
    func applicationDidEnterBackground() {
        photoActivityDepth = 0
        endOutgoingTyping()
        for task in typingExpiry.values { task.cancel() }
        typingExpiry = [:]
        typing = [:]
    }

    /// Убирает входящий индикатор конкретного чата и его задачу истечения.
    func clearTyping(chatID: String) {
        let targetID = ephemeralChatID(chatID) ?? chatID
        typing.removeValue(forKey: targetID)
        typingExpiry[targetID]?.cancel()
        typingExpiry[targetID] = nil
    }

    private func startOutgoingTyping(chatID: String, kind: String, now: Date) {
        let chatChanged = outgoingTyping?.chatID != chatID
        outgoingTyping = OutgoingTyping(chatID: chatID, kind: kind, lastActivity: now)
        outgoingTypingTask?.cancel()
        outgoingTypingTask = nil
        // Новый диалог начинает отсчёт троттлинга с нуля: первый кадр в нём
        // должен уйти сразу, а не ждать окна от предыдущего чата.
        if chatChanged { lastTypingFrameAt = .distantPast }
    }

    /// Текстовый набор: одна задача на паузу. Продление не нужно — пока
    /// человек печатает, приходят новые изменения черновика.
    private func scheduleTypingIdle() {
        outgoingTypingTask?.cancel()
        outgoingTypingTask = Task { [weak self] in
            let window = self?.typingIdleWindow ?? 4
            try? await Task.sleep(nanoseconds: UInt64((window + 0.2) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard let current = self.outgoingTyping, current.kind == "text",
                  Date().timeIntervalSince(current.lastActivity) >= self.typingIdleWindow
            else { return }
            self.endOutgoingTyping(chatID: current.chatID)
        }
    }

    /// Голос/фото: состояние известно точно, поэтому индикатор продлевается
    /// без пауз, пока запись или загрузка не закончится.
    private func startTypingRenewal(chatID: String) {
        outgoingTypingTask?.cancel()
        outgoingTypingTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval = self?.typingRenewInterval ?? 4
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                guard let current = self.outgoingTyping,
                      current.chatID == chatID,
                      current.kind == "voice" || current.kind == "photo"
                else { return }
                self.lastTypingFrameAt = Date()
                self.presenceSocket?.sendTyping(chatID: chatID, kind: current.kind)
            }
        }
    }

    /// Присутствие и «печатает…» с сервера: GET /v1/privacy/presence.
    /// Ошибка не показывается модально — настройка останется «неизвестной»,
    /// но придумывать её на клиенте нельзя. Возвращает true, если сервер
    /// действительно ответил.
    @discardableResult
    func refreshPresencePrivacy() async -> Bool {
        guard phase == .signedIn else { return false }
        do {
            presencePrivacy = try await api.presencePrivacy()
            return true
        } catch {
            NexusLog.error("presence privacy: \(error.localizedDescription)")
            return false
        }
    }

    /// Сохраняет настройку целиком: privacy, allow и never едут одним PUT,
    /// поэтому половина списка не может остаться активной после сбоя.
    /// Возвращает false при отказе, чтобы экран не показывал «сохранено».
    func updatePresencePrivacy(privacy: String,
                               allow: [String],
                               never: [String]) async -> Bool {
        guard phase == .signedIn else { return false }
        do {
            let saved = try await api.putPresencePrivacy(
                APIPresencePrivacy(privacy: privacy, allow: allow, never: never))
            presencePrivacy = saved
            Haptics.success()
            return true
        } catch {
            self.error = error.localizedDescription
            Haptics.error()
            return false
        }
    }

    /// Имена для списков исключений: сервер хранит только account id.
    /// Последовательный обход ограничен: списки маленькие, а веер запросов
    /// при каждом открытии экрана не нужен.
    func userNames(ids: [String]) async -> [String: APIUser] {
        var result: [String: APIUser] = [:]
        for id in Set(ids).sorted().prefix(120) where !id.isEmpty {
            if let user = try? await api.user(id: id) {
                result[id] = user
            }
        }
        return result
    }

    /// Один запрос присутствия при открытии диалога. Ошибка намеренно не
    /// показывается: «неизвестно» — это отсутствие индикатора под именем,
    /// а не офлайн и не повод для модального алерта.
    func loadPresence(for userID: String) async {
        guard !userID.isEmpty else { return }
        rememberPresenceWatch(userID)
        guard presenceFetches.insert(userID).inserted else { return }
        defer { presenceFetches.remove(userID) }
        do {
            let response = try await api.userPresence(userID: userID)
            applyPresence(response, userID: userID)
        } catch {
            // 404 / настройки приватности / нет сети: индикатора не будет.
        }
    }

    private func applyPresence(_ response: APIPresence, userID: String) {
        // online — переносимый алиас статуса; текущий сервер присылает status.
        let status = response.online.map { $0 ? "online" : "offline" } ?? response.status
        // Без живого эфемерного сокета переход «вышел из сети» может до нас
        // не дойти, поэтому REST-подтверждение онлайна живёт ограниченное
        // время. С подключённым сокетом статус подтверждается событиями.
        let serverDeadline = DateParsing.date(from: response.expiresAt)
        let deadline = serverDeadline
            ?? (presenceSocketConnected ? nil : Date().addingTimeInterval(60))
        recordPresence(userID: userID,
                       status: status,
                       lastSeenAt: response.lastSeenAt,
                       coarse: response.coarse,
                       deadline: deadline)
    }

    /// Кадр отдельного сокета присутствия. Приходит уже отфильтрованным
    /// сервером по настройкам приватности собеседника.
    private func applyPresenceFrame(_ frame: PresenceFrame) async {
        guard let userID = frame.userId else { return }
        recordPresence(userID: userID,
                       status: frame.status,
                       lastSeenAt: frame.lastSeenAt,
                       coarse: frame.lastSeenCoarse,
                       deadline: DateParsing.date(from: frame.expiresAt))
    }

    /// Presence из последовательного потока. Текущий сервер выносит presence
    /// в отдельный канал, но декодирование сохранено как совместимость:
    /// другая реализация может мультиплексировать кадры в outbox.
    private func applyPresenceEvent(_ event: RealtimePresence) {
        recordPresence(userID: event.userId,
                       status: event.status,
                       lastSeenAt: event.lastSeenAt,
                       coarse: event.coarse,
                       deadline: DateParsing.date(from: event.expiresAt))
    }

    /// Общее ядро присутствия: REST-ответ, кадр эфемерного сокета и (на
    /// случай другой реализации) событие outbox сходятся в одну точку.
    private func recordPresence(userID: String,
                                status: String?,
                                lastSeenAt: String?,
                                coarse: String?,
                                deadline: Date?) {
        guard !userID.isEmpty else { return }
        let normalized = status?.lowercased()
        // «В сети» — только по явному online/active. Отсутствие статуса
        // означает «неизвестно», а не офлайн.
        let online = normalized == "online" || normalized == "active"
        presence[userID] = NXPresence(online: online,
                                      lastSeenAt: DateParsing.date(from: lastSeenAt),
                                      coarse: coarse,
                                      expiresAt: deadline,
                                      receivedAt: Date())
        schedulePresenceExpiry(userID: userID, deadline: deadline)
    }

    private func applyTypingFrame(_ frame: PresenceFrame) async {
        guard let userID = frame.userId else { return }
        recordTyping(userID: userID,
                     chatID: frame.chatId,
                     kind: frame.kind ?? "",
                     expiresAt: frame.expiresAt,
                     stopping: frame.isTypingStop)
    }

    private func applyTypingEvent(_ event: RealtimeTyping, chatId: String?) {
        // Совместимость со старой формой события в outbox-потоке: там
        // «action» исторически означал вид набора, а не stop.
        let stopping = ["stop", "none"].contains(event.action.lowercased())
        recordTyping(userID: event.userId,
                     chatID: event.chatId ?? chatId,
                     kind: event.isVoiceAction ? "voice" : "text",
                     expiresAt: event.expiresAt,
                     stopping: stopping)
    }

    /// Общее ядро «печатает…». Запись живёт по expires_at (или ~6 секунд без
    /// срока) и снимается задачей, чтобы индикатор не залип. Явная остановка
    /// снимает её сразу — ждать срока не нужно и нельзя: человек уже перестал.
    private func recordTyping(userID: String,
                              chatID: String?,
                              kind: String,
                              expiresAt: String?,
                              stopping: Bool = false) {
        guard let chatID, !chatID.isEmpty, !userID.isEmpty else { return }
        // Своё «печатает» не показываем: индикатор адресован собеседнику.
        guard userID != userId else { return }
        if stopping {
            clearTyping(chatID: chatID)
            return
        }
        // Вид индикатора приходит с сервера; неизвестный вид считаем набором
        // текста, а не выдумываем запись голосового или отправку фото.
        let normalizedKind: String
        switch kind.lowercased() {
        case "voice", "voice_note", "recording": normalizedKind = "voice"
        case "photo", "image", "upload": normalizedKind = "photo"
        default: normalizedKind = "text"
        }
        let voice = normalizedKind == "voice"
        let deadline = DateParsing.date(from: expiresAt) ?? Date().addingTimeInterval(6)
        guard deadline > Date() else {
            clearTyping(chatID: chatID)
            return
        }
        typing[chatID] = NXTyping(userID: userID, voice: voice, kind: normalizedKind,
                                  expiresAt: deadline)
        scheduleTypingExpiry(chatID: chatID, deadline: deadline)
    }

    private func scheduleTypingExpiry(chatID: String, deadline: Date) {
        typingExpiry[chatID]?.cancel()
        typingExpiry[chatID] = Task { [weak self] in
            let delay = max(0.1, deadline.timeIntervalSinceNow + 0.05)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            // Снимаем только истёкшее событие: более новое «печатает…» не
            // должно быть погашено задачей от предыдущего.
            if let current = self.typing[chatID], current.expiresAt <= Date() {
                self.typing.removeValue(forKey: chatID)
                self.typingExpiry[chatID] = nil
            }
        }
    }

    private func schedulePresenceExpiry(userID: String, deadline: Date?) {
        presenceExpiry[userID]?.cancel()
        presenceExpiry[userID] = nil
        guard let deadline else { return }
        presenceExpiry[userID] = Task { [weak self] in
            let delay = max(0.1, deadline.timeIntervalSinceNow + 0.05)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard let current = self.presence[userID],
                  let currentDeadline = current.expiresAt,
                  currentDeadline <= Date() else { return }
            // Онлайн протух, но время последнего визита остаётся полезной
            // подписью под именем.
            self.presence[userID] = NXPresence(online: false,
                                               lastSeenAt: current.lastSeenAt,
                                               coarse: current.coarse,
                                               expiresAt: nil,
                                               receivedAt: current.receivedAt)
            self.presenceExpiry[userID] = nil
        }
    }

    /// Применяет одно realtime-событие и честно сообщает, применено ли оно.
    ///
    /// RealtimeClient подтверждает (ACK) только `.applied`/`.drop`; на
    /// `.retry` он сначала восстановит состояние (REST/история) и повторит
    /// применение. Для MLS-конвертов это критично: подтверждённый, но не
    /// расшифрованный `mls_application` исчез бы навсегда — его содержимое
    /// есть только в шифротексте.
    private func applyRealtimeResult(_ event: RealtimeEvent) async -> RealtimeApplyResult {
        // Присутствие и «печатает…» — эфемерные события шапки. У presence
        // может не быть chat_id, поэтому обрабатываем их до общего guard:
        // иначе событие молча терялось бы. Текущий сервер выносит их в
        // отдельный сокет (см. PresenceClient), это совместимость.
        if event.type == "presence" || event.type == "presence.changed",
           let presence = event.presence {
            applyPresenceEvent(presence)
            return .applied
        }

        if event.type == "typing", let typing = event.typing {
            applyTypingEvent(typing, chatId: event.chatId)
            return .applied
        }

        // События звонков идут по тому же последовательному outbox-потоку.
        // Пейлоад — APICall без LiveKit-токена (outbox долговечный): токен
        // берётся REST-запросом уже внутри NXCallService.
        if event.type.hasPrefix("call."), let call = event.call {
            let chat = event.chatId.flatMap { chatModels[$0] }
            // Viewer-relative проверка профиля ДО state machine: если сервер
            // прислал в peer самого зрителя (регрессия контракта), UI и
            // CallKit получат нейтральную метку, а инициатор будет догружен
            // GET-ом и обновит имя/аватар/галочку, когда сервер исправится.
            NXCallIdentityGate.shared.noteRealtimeEvent(type: event.type,
                                                        call: call,
                                                        fallbackChat: chat)
            NXCallService.shared.handleRealtimeEvent(type: event.type,
                                                     call: call,
                                                     fallbackChat: chat)
            // Сигналинг звонка не зависит от порядка MLS-сообщений: состояние
            // уже передано владельцу звонка, повторять событие незачем.
            return .applied
        }

        // Дальше события привязаны к чату. Неадресуемое событие подтверждаем,
        // чтобы оно не держало outbox.
        guard let chatId = event.chatId else { return .drop }

        // Служебные события подтверждений: у них другая форма payload, и в
        // ленту они не попадают. Раньше такое событие не декодировалось и
        // терялось целиком, поэтому вторая галочка не появлялась никогда.
        if event.type == "chat.read" || event.type == "chat.delivered",
           let receipt = event.receipt {
            await applyReceipt(receipt, type: event.type)
            return .applied
        }

        // Состав группы изменился: список чатов перерисует счётчик, а открытый
        // экран участников обновится сам, когда его откроют снова.
        if event.type == "chat.members" {
            await refreshChats()
            return .applied
        }

        if event.type == "message.deleted", let deleted = event.deleted {
            if var list = messages[deleted.chatId] {
                list.removeAll { $0.id == deleted.messageId }
                messages[deleted.chatId] = list
                cache.saveMessages(list, for: deleted.chatId)
            }
            await refreshChats()
            return .applied
        }

        if event.type == "message.reaction", let reaction = event.reaction {
            applyReactionEvent(reaction)
            return .applied
        }

        if event.type == "message.edited", let incoming = event.payload {
            let result = applyEdited(incoming, chatId: chatId)
            if result == .applied { await refreshChats() }
            return result
        }

        guard let incoming = event.payload else { return .drop }

        switch incoming.type {
        case "system_event":
            let known = messages[chatId]?.contains(where: { $0.id == incoming.id }) ?? false
            if !known, let card = incoming.systemCard {
                var list = messages[chatId] ?? cache.cachedMessages(for: chatId)
                list.append(ChatMessage(
                    id: incoming.id,
                    chatId: chatId,
                    seq: incoming.chatSeq,
                    senderId: incoming.senderId,
                    text: card.title,
                    createdAt: DateParsing.date(from: incoming.createdAt) ?? Date(),
                    status: .sent,
                    system: card
                ))
                list.sort { $0.seq < $1.seq }
                messages[chatId] = list
                cache.saveMessages(list, for: chatId)
            }
            noteProcessed(incoming, chatId: chatId)
            await refreshChats()
            return .applied
        case "mls_commit":
            // Commit нельзя ACK-ить, пока он не применён: без него следующие
            // конверты группы не расшифруются. RealtimeClient восстановит
            // историю из REST и повторит применение.
            if handledEnvelopeIDs.contains(incoming.id) {
                noteProcessed(incoming, chatId: chatId)
                NexusDiagnostics.record(.mlsCommitApplied, result: "ok",
                                        fields: [.chatID: chatId,
                                                 .chatSeq: String(incoming.chatSeq),
                                                 .transport: "ws",
                                                 .reason: "already_handled"])
                return .applied
            }
            if incoming.chatSeq > 0,
               incoming.chatSeq <= (appliedCommitSeq[chatId] ?? 0) {
                // Уже применённый commit: реплей outbox/истории. Это успех, а
                // не повод для retry — MLS-эпоха уже сдвинута, повторный
                // process только вернул бы ошибку.
                noteHandledEnvelope(incoming.id)
                noteProcessed(incoming, chatId: chatId)
                persistHandledEnvelopes()
                await refreshChats()
                return .applied
            }
            // created_by/тип чата нужны, чтобы отличить fork создателя от
            // чужого commit'а; модели чатов обновляет refreshChats.
            let commitChat = chatModels[chatId]
                ?? cache.cachedChats().first(where: { $0.id == chatId })
            guard applyCommit(incoming, chatId: chatId, chat: commitChat,
                              transport: "ws") else { return .retry }
            if incoming.chatSeq > 0 {
                appliedCommitSeq[chatId] = max(appliedCommitSeq[chatId] ?? 0,
                                               incoming.chatSeq)
            }
            noteHandledEnvelope(incoming.id)
            noteProcessed(incoming, chatId: chatId)
            persistHandledEnvelopes()
            await refreshChats()
            return .applied
        case "mls_application":
            // Уже известное сообщение — повтор после восстановления/потерянного
            // ACK: MLS-ключи одноразовые, повторно расшифровывать нельзя.
            if messages[chatId]?.contains(where: { $0.id == incoming.id }) == true {
                noteResolved(incoming.id, chatId: chatId)
                noteHandledEnvelope(incoming.id)
                noteProcessed(incoming, chatId: chatId)
                NexusDiagnostics.record(.messageDuplicateIgnored, fields: [
                    .chatID: chatId,
                    .messageID: incoming.id,
                    .senderID: incoming.senderId,
                    .transport: "ws",
                    .reason: "already_known",
                ])
                await refreshChats()
                return .applied
            }
            // Уже обработанный ранее (NXEK/расшифрованное вне кэша/надгробие)
            // не отправляем в MLS повторно: ключ израсходован.
            if handledEnvelopeIDs.contains(incoming.id) {
                noteResolved(incoming.id, chatId: chatId)
                noteProcessed(incoming, chatId: chatId)
                NexusDiagnostics.record(.messageDuplicateIgnored, fields: [
                    .chatID: chatId,
                    .messageID: incoming.id,
                    .senderID: incoming.senderId,
                    .transport: "ws",
                    .reason: "already_handled",
                ])
                await refreshChats()
                return .applied
            }
            NexusDiagnostics.record(.messageDeliveryReceived, fields: [
                .chatID: chatId,
                .messageID: incoming.id,
                .senderID: incoming.senderId,
                .chatSeq: String(incoming.chatSeq),
                .transport: "ws",
                .kind: incoming.type,
            ])
            switch decryptResult(incoming, chatId: chatId, transport: "ws") {
            case .message(let payload):
                var list = messages[chatId] ?? cache.cachedMessages(for: chatId)
                if let clientMsgId = incoming.clientMsgId, !clientMsgId.isEmpty {
                    list.removeAll { $0.seq == 0 && $0.id == clientMsgId }
                }
                list.append(ChatMessage(
                    id: incoming.id,
                    chatId: chatId,
                    seq: incoming.chatSeq,
                    senderId: incoming.senderId,
                    text: payload.text ?? "",
                    createdAt: DateParsing.date(from: incoming.createdAt) ?? Date(),
                    status: .sent,
                    media: payload.media.map(NXMedia.init(wire:)),
                    replyTo: incoming.replyTo,
                    editedAt: incoming.editedAt.flatMap { DateParsing.date(from: $0) },
                    reactions: incoming.reactions,
                    forwardedFrom: payload.forwardedFrom,
                    forwardedVerified: payload.forwardedVerified
                ))
                list.sort { $0.seq < $1.seq }
                messages[chatId] = list
                noteResolved(incoming.id, chatId: chatId)
                noteHandledEnvelope(incoming.id)
                noteProcessed(incoming, chatId: chatId)
                cache.saveMessages(list, for: chatId, handled: handledEnvelopeIDs)
                NexusDiagnostics.record(.messageReceived, fields: [
                    .chatID: chatId,
                    .messageID: incoming.id,
                    .senderID: incoming.senderId,
                    .chatSeq: String(incoming.chatSeq),
                    .transport: "ws",
                ])
                await refreshChats()
                return .applied
            case .callKeyEnvelope:
                // NXEK-конверт уже обработан слоем звонка: в ленту он не идёт,
                // но событие применено и подтверждать его можно.
                noteResolved(incoming.id, chatId: chatId)
                noteHandledEnvelope(incoming.id)
                noteProcessed(incoming, chatId: chatId)
                persistHandledEnvelopes()
                await refreshChats()
                return .applied
            case .failed:
                // Не открылся: не ACK-ить. Восстановление истории применит
                // пропущенный commit, повтор расшифрует этот же конверт.
                noteUnresolved(incoming, chatId: chatId)
                NexusDiagnostics.record(.messageUnresolved, result: "crypto_failed",
                                        fields: [.chatID: chatId,
                                                 .messageID: incoming.id,
                                                 .senderID: incoming.senderId,
                                                 .chatSeq: String(incoming.chatSeq),
                                                 .transport: "ws",
                                                 .errorClass: "crypto_failed"])
                return .retry
            }
        default:
            // Неизвестный этому клиенту тип: в UI ничего не добавляем, но
            // поток не блокируем.
            await refreshChats()
            return .drop
        }
    }

    /// Восстановление перед повтором неприменённого MLS-события: догружаем
    /// историю чата из REST. `merge` применяет commit/welcome и расшифровывает
    /// пропущенные сообщения, после чего RealtimeClient повторит применение
    /// того же события.
    ///
    /// `loadMessages` здесь не используется намеренно: он отмечает чат
    /// прочитанным, а фоновое восстановление не имеет права двигать read
    /// receipts.
    private func recoverRealtimeEvent(_ event: RealtimeEvent) async -> Bool {
        if event.type.hasPrefix("call.") { return false }
        if event.type != "message.edited" {
            guard let payload = event.payload,
                  payload.type == "mls_application" || payload.type == "mls_commit" else {
                return false
            }
        }
        guard let chatId = event.chatId else { return false }
        var chat = chatModels[chatId] ?? cache.cachedChats().first(where: { $0.id == chatId })
        if chat == nil, let list = try? await api.chats() {
            chat = list.first(where: { $0.id == chatId })
        }
        guard let chat else { return false }
        do {
            let page = try await api.messages(chatId: chatId)
            merge(page.messages, into: chat)
            // Устройство без группы (welcome дальше первой страницы) или
            // пропущенный commit: догружаем историю и повторяем проход.
            if chat.type != "system", needsHistoryRecovery(for: chat) {
                await recoverHistory(for: chat,
                                     before: page.messages.map(\.chatSeq).filter { $0 > 0 }.min())
            }
            return true
        } catch {
            NexusLog.error("realtime recovery: \(error.localizedDescription)")
            return false
        }
    }

    /// Правка приходит полным зашифрованным конвертом: расшифровываем и
    /// заменяем текст, не создавая второе сообщение и не двигая seq.
    ///
    /// `.retry` — конверт не открылся (пропущен commit/нет группы): событие
    /// нельзя ACK-ить, содержимое есть только в шифротексте. Уже удалённую
    /// правку применять не к чему — это `.applied`.
    private func applyEdited(_ item: APIMessage, chatId: String) -> RealtimeApplyResult {
        if item.deletedAt != nil { return .applied }
        switch decryptResult(item, chatId: chatId, transport: "ws") {
        case .message(let payload):
            applyEditedPayload(payload, item: item, chatId: chatId)
            return .applied
        case .callKeyEnvelope:
            return .applied
        case .failed:
            return .retry
        }
    }

    private func applyEditedPayload(_ payload: NXMessagePayload,
                                    item: APIMessage,
                                    chatId: String) {
        guard var list = messages[chatId],
              let index = list.firstIndex(where: { $0.id == item.id }) else { return }
        list[index].text = payload.text ?? list[index].text
        if let media = payload.media {
            list[index].media = NXMedia(wire: media)
        }
        list[index].editedAt = item.editedAt.flatMap { DateParsing.date(from: $0) } ?? Date()
        messages[chatId] = list
        cache.saveMessages(list, for: chatId)
    }

    private func applyReactionEvent(_ event: RealtimeReaction) {
        guard var list = messages[event.chatId],
              let index = list.firstIndex(where: { $0.id == event.messageId }) else { return }
        var chips = list[index].reactions ?? []
        applyReactionChips(&chips, userId: event.userId,
                           emoji: event.emoji, previous: event.previous, action: event.action)
        list[index].reactions = chips
        messages[event.chatId] = list
        cache.saveMessages(list, for: event.chatId)
    }

    /// Двигает галочки только по чужому подтверждению. Своё событие
    /// (user_id == me) означает «прочитано на другом моём устройстве»:
    /// оно снимает счётчик, но не может означать «собеседник прочитал».
    private func applyReceipt(_ receipt: RealtimeReceipt, type: String) async {
        let isOwn = receipt.userId == userId
        NexusDiagnostics.record(type == "chat.read" ? .readReceiptReceived : .deliveryReceiptReceived,
                                fields: [.chatID: receipt.chatId,
                                         .userID: receipt.userId,
                                         .seq: String(receipt.seq),
                                         .direction: isOwn ? "own" : "peer",
                                         .transport: "ws"])
        if isOwn {
            if type == "chat.read" {
                // Своё событие — «прочитано на другом моём устройстве»: сервер
                // уже подтвердил этот seq, и повторно отправлять его не нужно.
                serverReadSeq[receipt.chatId] = max(serverReadSeq[receipt.chatId] ?? 0,
                                                    receipt.seq)
                clearUnreadLocally(chatID: receipt.chatId)
            }
            return
        }
        // Чужое подтверждение не может быть отрицательным/нулевым.
        guard receipt.seq > 0 else { return }
        guard let chat = chatModels[receipt.chatId] else {
            await refreshChats()
            return
        }
        if chat.type == "direct" {
            // В личном диалоге галочки двигает только курсор собеседника:
            // событие с чужим user_id или от самого себя — не «прочитано».
            guard NXReceiptPolicy.acceptsPeerReceipt(viewerID: userId,
                                                     chatType: chat.type,
                                                     peerID: chat.peer?.id,
                                                     receiptUserID: receipt.userId,
                                                     seq: receipt.seq) else { return }
            var updated = chat
            if type == "chat.read" {
                updated.peerReadSeq = max(updated.peerReadSeq ?? 0, receipt.seq)
                // Прочитано всегда означает и доставлено: не оставляем
                // состояние, где вторая галочка есть, а «прочитано» меньше неё.
                updated.peerDeliveredSeq = max(updated.peerDeliveredSeq ?? 0, receipt.seq)
            } else {
                updated.peerDeliveredSeq = max(updated.peerDeliveredSeq ?? 0, receipt.seq)
            }
            chatModels[receipt.chatId] = updated
            return
        }
        // Группа: агрегированная галочка — минимум по участникам. Одно
        // подтверждение не превращаем в «прочитали все»; перечитываем
        // авторитетные серверные значения.
        await refreshChats()
    }

    // MARK: - Устройства

    func devices() async -> [APIDevice] {
        (try? await api.devices()) ?? []
    }

    /// Отзыв подписывается ключом аккаунта: сервер проверяет подпись и без
    /// неё отвечает 400, сколько бы валидной ни была сессия.
    func revoke(_ device: APIDevice) async {
        guard let identity, let userId = me?.id else {
            error = "Нет ключа аккаунта для подписи отзыва"
            return
        }
        do {
            let issued = ISO8601DateFormatter().string(from: Date())
            let message = DeviceIdentity.revocationMessage(userId: userId,
                                                           deviceId: device.id,
                                                           issuedAt: issued)
            let signature = try identity.sign(message)
            try await api.revokeDevice(id: device.id, issuedAt: issued, signature: signature)
            Haptics.success()
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: - Локальные данные

    func receivedDownloads() -> [NXDownload] {
        guard let owner = userId else { return [] }
        return cache.allMessages().compactMap { message in
            guard message.senderId != owner, chatModels[message.chatId] != nil,
                  let media = message.media, media.isUploaded, let path = MediaStore.shared.cacheURL(for:media) else { return nil }
            return NXDownload(path:path,chat:message.chatId,category:NXDownload.category(media))
        }
    }

    var cacheBytes: Int64 { cache.diskBytes() + MediaStore.shared.bytes() + Int64(ChatBackgroundStore.shared.storageBytes()) }

    func clearLocalData() {
        MediaStore.shared.clear()
        cache.clear()
        ChatBackgroundStore.shared.clearAllPhotos()
        Haptics.success()
    }
}

/// Профиль в UserDefaults, чтобы приложение открывалось офлайн с именем и
/// списком чатов, а не с экраном входа.
enum CachedProfile {
    private static let key = "cachedProfile"

    static func save(_ user: APIUser) {
        guard let data = try? JSONEncoder().encode(user) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    static func load() -> APIUser? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(APIUser.self, from: data)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

struct RootView: View {
    @EnvironmentObject private var session: AppSession
    @ObservedObject private var themes = NXThemeStore.shared
    /// Звонок — модальный слой поверх всего приложения: входящий может прийти
    /// в любой вкладке, а активный звонок не должен зависеть от навигации.
    @ObservedObject private var calls = NXCallService.shared

    var body: some View {
        ZStack {
            NXColor.bg.ignoresSafeArea()

            switch session.phase {
            case .launching:
                LaunchView()
            case .blocked(let reason):
                BlockedView(reason: reason)
            case .signedOut:
                OnboardingView()
            case .signedIn:
                MainShell()
            }
        }
        .task {
            if session.phase == .launching {
                await session.bootstrap()
            }
        }
        .fullScreenCover(item: $session.recoveryPresentation) { item in
            RecoveryKeyView(key: item.key,
                            username: item.username,
                            readOnly: item.readOnly,
                            onFinish: { session.recoveryPresentation = nil },
                            onContinue: { await session.awaitEntry() })
        }
        .fullScreenCover(isPresented: Binding(
            get: { calls.isPresenting },
            set: { presented in
                // Свайпа у fullScreenCover нет; сброс нужен на случай, если
                // система закроет покрытие сама.
                if !presented { calls.dismiss() }
            }
        )) {
            CallScreen()
        }
        .alert("Ошибка", isPresented: Binding(
            get: { session.error != nil },
            set: { if !$0 { session.error = nil } }
        )) {
            Button("OK", role: .cancel) { session.error = nil }
        } message: {
            Text(session.error ?? "")
        }
        .onOpenURL { url in
            // Ссылка на тему: nexus://theme/<base64url>. Разбирается и
            // проверяется до показа — устанавливает человек, не ссылка.
            if let theme = NXThemeStore.shared.theme(fromLink: url) {
                NXThemeStore.shared.pendingImport = theme
                return
            }
            // Ссылка-приглашение: nexus://u/<username> или https://…/u/<username>.
            Task { await session.handleInvite(url) }
        }
        .sheet(item: $themes.pendingImport) { theme in
            NXThemeImportView(theme: theme)
        }
    }
}

private struct LaunchView: View {
    @State private var pulse = false

    var body: some View {
        ZStack {
            NXColor.bg.ignoresSafeArea()
            RadialGradient(colors: [NXColor.accent.opacity(0.16), .clear],
                           center: .center, startRadius: 20, endRadius: 320)
                .ignoresSafeArea()

            VStack(spacing: 20) {
                NexusMark(size: 84)
                    .scaleEffect(pulse ? 1.02 : 0.98)
                    .animation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true), value: pulse)

                VStack(spacing: 6) {
                    Text("NEXUS")
                        .font(.system(size: 17, weight: .semibold))
                        .tracking(5)
                        .foregroundStyle(NXColor.text)
                    Text("приватный мессенджер")
                        .font(.system(size: 12.5))
                        .tracking(1.2)
                        .foregroundStyle(NXColor.textSecondary)
                }

                ProgressView()
                    .tint(NXColor.accent)
                    .padding(.top, 8)
            }
        }
        .onAppear { pulse = true }
    }
}

/// Единственный экран, который не даёт обойти повреждённое криптосостояние.
private struct BlockedView: View {
    let reason: String

    var body: some View {
        VStack(spacing: 18) {
            NXIconTile(systemName: "lock.trianglebadge.exclamationmark",
                       tint: NXColor.danger, size: 68)

            Text("Ключи устройства недоступны")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(NXColor.text)

            Text(reason)
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 30)

            Text("Пока проблема не устранена, отправка и чтение сообщений отключены — иначе можно потерять ключи групп безвозвратно.")
                .font(.system(size: 12.5))
                .foregroundStyle(NXColor.textTertiary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .padding(.horizontal, 30)
        }
        .padding(.vertical, 40)
    }
}

// MARK: - Готовность MLS-группы прямого чата

/// Правила готовности MLS-группы прямого чата по её фактическому ростеру.
///
/// Тип не трогает FFI, Keychain и сеть: `AppSession` подставляет сюда ростер,
/// прочитанный строгим API, а правила проверяются юнит-тестами. Главное
/// правило: маркер `mls-peer-device-*` — подсказка, а не доказательство.
///
/// Почему это критично: раньше готовность требовала маркер в UserDefaults и
/// фактический состав. Потеря маркера (обновление, переустановка) при живом
/// составе заставляла `add_member` добавлять уже добавленного собеседника.
/// Криптоядро отвечало DuplicateSignatureKey, Swift читал пустой ростер и
/// показывал «собеседник не подтверждён (участники: )». Теперь маркер
/// восстанавливается из состава, а ошибка чтения ростера не превращается
/// в пустой список.
enum MLSGroupRoster {
    /// Что фактический ростер говорит о готовности прямого чата.
    enum Readiness: Equatable {
        /// Оба устройства — наше и собеседника — в составе группы.
        /// `rememberPeer` = маркер был потерян, собеседник выведен из состава
        /// (единственное чужое устройство) и его нужно запомнить.
        case ready(peerDeviceId: String, rememberPeer: Bool)
        /// Нашего устройства в составе нет: писать в группу нельзя, и
        /// автоматический ремонт не поможет — нужен вход по Welcome.
        case ownDeviceMissing
        /// Состав не доказывает, что устройство собеседника уже внутри.
        case peerNotConfirmed
    }

    /// Строгое чтение ростера: ошибка FFI/JSON/отсутствия группы остаётся
    /// ошибкой. Пустой массив не должен означать «не прочиталось» — на этом
    /// уже обжигались: `add_member` после мнимого пустого ростера.
    static func read(chatId: String,
                     provider: (String) throws -> [String]) throws -> [String] {
        do {
            return try provider(chatId)
        } catch {
            throw NXError.mls("не удалось прочитать состав MLS-группы: \(error.localizedDescription)")
        }
    }

    /// Решение по составу группы. `peerMarker` — только подсказка из
    /// UserDefaults, доказательством служит `members`.
    static func readiness(members: [String],
                          ownDeviceId: String,
                          peerMarker: String?) -> Readiness {
        guard members.contains(ownDeviceId) else { return .ownDeviceMissing }
        if let peerMarker {
            return members.contains(peerMarker)
                ? .ready(peerDeviceId: peerMarker, rememberPeer: false)
                : .peerNotConfirmed
        }
        // Маркер потерян. У прямого чата ровно одно чужое устройство — это и
        // есть собеседник, его можно безопасно вспомнить. Несколько чужих
        // устройств — не угадываем: сверим устройство из KeyPackage ниже.
        let others = members.filter { $0 != ownDeviceId }
        if others.count == 1, let peer = others.first {
            return .ready(peerDeviceId: peer, rememberPeer: true)
        }
        return .peerNotConfirmed
    }

    /// Устройство уже в фактическом составе: add_member/commit не нужны.
    static func alreadyPresent(members: [String], deviceId: String) -> Bool {
        members.contains(deviceId)
    }

    /// Проверка ДО отправки Commit/Welcome: успешный `add_member` ещё не
    /// доказательство, ростер должен содержать и наше устройство, и
    /// устройство собеседника. Возвращает текст ошибки или nil.
    static func postAddProblem(members: [String],
                               ownDeviceId: String,
                               peerDeviceId: String) -> String? {
        guard members.contains(ownDeviceId) else {
            return "MLS: после add_member в ростере нет этого устройства \(ownDeviceId) (участники: \(description(members)))"
        }
        guard members.contains(peerDeviceId) else {
            return "MLS: после add_member устройство \(peerDeviceId) не подтверждено в ростере (участники: \(description(members)))"
        }
        return nil
    }

    /// Сообщение, когда нашего листа нет в фактическом составе: называет
    /// устройство и реальный состав, чтобы человек и QA видели, что именно
    /// прочитано, а не «участники: ».
    static func ownDeviceMissingProblem(ownDeviceId: String, members: [String]) -> String {
        "MLS: это устройство \(ownDeviceId) отсутствует в ростере группы (участники: \(description(members)))"
    }

    /// Человекочитаемый фактический состав. Пустой ростер — «пусто», а не
    /// пустая строка: «участники: » не объясняет человеку ничего.
    static func description(_ members: [String]) -> String {
        members.isEmpty ? "пусто" : members.joined(separator: ", ")
    }
}

extension UploadState {
    /// A vanished upload must start again. On a network or authorization
    /// failure keep the current ID and stop before sending any more bytes.
    @MainActor static func resumable(id: String, bytes: Int64, chunkSize: Int, count: Int,
                                     lookup: () async throws -> UploadState) async throws -> UploadState? {
        let state: UploadState
        do {
            state = try await lookup()
        } catch let error as APIError where error.code == "not_found" {
            return nil
        }
        guard state.status == "open" || state.status == "complete" else { return nil }
        guard state.uploadId == id, state.size == bytes,
              state.chunkSize == chunkSize, state.totalChunks == count,
              state.receivedChunks.allSatisfy({ $0 > 0 && $0 <= count }) else {
            throw NXMediaError.hashMismatch
        }
        return state
    }
}
