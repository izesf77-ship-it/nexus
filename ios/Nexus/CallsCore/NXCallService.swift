//
//  NXCallService.swift
//  NEXUS / NexusCallCore
//
//  Единственный владелец состояния звонка — один и тот же код для iOS и
//  Android. Сервер (internal/mvp/calls.go) сообщает статусы через REST и
//  WS-события call.*; этот сервис переводит их в фазы экрана и управляет
//  медиа через NXCallMediaClient. Никаких Apple-фреймворков здесь нет:
//  LiveKit/CallKit/AVAudioSession/PushKit приходят через протоколы
//  NXCallPlatform.swift, а их iOS-сборка живёт в
//  ios/Nexus/CallsCore/PlatformIOS/NXCallPlatformIOS.swift (собирает только
//  Xcode-приложение, в Package.swift этого файла нет). Android подключает свою
//  сборку из Sources/NexusAndroid.
//
//  Принципы, из которых нельзя выйти:
//    * никакого «успешного» звонка без ответа сервера: фаза active появляется
//      только после того, как сервер подтвердил accept/active И медиаканал
//      реально подключился И подтвердился прикладной E2EE;
//    * если медиа поднять не удалось — звонок завершается на сервере, а UI
//      показывает настоящую причину (SDK не подключён, сервер не выдал токен,
//      камера/микрофон недоступны), а не «говорите»;
//    * все сетевые ошибки показываются текстом NXCallText.message(for:), коды
//      взяты из контракта бэкенда;
//    * состояние меняется только на главном потоке.
//
//  Наблюдение за состоянием:
//    * iOS-приложение: файл собирается в модуль приложения, где есть Combine,
//      поэтому у сервиса есть objectWillChange и `@ObservedObject` на
//      CallScreen/RootView продолжает работать без правок вызовов;
//    * Skip/Android: Combine нет, UI подписывается на NXCallStateObserving
//      (addStateListener) и перерисовывает Compose по колбэку.
//

import Foundation
#if canImport(FoundationNetworking)
// На Linux и Android URLSession/URLError живут в отдельном модуле.
import FoundationNetworking
#endif
#if canImport(Combine)
// Только Apple-сборка: в модуле приложения Combine есть и SwiftUI-наблюдение
// остаётся прежним. В Skip/Android этой ветки нет.
import Combine
#endif
#if canImport(NexusCore)
import NexusCore
#endif

// MARK: - Сервис

/// Единственный владелец состояния звонка. Один и тот же код компилируется для
/// iOS-приложения (модуль Nexus) и для Android (модуль NexusCallCore в
/// Skip-пакете); платформенные реализации приходят через протоколы.
@MainActor
final class NXCallService {
    #if NEXUS_IOS_APP
    /// iOS-приложение: платформа собрана в CallsCore/PlatformIOS/
    /// NXCallPlatformIOS.swift. Файл собирает только Xcode-таргет (в
    /// Package.swift его нет); флаг NEXUS_IOS_APP задан в ios/project.yml.
    static let shared = NXCallService(platform: NXCallPlatformIOS.shared)
    #else
    /// Пакетная сборка (Android/Skip, iOS-проход метаданных пакета): платформа
    /// неизвестна общему слою. Android подключает её в attach(platform:).
    static let shared = NXCallService()
    #endif

    // MARK: Состояние для UI

    /// Наблюдаемое состояние. didSet у каждого свойства — единственное место,
    /// где сервис сообщает об изменении: на iOS это objectWillChange (SwiftUI
    /// @ObservedObject), на Android — слушатели NXCallStateObserving.
    private(set) var phase: NXCallPhase = .idle { didSet { notifyStateChange() } }
    private(set) var session: NXCallSession? { didSet { notifyStateChange() } }
    /// Ошибка, которая объясняет фазу failed. Не сбрасывается сама: человек
    /// должен прочитать причину и закрыть карточку.
    private(set) var failure: NXCallFailure? { didSet { notifyStateChange() } }
    /// REST-запрос в пути: кнопки на экране не должны давать нажать дважды.
    private(set) var isWorking = false { didSet { notifyStateChange() } }
    /// Длительность разговора, тикает раз в полсекунды, пока звонок активен.
    private(set) var elapsed: TimeInterval = 0 { didSet { notifyStateChange() } }
    /// Счётчик изменений видеослоя: UI должен пересчитать область видео,
    /// когда трек появился/пропал, не пересоздавая сам UIView.
    private(set) var videoRevision = 0 { didSet { notifyStateChange() } }
    /// История звонков (метаданные без медиа-токенов). Отдельного экрана в
    /// этой итерации нет, но контракт `GET /v1/calls/history` подключён и
    /// доступен UI одним вызовом.
    private(set) var history: [APICall] = [] { didSet { notifyStateChange() } }

    #if canImport(Combine)
    /// iOS/SwiftUI-наблюдение: сервис, собранный в модуль приложения, остаётся
    /// ObservableObject, поэтому `@ObservedObject` в CallScreen и RootView
    /// работает без изменений. В Skip/Android Combine нет — там слушатели.
    ///
    /// Publisher создаётся вручную (а не через @Published), потому что общий
    /// файл не может зависеть от Combine на Android; send() вызывается из
    /// notifyStateChange на главном акторе. nonisolated(unsafe) — потому что
    /// протокольный геттер ObservableObject не изолирован, как и у
    /// синтезированного @Published-варианта.
    nonisolated(unsafe) let objectWillChange = ObservableObjectPublisher()
    #endif

    // MARK: Зависимости и служебное

    private var transport: (any NXCallTransport)?
    private var me: APIUser?
    /// Фабрика медиаканала получает серверный call_id: Android-мосту он нужен
    /// для привязки MLS-ключа и фильтра событий, iOS-адаптер принимает его же.
    private var mediaFactory: @MainActor (String) -> any NXCallMediaClient = { _ in
        NXCallUnavailableMediaClient()
    }
    /// Протокольный источник E2EE-ключа (MLS: epoch/envelope/rotation/retire).
    private var keyProvider: (any NXCallE2EEKeyProviding)?
    /// Легаси-замыкание ключа: так NexusApp и юнит-тесты передают ключ сегодня.
    /// Даёт только сырые 32 байта: у него нет epoch/envelope, а retire в этом
    /// пути ничего не делает (в MLS-реестре нет записи, tombstone не нужен).
    private var e2eeKeyProvider: NXCallE2EEKeyProvider?
    private var media: (any NXCallMediaClient)?
    /// Системный экран и аудиосессия — протоколы: тестовый сервис не трогает
    /// системные фреймворки, а машина звонка остаётся проверяемой.
    private var callKit: any NXCallPlatformNotifications = NXCallPlatformNotificationsUnavailable()
    private var audio: any NXCallPlatformAudio = NXCallPlatformAudioUnavailable()
    private var haptics: any NXCallPlatformHaptics = NXCallPlatformHapticsNoop()
    /// Наблюдатели для платформ без Combine (Android/Skip).
    private var stateListeners: [NXCallWeakObserver] = []
    /// Сколько ждать подтверждения E2EE от SDK, прежде чем считать звонок
    /// неудавшимся. Вынесено в init ради тестов.
    private let e2eeConfirmationTimeout: TimeInterval
    /// Сколько ждать окна didActivate от CallKit. По документации Apple оно
    /// приходит сразу после fulfill, но iOS 27 иногда не присылает его для
    /// исходящего звонка — ждать вечно нельзя.
    private let audioActivationTimeout: TimeInterval

    /// Системный экран звонка реально запрошен и живёт до конца звонка.
    /// Не выставляется, если CallKit недоступен: тогда медиа поднимается с
    /// ручной активацией AVAudioSession, без выдуманного системного звонка.
    private var callKitReported = false
    /// Этот звонок отчитан как исходящий (только ему можно reportConnected).
    private var callKitOutgoing = false
    /// reportOutgoingCall(connectedAt:) уже отправлен: не дублируем.
    private var callKitConnectedReported = false
    /// CXAnswerCallAction запрошен; ответ придёт системным делегатом.
    private var awaitingSystemAnswer = false
    /// Принять просили, пока accept уже летел: после ответа сервера сразу end.
    private var endRequestedWhileAnswering = false
    /// Медиа ждёт окна didActivate от CallKit: LiveKit-движку нельзя
    /// включаться вне этого окна (см. CallAudioSession).
    private var pendingMediaCall: APICall?
    private var audioWaitTask: Task<Void, Never>?
    /// Прикладной E2EE: ключ реально передан, ждём подтверждения SDK.
    private var e2eeKeyConfigured = false
    /// Эпоха MLS, под которую установлен ключ (0 — ключ из легаси-замыкания:
    /// у него эпохи нет). Нужна handshake-слою (docs/calls/E2EE.md §7).
    private var installedE2EEKeyEpoch: UInt64 = 0
    /// Эпоха, которую подтвердил конверт собеседника. Пока handshake не
    /// подключён к MLSChat.swift, остаётся nil — гейт активации намеренно не
    /// зависит от него, чтобы не менять текущее поведение звонков.
    private var peerConfirmedEpoch: UInt64?
    private var e2eeConfirmTask: Task<Void, Never>?
    /// Аудио приостановлено системой: помним, каким был mute до прерывания,
    /// чтобы вернуть именно предпочтение человека, а не «по умолчанию».
    private var isAudioInterrupted = false
    private var interruptedMutePreference: Bool?
    private var muteChangeInFlight = false
    /// Ответ принят, но transport появится позже (приложение разбужено
    /// VoIP-push раньше, чем восстановилась сессия).
    private var pendingAcceptCallID: String?

    private var ticker: Task<Void, Never>?
    private var watcher: Task<Void, Never>?
    private var ringTimer: Task<Void, Never>?
    private var mediaTimer: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?

    /// Что повторять, если человек нажмёт «повторить» на экране ошибки.
    private enum RetryTarget {
        case start
        case accept
    }
    private var retryTarget: RetryTarget?
    /// Человек отменил звонок, пока create ещё летел. Ответ сервера придёт
    /// позже, и его нужно погасить на сервере, иначе собеседник продолжит
    /// слышать вызов, которого на этом экране уже нет.
    private var cancelRequested = false
    /// Уже обработанные входящие, чтобы переподключение сокета не показало
    /// один и тот же звонок дважды.
    private var handledInvites: Set<String> = []
    /// Живое окно системной аудиосессии. Не наблюдаемое: это диагностика,
    /// а не состояние звонка.
    private(set) var callKitAudioActive = false

    var isPresenting: Bool {
        phase != .idle
    }

    var mediaConnected: Bool {
        session?.media.isConnected ?? false
    }

    var hasRemoteVideo: Bool {
        media?.hasRemoteVideo ?? false
    }

    var hasLocalVideo: Bool {
        media?.hasLocalVideo ?? false
    }

    /// Текущий медиаканал. Нужен только платформенному мосту iOS, который
    /// добавляет SwiftUI-видео (файл PlatformIOS/NXCallPlatformIOS.swift).
    var currentMediaClient: (any NXCallMediaClient)? {
        media
    }

    var canRetry: Bool {
        failure?.retryable == true && retryTarget != nil
    }

    // MARK: Инициализация

    /// Тестовый/платформенный конструктор «по частям»: каждый кусок платформы
    /// можно подменить отдельно. Продакшн-сборки приложения передают готовый
    /// NXCallPlatform (designated init ниже).
    convenience init(transport: (any NXCallTransport)? = nil,
                     mediaFactory: (@MainActor (String) -> any NXCallMediaClient)? = nil,
                     e2eeKeyProvider: NXCallE2EEKeyProvider? = nil,
                     keyProvider: (any NXCallE2EEKeyProviding)? = nil,
                     callKit: (any NXCallPlatformNotifications)? = nil,
                     audio: (any NXCallPlatformAudio)? = nil,
                     haptics: (any NXCallPlatformHaptics)? = nil,
                     e2eeConfirmationTimeout: TimeInterval = 8,
                     audioActivationTimeout: TimeInterval = 3) {
        let platform = NXCallPlatform(
            mediaFactory: mediaFactory ?? { _ in NXCallUnavailableMediaClient() },
            audio: audio ?? NXCallPlatformAudioUnavailable(),
            notifications: callKit ?? NXCallPlatformNotificationsUnavailable(),
            haptics: haptics ?? NXCallPlatformHapticsNoop())
        self.init(transport: transport,
                  platform: platform,
                  e2eeKeyProvider: e2eeKeyProvider,
                  keyProvider: keyProvider,
                  e2eeConfirmationTimeout: e2eeConfirmationTimeout,
                  audioActivationTimeout: audioActivationTimeout)
    }

    init(transport: (any NXCallTransport)? = nil,
         platform: NXCallPlatform,
         e2eeKeyProvider: NXCallE2EEKeyProvider? = nil,
         keyProvider: (any NXCallE2EEKeyProviding)? = nil,
         e2eeConfirmationTimeout: TimeInterval = 8,
         audioActivationTimeout: TimeInterval = 3) {
        self.transport = transport
        self.e2eeKeyProvider = e2eeKeyProvider
        self.keyProvider = keyProvider
        self.e2eeConfirmationTimeout = e2eeConfirmationTimeout
        self.audioActivationTimeout = audioActivationTimeout
        installPlatform(platform)
    }

    /// Подключает/меняет платформенные реализации. Маршрут и прерывания —
    /// события аудиосессии; сервис переводит их в состояние звонка, но не
    /// владеет AVAudioSession.
    private func installPlatform(_ platform: NXCallPlatform) {
        mediaFactory = platform.mediaFactory
        audio = platform.audio
        callKit = platform.notifications
        haptics = platform.haptics
        audio.onRouteChange = { [weak self] route in
            self?.handleAudioRouteChange(route)
        }
        audio.onInterruption = { [weak self] event in
            self?.handleAudioInterruption(event)
        }
    }

    // MARK: Наблюдение за состоянием

    /// Подписка для платформ без Combine (Android/Skip): колбэк приходит на
    /// главном акторе после любого изменения наблюдаемого состояния.
    func addStateListener(_ listener: any NXCallStateObserving) {
        stateListeners.removeAll { $0.value == nil }
        if stateListeners.contains(where: { $0.value === listener }) { return }
        stateListeners.append(NXCallWeakObserver(listener))
    }

    func removeStateListener(_ listener: any NXCallStateObserving) {
        stateListeners.removeAll { $0.value == nil || $0.value === listener }
    }

    private func notifyStateChange() {
        #if canImport(Combine)
        objectWillChange.send()
        #endif
        guard !stateListeners.isEmpty else { return }
        for box in stateListeners {
            box.value?.callServiceDidChangeState(self)
        }
    }

    // MARK: - Подключение к сессии

    /// Вызывается после входа: даёт сервису API-клиент и включает push звонков.
    /// Пока сессия не подключена, кнопки звонка честно отвечают ошибкой.
    ///
    /// `platform` — для платформ, где платформа собирается не при создании
    /// сервиса (Android подключает её здесь). iOS-приложение передаёт её в
    /// designated init, поэтому вызов в NexusApp не меняется.
    func attach(api: APIClient,
                me: APIUser?,
                e2eeKeyProvider: NXCallE2EEKeyProvider? = nil,
                keyProvider: (any NXCallE2EEKeyProviding)? = nil,
                platform: NXCallPlatform? = nil) {
        self.transport = NXCallAPITransport(api: api)
        self.me = me
        if let platform { installPlatform(platform) }
        if let keyProvider { self.keyProvider = keyProvider }
        if let e2eeKeyProvider { self.e2eeKeyProvider = e2eeKeyProvider }
        installLifecycleObservers()
        callKit.startPushNotifications(api: api)
        // VoIP-push мог разбудить приложение раньше, чем восстановилась
        // сессия: досылаем отложенный ответ и догружаем имя собеседника.
        if pendingAcceptCallID != nil {
            pendingAcceptCallID = nil
            acceptIncomingDirect()
        }
        if phase == .incoming, let callID = session?.callID,
           session?.peer.isKnownName == false {
            enrichIncoming(callID: callID)
        }
    }

    /// Загружает историю звонков текущего аккаунта. `before` — эксклюзивный
    /// курсор: call_id или RFC 3339 (сервер понимает оба). Токенов LiveKit в
    /// истории нет по контракту, поэтому звонить «из истории» можно только
    /// повторным create.
    @discardableResult
    func loadHistory(before: String? = nil, limit: Int = 50) async -> [APICall] {
        guard let transport else { return [] }
        do {
            let page = try await transport.callHistory(before: before, limit: limit)
            history = page.calls
            return page.calls
        } catch {
            NXCallLog.error("call history: \(NXCallText.message(for: error))")
            return []
        }
    }

    /// Выход из аккаунта: активный звонок завершается, медиа гасится, CallKit
    /// получает отчёт о конце. Никаких «висит звонок» после sign out.
    func detach() async {
        if let callID = session?.callID {
            switch phase {
            case .outgoing:
                _ = try? await transport?.cancelCall(id: callID)
            case .incoming:
                _ = try? await transport?.rejectCall(id: callID, reason: "declined")
            case .connecting, .active:
                _ = try? await transport?.endCall(id: callID)
            default:
                break
            }
        }
        stopAllTimers()
        endRingingBackgroundTask()
        if let client = takeMediaClient() {
            await client.disconnect()
        }
        if callKitReported, let callID = session?.callID, !callID.isEmpty {
            callKit.reportEnded(callID: callID, reason: .remoteEnded)
        }
        callKit.reset()
        audio.deactivateForMedia()
        removeLifecycleObservers()
        callKit.stopPushNotifications()
        retireE2EEKey()
        history = []
        resetState()
        transport = nil
        me = nil
    }

    // MARK: - Исходящий звонок

    /// Звонок из открытого диалога. Сервер — единственный арбитр: он проверяет
    /// членство, блокировки и занятость и может ответить 403/409/503. Клиент
    /// не изображает звонок до ответа сервера.
    func startCall(chat: APIChat, kind: APICallKind) {
        guard phase == .idle else { return }
        guard transport != nil else {
            failImmediately(title: "Звонки недоступны",
                            message: "Сессия ещё не готова. Войдите заново.")
            return
        }
        guard !chat.isOfficial else {
            failImmediately(title: "Позвонить нельзя",
                            message: "Официальный аккаунт NEXUS принимает только сообщения — звонков у него нет.")
            return
        }
        guard let chatID = chat.id.isEmpty ? nil : chat.id else {
            failImmediately(title: "Позвонить нельзя", message: "У чата нет идентификатора.")
            return
        }
        guard chat.type != "group" else {
            failImmediately(title: "Позвонить нельзя",
                            message: "Звонки в группах пока не поддерживаются — только личные диалоги.")
            return
        }
        handledInvites.removeAll()
        cancelRequested = false
        // Аудиосессию готовим до отчёта CallKit: к моменту, когда система
        // откроет окно didActivate, категория уже должна быть playAndRecord.
        audio.prepareForCall(isVideo: kind == .video)
        session = NXCallSession(chatID: chatID,
                                kind: kind,
                                peer: NXCallPeer(chat: chat),
                                isCaller: true)
        updateSession { $0.audioRoute = self.audio.refreshRoute() }
        failure = nil
        retryTarget = .start
        elapsed = 0
        phase = .outgoing
        armRingTimeout(deadline: Date().addingTimeInterval(30))
        createOnServer()
    }

    /// Звонок из профиля, где открытого чата может не быть. Сервер сам
    /// создаст/найдёт личный диалог, после чего пойдёт обычный путь createCall.
    func startCall(with user: APIUser, kind: APICallKind, existingChat: APIChat?) {
        if let existingChat {
            startCall(chat: existingChat, kind: kind)
            return
        }
        guard phase == .idle else { return }
        guard transport != nil, !user.id.isEmpty else {
            failImmediately(title: "Звонки недоступны",
                            message: "Не удалось определить собеседника или сессию.")
            return
        }
        guard user.official != true else {
            failImmediately(title: "Позвонить нельзя",
                            message: "Официальный аккаунт NEXUS принимает только сообщения — звонков у него нет.")
            return
        }
        cancelRequested = false
        audio.prepareForCall(isVideo: kind == .video)
        session = NXCallSession(chatID: nil,
                                kind: kind,
                                peer: NXCallPeer(user: user, fallbackName: "@" + user.username),
                                isCaller: true)
        updateSession { $0.audioRoute = self.audio.refreshRoute() }
        failure = nil
        retryTarget = .start
        elapsed = 0
        phase = .outgoing
        armRingTimeout(deadline: Date().addingTimeInterval(30))
        openChatAndCreate(peerID: user.id)
    }

    private func openChatAndCreate(peerID: String) {
        guard let transport, !isWorking else { return }
        isWorking = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let chat = try await transport.createDirectChat(peerId: peerID)
                self.isWorking = false
                guard self.phase == .outgoing else { return }
                self.updateSession { current in
                    current.chatID = chat.id
                    if !current.peer.isKnownName {
                        current.peer = NXCallPeer(chat: chat)
                    }
                }
                self.createOnServer()
            } catch {
                self.isWorking = false
                guard self.phase == .outgoing else { return }
                self.failStart(error)
            }
        }
    }

    private func createOnServer() {
        guard let transport, !isWorking, let chatID = session?.chatID, !chatID.isEmpty,
              let clientCallID = session?.clientCallID, let kind = session?.kind else { return }
        isWorking = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let call = try await transport.createCall(chatId: chatID,
                                                          kind: kind,
                                                          clientCallId: clientCallID)
                self.isWorking = false
                // Пока шёл запрос, человек мог нажать «Отменить»: экран уже
                // закрыт, но серверный звонок надо погасить, иначе он будет
                // звонить собеседнику в пустоту.
                if self.cancelRequested || self.phase != .outgoing {
                    self.cancelRequested = false
                    _ = try? await transport.cancelCall(id: call.id)
                    return
                }
                self.applyCreated(call)
            } catch {
                self.isWorking = false
                if self.cancelRequested {
                    self.cancelRequested = false
                    return
                }
                guard self.phase == .outgoing else { return }
                self.failStart(error)
            }
        }
    }

    private func applyCreated(_ call: APICall) {
        updateSession { current in
            current.callID = call.id
            current.status = call.status
            current.startedAt = DateParsing.date(from: call.startedAt)
            current.answeredAt = DateParsing.date(from: call.answeredAt)
            current.ringExpiresAt = DateParsing.date(from: call.ringExpiresAt)
            current.livekit = call.livekit
            if !current.peer.isKnownName, let peer = call.peer {
                current.peer = NXCallPeer(user: peer, fallbackName: current.peer.name)
            }
        }
        if !callKitReported, let current = session {
            let reported = callKit.reportOutgoing(callID: call.id,
                                                  peerName: current.peer.displayName,
                                                  hasVideo: current.isVideo)
            callKitReported = reported
            callKitOutgoing = reported
            if !reported {
                // Системного экрана нет (нет права, симулятор, урезанная
                // сборка): звонок идёт в приложении, аудиосессию активируем
                // сами. Это не повод изображать системный звонок.
                NXCallLog.info("callkit screen unavailable; call continues in app")
            }
        }
        armRingTimeout(deadline: session?.ringExpiresAt ?? Date().addingTimeInterval(30))
        startWatcher()
        if call.isActive {
            // Сервер уже считает звонок активным (например, повтор после
            // потерянного ответа). Медиа поднимаем тем же путём, что и по
            // call.accept.
            handleRemoteAccepted(call)
        } else if call.isTerminal {
            applyRemoteTerminal(call, eventType: "call.end")
        }
    }

    private func failStart(_ error: Error) {
        retireE2EEKey()
        let message = NXCallText.message(for: error)
        stopAllTimers()
        endRingingBackgroundTask()
        failure = NXCallFailure(title: "Не удалось позвонить", message: message, retryable: true)
        retryTarget = .start
        phase = .failed
        isWorking = false
        pendingMediaCall = nil
        callKitReported = false
        callKitOutgoing = false
        callKitConnectedReported = false
        audio.deactivateForMedia()
        NXCallLog.error("call start: \(message)")
    }

    // MARK: - Входящий звонок

    private func beginIncoming(_ call: APICall, fallbackChat: APIChat?) {
        guard phase == .idle else {
            // Уже разговариваем: вежливо отказываем, чтобы сервер не держал
            // второго звонка в ringing. Сервер обычно не присылает invite
            // занятому абоненту, но клиент не должен на это рассчитывать.
            // Повторный invite того же звонка (переподключение сокета) не
            // должен отменить текущий разговор.
            if session?.callID != call.id {
                autoRejectBusy(callID: call.id)
            }
            return
        }
        guard handledInvites.insert(call.id).inserted else { return }
        // Приглашение на уже завершённый/пропущенный звонок — не входящий
        // звонок: не показываем кнопку «ответить» на то, что сервер закрыл.
        guard call.isRinging else {
            NXCallLog.error("call invite in status \(call.status) ignored")
            return
        }
        // Свои же другие устройства получают call.invite вместе с
        // собеседником (fan-out идёт по устройствам всех участников).
        // Показывать себе входящий звонок на исходящий нельзя: это не звонок
        // нам, а зеркало нашего же вызова.
        if let me = me, !me.id.isEmpty, call.initiatorId == me.id {
            NXCallLog.info("call invite for own outgoing call ignored")
            return
        }

        let chatPeer = fallbackChat.map { NXCallPeer(chat: $0) }
        let peer = NXCallPeer(user: call.peer,
                              fallbackName: chatPeer?.name ?? "",
                              fallbackUsername: chatPeer?.username ?? "",
                              fallbackVerified: chatPeer?.verified ?? false)
        var incoming = NXCallSession(clientCallID: call.id,
                                     chatID: call.chatId.isEmpty ? fallbackChat?.id : call.chatId,
                                     kind: call.kind,
                                     peer: peer,
                                     isCaller: false)
        incoming.callID = call.id
        incoming.status = call.status
        incoming.startedAt = DateParsing.date(from: call.startedAt)
        incoming.ringExpiresAt = DateParsing.date(from: call.ringExpiresAt)
        incoming.livekit = call.livekit
        session = incoming
        failure = nil
        retryTarget = nil
        elapsed = 0
        phase = .incoming
        // Категория playAndRecord нужна до отчёта CallKit: на заблокированном
        // экране без неё системный экран входящего звонка может не появиться.
        beginRingingBackgroundTaskIfNeeded()
        audio.prepareForCall(isVideo: incoming.isVideo)
        updateSession { $0.audioRoute = self.audio.refreshRoute() }
        callKitReported = callKit.reportIncoming(callID: call.id,
                                                 peerName: incoming.peer.displayName,
                                                 hasVideo: incoming.isVideo)
        callKitOutgoing = false
        haptics.tap()
        armRingTimeout(deadline: incoming.ringExpiresAt ?? Date().addingTimeInterval(30))
        if !incoming.peer.isKnownName {
            enrichIncoming(callID: call.id)
        }
    }

    /// VoIP-push не несёт ни имени, ни вида звонка — только opaque ids
    /// (ADR-0009). Поэтому сначала показываем «входящий звонок» и CallKit-отчёт
    /// с нейтральным именем, а детали догружаем из REST. Если сервер не ответил,
    /// имя остаётся неизвестным: выдумывать его нельзя.
    func handleVoIPPush(callID: String, chatID: String?, kind: String) {
        guard phase == .idle, !callID.isEmpty else {
            if phase.isLive, session?.callID != callID {
                autoRejectBusy(callID: callID)
            }
            return
        }
        guard handledInvites.insert(callID).inserted else { return }
        var incoming = NXCallSession(clientCallID: callID,
                                     chatID: chatID,
                                     kind: .audio,
                                     peer: NXCallPeer(name: ""),
                                     isCaller: false)
        incoming.callID = callID
        incoming.status = "ringing"
        session = incoming
        failure = nil
        retryTarget = nil
        elapsed = 0
        phase = .incoming
        // Пуш не несёт вид звонка: категорию готовим как аудиозвонок, а
        // enrichIncoming уточнит её, если сервер скажет «video».
        beginRingingBackgroundTaskIfNeeded()
        audio.prepareForCall(isVideo: false)
        updateSession { $0.audioRoute = self.audio.refreshRoute() }
        // CallKit обязан получить отчёт до completion VoIP-push, поэтому имя
        // нейтральное: имя собеседника придёт отдельным update.
        callKitReported = callKit.reportIncoming(callID: callID,
                                                 peerName: "NEXUS",
                                                 hasVideo: false)
        callKitOutgoing = false
        haptics.tap()
        armRingTimeout(deadline: Date().addingTimeInterval(30))
        enrichIncoming(callID: callID)
    }

    /// Догружает профиль собеседника и настоящий вид звонка для входящего.
    /// Ошибка здесь не отменяет звонок: имя останется неизвестным, но принять
    /// его всё равно можно (сервер проверит права при accept).
    private func enrichIncoming(callID: String) {
        guard let transport else { return }
        Task { [weak self] in
            guard let self, let call = try? await transport.fetchCall(id: callID) else { return }
            guard self.phase == .incoming || self.phase == .connecting,
                  self.session?.callID == callID else { return }
            self.applyRemoteMeta(call)
            if self.phase == .incoming {
                // Вид звонка из REST авторитетнее пуша: обновляем категорию
                // аудиосессии до ответа, пока окно CallKit ещё закрыто.
                self.audio.prepareForCall(isVideo: call.kind == .video)
            }
            if self.callKitReported, let current = self.session, current.peer.isKnownName {
                self.callKit.updateIncoming(callID: callID,
                                            peerName: current.peer.displayName,
                                            hasVideo: current.isVideo)
            }
            if call.isTerminal {
                self.applyRemoteTerminal(call, eventType: "call.end")
            }
        }
    }

    /// Принять входящий. Ответ сервера — единственное подтверждение; медиа
    /// поднимается из выданного в ответе LiveKit-токена. Если звонок отчитан
    /// в CallKit, ответ обязан пройти через CXAnswerCallAction: иначе
    /// системный экран остался бы «звонящим», а аудиосессия — неактивной.
    func acceptIncoming() {
        guard let callID = session?.callID, !callID.isEmpty else { return }
        guard phase == .incoming || (phase == .failed && retryTarget == .accept) else { return }
        guard !isWorking, !awaitingSystemAnswer else { return }
        retryTarget = .accept
        if callKitReported, phase == .incoming {
            awaitingSystemAnswer = true
            callKit.requestAnswer(callID: callID)
            return
        }
        acceptIncomingDirect()
    }

    /// Непосредственный accept на сервере. Вызывается либо напрямую (нет
    /// системного экрана), либо из CXAnswerCallAction через systemAnswer.
    private func acceptIncomingDirect() {
        guard let callID = session?.callID, !callID.isEmpty else { return }
        guard phase == .incoming || (phase == .failed && retryTarget == .accept) else { return }
        guard !isWorking else { return }
        guard let transport else {
            // Приложение разбужено VoIP-push раньше, чем восстановилась
            // сессия: accept не теряем, он уйдёт из attach.
            pendingAcceptCallID = callID
            updateSession { $0.notice = "Сессия ещё восстанавливается: ответим, как только будет готово." }
            return
        }
        isWorking = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let call = try await transport.acceptCall(id: callID)
                self.isWorking = false
                guard self.phase == .incoming || self.phase == .failed else { return }
                self.applyAccepted(call)
            } catch {
                self.isWorking = false
                guard self.phase == .incoming || self.phase == .failed else { return }
                self.failAccept(error)
            }
        }
    }

    private func applyAccepted(_ call: APICall) {
        updateSession { current in
            current.callID = call.id
            current.status = call.status
            current.answeredAt = DateParsing.date(from: call.answeredAt)
            current.ringExpiresAt = DateParsing.date(from: call.ringExpiresAt)
            current.livekit = call.livekit ?? current.livekit
            if let peer = call.peer, !current.peer.isKnownName {
                current.peer = NXCallPeer(user: peer, fallbackName: current.peer.name)
            }
        }
        failure = nil
        retryTarget = nil
        phase = .connecting
        stopRingTimer()
        endRingingBackgroundTask()
        if endRequestedWhileAnswering {
            // Человек нажал «завершить» пока accept летел: завершаем сразу
            // после подтверждения сервером, не оставляя висящий звонок.
            endRequestedWhileAnswering = false
            endActiveCall()
            return
        }
        connectMediaIfPossible(call)
    }

    private func failAccept(_ error: Error) {
        retireE2EEKey()
        let message = NXCallText.message(for: error)
        stopAllTimers()
        endRingingBackgroundTask()
        failure = NXCallFailure(title: "Не удалось ответить",
                                message: message,
                                retryable: true)
        retryTarget = .accept
        phase = .failed
        isWorking = false
        awaitingSystemAnswer = false
        endRequestedWhileAnswering = false
        pendingAcceptCallID = nil
        // Системный экран уже считает звонок отвеченным (CXAnswerCallAction
        // fulfilled): если ответить не удалось, CallKit обязан узнать конец,
        // иначе на локскрине останется висеть «идущий» звонок.
        if callKitReported, let callID = session?.callID, !callID.isEmpty {
            callKit.reportEnded(callID: callID, reason: .failed)
        }
        callKitReported = false
        callKitOutgoing = false
        callKitConnectedReported = false
        audio.deactivateForMedia()
        NXCallLog.error("call accept: \(message)")
    }

    // MARK: - Завершение

    func rejectIncoming() {
        guard phase == .incoming, let callID = session?.callID else { return }
        if isWorking {
            // accept уже в пути: отклонить запрос нельзя, но после
            // подтверждения сервером звонок нужно сразу завершить.
            endRequestedWhileAnswering = true
            return
        }
        awaitingSystemAnswer = false
        isWorking = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let call = try await self.transport?.rejectCall(id: callID, reason: "declined")
                self.isWorking = false
                self.finishEnded(status: call?.status ?? "declined",
                                 reason: call?.endReason ?? "declined",
                                 local: true)
            } catch {
                self.isWorking = false
                // Отклонение — локальное решение человека; даже если сервер
                // не ответил, показывать «звонит дальше» нельзя. Сервер сам
                // закроет звонок по таймауту, если запрос не дошёл.
                NXCallLog.error("call reject: \(NXCallText.message(for: error))")
                self.finishEnded(status: "declined", reason: "declined", local: true)
            }
        }
    }

    func cancelOutgoing() {
        guard phase == .outgoing else { return }
        guard let callID = session?.callID else {
            // create ещё в пути. Экран закрываем сразу, а серверный звонок
            // погасим при получении call_id (createOnServer).
            cancelRequested = true
            stopAllTimers()
            isWorking = false
            finishEnded(status: "ended", reason: "canceled", local: true)
            return
        }
        guard !isWorking else { return }
        isWorking = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let call = try await self.transport?.cancelCall(id: callID)
                self.isWorking = false
                self.finishEnded(status: call?.status ?? "ended",
                                 reason: call?.endReason ?? "canceled",
                                 local: true)
            } catch {
                self.isWorking = false
                NXCallLog.error("call cancel: \(NXCallText.message(for: error))")
                self.finishEnded(status: "ended", reason: "canceled", local: true)
            }
        }
    }

    func endActiveCall() {
        guard phase == .connecting || phase == .active, let callID = session?.callID else {
            // До серверного call_id завершать нечего: звонок ещё не создан.
            if phase == .outgoing { cancelOutgoing() }
            return
        }
        guard !isWorking else { return }
        isWorking = true
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.transport?.endCall(id: callID)
            } catch {
                NXCallLog.error("call end: \(NXCallText.message(for: error))")
            }
            self.isWorking = false
            self.finishEnded(status: "ended", reason: "hangup", local: true)
        }
    }

    /// Повторить неудавшееся действие тем же путём. Для createCall повтор
    /// использует тот же client_call_id, поэтому сервер не создаст второй звонок.
    func retry() {
        guard let target = retryTarget else { return }
        failure = nil
        switch target {
        case .start:
            phase = .outgoing
            if let chatID = session?.chatID, !chatID.isEmpty {
                createOnServer()
            } else if let peerID = session?.peer.userID, !peerID.isEmpty {
                openChatAndCreate(peerID: peerID)
            } else {
                failImmediately(title: "Не удалось позвонить",
                                message: "Потерян идентификатор собеседника — начните звонок заново.")
            }
        case .accept:
            phase = .incoming
            acceptIncoming()
        }
    }

    /// Закрыть карточку (завершённого звонка или ошибки) и вернуться в idle.
    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        stopAllTimers()
        endRingingBackgroundTask()
        if let client = takeMediaClient() {
            Task { await client.disconnect() }
        }
        if callKitReported, let callID = session?.callID, !callID.isEmpty {
            // Защита от гонки: карточку закрыли, а отчёт о конце не ушёл.
            callKit.reportEnded(callID: callID, reason: .remoteEnded)
        }
        audio.deactivateForMedia()
        retireE2EEKey()
        resetState()
    }

    private func failImmediately(title: String, message: String) {
        retireE2EEKey()
        session = nil
        failure = NXCallFailure(title: title, message: message, retryable: false)
        retryTarget = nil
        phase = .failed
        audio.deactivateForMedia()
    }

    private func finishEnded(status: String, reason: String?, local: Bool) {
        // Если звонок уже оборвался по ошибке медиа, оставляем экран ошибки:
        // он честнее, чем «разговор завершён» без разговора.
        if phase == .failed || phase == .ended || phase == .idle { return }
        retireE2EEKey()
        let endedSession = session
        updateSession { current in
            current.status = status
            current.endReason = reason
            current.endedAt = Date()
            current.isAudioInterrupted = false
        }
        stopAllTimers()
        endRingingBackgroundTask()
        pendingMediaCall = nil
        awaitingSystemAnswer = false
        endRequestedWhileAnswering = false
        pendingAcceptCallID = nil
        interruptedMutePreference = nil
        isAudioInterrupted = false
        if let client = takeMediaClient() {
            Task { await client.disconnect() }
        }
        if callKitReported, let callID = endedSession?.callID, !callID.isEmpty {
            callKit.reportEnded(callID: callID,
                                reason: Self.callKitReason(status: status, reason: reason))
        }
        callKitReported = false
        callKitOutgoing = false
        callKitConnectedReported = false
        // Звук гасим сразу, не дожидаясь didDeactivate: иначе после конца
        // звонка мог бы остаться работающий аудиодвижок.
        audio.deactivateForMedia()
        retryTarget = nil
        failure = nil
        phase = .ended
        isWorking = false
        elapsed = endedSession?.duration() ?? elapsed
        _ = local
        scheduleAutoDismiss()
    }

    /// Терминальное событие/статус от сервера: call.reject/cancel/end или
    /// звонок, который сервер уже закрыл. Причина показывается человеку.
    private func applyRemoteTerminal(_ call: APICall, eventType: String) {
        if phase == .failed || phase == .ended || phase == .idle { return }
        var reason = call.endReason
        if reason == nil {
            switch call.status {
            case "missed": reason = "timeout"
            case "declined": reason = "declined"
            case "busy": reason = "busy"
            case "failed": reason = "failed"
            default: reason = eventType == "call.cancel" ? "canceled" : "hangup"
            }
        }
        updateSession { current in
            current.status = call.status
            current.endReason = reason
            current.endedAt = DateParsing.date(from: call.endedAt)
        }
        finishEnded(status: call.status, reason: reason, local: false)
    }

    private static func callKitReason(status: String, reason: String?) -> NXCallEndReason {
        switch (reason ?? "").lowercased() {
        case "declined", "canceled", "cancelled":
            return .declined
        case "timeout":
            return .unanswered
        case "failed":
            return .failed
        default:
            break
        }
        switch status {
        case "missed": return .unanswered
        case "declined": return .declined
        case "failed": return .failed
        default: return .remoteEnded
        }
    }

    // MARK: - События WebSocket

    /// Точка входа из AppSession.applyRealtime. `fallbackChat` — чат события,
    /// если он есть в локальном состоянии: оттуда берётся имя собеседника для
    /// серверного пейлоада без профиля.
    func handleRealtimeEvent(type: String, call: APICall, fallbackChat: APIChat?) {
        switch type {
        case "call.invite":
            beginIncoming(call, fallbackChat: fallbackChat)
        case "call.accept":
            guard let current = session, current.callID == call.id else { return }
            if current.isCaller {
                if phase == .outgoing || phase == .connecting {
                    handleRemoteAccepted(call)
                }
            } else if phase == .incoming {
                // Ответили на другом устройстве этого же аккаунта: здесь
                // входящий экран больше не актуален. Не показываем ни
                // «принят», ни ошибку — звонок идёт в другом месте.
                remoteAnsweredElsewhere(call)
            }
        case "call.reject", "call.cancel", "call.end":
            guard let current = session, current.callID == call.id else { return }
            guard phase.isLive || phase == .incoming else { return }
            applyRemoteTerminal(call, eventType: type)
        default:
            break
        }
    }

    /// Собеседник принял (call.accept или active-статус из REST). Нужно
    /// получить свежий LiveKit-токен и подключить медиа; без этого фаза active
    /// не наступает.
    private func handleRemoteAccepted(_ call: APICall) {
        guard let current = session, current.isCaller else { return }
        guard phase == .outgoing || phase == .connecting else { return }
        // Повторное событие accept или одновременный ответ опроса не должны
        // поднимать вторую медиасессию и второй UIKit-слой видео.
        if phase == .connecting, media != nil { return }
        phase = .connecting
        stopRingTimer()
        updateSession { value in
            value.status = call.status
            value.answeredAt = DateParsing.date(from: call.answeredAt)
            if let livekit = call.livekit { value.livekit = livekit }
            if let peer = call.peer, !value.peer.isKnownName {
                value.peer = NXCallPeer(user: peer, fallbackName: value.peer.name)
            }
        }
        // В event токена нет — нужен свежий. Если сервер недоступен, пробуем
        // токен, выданный при create: он ещё может быть жив.
        if call.livekit?.isUsable != true, let callID = current.callID, let transport {
            Task { [weak self] in
                guard let self else { return }
                var resolved = call
                if let fresh = try? await transport.fetchCall(id: callID) {
                    self.updateSession { $0.livekit = fresh.livekit ?? $0.livekit }
                    resolved = fresh
                }
                guard self.phase == .connecting else { return }
                self.connectMediaIfPossible(resolved)
            }
            return
        }
        connectMediaIfPossible(call)
    }

    /// Звонок приняли на другом устройстве этого аккаунта: снимаем входящий
    /// экран и CallKit-отчёт, не показывая терминальную карточку — здесь
    /// ничего не произошло.
    private func remoteAnsweredElsewhere(_ call: APICall) {
        guard let callID = session?.callID, callID == call.id else { return }
        retireE2EEKey(callID)
        stopAllTimers()
        endRingingBackgroundTask()
        pendingMediaCall = nil
        awaitingSystemAnswer = false
        pendingAcceptCallID = nil
        if callKitReported {
            callKit.reportEnded(callID: callID, reason: .remoteEnded)
            callKitReported = false
        }
        audio.deactivateForMedia()
        resetState()
    }

    /// Запасной путь для исходящего: опрос GET /v1/calls/{id} раз в три
    /// секунды, пока не ответили. Нужен, если WS-событие потерялось или сокет
    /// переподключается; никаких локальных «догадок» — только ответ сервера.
    private func startWatcher() {
        watcher?.cancel()
        guard let callID = session?.callID, transport != nil else { return }
        watcher = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { return }
                guard self.phase == .outgoing, let transport = self.transport else { return }
                guard let fresh = try? await transport.fetchCall(id: callID) else { continue }
                self.applyRemoteMeta(fresh)
                if fresh.isTerminal {
                    self.applyRemoteTerminal(fresh, eventType: "call.end")
                    return
                }
                if fresh.isActive {
                    self.handleRemoteAccepted(fresh)
                    return
                }
            }
        }
    }

    private func applyRemoteMeta(_ call: APICall) {
        updateSession { current in
            current.callID = call.id
            current.status = call.status
            if let started = DateParsing.date(from: call.startedAt) { current.startedAt = started }
            if let answered = DateParsing.date(from: call.answeredAt) { current.answeredAt = answered }
            if let expires = DateParsing.date(from: call.ringExpiresAt) { current.ringExpiresAt = expires }
            if let livekit = call.livekit, livekit.isUsable { current.livekit = livekit }
            if let peer = call.peer, !current.peer.isKnownName {
                current.peer = NXCallPeer(user: peer, fallbackName: current.peer.name)
            }
            // Вид звонка из REST авторитетнее: VoIP-push его не несёт.
            current.kind = call.kind
        }
    }

    // MARK: - Медиа

    private func connectMediaIfPossible(_ call: APICall) {
        guard let current = session else { return }
        guard let livekit = call.livekit ?? current.livekit, livekit.isUsable else {
            mediaFailure("Сервер не выдал параметры LiveKit (url/token), медиаканал поднять нечем.")
            return
        }
        guard URL(string: livekit.url) != nil else {
            mediaFailure("Сервер вернул некорректный адрес LiveKit.")
            return
        }
        guard media == nil, phase == .connecting else { return }
        // Медиа поднимаем только внутри активного окна аудиосессии. CallKit
        // активирует сессию сам после ответа/CXStartCallAction; без этого
        // LiveKit не имеет права запускать аудиодвижок.
        if callKitReported {
            guard audio.isMediaAudioReady else {
                if pendingMediaCall == nil {
                    pendingMediaCall = call
                    armAudioActivationWait()
                }
                return
            }
            startMediaConnection(call)
        } else {
            startMediaConnectionWithManualAudio(call)
        }
    }

    /// Ждём окно didActivate разумное время. По документации Apple оно
    /// приходит сразу после fulfill, но iOS 27 иногда не присылает его для
    /// исходящего звонка — вечное «Соединяем…» недопустимо.
    private func armAudioActivationWait() {
        audioWaitTask?.cancel()
        let timeout = max(0.1, audioActivationTimeout)
        audioWaitTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.audioWaitTask = nil
            // Система в прерывании: активировать сессию самим нельзя,
            // дождёмся его окончания и повторим попытку.
            if self.isAudioInterrupted {
                self.armAudioActivationWait()
                return
            }
            guard self.phase == .connecting, let call = self.pendingMediaCall else { return }
            self.pendingMediaCall = nil
            NXCallLog.error("callkit audio activation timed out; activating audio session manually")
            self.startMediaConnectionWithManualAudio(call)
        }
    }

    /// Резервный путь, когда системного экрана/окна CallKit нет: активируем
    /// AVAudioSession сами. Ошибка активации — честный провал звонка.
    private func startMediaConnectionWithManualAudio(_ call: APICall) {
        do {
            try audio.activateForMedia(isVideo: session?.isVideo == true)
        } catch {
            mediaFailure("Не удалось активировать аудиосеанс: \(error.localizedDescription)")
            return
        }
        startMediaConnection(call)
    }

    /// Ключ E2EE на момент connect. Возвращает сырые 32 байта MLS и эпоху.
    /// Протокольный провайдер — основной путь (epoch/envelope/rotation);
    /// легаси-замыкание эпохи не знает, поэтому 0. nil — ключа нет, и звонок
    /// обязан завершиться (fail closed), а не поднимать plaintext-медиа.
    private func e2eeKeyMaterial(for call: APICall) throws -> (key: Data, epoch: UInt64)? {
        if let keyProvider {
            let material = try keyProvider.exportCallKeyMaterial(groupId: call.chatId,
                                                                 callId: call.id,
                                                                 expectedEpoch: nil)
            let epoch = material.epoch
            let key = material.copyRawKeyAndZeroize()
            return (key, epoch)
        }
        guard let key = e2eeKeyProvider?(call), !key.isEmpty else { return nil }
        return (key, 0)
    }

    /// Ключ для connect или видимый fail-closed: причина уже выставлена в
    /// failure, звонок завершается на сервере, plaintext-медиа не поднимается.
    private func resolveE2EEKeyMaterial(for call: APICall) -> (key: Data, epoch: UInt64)? {
        do {
            guard let material = try e2eeKeyMaterial(for: call) else {
                mediaFailure("E2EE-ключ звонка недоступен. Незашифрованный звонок запрещён.")
                return nil
            }
            return material
        } catch {
            mediaFailure("E2EE-ключ звонка недоступен: \(error.localizedDescription)")
            return nil
        }
    }

    /// Терминальный переход: ключ звонка больше не нужен. Идемпотентно;
    /// вызывается на обоих концах (звонящий/принявший), в том числе когда
    /// ключ ещё ни разу не выводился — Rust-ядро tombstones call id.
    ///
    /// Если провайдера нет (легаси-замыкание или звонок без ключа), выходим
    /// молча: MLS-реестр в этом пути не открывался, tombstone-ать нечего.
    private func retireE2EEKey(_ callID: String? = nil) {
        guard let keyProvider, let resolved = callID ?? session?.callID, !resolved.isEmpty else {
            return
        }
        keyProvider.retireCallKey(callId: resolved)
    }

    private func startMediaConnection(_ call: APICall) {
        guard let current = session, media == nil, phase == .connecting else { return }
        guard let livekit = call.livekit ?? current.livekit, livekit.isUsable,
              let url = URL(string: livekit.url) else { return }
        guard let callID = current.callID, !callID.isEmpty else {
            mediaFailure("Серверный id звонка неизвестен: медиаканал поднять нельзя.")
            return
        }
        updateSession { $0.livekit = livekit; $0.media = .connecting }
        // callID — явный параметр и фабрики, и connect: Android-мосту он нужен
        // для привязки MLS-ключа и фильтра событий чужого звонка.
        let client = mediaFactory(callID)
        media = client
        client.onStateChange = { [weak self, weak client] state in
            guard let self, let client, self.media === client else { return }
            self.applyMediaState(state)
        }
        client.onRemoteVideoChanged = { [weak self, weak client] in
            guard let self, let client, self.media === client else { return }
            self.videoRevision += 1
        }
        client.onLocalVideoChanged = { [weak self, weak client] in
            guard let self, let client, self.media === client else { return }
            self.videoRevision += 1
        }
        // E2EE включается только если слой звонка реально передал ключ.
        client.onE2EEStateChange = { [weak self, weak client] state in
            guard let self, let client, self.media === client else { return }
            self.applyE2EEState(state)
        }
        let videoEnabled = current.kind == .video
        let token = livekit.token
        // Fail closed: an unencrypted media call is not an acceptable
        // fallback. Until the call layer supplies the MLS-derived key, the
        // user sees an explicit error instead of a silent DTLS-only call.
        guard let e2eeMaterial = resolveE2EEKeyMaterial(for: call) else { return }
        installedE2EEKeyEpoch = e2eeMaterial.epoch
        e2eeKeyConfigured = true
        // Медиаканал не может висеть «Соединяем…» вечно: сервер согласился,
        // но connect не завершился — это тоже провал, и о нём надо сказать,
        // а не держать человека перед вечным спиннером.
        mediaTimer?.cancel()
        mediaTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard let self, !Task.isCancelled, self.phase == .connecting else { return }
            self.mediaFailure("Медиа не подключилось за 20 секунд: сеть до LiveKit недоступна или сервер не отвечает.")
        }
        Task { [weak self, weak client] in
            guard let self, let client else { return }
            // Локальная копия ключа живёт только до конца connect и стирается
            // после: ни в NXCallSession, ни в логах ключа нет.
            var key = e2eeMaterial.key
            defer {
                if !key.isEmpty { key.resetBytes(in: 0..<key.count) }
            }
            do {
                try await client.connect(url: url,
                                         token: token,
                                         videoEnabled: videoEnabled,
                                         callID: callID,
                                         e2eeKey: key)
                // Если человека заглушили (или система прервала звук) ещё до
                // конца connect, микрофон не должен оказаться включённым:
                // Native-клиент публикует его включённым сразу после connect.
                if self.session?.isMuted == true {
                    try? await client.setMicrophone(enabled: false)
                }
            } catch {
                guard self.media === client else { return }
                self.mediaFailure(error.localizedDescription)
            }
        }
    }

    private func applyMediaState(_ state: NXCallMediaState) {
        guard session != nil else { return }
        updateSession { $0.media = state }
        switch state {
        case .connected:
            mediaTimer?.cancel()
            mediaTimer = nil
            if phase == .connecting { maybeActivateAfterMedia() }
        case .failed(let reason), .unavailable(let reason):
            mediaFailure(reason)
        case .pending, .connecting:
            break
        }
    }

    /// Фаза active наступает после медиа И подтверждения E2EE. До этого
    /// CallKit не получает «connected»: системный экран не должен показывать
    /// разговор, которого ещё (или вообще) нет.
    private func maybeActivateAfterMedia() {
        guard phase == .connecting, session?.media.isConnected == true else { return }
        if e2eeKeyConfigured, session?.isE2EE != true {
            armE2EEConfirmationTimeout()
            return
        }
        activate()
    }

    /// E2EE-ключ передан, но SDK ещё не подтвердил шифрование. Ждём не
    /// бесконечно: неподтверждённый E2EE — это не звонок.
    private func armE2EEConfirmationTimeout() {
        guard e2eeConfirmTask == nil else { return }
        let timeout = max(0.2, e2eeConfirmationTimeout)
        e2eeConfirmTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard let self, !Task.isCancelled, self.phase == .connecting else { return }
            self.mediaFailure("E2EE-медиа не подтверждено SDK за \(Int(timeout.rounded())) с. Звонок завершён: выдавать неподтверждённое шифрование за разговор нельзя.")
        }
    }

    private func applyE2EEState(_ state: NXCallE2EEState) {
        switch state {
        case .inactive:
            updateSession { $0.isE2EE = false }
        case .active:
            updateSession { $0.isE2EE = true }
            e2eeConfirmTask?.cancel()
            e2eeConfirmTask = nil
            if phase == .connecting, session?.media.isConnected == true {
                activate()
            }
        case .failed(let reason):
            updateSession { $0.isE2EE = false }
            guard phase == .connecting || phase == .active else { return }
            mediaFailure("E2EE-медиа не работает: \(reason). Незашифрованный звонок запрещён.")
        }
    }

    private func activate() {
        guard phase == .connecting, session != nil else { return }
        e2eeConfirmTask?.cancel()
        e2eeConfirmTask = nil
        phase = .active
        let route = audio.refreshRoute()
        updateSession { current in
            current.status = "active"
            current.connectedAt = Date()
            current.media = .connected
            // Видеозвонок по умолчанию начинает с включённой камеры: именно
            // это человек выбрал кнопкой «видеозвонок». Выключить он может
            // кнопкой камеры, и тогда состояние меняет адаптер.
            current.isCameraOn = current.isVideo
            current.audioRoute = route
            current.isSpeakerOn = route == .speaker
        }
        elapsed = 0
        startTicker()
        if callKitReported, callKitOutgoing, !callKitConnectedReported,
           let callID = session?.callID {
            // Строго после медиа и подтверждённого E2EE.
            callKitConnectedReported = true
            callKit.reportConnected(callID: callID)
        }
        haptics.success()
    }

    /// Медиа не поднялось. Это не «ошибка сети в углу экрана»: без медиа
    /// звонок бессмыслен, поэтому он завершается и на сервере, а UI объясняет
    /// причину. Именно здесь чаще всего оказывается сборка без LiveKit SDK.
    private func mediaFailure(_ reason: String) {
        guard phase == .connecting || phase == .active else { return }
        let callID = session?.callID
        retireE2EEKey(callID)
        stopAllTimers()
        endRingingBackgroundTask()
        phase = .failed
        failure = NXCallFailure(
            title: "Медиа недоступно",
            message: reason + "\n\nБез аудио/видео звонок невозможен, поэтому он завершён на сервере.",
            retryable: false
        )
        retryTarget = nil
        isWorking = false
        pendingMediaCall = nil
        pendingAcceptCallID = nil
        awaitingSystemAnswer = false
        endRequestedWhileAnswering = false
        e2eeKeyConfigured = false
        if callKitReported, let callID, !callID.isEmpty {
            callKit.reportEnded(callID: callID, reason: .failed)
        }
        callKitReported = false
        callKitOutgoing = false
        callKitConnectedReported = false
        audio.deactivateForMedia()
        let client = takeMediaClient()
        Task { [weak self] in
            if let client { await client.disconnect() }
            guard let self, let callID, let transport = self.transport else { return }
            _ = try? await transport.endCall(id: callID)
        }
        haptics.error()
        NXCallLog.error("call media: \(reason)")
    }

    /// Забирает медиа-клиент из сервиса, чтобы погасить его ровно один раз.
    /// Возврат синхронный: иначе `resetState()` успел бы обнулить ссылку, и
    /// отключение комнаты потерялось бы.
    private func takeMediaClient() -> (any NXCallMediaClient)? {
        let client = media
        media = nil
        return client
    }

    // MARK: - Управление медиа

    func toggleMute() {
        guard phase == .active, let session else { return }
        guard let media = media, session.media.isConnected else {
            updateSession { $0.notice = "Микрофон недоступен: медиаканал не подключён." }
            return
        }
        guard !muteChangeInFlight else { return }
        let target = !session.isMuted
        muteChangeInFlight = true
        Task { [weak self] in
            guard let self else { return }
            do {
                try await media.setMicrophone(enabled: !target)
                self.muteChangeInFlight = false
                self.updateSession { $0.isMuted = target; $0.notice = nil }
                if self.isAudioInterrupted {
                    // Человек сам переключил микрофон во время прерывания:
                    // после него вернём именно это предпочтение.
                    self.interruptedMutePreference = target
                }
                self.syncMuteToCallKit(target)
                haptics.tap()
            } catch {
                self.muteChangeInFlight = false
                self.updateSession { $0.notice = "Не удалось переключить микрофон: \(error.localizedDescription)" }
            }
        }
    }

    private func syncMuteToCallKit(_ muted: Bool) {
        guard callKitReported, phase == .active,
              let callID = session?.callID, !callID.isEmpty else { return }
        callKit.syncMuted(callID: callID, muted: muted)
    }

    /// Действие mute с системного экрана. Completion отражает реальный
    /// результат: CallKit-action нельзя fulfill, если микрофон не переключился.
    func systemMute(callID: String, muted: Bool, completion: @escaping (Bool) -> Void) {
        guard session?.callID == callID, phase == .active else {
            completion(false)
            return
        }
        guard let media, session?.media.isConnected == true else {
            completion(false)
            return
        }
        guard !muteChangeInFlight else {
            completion(false)
            return
        }
        guard (session?.isMuted ?? false) != muted else {
            // Состояние уже такое (например, эхо нашего же mute) — повтор не
            // нужен, но действие честно выполнено.
            completion(true)
            return
        }
        muteChangeInFlight = true
        Task { [weak self] in
            guard let self else {
                completion(false)
                return
            }
            do {
                try await media.setMicrophone(enabled: !muted)
                self.muteChangeInFlight = false
                self.updateSession { $0.isMuted = muted; $0.notice = nil }
                completion(true)
            } catch {
                self.muteChangeInFlight = false
                self.updateSession { $0.notice = "Не удалось переключить микрофон: \(error.localizedDescription)" }
                completion(false)
            }
        }
    }

    func toggleSpeaker() {
        guard phase == .active, let session else { return }
        guard session.media.isConnected else {
            updateSession { $0.notice = "Маршрут звука недоступен: медиаканал не подключён." }
            return
        }
        let target = !session.audioRoute.isSpeaker
        do {
            let route = try audio.setSpeaker(enabled: target)
            handleAudioRouteChange(route)
            haptics.tap()
        } catch {
            updateSession { $0.notice = "Не удалось переключить звук: \(error.localizedDescription)" }
        }
    }

    func toggleCamera() {
        guard phase == .active, let session, session.isVideo else { return }
        guard let media = media, session.media.isConnected else {
            updateSession { $0.notice = "Камера недоступна: медиаканал не подключён." }
            return
        }
        let target = !session.isCameraOn
        Task { [weak self] in
            do {
                try await media.setCamera(enabled: target)
                self?.updateSession { $0.isCameraOn = target; $0.notice = nil }
                self?.videoRevision += 1
                haptics.tap()
            } catch {
                self?.updateSession { $0.notice = "Не удалось переключить камеру: \(error.localizedDescription)" }
            }
        }
    }

    func flipCamera() {
        guard phase == .active, let session, session.isVideo else { return }
        guard let media = media, session.media.isConnected else {
            updateSession { $0.notice = "Камера недоступна: медиаканал не подключён." }
            return
        }
        Task { [weak self] in
            do {
                try await media.flipCamera()
                self?.updateSession { $0.isFrontCamera.toggle(); $0.notice = nil }
                self?.videoRevision += 1
                haptics.tap()
            } catch {
                self?.updateSession { $0.notice = "Не удалось повернуть камеру: \(error.localizedDescription)" }
            }
        }
    }

    // MARK: - CallKit

    /// Системный экран ответил на звонок (lock screen / кнопка в CallKit UI).
    func systemAnswer(callID: String) {
        guard session?.callID == callID else { return }
        awaitingSystemAnswer = false
        guard phase == .incoming else { return }
        acceptIncomingDirect()
    }

    /// Системный ответ не удалось провести через CXAnswerCallAction: дальше
    /// звонок живёт в приложении, аудиосессию активируем сами. Это не
    /// «успешный CallKit-звонок»: системного экрана просто нет.
    func systemAnswerRequestFailed(callID: String) {
        guard session?.callID == callID, phase == .incoming else { return }
        awaitingSystemAnswer = false
        callKitReported = false
        callKitOutgoing = false
        NXCallLog.error("callkit answer failed; falling back to in-app accept")
        acceptIncomingDirect()
    }

    /// Отчёт в CallKit не удался (нет права/симулятор/система отказала):
    /// звонок продолжается внутри приложения с ручной активацией аудиосессии.
    func systemCallKitReportUnavailable(callID: String) {
        guard session?.callID == callID else { return }
        callKitReported = false
        callKitOutgoing = false
        callKitConnectedReported = false
        NXCallLog.error("callkit report unavailable; call continues in app")
        guard phase == .connecting, let call = pendingMediaCall else { return }
        pendingMediaCall = nil
        audioWaitTask?.cancel()
        audioWaitTask = nil
        startMediaConnectionWithManualAudio(call)
    }

    func systemEnd(callID: String) {
        guard session?.callID == callID else { return }
        awaitingSystemAnswer = false
        pendingMediaCall = nil
        switch phase {
        case .incoming:
            rejectIncoming()
        case .outgoing:
            cancelOutgoing()
        case .connecting, .active:
            endActiveCall()
        case .ended, .failed:
            dismiss()
        case .idle:
            break
        }
    }

    func systemProviderReset() {
        awaitingSystemAnswer = false
        pendingMediaCall = nil
        pendingAcceptCallID = nil
        audio.deactivateForMedia()
        if phase.isLive {
            finishEnded(status: "ended", reason: "hangup", local: true)
        }
    }

    /// CallKit активировал аудиосессию: LiveKit-движок уже разрешён
    /// (NXCallAudioSession.callKitDidActivate), теперь можно поднимать медиа.
    func systemAudioActivated() {
        callKitAudioActive = true
        audioWaitTask?.cancel()
        audioWaitTask = nil
        // Если система сама вернула звук после прерывания — восстанавливаем
        // микрофон по предпочтению человека.
        if interruptedMutePreference != nil {
            isAudioInterrupted = false
            restoreMicrophoneAfterSystemAudio()
        }
        guard let pending = pendingMediaCall else { return }
        pendingMediaCall = nil
        startMediaConnection(pending)
    }

    /// CallKit забрал аудиосессию (прерывание, окончание, системный звонок).
    func systemAudioDeactivated() {
        callKitAudioActive = false
        audioWaitTask?.cancel()
        audioWaitTask = nil
        guard phase.isLive else { return }
        // Система забрала звук: не делаем вид, что разговор продолжается
        // как обычно. Глушим микрофон и говорим об этом прямо.
        suspendMicrophoneForSystemAudio(with: "Звук приостановлен системой.")
        // Медиа ещё не подключилось и ждало окна CallKit: окно закрылось, но
        // звонок жив — попробуем дождаться его или активировать сессию сами.
        if pendingMediaCall != nil {
            armAudioActivationWait()
        }
    }

    // MARK: - Аудиосессия: прерывания и маршрут

    private func handleAudioRouteChange(_ route: NXCallAudioRoute) {
        guard session != nil else { return }
        updateSession { current in
            current.audioRoute = route
            current.isSpeakerOn = route == .speaker
        }
    }

    private func handleAudioInterruption(_ event: NXCallAudioInterruption) {
        guard phase == .active || phase == .connecting else { return }
        switch event {
        case .began:
            guard !isAudioInterrupted else { return }
            isAudioInterrupted = true
            suspendMicrophoneForSystemAudio(with: "Звук приостановлен системой (прерывание).")
        case .ended(let shouldResume):
            guard isAudioInterrupted else { return }
            isAudioInterrupted = false
            if shouldResume {
                restoreMicrophoneAfterSystemAudio()
            } else {
                updateSession { $0.notice = "Система не разрешила продолжить звук: микрофон остаётся выключенным." }
            }
        }
    }

    /// Микрофон выключаем, но запоминаем предпочтение человека: после
    /// прерывания вернуть нужно именно его, а не «по умолчанию включён».
    private func suspendMicrophoneForSystemAudio(with notice: String) {
        guard phase == .active || phase == .connecting else { return }
        if interruptedMutePreference == nil {
            interruptedMutePreference = session?.isMuted ?? false
        }
        updateSession { $0.isMuted = true; $0.notice = notice }
        guard let media, session?.media.isConnected == true else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await media.setMicrophone(enabled: false)
            } catch {
                self.updateSession { $0.notice = "Система приостановила звук, микрофон не выключился: \(error.localizedDescription)" }
            }
        }
    }

    private func restoreMicrophoneAfterSystemAudio() {
        guard let preference = interruptedMutePreference else { return }
        interruptedMutePreference = nil
        updateSession { $0.isMuted = preference; $0.notice = nil }
        guard let media, session?.media.isConnected == true else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await media.setMicrophone(enabled: !preference)
            } catch {
                self.updateSession { $0.notice = "Не удалось вернуть микрофон после прерывания: \(error.localizedDescription)" }
            }
        }
    }

    // MARK: - Фон и блокировка

    /// Входящий звонок из VoIP-push обрабатывается, когда приложение в фоне.
    /// Фоновое время держит платформа (iOS — UIApplication, Android — foreground
    /// service), чтобы дождаться серверного конца/таймаута и снять системный
    /// экран, а не оставить его висеть.
    private func beginRingingBackgroundTaskIfNeeded() {
        callKit.beginRingingBackgroundTask()
    }

    private func endRingingBackgroundTask() {
        callKit.endRingingBackgroundTask()
    }

    /// Наблюдатель возврата на передний план — платформенный (iOS:
    /// UIApplication.willEnterForegroundNotification). Сервис получает только
    /// колбэк и перепроверяет звонок по REST.
    private func installLifecycleObservers() {
        callKit.installLifecycleObserver { [weak self] in
            self?.refreshCallOnForeground()
        }
    }

    private func removeLifecycleObservers() {
        callKit.removeLifecycleObserver()
    }

    /// Пока приложение было в фоне/на локскрине, WS-события могли потеряться
    /// (сокет уснул). Возврат на экран не должен показывать звонок, который
    /// сервер уже завершил, и не должен терять принятый. Источник истины —
    /// только сервер.
    private func refreshCallOnForeground() {
        guard phase.isLive, let callID = session?.callID,
              let transport, !isWorking else { return }
        Task { [weak self] in
            guard let self,
                  let fresh = try? await transport.fetchCall(id: callID) else { return }
            guard self.phase.isLive, self.session?.callID == callID else { return }
            self.applyRemoteMeta(fresh)
            if fresh.isTerminal {
                self.applyRemoteTerminal(fresh, eventType: "call.end")
                return
            }
            if fresh.isActive, self.phase == .outgoing || self.phase == .connecting {
                self.handleRemoteAccepted(fresh)
            }
        }
    }


    // MARK: - Вспомогательное

    private func autoRejectBusy(callID: String) {
        guard !callID.isEmpty, let transport else { return }
        Task { [weak self] in
            _ = try? await transport.rejectCall(id: callID, reason: "declined")
            self?.handledInvites.insert(callID)
        }
    }

    private func armRingTimeout(deadline: Date) {
        stopRingTimer()
        guard phase == .incoming || phase == .outgoing else { return }
        let delay = max(0.5, deadline.timeIntervalSinceNow)
        ringTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.ringDidExpire()
        }
    }

    private func ringDidExpire() {
        guard phase == .outgoing || phase == .incoming else { return }
        // Сервер пришлёт call.end(missed, timeout); локальный таймер только
        // закрывает UI, если событие не дошло. Никаких «отмен» после таймаута
        // не шлём: сервер уже распорядился звонком.
        finishEnded(status: "missed", reason: "timeout", local: false)
        NXCallLog.info("call ring timeout")
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.phase == .active, let session = self.session else { return }
                self.elapsed = session.duration() ?? 0
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func scheduleAutoDismiss() {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled, self.phase == .ended else { return }
            self.dismiss()
        }
    }

    private func stopRingTimer() {
        ringTimer?.cancel()
        ringTimer = nil
    }

    private func stopAllTimers() {
        ticker?.cancel()
        ticker = nil
        watcher?.cancel()
        watcher = nil
        mediaTimer?.cancel()
        mediaTimer = nil
        e2eeConfirmTask?.cancel()
        e2eeConfirmTask = nil
        audioWaitTask?.cancel()
        audioWaitTask = nil
        stopRingTimer()
        // dismissTask отдельно: карточку завершённого звонка он и закрывает.
    }

    private func resetState() {
        phase = .idle
        session = nil
        failure = nil
        retryTarget = nil
        isWorking = false
        elapsed = 0
        callKitReported = false
        callKitOutgoing = false
        callKitConnectedReported = false
        awaitingSystemAnswer = false
        endRequestedWhileAnswering = false
        pendingAcceptCallID = nil
        pendingMediaCall = nil
        e2eeKeyConfigured = false
        e2eeConfirmTask?.cancel()
        e2eeConfirmTask = nil
        audioWaitTask?.cancel()
        audioWaitTask = nil
        isAudioInterrupted = false
        interruptedMutePreference = nil
        muteChangeInFlight = false
        callKitAudioActive = false
        endRingingBackgroundTask()
        handledInvites.removeAll()
        cancelRequested = false
        media = nil
        dismissTask?.cancel()
        dismissTask = nil
    }

    private func updateSession(_ body: (inout NXCallSession) -> Void) {
        guard var current = session else { return }
        body(&current)
        session = current
    }

    // MARK: - E2EE handshake: точка входа для MLS-конверта

    /// Точка входа для key-конверта, пришедшего MLS-сообщением. Роутинг
    /// конверта в MLSChat.swift (после расшифровки MLS, до JSON/UTF-8-ветки
    /// чата) — отдельная задача; пока этот метод никем не вызывается, поэтому
    /// поведение текущих звонков не меняется.
    ///
    /// Возврат: true — payload съеден слоем звонка и НЕ должен попадать в
    /// историю чата; false — это не конверт активного звонка, обрабатывайте как
    /// обычное сообщение. Сам ключ и его байты никогда не логируются.
    ///
    /// Гейт активации E2EE намеренно пока не требует peerConfirmedEpoch: без
    /// роутинга конверта звонки бы перестали подтверждаться. Это будет включено
    /// вместе с lifecycle-слоем (docs/calls/E2EE.md §7).
    @discardableResult
    func handleCallKeyPayload(_ bytes: Data, envelope: NXCallKeyEnvelope) -> Bool {
        guard let current = session,
              current.chatID == envelope.groupId,
              current.callID == envelope.callId,
              phase == .connecting || phase == .active else {
            return false
        }
        guard let keyProvider else {
            // Легаси-замыкание handshake не умеет; но конверт — служебная
            // нагрузка MLS, в историю чата его отдавать нельзя.
            NXCallLog.error("call key: envelope ignored (legacy key provider)")
            return true
        }
        do {
            let verified = try keyProvider.acceptCallKeyEnvelope(
                groupId: envelope.groupId,
                callId: envelope.callId,
                envelope: bytes)
            if verified.epoch != installedE2EEKeyEpoch {
                // Гонка эпох: конверт не подтверждает установленный ключ.
                // Resync MLS-коммитов и повтор — задача lifecycle-слоя; ключ
                // молча не меняем.
                NXCallLog.error("call key: epoch \(verified.epoch) != installed \(installedE2EEKeyEpoch)")
                return true
            }
            peerConfirmedEpoch = verified.epoch
            NXCallLog.info("call key: peer envelope verified epoch \(verified.epoch)")
            return true
        } catch NXCallKeyError.epochMismatch(let expected, let current) {
            // Повторяемая гонка эпох: звонок не рвём, конверт съеден.
            NXCallLog.error("call key: epoch mismatch (expected \(expected), current \(current)); resync required")
            return true
        } catch NXCallKeyError.envelopeMismatch {
            // Повторяемое несовпадение конверта: один resync+retry — задача
            // lifecycle-слоя; до неё звонок не рвём, конверт съеден.
            NXCallLog.error("call key: envelope mismatch; retry required")
            return true
        } catch {
            NXCallLog.error("call key: \(error.localizedDescription)")
            mediaFailure("E2EE handshake: \(error.localizedDescription)")
            return true
        }
    }
}

#if canImport(Combine)
// Только Apple-сборка (модуль приложения): SwiftUI-наблюдение остаётся
// прежним. В Skip/Android Combine нет — UI подписывается на
// NXCallStateObserving через addStateListener.
extension NXCallService: ObservableObject {}
#endif
