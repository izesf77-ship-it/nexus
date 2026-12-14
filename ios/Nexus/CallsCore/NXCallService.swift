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
//    * звонок начинается только из сервиса, подключённого к живой сессии
//      (attach после входа/восстановления/refresh, detach при выходе). Пока
//      сервис не подключён, startCall() честно говорит «сервис звонков ещё не
//      подключён к сессии», а не «войдите заново»: это разные вещи, и путать
//      их нельзя — иначе человек, у которого просто ещё идёт восстановление,
//      получает ложное «вас разлогинило»;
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

// MARK: - Ранний конверт ключа

/// NXEK-конверт, пришедший до того, как сервис поднял сессию/установил ключ
/// (MLS-сообщение может обогнать call.accept или media.connect). Хранит байты
/// envelope — в них есть key material, поэтому очередь ограничена, живёт TTL и
/// затирает байты при вытеснении/терминальном переходе. Проверка всё равно
/// происходит через `acceptCallKeyEnvelope`, это только транспортный буфер.
private struct NXCallEarlyKeyEnvelope {
    var bytes: Data
    let envelope: NXCallKeyEnvelope
    let receivedAt: Date
    /// Уже учтён в счётчиках handler/received (конверт пришёл, когда сессия
    /// этого звонка уже существовала). Для конвертов, пришедших до call.invite
    /// (сессии ещё нет), — false: их учтёт дренаж на старте медиа. Без этого
    /// «received=0» на таймауте нельзя отличить от «конверт был, но в ранней
    /// очереди не посчитан».
    let counted: Bool

    func isExpired(now: Date, ttl: TimeInterval) -> Bool {
        now.timeIntervalSince(receivedAt) > ttl
    }
}

// MARK: - Диагностика handshake

/// Этапы peer-confirmed E2EE handshake и медиа. Метки строковые и безопасные:
/// сюда нельзя класть envelope, ключ, LiveKit-токен или plaintext. `epoch` и
/// роль (initiator/callee) — метаданные, по которым видно, на каком шаге
/// звонок реально встал: «конверт собран», «отправка принята», «NXEK дошёл до
/// call-слоя», «подтверждён», «SDK подтвердил», «гейт открыт».
enum NXCallHandshakeStage: String, Equatable {
    case keyExported
    case keyUnavailable
    case envelopeGenerated
    case envelopeSendStarted
    case envelopeSendAccepted
    case envelopeSendFailed
    case handlerCalled
    case peerEnvelopeReceived
    case peerEnvelopeVerified
    case peerEnvelopeRejected
    case earlyEnvelopeQueued
    case earlyEnvelopeDrained
    case mediaConnecting
    case mediaConnected
    case sdkE2EEState
    case rotationStarted
    case rotationWaitingLocalMLS
    case rotationApplied
    case rotationFailed
    case gateOpened
    case gateClosed
    case handshakeTimedOut
    case rotationTimedOut
    case terminal
}

/// Одно событие диагностики. `detail` — только класс причины/состояние SDK,
/// никогда не байты конверта/ключа.
struct NXCallHandshakeEvent: Equatable {
    let at: Date
    let role: String
    let stage: NXCallHandshakeStage
    let epoch: UInt64?
    let detail: String?
    let elapsed: TimeInterval
}

/// Снимок условий E2EE-гейта: точный уровень отказа для текста человеку и для
/// лога, без key material. Используется таймаутом handshake/ротации, чтобы
/// вместо «собеседник или SDK» показать, чего именно не хватило.
private struct NXCallE2EEGateSnapshot: Equatable {
    let keyConfigured: Bool
    let mediaConnected: Bool
    let sdkConfirmed: Bool
    let peerConfirmed: Bool
    let installedEpoch: UInt64
    let peerEpoch: UInt64?
    let sentEnvelopes: Int
    let receivedEnvelopes: Int
    let earlyQueueCount: Int
    let expiredEarlyEnvelopes: Int
    let lastSDKState: String
    let gateWasOpen: Bool
    /// Роль этой стороны: инициатор/принявший. Один и тот же текст таймаута
    /// обязан быть понятен на обоих концах.
    let role: String
    /// Раздельные счётчики стадий NXEK: вызов sender-а, подтверждение сервера,
    /// вызов обработчика в call-слое, подтверждение ключа собеседника.
    let senderInvoked: Int
    let serverAccepted: Int
    let handlerCalled: Int
    let peerVerified: Int
    /// Стадии стороны собеседника из журнала диагностики (messaging-слой):
    /// NXEK_DELIVERY_RECEIVED (дошёл/расшифрован) и NXEK_PARSED (заголовок
    /// разобран). Отделяют «сервер принял» от «собеседник получил».
    let receiverDelivered: Int
    let receiverParsed: Int
    /// Последний реально пройденный успешный этап и следующий недостающий —
    /// чтобы карточка таймаута называла не только «не подтверждено», но и где
    /// именно встала цепочка.
    let lastSuccessfulStage: String?
    let nextMissingStage: String

    var satisfiesGate: Bool {
        keyConfigured && mediaConnected && sdkConfirmed && peerConfirmed
    }

    /// Что именно не выполнено из четырёх условий (docs/calls/E2EE.md §7.4 п.4).
    var missing: [String] {
        var items: [String] = []
        if !keyConfigured { items.append("ключ MLS не установлен") }
        if !mediaConnected { items.append("медиа не подключено") }
        if !sdkConfirmed {
            items.append("LiveKit SDK не подтвердил E2EE (последнее состояние: \(lastSDKState))")
        }
        if !peerConfirmed {
            if let peerEpoch {
                items.append("конверт собеседника не подтвердил эпоху \(installedEpoch) (подтверждена эпоха \(peerEpoch))")
            } else {
                items.append("конверт собеседника не получен или не проверен для эпохи \(installedEpoch)")
            }
        }
        return items
    }

    var missingText: String {
        missing.isEmpty ? "все условия E2EE выполнены" : missing.joined(separator: "; ")
    }

    /// Безопасная строка для лога и карточки ошибки: только счётчики/эпохи/метки.
    var diagnosticSummary: String {
        var parts: [String] = []
        parts.append("роль \(role)")
        parts.append("эпоха MLS \(installedEpoch)")
        parts.append("ключ MLS \(keyConfigured ? "установлен" : "не установлен")")
        parts.append("медиа \(mediaConnected ? "подключено" : "не подключено")")
        parts.append("SDK: \(lastSDKState)")
        parts.append("NXEK: создан \(sentEnvelopes), sender вызван \(senderInvoked), сервер принял \(serverAccepted), у собеседника доставлен \(receiverDelivered)/разобран \(receiverParsed), доставлен в call-слой \(receivedEnvelopes), handler \(handlerCalled), peer verified \(peerVerified)")
        if earlyQueueCount > 0 || expiredEarlyEnvelopes > 0 {
            parts.append("ранняя очередь \(earlyQueueCount), истекло \(expiredEarlyEnvelopes)")
        }
        if gateWasOpen { parts.append("гейт уже открывался") }
        if let lastSuccessfulStage {
            parts.append("последний успешный этап: \(lastSuccessfulStage)")
        } else {
            parts.append("успешных этапов ещё нет")
        }
        parts.append("следующий недостающий этап: \(nextMissingStage)")
        return parts.joined(separator: ", ")
    }
}

// MARK: - Подключение к сессии

/// Состояние подключения сервиса звонка к живой сессии.
///
/// Отличает «сессия ещё восстанавливается» от «пользователь вышел из
/// аккаунта»: первое — временное состояние, второе — повод просить вход.
/// Раньше оба случая давали generic «Сессия ещё не готова. Войдите заново»
/// (и на реальном iPhone это видел человек, который никуда не выходил).
enum NXCallAttachmentState: Equatable {
    /// Сервис ещё не подключался к сессии в этом запуске: вход/восстановление
    /// в процессе, звонки временно недоступны.
    case awaitingSession
    /// Сервис подключён: транспорт, пользователь и E2EE-контракт актуальны.
    case attached
    /// Сессия была и завершена (выход из аккаунта/истёкший токен). Только в
    /// этом состоянии уместно просить войти снова.
    case signedOut
}

/// Причина отказа действию звонка, когда сервис уже не подключён к сессии.
enum NXCallAttachmentError: LocalizedError, Equatable {
    case signedOut

    var errorDescription: String? {
        switch self {
        case .signedOut:
            return "Вы вышли из аккаунта. Войдите снова, чтобы принимать звонки."
        }
    }
}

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

    // MARK: Подключение к сессии (наблюдаемое состояние)

    /// Готовность сервиса к звонкам. UI обязан скрывать/гасить кнопки звонка,
    /// пока это не `.attached`, но даже прямой вызов startCall при этом честно
    /// объясняет причину, а не изображает звонок.
    private(set) var attachmentState: NXCallAttachmentState = .awaitingSession
    /// Поколение подключения: растёт на каждом attach() и detach(). Нужно,
    /// чтобы асинхронные хвосты прошлого поколения (загрузка истории, старый
    /// detach) не имели права менять состояние нового подключения.
    private(set) var attachmentGeneration: UInt64 = 0

    var isAttached: Bool { attachmentState == .attached }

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
    /// Отправка готового NXEK-конверта через MLS-сообщение чата:
    /// (envelope bytes, groupId = chatId). nil — сборка не умеет отправлять
    /// конверты; тогда peer-confirmed handshake не завершится и звонок
    /// провалится по handshake-таймауту (fail closed), а не выдаст себя за E2EE.
    private var callKeySender: NXCallKeyEnvelopeSender?

    // Internal diagnostics for unit tests (no production UI dependency).
    var testingKeyProvider: (any NXCallE2EEKeyProviding)? { keyProvider }
    var testingCallKeySender: NXCallKeyEnvelopeSender? { callKeySender }
    /// Транспорт живого подключения; nil после detach(). Тестовая диагностика:
    /// доказывает, что выход действительно рвёт старую сессию, а не оставляет
    /// висеть её транспорт.
    var testingTransport: (any NXCallTransport)? { transport }
    var testingMe: APIUser? { me }
    /// Диагностика handshake текущего звонка: роль/этап/эпоха/класс причины.
    var testingHandshakeTrace: [NXCallHandshakeEvent] { handshakeEvents }
    func testingHandshakeStages() -> [NXCallHandshakeStage] {
        handshakeEvents.map(\.stage)
    }
    /// Сколько раз конверт этой эпохи реально ушёл в sender (включая recovery).
    func testingEnvelopeSendCount(forEpoch epoch: UInt64) -> Int {
        envelopeSendTimes[epoch]?.count ?? 0
    }
    /// Раздельные счётчики стадий handshake (см. NXCallE2EEGateSnapshot).
    var testingSenderInvokedCount: Int { senderInvokedCount }
    var testingServerAcceptedCount: Int { envelopeServerAcceptedCount }
    var testingHandlerCalledCount: Int { handlerCalledCount }
    var testingPeerVerifiedCount: Int { peerVerifiedCount }
    /// Последний успешный/следующий недостающий этап — для тестов и карточки
    /// таймаута.
    var testingLastSuccessfulStage: String? { e2eeGateSnapshot().lastSuccessfulStage }
    var testingNextMissingStage: String { e2eeGateSnapshot().nextMissingStage }
    /// Последнее состояние E2EE от SDK (метка, не key material).
    var testingLastE2EEState: String { lastE2EEStateDetail }
    /// Точное описание невыполненных условий гейта (для ассертов и карточки ошибки).
    var testingGateMissingText: String { e2eeGateSnapshot().missingText }
    /// Прикладной E2EE: ключ реально передан, ждём подтверждения peer + SDK.
    private var e2eeKeyConfigured = false
    /// Эпоха MLS, под которую установлен ключ (0 — ключ из легаси-замыкания:
    /// у него эпохи нет, envelope/handshake с ним невозможен). Внутренняя
    /// тестовая диагностика; менять может только сам сервис.
    private(set) var installedE2EEKeyEpoch: UInt64 = 0
    /// Эпоха, которую подтвердил верифицированный конверт собеседника. Гейт
    /// E2EE активен только когда это значение равно installedE2EEKeyEpoch
    /// (docs/calls/E2EE.md §5.4/§7.4 п.4). Внутренняя тестовая диагностика.
    private(set) var confirmedPeerE2EEKeyEpoch: UInt64?
    /// SDK подтвердил прикладное шифрование для установленного ключа
    /// (E2EEState.ok). Переданный ключ сам по себе E2EE не делает.
    private(set) var sdkE2EEConfirmed = false
    /// Эпохи, для которых NXEK-конверт уже отправлен: ровно один раз на эпоху.
    private var sentCallKeyEnvelopeEpochs: Set<UInt64> = []
    /// Сколько конвертов реально ушло через callKeySender (диагностика тестов).
    private(set) var sentCallKeyEnvelopeCount = 0
    /// Счётчики стадий handshake, раздельные по смыслу (диагностика и текст
    /// таймаута): сколько раз реально вызван callKeySender, сколько отправок
    /// подтвердил сервер, сколько раз NXEK дошёл до обработчика call-слоя и
    /// сколько раз ключ собеседника был проверен. Раньше «sent=1» означало
    /// только «конверт собран», а не «сервер принял», и по счётчикам нельзя
    /// было понять, где встала цепочка.
    private(set) var senderInvokedCount = 0
    private(set) var envelopeServerAcceptedCount = 0
    private(set) var handlerCalledCount = 0
    private(set) var peerVerifiedCount = 0
    /// Время отправок конверта по эпохам. Первый конверт эпохи уходит ровно
    /// один раз, восстановление потерянного — ограниченно (не больше 4 попыток
    /// на эпоху и не чаще раза в 2 секунды): спамить MLS-группу нельзя.
    private var envelopeSendTimes: [UInt64: [Date]] = [:]
    private let maxEnvelopeSendsPerEpoch = 4
    /// Минимальный интервал между восстановительными отправками конверта.
    /// Вынесен в init ради тестов; продакшн-значение — 2 секунды.
    private let envelopeResendInterval: TimeInterval
    /// MLS-группа, под которую установлен ключ. Источник истины для маршрутизации
    /// NXEK, когда `session.chatID` пуст (VoIP-push/терминальные переходы):
    /// иначе поздний конверт собеседника не совпал бы с сессией и звонок упал
    /// бы по handshake-таймауту при живом MLS-состоянии.
    private var installedE2EEGroupID: String?
    /// Ранние NXEK-конверты, пришедшие до старта сессии/медиа: ключ
    /// callID|chatID → ограниченная очередь с TTL. Дренируется на старте
    /// сессии, стирается на терминальном переходе.
    private var earlyCallKeyEnvelopes: [String: [NXCallEarlyKeyEnvelope]] = [:]
    private var earlyCallKeyEnvelopeCount = 0
    private let earlyCallKeyEnvelopeTTL: TimeInterval
    private let maxEarlyCallKeyEnvelopes = 16
    /// Диагностика handshake текущего звонка: только этапы/эпохи/роль. Живёт
    /// до терминального перехода/нового звонка, чтобы карточка ошибки и тест
    /// могли показать, на каком шаге всё встало.
    private var handshakeStartedAt = Date()
    private var handshakeEvents: [NXCallHandshakeEvent] = []
    private let maxHandshakeEvents = 64
    /// Последнее состояние E2EE от SDK: `ok` / `inactive` / `failed: <state>`.
    /// Только метка состояния — ни ключа, ни кадров.
    private var lastE2EEStateDetail = "not-reported"
    /// Окно ротации: кадры старой MLS-эпохи в полёте дают decryption_failed —
    /// это ожидаемый разрыв, а не повод рвать звонок. Решение принимает
    /// bounded rotation timeout (docs/calls/E2EE.md §5.5).
    private var e2eeRotationGrace = false
    /// true, если гейт хоть раз открывался в этом звонке: нужно, чтобы
    /// «гейт закрылся после подтверждения» отличать от «ещё не подтверждали».
    private var gateWasOpen = false
    /// Сколько NXEK-конвертов текущего звонка дошло до call-слоя (любой исход).
    private var receivedPeerEnvelopeCount = 0
    /// Сколько ранних конвертов этого звонка выброшено по TTL до старта медиа.
    private var expiredEarlyEnvelopeCount = 0
    /// Ограниченный повтор NXEK той же эпохи, пока гейт не подтверждён:
    /// потерянный/неприменённый первый конверт не должен ждать таймаута молча.
    private var handshakeRetryTask: Task<Void, Never>?
    /// Отклонения handshake (envelopeMismatch/confirmationFailed/malformed):
    /// синхронизация MLS + повтор, но не больше трёх — иначе терминальный провал.
    private var handshakeRejectionCount = 0
    private var handshakeTimeoutTask: Task<Void, Never>?
    /// Ротация ключа при смене MLS-эпохи: одна на звонок за раз.
    private var rotationTask: Task<Void, Never>?
    private var rotationPendingEpoch: UInt64?
    private var rotationTimeoutTask: Task<Void, Never>?
    /// Новый ключ, полученный при ротации, пока медиа ещё устанавливается:
    /// доустанавливается в SDK сразу после успешного connect.
    private var pendingMediaE2EEKey: Data?
    /// Сохранённые MLSChat-хуки: attach ставит свои (last-writer-wins, один
    /// слот), detach возвращает прежние. MLSChat сам их не регистрирует.
    private var previousCallKeyEnvelopeHandler: (@MainActor (Data, NXCallKeyEnvelope) -> Bool)?
    private var previousMLSEpochChangedHandler: (@MainActor (String, UInt64) -> Void)?
    /// Хуки реально установлены этим сервисом (чтобы не снять чужие повторно).
    private var e2eeRoutingHandlersInstalled = false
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
    /// Отказ «сервис звонков ещё не подключён»: attach() должен снять эту
    /// карточку (сессия подключилась), а не оставлять человека с устаревшей
    /// ошибкой. Настоящие ошибки звонка этим флагом не считаются.
    private var failedDueToMissingAttachment = false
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
                     callKeySender: NXCallKeyEnvelopeSender? = nil,
                     callKit: (any NXCallPlatformNotifications)? = nil,
                     audio: (any NXCallPlatformAudio)? = nil,
                     haptics: (any NXCallPlatformHaptics)? = nil,
                     e2eeConfirmationTimeout: TimeInterval = 10,
                     earlyCallKeyEnvelopeTTL: TimeInterval = 15,
                     audioActivationTimeout: TimeInterval = 3,
                     handshakeResendInterval: TimeInterval = 2) {
        let platform = NXCallPlatform(
            mediaFactory: mediaFactory ?? { _ in NXCallUnavailableMediaClient() },
            audio: audio ?? NXCallPlatformAudioUnavailable(),
            notifications: callKit ?? NXCallPlatformNotificationsUnavailable(),
            haptics: haptics ?? NXCallPlatformHapticsNoop())
        self.init(transport: transport,
                  platform: platform,
                  e2eeKeyProvider: e2eeKeyProvider,
                  keyProvider: keyProvider,
                  callKeySender: callKeySender,
                  e2eeConfirmationTimeout: e2eeConfirmationTimeout,
                  earlyCallKeyEnvelopeTTL: earlyCallKeyEnvelopeTTL,
                  audioActivationTimeout: audioActivationTimeout,
                  handshakeResendInterval: handshakeResendInterval)
    }

    init(transport: (any NXCallTransport)? = nil,
         platform: NXCallPlatform,
         e2eeKeyProvider: NXCallE2EEKeyProvider? = nil,
         keyProvider: (any NXCallE2EEKeyProviding)? = nil,
         callKeySender: NXCallKeyEnvelopeSender? = nil,
         e2eeConfirmationTimeout: TimeInterval = 10,
         earlyCallKeyEnvelopeTTL: TimeInterval = 15,
         audioActivationTimeout: TimeInterval = 3,
         handshakeResendInterval: TimeInterval = 2) {
        self.transport = transport
        self.e2eeKeyProvider = e2eeKeyProvider
        self.keyProvider = keyProvider
        self.callKeySender = callKeySender
        self.e2eeConfirmationTimeout = e2eeConfirmationTimeout
        self.earlyCallKeyEnvelopeTTL = max(0.1, earlyCallKeyEnvelopeTTL)
        self.audioActivationTimeout = audioActivationTimeout
        self.envelopeResendInterval = max(0.05, handshakeResendInterval)
        installPlatform(platform)
        // Явно переданный транспорт — уже готовое подключение: так собираются
        // тесты и встраиваемые сборки. Production-синглтон создаётся без
        // транспорта и до attach() честно не готов к звонкам.
        if transport != nil {
            attachmentState = .attached
            attachmentGeneration = 1
        }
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

    /// Подключает сервис к живой сессии: транспорт, пользователь и весь
    /// E2EE-контракт. Вызывается после входа, восстановления из offline-кэша,
    /// token refresh и возврата приложения на передний план. Повторный вызов
    /// идемпотентен: активный звонок не сбрасывается, хуки MLSChat/наблюдатель
    /// foreground/push не дублируются, а транспорт/провайдер/sender просто
    /// заменяются свежими — старого транспорта в сервисе не остаётся.
    ///
    /// `platform` — для платформ, где платформа собирается не при создании
    /// сервиса (Android подключает её здесь). iOS-приложение передаёт её в
    /// designated init, поэтому вызов в NexusApp не меняется.
    ///
    /// `transport` — для тестов и встроенных сборок: позволяет проверить
    /// жизненный цикл без живого APIClient. Приложение его не передаёт.
    ///
    /// E2EE-аргументы декларативны: непереданный провайдер/sender собираются
    /// (nil), а не наследуются от прошлой сессии. Иначе после смены аккаунта
    /// звонок мог бы уйти старым MLS-ключом или старым sender-ом.
    ///
    /// `callKeySender` — единственный путь, которым NXEK-конверт попадает к
    /// собеседнику: сервис не владеет MLS, поэтому app/Android-слой передаёт
    /// замыкание «отправь эти байты MLS-сообщением в чат chatId». Источником
    /// конверта и получателем входящих остаётся MLSChat.swift: attach
    /// регистрирует статические хуки `MLSChat.callKeyEnvelopeHandler` и
    /// `MLSChat.mlsEpochChangedHandler`, detach — снимает их. Без sender-а
    /// peer-confirmed handshake не завершится, и звонок упадёт fail-closed.
    func attach(api: APIClient,
                me: APIUser?,
                e2eeKeyProvider: NXCallE2EEKeyProvider? = nil,
                keyProvider: (any NXCallE2EEKeyProviding)? = nil,
                callKeySender: NXCallKeyEnvelopeSender? = nil,
                platform: NXCallPlatform? = nil,
                transport: (any NXCallTransport)? = nil) {
        // Новое поколение подключения: незавершённые хвосты прошлой сессии
        // (detach, загрузка истории) не имеют права менять это подключение.
        attachmentGeneration &+= 1
        attachmentState = .attached
        if let transport {
            self.transport = transport
        } else {
            self.transport = NXCallAPITransport(api: api)
        }
        self.me = me
        if let platform { installPlatform(platform) }
        // Декларативно: E2EE-контракт принадлежит именно этому вызову.
        self.keyProvider = keyProvider
        self.e2eeKeyProvider = e2eeKeyProvider
        self.callKeySender = callKeySender
        // Все три регистрации идемпотентны на уровне владельцев: хуки MLSChat
        // ставятся один раз, foreground-наблюдатель не дублируется, PushKit
        // start(api:) переиспользует реестр. Повторный attach их не плодит.
        installE2EERoutingHandlers()
        installLifecycleObservers()
        callKit.startPushNotifications(api: api)
        NexusDiagnostics.record(.callServiceAttached, result: "ok",
                                fields: [.role: "service"])
        // Сессия подключилась — устаревшая карточка «сервис ещё не подключён»
        // больше не правда. Сам звонок не начинаем: человек нажимает заново.
        if failedDueToMissingAttachment, phase == .failed {
            failedDueToMissingAttachment = false
            failure = nil
            retryTarget = nil
            phase = .idle
        }
        notifyStateChange()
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
        guard let transport, isAttached else { return [] }
        let generation = beginAttachmentScopedOperation()
        do {
            let page = try await transport.callHistory(before: before, limit: limit)
            // Ответ мог прийти после выхода из аккаунта или нового входа:
            // история прошлого поколения не имеет права попасть в новую
            // сессию, даже если сервер ответил с задержкой.
            guard isAttachmentCurrent(generation) else { return page.calls }
            history = page.calls
            return page.calls
        } catch {
            NXCallLog.error("call history: \(NXCallText.message(for: error))")
            return []
        }
    }

    /// Выход из аккаунта: сервис немедленно (синхронно, до первого await)
    /// перестаёт быть подключённым, затем завершает звонок на сервере, гасит
    /// медиа и снимает CallKit-отчёт. Никаких «висит звонок» после sign out.
    ///
    /// Синхронная часть — это и есть защита от гонки attach/detach:
    /// транспорт/me/провайдер/sender снимаются ДО ожиданий, а всё, что делает
    /// detach после await-ов, использует захваченные локальные значения. Поэтому
    /// attach(), вызванный во время уже начавшегося detach(), ставит новую
    /// сессию, которую поздние шаги detach не могут обнулить. Повторный detach
    /// идемпотентен: второй вызов не находит ни сессии, ни транспорта и не
    /// плодит повторных REST-запросов.
    func detach() async {
        // 1. Синхронный переход в «вышли из аккаунта» и захват того, что нужно
        //    погасить на сервере. Никаких await до этой точки: иначе attach или
        //    startCall успели бы увидеть полуживую сессию.
        let previousTransport = transport
        let previousCallID = session?.callID
        let previousPhase = phase
        let previousCallKitReported = callKitReported
        attachmentGeneration &+= 1
        let detachGeneration = attachmentGeneration
        attachmentState = .signedOut
        failedDueToMissingAttachment = false
        // Старый звонок больше не обслуживается: таймеры, аудио и медиа гасим
        // сразу, чтобы после выхода не осталось «висящего» звонка.
        stopAllTimers()
        endRingingBackgroundTask()
        let client = takeMediaClient()
        if previousCallKitReported, let callID = previousCallID, !callID.isEmpty {
            callKit.reportEnded(callID: callID, reason: .remoteEnded)
        }
        callKit.reset()
        audio.deactivateForMedia()
        removeLifecycleObservers()
        uninstallE2EERoutingHandlers()
        if let previousSession = session {
            NexusDiagnostics.record(.callEnded, result: "detached", fields: [
                .callID: previousSession.callID ?? "",
                .chatID: previousSession.chatID ?? "",
                .role: previousSession.isCaller ? "initiator" : "callee"
            ])
        }
        NexusDiagnostics.record(.callServiceDetached, result: "ok",
                                fields: [.role: "service"])
        // Ключ звонка ретируется, пока сессия и провайдер ещё известны.
        retireE2EEKey()
        // 2. Только теперь рвём ссылки на сессию — и строго один раз, до
        //    ожиданий ниже. Если attach() уже выполнился (быстрый повторный
        //    вход), здесь лежит ЕГО транспорт, и detach его не трогает.
        history = []
        resetState()
        transport = nil
        me = nil
        keyProvider = nil
        e2eeKeyProvider = nil
        callKeySender = nil
        callKit.stopPushNotifications()
        // 3. Асинхронная уборка старого звонка — через захваченные локальные
        //    значения, без повторного чтения self.transport/self.session.
        if let previousCallID, !previousCallID.isEmpty {
            switch previousPhase {
            case .outgoing:
                _ = try? await previousTransport?.cancelCall(id: previousCallID)
            case .incoming:
                _ = try? await previousTransport?.rejectCall(id: previousCallID,
                                                            reason: "declined")
            case .connecting, .active:
                _ = try? await previousTransport?.endCall(id: previousCallID)
            default:
                break
            }
        }
        if let client {
            await client.disconnect()
        }
        // Быстрый повторный вход: сервис уже подключён заново, и хвост detach
        // его не тронул. Генерация здесь — точка контроля этого инварианта.
        if attachmentGeneration != detachGeneration {
            NXCallLog.info("detach finished after newer attach; keeping new session")
        }
    }

    /// Отказ исходящему звонку до подключения к сессии. Это НЕ «войдите
    /// заново»: до attach() сессия ещё восстанавливается, и человеку достаточно
    /// подождать и нажать звонок ещё раз. «Войдите снова» — только после
    /// реального выхода (detach → .signedOut).
    ///
    /// Ничего не начинается: ни сессии звонка, ни медиа, ни аудиосессии, ни
    /// запроса на сервер. Возврат true — звонок отклонён, дальше идти нельзя.
    private func rejectStartIfNotAttached() -> Bool {
        guard !isAttached else { return false }
        let message: String
        switch attachmentState {
        case .signedOut:
            message = "Вы вышли из аккаунта. Войдите снова, чтобы звонить."
        case .awaitingSession:
            message = "Сервис звонков ещё не подключён к сессии: вход или "
                + "восстановление ещё в процессе. Подождите пару секунд и "
                + "нажмите звонок ещё раз."
        case .attached:
            return false
        }
        session = nil
        isWorking = false
        retryTarget = nil
        failedDueToMissingAttachment = true
        failure = NXCallFailure(title: "Звонки недоступны",
                                message: message,
                                retryable: false)
        phase = .failed
        NXCallLog.error("call start rejected: service is not attached to a session")
        return true
    }

    // MARK: - Исходящий звонок

    /// Звонок из открытого диалога. Сервер — единственный арбитр: он проверяет
    /// членство, блокировки и занятость и может ответить 403/409/503. Клиент
    /// не изображает звонок до ответа сервера.
    func startCall(chat: APIChat, kind: APICallKind) {
        guard phase == .idle else { return }
        guard !rejectStartIfNotAttached() else { return }
        failedDueToMissingAttachment = false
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
        beginHandshakeDiagnostics()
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
        guard !rejectStartIfNotAttached() else { return }
        failedDueToMissingAttachment = false
        guard !user.id.isEmpty else {
            failImmediately(title: "Не удалось позвонить",
                            message: "Не удалось определить собеседника: у профиля нет идентификатора.")
            return
        }
        guard user.official != true else {
            failImmediately(title: "Позвонить нельзя",
                            message: "Официальный аккаунт NEXUS принимает только сообщения — звонков у него нет.")
            return
        }
        cancelRequested = false
        beginHandshakeDiagnostics()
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
        let generation = beginAttachmentScopedOperation()
        Task { [weak self] in
            guard let self else { return }
            do {
                let chat = try await transport.createDirectChat(peerId: peerID)
                guard self.isAttachmentCurrent(generation) else { return }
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
                guard self.isAttachmentCurrent(generation) else { return }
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
        let generation = beginAttachmentScopedOperation()
        Task { [weak self] in
            guard let self else { return }
            do {
                let call = try await transport.createCall(chatId: chatID,
                                                          kind: kind,
                                                          clientCallId: clientCallID)
                // Ответ старого поколения (detach/повторный вход, пока запрос
                // летел) не имеет права ни переписать новую сессию, ни
                // оставить звонок звенящим на сервере.
                guard self.isAttachmentCurrent(generation) else {
                    _ = try? await transport.cancelCall(id: call.id)
                    return
                }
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
                // Ошибка старого поколения не имеет права ни разблокировать
                // UI нового звонка, ни провалить его своей причиной.
                guard self.isAttachmentCurrent(generation) else { return }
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
        NexusDiagnostics.record(.callCreated, result: "ok", fields: [
            .callID: call.id,
            .chatID: call.chatId,
            .kind: call.kind.rawValue,
            .role: "initiator"
        ])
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
        clearE2EELifecycleForTerminal()
        let message = NXCallText.message(for: error)
        NexusDiagnostics.record(.callFailed, result: "start_failed", fields: [
            .callID: session?.callID ?? "",
            .chatID: session?.chatID ?? "",
            .reason: message,
            .role: "initiator"
        ], level: .error)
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
        beginHandshakeDiagnostics()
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
        let incomingChatID = (call.chatId.isEmpty ? fallbackChat?.id : call.chatId) ?? ""
        NexusDiagnostics.record(.callInviteReceived, result: "ok", fields: [
            .callID: call.id,
            .chatID: incomingChatID,
            .kind: call.kind.rawValue,
            .role: "callee",
            .transport: "ws"
        ])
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
        beginHandshakeDiagnostics()
        var incoming = NXCallSession(clientCallID: callID,
                                     chatID: chatID,
                                     kind: .audio,
                                     peer: NXCallPeer(name: ""),
                                     isCaller: false)
        incoming.callID = callID
        incoming.status = "ringing"
        session = incoming
        NexusDiagnostics.record(.callInviteReceived, result: "ok", fields: [
            .callID: callID,
            .chatID: chatID ?? "",
            .kind: kind,
            .role: "callee",
            .transport: "voip_push"
        ])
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
        let generation = beginAttachmentScopedOperation()
        Task { [weak self] in
            guard let self, let call = try? await transport.fetchCall(id: callID) else { return }
            guard self.isAttachmentCurrent(generation),
                  self.phase == .incoming || self.phase == .connecting,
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
            if attachmentState == .signedOut {
                // Сессия уже завершена (выход из аккаунта): VoIP-push мог
                // опередить, но принимать звонок не от имени какой сессии —
                // отказываем явно, а не держим «ответим когда-нибудь».
                failAccept(NXCallAttachmentError.signedOut)
                return
            }
            // Приложение разбужено VoIP-push раньше, чем восстановилась
            // сессия: accept не теряем, он уйдёт из attach.
            pendingAcceptCallID = callID
            updateSession { $0.notice = "Сессия ещё восстанавливается: ответим, как только будет готово." }
            return
        }
        isWorking = true
        let generation = beginAttachmentScopedOperation()
        Task { [weak self] in
            guard let self else { return }
            do {
                let call = try await transport.acceptCall(id: callID)
                guard self.isAttachmentCurrent(generation),
                      self.session?.callID == callID else { return }
                self.isWorking = false
                guard self.phase == .incoming || self.phase == .failed else { return }
                self.applyAccepted(call)
            } catch {
                guard self.isAttachmentCurrent(generation),
                      self.session?.callID == callID else { return }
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
        NexusDiagnostics.record(.callAccepted, result: "ok", fields: [
            .callID: call.id,
            .chatID: call.chatId,
            .kind: call.kind.rawValue,
            .role: "callee"
        ])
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
        clearE2EELifecycleForTerminal()
        let message = NXCallText.message(for: error)
        NexusDiagnostics.record(.callFailed, result: "accept_failed", fields: [
            .callID: session?.callID ?? "",
            .chatID: session?.chatID ?? "",
            .reason: message,
            .role: "callee"
        ], level: .error)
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
        let generation = beginAttachmentScopedOperation()
        Task { [weak self] in
            guard let self else { return }
            do {
                let call = try await self.transport?.rejectCall(id: callID, reason: "declined")
                // Хвост старого поколения не имеет права закрыть карточкой
                // reject новый входящий звонок новой сессии.
                guard self.isAttachmentCurrent(generation),
                      self.session?.callID == callID else { return }
                self.isWorking = false
                self.finishEnded(status: call?.status ?? "declined",
                                 reason: call?.endReason ?? "declined",
                                 local: true)
            } catch {
                guard self.isAttachmentCurrent(generation),
                      self.session?.callID == callID else { return }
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
        let generation = beginAttachmentScopedOperation()
        Task { [weak self] in
            guard let self else { return }
            do {
                let call = try await self.transport?.cancelCall(id: callID)
                guard self.isAttachmentCurrent(generation),
                      self.session?.callID == callID else { return }
                self.isWorking = false
                self.finishEnded(status: call?.status ?? "ended",
                                 reason: call?.endReason ?? "canceled",
                                 local: true)
            } catch {
                guard self.isAttachmentCurrent(generation),
                      self.session?.callID == callID else { return }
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
        let generation = beginAttachmentScopedOperation()
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.transport?.endCall(id: callID)
            } catch {
                NXCallLog.error("call end: \(NXCallText.message(for: error))")
            }
            guard self.isAttachmentCurrent(generation),
                  self.session?.callID == callID else { return }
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
        NexusDiagnostics.record(.callFailed, result: "rejected", fields: [
            .callID: session?.callID ?? "",
            .chatID: session?.chatID ?? "",
            .reason: message,
            .role: "initiator"
        ], level: .error)
        retireE2EEKey()
        clearE2EELifecycleForTerminal()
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
        let endRole = handshakeRole
        let endCode: NexusDiagnosticCode
        switch (reason ?? "").lowercased() {
        case "declined":
            endCode = .callRejected
        case "canceled", "cancelled":
            endCode = .callCancelled
        case "timeout":
            endCode = .callTimeout
        default:
            endCode = .callEnded
        }
        var endFields: [NexusDiagnosticField: String] = [
            .role: endRole,
            .kind: session?.kind.rawValue ?? "",
            .callID: session?.callID ?? "",
            .chatID: (session?.chatID ?? installedE2EEGroupID) ?? ""
        ]
        if !status.isEmpty { endFields[.status] = status }
        if let reason, !reason.isEmpty { endFields[.reason] = reason }
        NexusDiagnostics.record(endCode, result: reason ?? status, fields: endFields)
        retireE2EEKey()
        // Терминальный переход: handshake/ротация завершены, ранняя очередь
        // конвертов и pending-ключ стираются, ключ уже ретирован.
        clearE2EELifecycleForTerminal()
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
        let firstAccept = phase == .outgoing
        phase = .connecting
        if firstAccept {
            NexusDiagnostics.record(.callAccepted, result: "ok", fields: [
                .callID: call.id,
                .chatID: call.chatId,
                .kind: call.kind.rawValue,
                .role: "initiator"
            ])
        }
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
            let generation = beginAttachmentScopedOperation()
            Task { [weak self] in
                guard let self else { return }
                var resolved = call
                if let fresh = try? await transport.fetchCall(id: callID) {
                    guard self.isAttachmentCurrent(generation),
                          self.session?.callID == callID else { return }
                    self.updateSession { $0.livekit = fresh.livekit ?? $0.livekit }
                    resolved = fresh
                }
                guard self.isAttachmentCurrent(generation),
                      self.phase == .connecting else { return }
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
        NexusDiagnostics.record(.callEnded, result: "answered_elsewhere", fields: [
            .callID: callID,
            .chatID: call.chatId,
            .role: "callee"
        ])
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
            // Группа — из сессии (сервер уже подтвердил звонок), payload —
            // запасной путь: так chat_id из REST-ответа не подменяет группу.
            guard let groupID = resolvedGroupID(call) else {
                throw NXCallE2EEKeyError.keyUnavailable("сервер не сообщил MLS-группу чата")
            }
            let material = try keyProvider.exportCallKeyMaterial(groupId: groupID,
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
                recordHandshake(.keyUnavailable, detail: "провайдер ключа не настроен")
                mediaFailure("E2EE-ключ звонка недоступен. Незашифрованный звонок запрещён.")
                NexusDiagnostics.record(.e2eeKeyUnavailable, result: "provider_missing", fields: [
                    .callID: call.id,
                    .chatID: call.chatId,
                    .errorClass: "key_provider_missing",
                    .role: handshakeRole
                ], level: .error)
                return nil
            }
            return material
        } catch {
            recordHandshake(.keyUnavailable, detail: error.localizedDescription)
            NexusDiagnostics.record(.e2eeKeyUnavailable, result: "export_failed", fields: [
                .callID: call.id,
                .chatID: call.chatId,
                .errorClass: "key_export",
                .reason: error.localizedDescription,
                .role: handshakeRole
            ], level: .error)
            NexusDiagnostics.record(.mlsCallKeyExportFailed, result: "failed", fields: [
                .callID: call.id,
                .chatID: call.chatId,
                .errorClass: "key_export",
                .reason: error.localizedDescription,
                .role: handshakeRole
            ], level: .error)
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
        // Группа MLS: payload звонка — основной источник, сессия/установленный
        // ключ — запасные (сервер мог не продублировать chat_id в ответе).
        // Раньше пустой call.chatId при известной группе сессии останавливал
        // медиа и E2EE-конверт не уходил вовсе.
        guard let groupID = resolvedGroupID(call) else {
            mediaFailure("Сервер не сообщил MLS-группу чата в ответе по звонку: E2EE-ключ привязать не к чему.")
            return
        }
        updateSession { $0.livekit = livekit; $0.media = .connecting }
        recordHandshake(.mediaConnecting, epoch: installedE2EEKeyEpoch)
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
        // Ключ установлен, но E2EE ещё НЕ активно: гейт включится только после
        // подтверждённой peer-эпохи и E2EEState.ok от SDK (docs/calls/E2EE.md
        // §5.4/§7.4 п.4). Ключ сам по себе E2EE не делает.
        installedE2EEKeyEpoch = e2eeMaterial.epoch
        installedE2EEGroupID = groupID
        e2eeKeyConfigured = true
        confirmedPeerE2EEKeyEpoch = nil
        sdkE2EEConfirmed = false
        lastE2EEStateDetail = "not-reported"
        e2eeRotationGrace = false
        handshakeRejectionCount = 0
        sentCallKeyEnvelopeEpochs.removeAll()
        sentCallKeyEnvelopeCount = 0
        senderInvokedCount = 0
        envelopeServerAcceptedCount = 0
        envelopeSendTimes.removeAll()
        handshakeRetryTask?.cancel()
        handshakeRetryTask = nil
        updateSession { $0.isE2EE = false }
        recordHandshake(.keyExported, epoch: e2eeMaterial.epoch)
        NexusDiagnostics.record(.mlsCallKeyExported, result: "ok", fields: [
            .callID: callID,
            .chatID: groupID,
            .groupID: groupID,
            .epoch: String(e2eeMaterial.epoch),
            .role: handshakeRole
        ])
        // Конверт уходит поверх MLS сразу после вывода ключа: собеседник
        // должен подтвердить ту же эпоху до того, как UI покажет E2EE.
        sendCallKeyEnvelope(chatID: groupID,
                            callID: callID,
                            expectedEpoch: e2eeMaterial.epoch)
        // Ранние NXEK-конверты, пришедшие до старта медиа, теперь есть куда
        // применить: сессия известна, ключ установлен.
        drainEarlyCallKeyEnvelopes(callID: callID, groupID: groupID)
        // Медиаканал не может висеть «Соединяем…» вечно: сервер согласился,
        // но connect не завершился — это тоже провал, и о нём надо сказать,
        // а не держать человека перед вечным спиннером.
        mediaTimer?.cancel()
        mediaTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard let self, !Task.isCancelled, self.phase == .connecting else { return }
            self.mediaFailure("Медиа не подключилось за 20 секунд: сеть до LiveKit недоступна или сервер не отвечает.")
        }
        NexusDiagnostics.record(.livekitConnectStarted, result: "ok", fields: [
            .callID: callID,
            .chatID: groupID,
            .kind: current.kind.rawValue,
            .sdk: "livekit",
            .role: handshakeRole
        ])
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
                // Ротация могла прийти, пока connect летел: новый ключ
                // доустанавливаем в уже поднятый SDK, а не оставляем старый.
                await self.applyPendingE2EEKeyUpdate(client)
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
            recordHandshake(.mediaConnected, epoch: installedE2EEKeyEpoch)
            NexusDiagnostics.record(.livekitConnected, result: "ok", fields: [
                .callID: session?.callID ?? "",
                .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
                .epoch: String(installedE2EEKeyEpoch),
                .sdk: "livekit",
                .role: handshakeRole
            ])
            mediaTimer?.cancel()
            mediaTimer = nil
            if phase == .connecting { maybeActivateAfterMedia() }
            // Reconnect после обрыва медиа: гейт E2EE не имеет права
            // «запомнить» неподтверждённое состояние — перепроверяем его
            // и повторяем конверт той же эпохи (bounded recovery, не спам).
            if phase == .active, session?.isE2EE != true {
                ensureE2EEHandshake()
            }
        case .failed(let reason), .unavailable(let reason):
            NexusDiagnostics.record(.livekitConnectFailed, result: "failed", fields: [
                .callID: session?.callID ?? "",
                .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
                .epoch: String(installedE2EEKeyEpoch),
                .errorClass: "media",
                .reason: reason,
                .sdk: "livekit",
                .role: handshakeRole
            ], level: .error)
            mediaFailure(reason)
        case .pending, .connecting:
            break
        }
    }

    /// Фаза active наступает только после серверного accept, подключённого
    /// медиа, SDK-подтверждённого E2EE И проверенного конверта собеседника для
    /// установленной эпохи. «Ключ передали» — не E2EE.
    private func maybeActivateAfterMedia() {
        guard phase == .connecting, session?.media.isConnected == true else { return }
        // Медиа уже поднято, а peer-конверта ещё нет: это первый момент, когда
        // восстановительная отправка безопасна и может реально помочь (первый
        // NXEK мог уйти до готовности MLS-группы собеседника). Отправка bounded.
        ensureE2EEHandshake()
        if phase == .connecting { armE2EEHandshakeTimeout() }
    }

    /// Единая точка гейта E2EE: session.isE2EE и фаза active зависят только от
    /// неё. Условия (docs/calls/E2EE.md §7.4 п.4):
    ///   * ключ установлен (e2eeKeyConfigured);
    ///   * SDK отдал E2EEState.ok для установленного ключа;
    ///   * конверт собеседника проверен, и его эпоха == installedEpoch;
    ///   * медиа реально подключено (для фазы active).
    /// В active-фазе гейт проходит и при ротации: isE2EE временно снимается,
    /// пока новый ключ не подтверждён обеими сторонами, но звонок не рвётся
    /// сам по себе — только по явному провалу/таймауту ротации.
    private func reevaluateE2EEGate() {
        guard session != nil, e2eeKeyConfigured else { return }
        // Все четыре условия обязательны: серверный accept уже произошёл (фаза
        // connecting/active), медиа подключено, SDK подтвердил E2EE и конверт
        // собеседника подтвердил установленную эпоху. Ключ без медиа/peer —
        // не E2EE.
        let snapshot = e2eeGateSnapshot()
        let sdkReady = sdkE2EEConfirmed || (media?.isE2EEActive == true)
        let peerReady = confirmedPeerE2EEKeyEpoch == installedE2EEKeyEpoch
        let mediaReady = snapshot.mediaConnected
        if sdkReady && peerReady && mediaReady {
            handshakeTimeoutTask?.cancel()
            handshakeTimeoutTask = nil
            handshakeRetryTask?.cancel()
            handshakeRetryTask = nil
            rotationTimeoutTask?.cancel()
            rotationTimeoutTask = nil
            handshakeRejectionCount = 0
            e2eeRotationGrace = false
            if !gateWasOpen {
                gateWasOpen = true
                recordHandshake(.gateOpened, epoch: installedE2EEKeyEpoch)
                NexusDiagnostics.record(.e2eeGateOpened, result: "ok", fields: [
                    .callID: session?.callID ?? "",
                    .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
                    .epoch: String(installedE2EEKeyEpoch),
                    .gate: "peer=1,sdk=1,media=1",
                    .role: handshakeRole
                ])
            }
            updateSession { $0.isE2EE = true }
            if phase == .connecting {
                activate()
            }
        } else {
            if gateWasOpen {
                gateWasOpen = false
                recordHandshake(.gateClosed, epoch: installedE2EEKeyEpoch,
                                detail: snapshot.missingText)
                NexusDiagnostics.record(.e2eeGateClosed, result: "closed", fields: [
                    .callID: session?.callID ?? "",
                    .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
                    .epoch: String(installedE2EEKeyEpoch),
                    .reason: snapshot.missingText,
                    .missing: snapshot.nextMissingStage,
                    .role: handshakeRole
                ])
            }
            updateSession { $0.isE2EE = false }
        }
    }

    /// E2EE-handshake целиком (peer envelope + SDK E2EEState.ok) обязан
    /// завершиться за ограниченное время: неподтверждённое «шифрование» — это
    /// не звонок. По таймауту — видимый терминальный провал, без
    /// plaintext-фолбэка и без «подождём ещё».
    private func armE2EEHandshakeTimeout() {
        guard handshakeTimeoutTask == nil, session?.isE2EE != true else { return }
        guard phase == .connecting || phase == .active else { return }
        let timeout = max(0.2, e2eeConfirmationTimeout)
        handshakeTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard let self, !Task.isCancelled,
                  self.phase == .connecting || self.phase == .active,
                  self.session?.isE2EE != true else { return }
            self.handshakeTimeoutTask = nil
            let snapshot = self.e2eeGateSnapshot()
            self.recordHandshake(.handshakeTimedOut,
                                 epoch: snapshot.installedEpoch,
                                 detail: snapshot.diagnosticSummary)
            NexusDiagnostics.record(.e2eeHandshakeTimeout, result: "timeout", fields: [
                .callID: self.session?.callID ?? "",
                .chatID: self.session?.chatID ?? "",
                .epoch: String(snapshot.installedEpoch),
                .missing: snapshot.nextMissingStage,
                .reason: snapshot.missingText,
                .role: snapshot.role
            ], level: .error)
            self.e2eeFailure("E2EE handshake timeout: за \(Int(timeout.rounded())) с не подтверждено: "
                + "\(snapshot.missingText). Диагностика: \(snapshot.diagnosticSummary). "
                + "Без подтверждённого E2EE разговор невозможен.")
        }
    }

    /// Терминальный провал E2EE-слоя: звонок завершается на сервере, ключ
    /// ретируется, старый ключ/plaintext не продолжаются, CallKit/аудио
    /// гасятся. Отдельный заголовок, чтобы человек видел настоящую причину.
    private func e2eeFailure(_ reason: String) {
        failClosedTerminal(title: "E2EE недоступно",
                           message: reason + "\n\nНезашифрованный звонок невозможен, поэтому он завершён на сервере.",
                           logPrefix: "call e2ee",
                           logDetail: reason)
    }

    private func applyE2EEState(_ state: NXCallE2EEState) {
        switch state {
        case .inactive:
            // SDK прямо сказал, что шифрования сейчас нет: E2EE-гейт закрыт,
            // звонок не может считаться защищённым.
            let wasConfirmed = sdkE2EEConfirmed
            sdkE2EEConfirmed = false
            lastE2EEStateDetail = "inactive"
            recordHandshake(.sdkE2EEState, epoch: installedE2EEKeyEpoch, detail: "inactive")
            NexusDiagnostics.record(.livekitE2EEStateInactive, result: "inactive", fields: [
                .callID: session?.callID ?? "",
                .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
                .epoch: String(installedE2EEKeyEpoch),
                .sdkState: "inactive",
                .sdk: "livekit",
                .role: handshakeRole
            ])
            updateSession { $0.isE2EE = false }
            // Потеря подтверждения уже в подтверждённом звонке не может
            // «висеть»: ограниченное окно на восстановление, иначе fail-closed.
            if wasConfirmed, !e2eeRotationGrace {
                armE2EEConfirmationWatchdog()
            }
        case .active:
            sdkE2EEConfirmed = true
            lastE2EEStateDetail = "ok"
            e2eeRotationGrace = false
            recordHandshake(.sdkE2EEState, epoch: installedE2EEKeyEpoch, detail: "ok")
            NexusDiagnostics.record(.livekitE2EEStateOK, result: "ok", fields: [
                .callID: session?.callID ?? "",
                .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
                .epoch: String(installedE2EEKeyEpoch),
                .sdkState: "ok",
                .sdk: "livekit",
                .role: handshakeRole
            ])
            reevaluateE2EEGate()
        case .failed(let reason):
            sdkE2EEConfirmed = false
            lastE2EEStateDetail = "failed: \(reason)"
            recordHandshake(.sdkE2EEState, epoch: installedE2EEKeyEpoch,
                            detail: "failed: \(reason)")
            NexusDiagnostics.record(.livekitE2EEStateFailed, result: "failed", fields: [
                .callID: session?.callID ?? "",
                .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
                .epoch: String(installedE2EEKeyEpoch),
                .sdkState: "failed",
                .errorClass: "sdk_e2ee",
                .reason: reason,
                .sdk: "livekit",
                .role: handshakeRole
            ], level: .error)
            updateSession { $0.isE2EE = false }
            guard phase == .connecting || phase == .active else { return }
            if e2eeRotationGrace {
                // Ожидаемое окно ротации: кадры старой MLS-эпохи ещё в полёте.
                // Звонок не рвём сразу — решение принимает bounded rotation
                // timeout; гейт остаётся закрыт, plaintext не включается.
                NXCallLog.error("call e2ee: SDK state during rotation grace: \(reason)")
                armE2EEConfirmationWatchdog()
                return
            }
            e2eeFailure("E2EE-медиа не работает: \(reason). Незашифрованный звонок запрещён.")
        }
    }

    /// Ограниченный watchdog после потери подтверждённого E2EE (SDK inactive /
    /// transient failure): не держим звонок «непонятно с чем», но и не рвём на
    /// первом же кадре ротации. В connecting работает общий handshake timeout,
    /// в active — bounded rotation timeout.
    private func armE2EEConfirmationWatchdog() {
        guard session?.isE2EE != true else { return }
        switch phase {
        case .connecting:
            handshakeTimeoutTask?.cancel()
            handshakeTimeoutTask = nil
            armE2EEHandshakeTimeout()
        case .active:
            if rotationTimeoutTask == nil { armE2EERotationTimeout() }
        default:
            break
        }
    }

    private func activate() {
        guard phase == .connecting, session != nil else { return }
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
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
        failClosedTerminal(
            title: "Медиа недоступно",
            message: reason + "\n\nБез аудио/видео звонок невозможен, поэтому он завершён на сервере.",
            logPrefix: "call media",
            logDetail: reason)
    }

    /// Единый терминальный fail-closed для медиа и E2EE: звонок завершается на
    /// сервере, ключ ретируется (в том числе если он ещё не выводился),
    /// CallKit/аудио гасятся, старое медиа отключается. Никакого продолжения
    /// на старом ключе или без шифрования.
    private func failClosedTerminal(title: String, message: String,
                                    logPrefix: String, logDetail: String) {
        guard phase == .connecting || phase == .active else { return }
        let callID = session?.callID
        NexusDiagnostics.record(.callFailed, result: "fail_closed", fields: [
            .callID: session?.callID ?? "",
            .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
            .errorClass: logPrefix,
            .reason: logDetail,
            .role: handshakeRole
        ], level: .error)
        recordHandshake(.terminal, epoch: installedE2EEKeyEpoch, detail: title)
        retireE2EEKey(callID)
        stopAllTimers()
        endRingingBackgroundTask()
        phase = .failed
        failure = NXCallFailure(title: title, message: message, retryable: false)
        retryTarget = nil
        isWorking = false
        pendingMediaCall = nil
        pendingAcceptCallID = nil
        awaitingSystemAnswer = false
        endRequestedWhileAnswering = false
        e2eeKeyConfigured = false
        e2eeRotationGrace = false
        gateWasOpen = false
        updateSession { $0.isE2EE = false }
        clearE2EELifecycleForTerminal()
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
        // В лог попадает только текст ошибки без key material: envelope и
        // ключи сюда не передаются никогда.
        NXCallLog.error("\(logPrefix): \(logDetail)")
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
        let generation = beginAttachmentScopedOperation()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await media.setMicrophone(enabled: !target)
                guard self.isAttachmentCurrent(generation) else {
                    self.muteChangeInFlight = false
                    return
                }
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
                guard self.isAttachmentCurrent(generation) else {
                    self.muteChangeInFlight = false
                    return
                }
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
        let generation = beginAttachmentScopedOperation()
        Task { [weak self] in
            guard let self else {
                completion(false)
                return
            }
            do {
                try await media.setMicrophone(enabled: !muted)
                guard self.isAttachmentCurrent(generation) else {
                    self.muteChangeInFlight = false
                    completion(false)
                    return
                }
                self.muteChangeInFlight = false
                self.updateSession { $0.isMuted = muted; $0.notice = nil }
                completion(true)
            } catch {
                guard self.isAttachmentCurrent(generation) else {
                    self.muteChangeInFlight = false
                    completion(false)
                    return
                }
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
        let generation = beginAttachmentScopedOperation()
        Task { [weak self] in
            do {
                try await media.setCamera(enabled: target)
                guard let self, self.isAttachmentCurrent(generation) else { return }
                self.updateSession { $0.isCameraOn = target; $0.notice = nil }
                self.videoRevision += 1
                haptics.tap()
            } catch {
                guard let self, self.isAttachmentCurrent(generation) else { return }
                self.updateSession { $0.notice = "Не удалось переключить камеру: \(error.localizedDescription)" }
            }
        }
    }

    func flipCamera() {
        guard phase == .active, let session, session.isVideo else { return }
        guard let media = media, session.media.isConnected else {
            updateSession { $0.notice = "Камера недоступна: медиаканал не подключён." }
            return
        }
        let generation = beginAttachmentScopedOperation()
        Task { [weak self] in
            do {
                try await media.flipCamera()
                guard let self, self.isAttachmentCurrent(generation) else { return }
                self.updateSession { $0.isFrontCamera.toggle(); $0.notice = nil }
                self.videoRevision += 1
                haptics.tap()
            } catch {
                guard let self, self.isAttachmentCurrent(generation) else { return }
                self.updateSession { $0.notice = "Не удалось повернуть камеру: \(error.localizedDescription)" }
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
        let generation = beginAttachmentScopedOperation()
        Task { [weak self] in
            guard let self,
                  let fresh = try? await transport.fetchCall(id: callID) else { return }
            guard self.isAttachmentCurrent(generation),
                  self.phase.isLive, self.session?.callID == callID else { return }
            self.applyRemoteMeta(fresh)
            if fresh.isTerminal {
                self.applyRemoteTerminal(fresh, eventType: "call.end")
                return
            }
            if fresh.isActive, self.phase == .outgoing || self.phase == .connecting {
                self.handleRemoteAccepted(fresh)
            }
            // Вернулись из фона: WS-событие handshake могло потеряться.
            // Перепроверяем гейт E2EE и при необходимости повторяем конверт
            // (bounded recovery: lost NXEK нельзя «потерять навсегда», иначе
            // звонок завершится E2EE handshake timeout).
            self.ensureE2EEHandshake()
        }
    }


    // MARK: - Вспомогательное

    /// Захватывает поколение подключения в начале операции. Любой хвост после
    /// await обязан позвать isAttachmentCurrent: после detach()/повторного
    /// attach() ответ старой операции не имеет права менять новую сессию
    /// (и не должен оставлять звонок звенящим на сервере).
    private func beginAttachmentScopedOperation() -> UInt64 {
        attachmentGeneration
    }

    /// Принадлежит ли захваченное поколение текущему подключению. После
    /// detach()/повторного attach() хвост старой операции обязан молчать.
    private func isAttachmentCurrent(_ generation: UInt64) -> Bool {
        isAttached && attachmentGeneration == generation
    }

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
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
        handshakeRetryTask?.cancel()
        handshakeRetryTask = nil
        rotationTask?.cancel()
        rotationTask = nil
        rotationTimeoutTask?.cancel()
        rotationTimeoutTask = nil
        rotationPendingEpoch = nil
        audioWaitTask?.cancel()
        audioWaitTask = nil
        stopRingTimer()
        // dismissTask отдельно: карточку завершённого звонка он и закрывает.
    }

    private func resetState() {
        beginHandshakeDiagnostics()
        phase = .idle
        session = nil
        failure = nil
        retryTarget = nil
        failedDueToMissingAttachment = false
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
        installedE2EEKeyEpoch = 0
        confirmedPeerE2EEKeyEpoch = nil
        sdkE2EEConfirmed = false
        sentCallKeyEnvelopeEpochs.removeAll()
        sentCallKeyEnvelopeCount = 0
        envelopeSendTimes.removeAll()
        handshakeRejectionCount = 0
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
        rotationTask?.cancel()
        rotationTask = nil
        rotationTimeoutTask?.cancel()
        rotationTimeoutTask = nil
        rotationPendingEpoch = nil
        wipePendingMediaE2EEKey()
        wipeEarlyCallKeyEnvelopes()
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

    // MARK: - Диагностика handshake

    private var handshakeRole: String {
        session?.isCaller == true ? "initiator" : "callee"
    }

    /// Начинает диагностику нового звонка. Старый trace не имеет права
    /// смешиваться с новым: иначе карточка ошибки показывает чужие этапы.
    private func beginHandshakeDiagnostics() {
        handshakeStartedAt = Date()
        handshakeEvents.removeAll()
        lastE2EEStateDetail = "not-reported"
        e2eeRotationGrace = false
        gateWasOpen = false
        receivedPeerEnvelopeCount = 0
        expiredEarlyEnvelopeCount = 0
        senderInvokedCount = 0
        envelopeServerAcceptedCount = 0
        handlerCalledCount = 0
        peerVerifiedCount = 0
        envelopeSendTimes.removeAll()
        handshakeRetryTask?.cancel()
        handshakeRetryTask = nil
        installedE2EEGroupID = nil
    }

    /// Пишет безопасное событие handshake: только этап/эпоха/роль и класс
    /// причины. Envelope, ключи, токены и plaintext сюда не попадают никогда.
    private func recordHandshake(_ stage: NXCallHandshakeStage,
                                 epoch: UInt64? = nil,
                                 detail: String? = nil) {
        let now = Date()
        let event = NXCallHandshakeEvent(at: now,
                                         role: handshakeRole,
                                         stage: stage,
                                         epoch: epoch,
                                         detail: detail,
                                         elapsed: now.timeIntervalSince(handshakeStartedAt))
        handshakeEvents.append(event)
        if handshakeEvents.count > maxHandshakeEvents {
            handshakeEvents.removeFirst(handshakeEvents.count - maxHandshakeEvents)
        }
        let epochText = epoch.map { " epoch=\($0)" } ?? ""
        let detailText = detail.map { " (\($0))" } ?? ""
        NXCallLog.info("call handshake [\(event.role)] \(stage.rawValue)\(epochText)\(detailText)")
    }

    /// Условия гейта на текущий момент — для точного текста таймаута и тестов.
    private func e2eeGateSnapshot() -> NXCallE2EEGateSnapshot {
        let mediaConnected = session?.media.isConnected == true
        let sdkConfirmed = sdkE2EEConfirmed || (media?.isE2EEActive == true)
        let peerConfirmed = confirmedPeerE2EEKeyEpoch == installedE2EEKeyEpoch
        // Стадии стороны собеседника (messaging-слой) — по call_id из журнала.
        // Они не входят в гейт: это диагностика, где встала доставка.
        let callIDForCounts = session?.callID ?? ""
        let receiverDelivered = callIDForCounts.isEmpty ? 0 : NexusDiagnostics.count(
            .nxekDeliveryReceived, idField: .callID, idValue: callIDForCounts)
        let receiverParsed = callIDForCounts.isEmpty ? 0 : NexusDiagnostics.count(
            .nxekParsed, idField: .callID, idValue: callIDForCounts)
        return NXCallE2EEGateSnapshot(
            keyConfigured: e2eeKeyConfigured,
            mediaConnected: mediaConnected,
            sdkConfirmed: sdkConfirmed,
            peerConfirmed: peerConfirmed,
            installedEpoch: installedE2EEKeyEpoch,
            peerEpoch: confirmedPeerE2EEKeyEpoch,
            sentEnvelopes: sentCallKeyEnvelopeCount,
            receivedEnvelopes: receivedPeerEnvelopeCount,
            earlyQueueCount: earlyCallKeyEnvelopeCount,
            expiredEarlyEnvelopes: expiredEarlyEnvelopeCount,
            lastSDKState: lastE2EEStateDetail,
            gateWasOpen: gateWasOpen,
            role: handshakeRole,
            senderInvoked: senderInvokedCount,
            serverAccepted: envelopeServerAcceptedCount,
            handlerCalled: handlerCalledCount,
            peerVerified: peerVerifiedCount,
            receiverDelivered: receiverDelivered,
            receiverParsed: receiverParsed,
            lastSuccessfulStage: lastSuccessfulHandshakeStage(),
            nextMissingStage: nextMissingHandshakeStage(
                keyConfigured: e2eeKeyConfigured,
                mediaConnected: mediaConnected,
                sdkConfirmed: sdkConfirmed,
                peerConfirmed: peerConfirmed,
                receiverDelivered: receiverDelivered,
                receiverParsed: receiverParsed))
    }

    /// Следующий недостающий этап цепочки — чтобы таймаут называл не только
    /// «не подтверждено», но и конкретный шаг: конверт не собран, sender не
    /// вызван, сервер не подтвердил, конверт не дошёл до call-слоя, не прошёл
    /// проверку или SDK не подтвердил E2EE. Текст одинаков для инициатора и
    /// принявшего (роль указана в начале).
    private func nextMissingHandshakeStage(keyConfigured: Bool,
                                           mediaConnected: Bool,
                                           sdkConfirmed: Bool,
                                           peerConfirmed: Bool,
                                           receiverDelivered: Int,
                                           receiverParsed: Int) -> String {
        if !keyConfigured {
            return keyProvider == nil
                ? "вывод ключа MLS (провайдер ключа не установлен)"
                : "вывод ключа MLS (MLS_CALL_KEY_EXPORTED)"
        }
        if !mediaConnected {
            return "подключение медиа (LIVEKIT_CONNECT_STARTED → LIVEKIT_CONNECTED)"
        }
        if !peerConfirmed {
            if receivedPeerEnvelopeCount == 0 {
                if sentCallKeyEnvelopeCount == 0 {
                    return "создание конверта NXEK (NXEK_ENCRYPT_STARTED → NXEK_CIPHERTEXT_CREATED)"
                }
                if senderInvokedCount == 0 {
                    return "вызов отправки NXEK (NXEK_SEND_STARTED; callKeySender не вызван)"
                }
                if envelopeServerAcceptedCount == 0 {
                    return "подтверждение сервера о приёме NXEK (NXEK_SERVER_ACCEPTED)"
                }
                if receiverDelivered == 0 {
                    return "доставка NXEK собеседнику: сервер принял, но конверт не дошёл до устройства собеседника (WS/MLS_DECRYPT_*/NXEK_DELIVERY_RECEIVED)"
                }
                if receiverParsed == 0 {
                    return "разбор NXEK на устройстве собеседника (NXEK_DELIVERY_RECEIVED есть, NXEK_PARSED нет)"
                }
                return "доставка NXEK в call-слой собеседника (NXEK_PARSED есть, NXEK_HANDLER_CALLED нет: хук MLSChat/ранняя очередь)"
            }
            if earlyCallKeyEnvelopeCount > 0 {
                return "обработка раннего NXEK (NXEK_EARLY_DRAINED)"
            }
            return "проверка конверта собеседника (NXEK_PEER_VERIFIED)"
        }
        if !sdkConfirmed {
            return "подтверждение E2EE от LiveKit SDK (LIVEKIT_E2EE_STATE_OK)"
        }
        return "открытие E2EE-гейта (E2EE_GATE_OPENED)"
    }

    /// Последний реально пройденный успешный этап handshake (по trace).
    private func lastSuccessfulHandshakeStage() -> String? {
        for event in handshakeEvents.reversed() {
            let stage = event.stage
            if stage == .keyExported {
                return "вывод ключа MLS (MLS_CALL_KEY_EXPORTED)"
            } else if stage == .envelopeGenerated {
                return "конверт NXEK создан (NXEK_CIPHERTEXT_CREATED)"
            } else if stage == .envelopeSendStarted {
                return "отправка NXEK вызвана (NXEK_SEND_STARTED)"
            } else if stage == .envelopeSendAccepted {
                return "сервер принял NXEK (NXEK_SERVER_ACCEPTED)"
            } else if stage == .mediaConnected {
                // Медиа — отдельная ветка статуса; для «последнего успешного
                // этапа handshake» важнее последний NXEK-шаг.
                continue
            } else if stage == .handlerCalled {
                return "обработчик NXEK вызван (NXEK_HANDLER_CALLED)"
            } else if stage == .peerEnvelopeReceived {
                return "NXEK собеседника дошёл до call-слоя"
            } else if stage == .peerEnvelopeVerified {
                return "ключ собеседника подтверждён (NXEK_PEER_VERIFIED)"
            } else if stage == .sdkE2EEState, event.detail == "ok" {
                return "SDK подтвердил E2EE (LIVEKIT_E2EE_STATE_OK)"
            } else if stage == .gateOpened {
                return "E2EE-гейт открыт (E2EE_GATE_OPENED)"
            } else if stage == .earlyEnvelopeDrained {
                return "ранняя очередь NXEK обработана (NXEK_EARLY_DRAINED)"
            } else if stage == .rotationApplied {
                return "ротация ключа применена (E2EE_ROTATION_APPLIED)"
            } else if stage == .mediaConnecting {
                return "подключение медиа начато (LIVEKIT_CONNECT_STARTED)"
            }
        }
        return nil
    }

    /// MLS-группа звонка: серверный payload — источник истины, сессия и
    /// установленный ключ — запасные пути. Если сервер не сообщил ни chat_id
    /// звонка, ни chat_id сессии, ключ выводить не к чему — это видимый
    /// fail-closed, а не пустая группа.
    private func resolvedGroupID(_ call: APICall) -> String? {
        if !call.chatId.isEmpty { return call.chatId }
        if let chatID = session?.chatID, !chatID.isEmpty { return chatID }
        if let installed = installedE2EEGroupID, !installed.isEmpty { return installed }
        return nil
    }

    /// Первый конверт эпохи отправляется сразу, восстановление потерянного —
    /// bounded (<=4 попыток на эпоху, не чаще раза в 2 секунды). Отказ в
    /// повторе — не ошибка: следующий повод (reconnect/foreground/отклонение)
    /// снова попробует в пределах лимита.
    private func canSendCallKeyEnvelope(epoch: UInt64, force: Bool) -> Bool {
        let times = envelopeSendTimes[epoch] ?? []
        guard force else { return times.isEmpty }
        guard times.count < maxEnvelopeSendsPerEpoch else { return false }
        if let last = times.last,
           Date().timeIntervalSince(last) < envelopeResendInterval {
            return false
        }
        return true
    }

    // MARK: - E2EE lifecycle: маршрутизация NXEK из MLSChat

    /// Регистрирует единственный канал входящих конвертов: статические хуки
    /// MLSChat. Сам MLSChat их не выставляет — владелец хука сервис звонков;
    /// detach возвращает прежние значения (в приложении — nil). Хуки
    /// вызываются на MainActor, байты envelope нигде не логируются.
    private func installE2EERoutingHandlers() {
        guard !e2eeRoutingHandlersInstalled else { return }
        previousCallKeyEnvelopeHandler = MLSChat.callKeyEnvelopeHandler
        previousMLSEpochChangedHandler = MLSChat.mlsEpochChangedHandler
        MLSChat.callKeyEnvelopeHandler = { [weak self] bytes, envelope in
            guard let self else { return false }
            return self.handleCallKeyPayload(bytes, envelope: envelope)
        }
        MLSChat.mlsEpochChangedHandler = { [weak self] chatId, epoch in
            self?.handleMLSEpochChanged(chatId: chatId, epoch: epoch)
        }
        e2eeRoutingHandlersInstalled = true
        NexusDiagnostics.record(.callHandlerInstalled, result: "ok", fields: [
            .role: "service",
            .replaced: previousCallKeyEnvelopeHandler == nil ? "0" : "1"
        ])
    }

    /// Снимает хуки и возвращает те, что были до attach: после detach сервис
    /// не оставляет обработчиков, ссылающихся на мёртвую сессию.
    private func uninstallE2EERoutingHandlers() {
        guard e2eeRoutingHandlersInstalled else { return }
        MLSChat.callKeyEnvelopeHandler = previousCallKeyEnvelopeHandler
        MLSChat.mlsEpochChangedHandler = previousMLSEpochChangedHandler
        let restored = previousCallKeyEnvelopeHandler != nil ? "1" : "0"
        previousCallKeyEnvelopeHandler = nil
        previousMLSEpochChangedHandler = nil
        e2eeRoutingHandlersInstalled = false
        NexusDiagnostics.record(.callHandlerUninstalled, result: "ok", fields: [
            .role: "service",
            .restored: restored
        ])
    }

    /// Хук MLSChat: расшифрованный MLS-plaintext оказался NXEK-конвертом.
    ///
    /// Правила (docs/calls/E2EE.md §4.2/§5.4/§7.4):
    ///  * принимаем только конверт текущего звонка и его MLS-группы;
    ///  * на фазе .connecting/.active проверяем через провайдера и только
    ///    устанавливаем peerConfirmedEpoch (ключ из конверта не берём никогда);
    ///  * конверт, пришедший до старта сессии/медиа, кладём в ограниченную
    ///    очередь с TTL и дренируем, когда сессия начнёт стартовать;
    ///  * повторный конверт той же эпохи идемпотентен; stale/чужой отклоняется.
    ///
    /// Возврат true: нагрузка — служебный NXEK-конверт, не сообщение чата
    /// (MLSChat фильтрует NXEK из истории независимо от этого значения).
    @discardableResult
    func handleCallKeyPayload(_ bytes: Data, envelope: NXCallKeyEnvelope) -> Bool {
        // Минимальный v1 NXEK-wire — 18 байт заголовка + id + 96. Меньше быть
        // не может: это не конверт, слой звонка его не «съедает» (роутер сам
        // отбрасывает битый NXEK из истории независимо от ответа).
        guard bytes.count >= 18 else { return false }
        // «Обработчик вызван» фиксируем с id из самого конверта (они
        // хешируются): даже если сессии ещё нет, видно, что NXEK дошёл до
        // call-слоя и был ли он принят/отложен/отклонён.
        let resolvedChat = (session?.chatID?.isEmpty == false) ? session?.chatID : installedE2EEGroupID
        NexusDiagnostics.record(.nxekHandlerCalled, result: "ok", fields: [
            .callID: envelope.callId,
            .groupID: envelope.groupId,
            .chatID: resolvedChat ?? "",
            .epoch: String(envelope.epoch),
            .direction: "in",
            .role: handshakeRole
        ])
        guard let current = session, let callID = current.callID, !callID.isEmpty else {
            // Сессия ещё не создана: при reconnect backlog message.new может
            // прийти раньше call.invite. Конверт не теряем и не принимаем без
            // сессии — ограниченная очередь с TTL.
            recordHandshake(.handlerCalled, epoch: envelope.epoch,
                            detail: "сессия ещё не создана")
            recordHandshake(.earlyEnvelopeQueued, epoch: envelope.epoch,
                            detail: "сессия ещё не создана")
            enqueueEarlyCallKeyEnvelope(bytes, envelope: envelope, counted: false)
            return true
        }
        guard envelope.callId == callID else {
            // Чужой звонок: это служебный NXEK (в историю не попадёт), но к
            // гейту текущего звонка отношения не имеет — отклоняем.
            recordHandshake(.handlerCalled, epoch: envelope.epoch, detail: "другой call")
            rejectPeerEnvelope(envelope, errorClass: "call_mismatch", detail: "другой call")
            NXCallLog.error("call key: envelope for another call rejected")
            return true
        }
        // callID совпал — обработчик вызван именно для текущего звонка.
        handlerCalledCount += 1
        recordHandshake(.handlerCalled, epoch: envelope.epoch)
        // Группа сессии может быть пуста (VoIP-push до enrichIncoming):
        // отклонять такой конверт нельзя — откладываем, а группа проверится
        // на старте медиа, когда ключ выведен и installedE2EEGroupID известен.
        let chatID = (current.chatID?.isEmpty == false) ? current.chatID : installedE2EEGroupID
        if let chatID, !chatID.isEmpty {
            // Конверт обязан быть привязан и к call_id, и к MLS-группе звонка.
            guard envelope.callId == callID, envelope.groupId == chatID else {
                rejectPeerEnvelope(envelope, errorClass: "group_mismatch",
                                   detail: "другой group")
                NXCallLog.error("call key: envelope for another group rejected")
                return true
            }
        }
        if let installed = installedE2EEGroupID, !installed.isEmpty,
           envelope.groupId != installed {
            rejectPeerEnvelope(envelope, errorClass: "group_mismatch",
                               detail: "группа не совпадает с установленным ключом")
            NXCallLog.error("call key: envelope group differs from installed key group")
            return true
        }
        let groupKnown = !(chatID?.isEmpty ?? true)
        receivedPeerEnvelopeCount += 1
        recordHandshake(.peerEnvelopeReceived, epoch: envelope.epoch,
                        detail: groupKnown ? nil : "группа ещё неизвестна")
        switch phase {
        case .connecting, .active:
            processCallKeyEnvelope(bytes, envelope: envelope)
        case .failed, .ended:
            // Терминальный звонок больше не принимает ключи: late envelope не
            // должен попасть даже в раннюю очередь следующего звонка.
            rejectPeerEnvelope(envelope, errorClass: "terminal_call",
                               detail: "звонок уже завершён")
            NXCallLog.error("call key: envelope for terminal call ignored")
        case .idle, .outgoing, .incoming:
            // Звонок уже известен, но ключ/медиа ещё не подняты
            // (.incoming/.outgoing): придержим до старта сессии.
            recordHandshake(.earlyEnvelopeQueued, epoch: envelope.epoch,
                            detail: "фаза \(phase.rawValue)")
            enqueueEarlyCallKeyEnvelope(bytes, envelope: envelope, counted: true)
        }
        return true
    }

    /// Единая точка отказа NXEK собеседника: trace + журнал диагностики.
    /// Только класс причины и id (хешируются), без байтов конверта.
    private func rejectPeerEnvelope(_ envelope: NXCallKeyEnvelope,
                                    errorClass: String,
                                    detail: String) {
        recordHandshake(.peerEnvelopeRejected, epoch: envelope.epoch, detail: detail)
        NexusDiagnostics.record(.nxekPeerRejected, result: "rejected", fields: [
            .callID: envelope.callId,
            .groupID: envelope.groupId,
            .epoch: String(envelope.epoch),
            .errorClass: errorClass,
            .role: handshakeRole
        ])
    }

    /// Проверка NXEK-конверта для установленного ключа. Сам ключевой материал
    /// из конверта не принимается: провайдер возвращает локально выведенный
    /// ключ, а мы используем только его эпоху.
    private func processCallKeyEnvelope(_ bytes: Data, envelope: NXCallKeyEnvelope) {
        guard phase == .connecting || phase == .active else { return }
        guard let keyProvider else {
            // Легаси-замыкание handshake не умеет: звонок не станет E2EE и
            // упадёт по handshake-таймауту. Конверт всё равно не отдаём в чат.
            rejectPeerEnvelope(envelope, errorClass: "legacy_provider",
                               detail: "legacy key provider")
            NXCallLog.error("call key: envelope ignored (legacy key provider)")
            return
        }
        // Группа установленного ключа — источник истины. Ранний конверт с
        // chatID из VoIP-push/инвайта проверяется здесь, когда ключ уже выведен.
        if let installed = installedE2EEGroupID, !installed.isEmpty,
           envelope.groupId != installed {
            rejectPeerEnvelope(envelope, errorClass: "group_mismatch",
                               detail: "группа не совпадает с установленной")
            NXCallLog.error("call key: envelope group differs from installed key group")
            return
        }
        guard e2eeKeyConfigured else {
            recordHandshake(.earlyEnvelopeQueued, epoch: envelope.epoch,
                            detail: "ключ ещё не установлен")
            enqueueEarlyCallKeyEnvelope(bytes, envelope: envelope, counted: true)
            return
        }
        // Stale: конверт старой эпохи не может подтвердить новый ключ. Тихо
        // отклоняем — собеседник получит наш конверт текущей эпохи.
        guard envelope.epoch >= installedE2EEKeyEpoch else {
            rejectPeerEnvelope(envelope, errorClass: "stale_epoch",
                               detail: "stale epoch \(envelope.epoch) < \(installedE2EEKeyEpoch)")
            NXCallLog.error("call key: stale epoch \(envelope.epoch) < installed \(installedE2EEKeyEpoch); rejected")
            return
        }
        if envelope.epoch > installedE2EEKeyEpoch {
            // Собеседник уже на новой эпохе: синхронизируем MLS и ротируем
            // ключ; продолжать на старом нельзя.
            rejectPeerEnvelope(envelope, errorClass: "peer_epoch_ahead",
                               detail: "peer epoch \(envelope.epoch) > \(installedE2EEKeyEpoch), нужна ротация")
            NXCallLog.error("call key: peer epoch \(envelope.epoch) ahead of installed \(installedE2EEKeyEpoch); rotation required")
            beginEpochRotation(triggeredByPeerEpoch: envelope.epoch)
            return
        }
        do {
            let verified = try keyProvider.acceptCallKeyEnvelope(
                groupId: envelope.groupId,
                callId: envelope.callId,
                envelope: bytes)
            let verifiedEpoch = verified.epoch
            verified.zeroize()
            guard verifiedEpoch == installedE2EEKeyEpoch else {
                // Провайдер вывел ключ другой эпохи: конверт не подтверждает
                // установленный ключ. Пробуем ротацию, вслепую не продолжаем.
                rejectPeerEnvelope(envelope, errorClass: "verified_epoch_mismatch",
                                   detail: "verified \(verifiedEpoch) != installed \(installedE2EEKeyEpoch)")
                NXCallLog.error("call key: verified epoch \(verifiedEpoch) != installed \(installedE2EEKeyEpoch)")
                beginEpochRotation(triggeredByPeerEpoch: verifiedEpoch)
                return
            }
            if confirmedPeerE2EEKeyEpoch == verifiedEpoch {
                recordDuplicatePeerEnvelope(envelope, epoch: verifiedEpoch)
                return
            }
            confirmedPeerE2EEKeyEpoch = verifiedEpoch
            peerVerifiedCount += 1
            handshakeRejectionCount = 0
            recordHandshake(.peerEnvelopeVerified, epoch: verifiedEpoch)
            recordPeerVerifiedEvent(envelope, epoch: verifiedEpoch, result: "ok")
            NXCallLog.info("call key: peer envelope verified epoch \(verifiedEpoch)")
            reevaluateE2EEGate()
        } catch {
            handleCallKeyAcceptError(error)
        }
    }

    /// Событие NXEK_PEER_VERIFIED для журнала: id/группа/эпоха (id хешируются),
    /// без байтов конверта и ключа.
    private func recordPeerVerifiedEvent(_ envelope: NXCallKeyEnvelope,
                                         epoch: UInt64,
                                         result: String) {
        NexusDiagnostics.record(.nxekPeerVerified, result: result, fields: [
            .callID: envelope.callId,
            .chatID: envelope.groupId,
            .groupID: envelope.groupId,
            .epoch: String(epoch),
            .role: handshakeRole
        ])
    }

    /// At-least-once доставка MLS: повторный конверт той же эпохи идемпотентен —
    /// засчитывается как verified (result=duplicate), но не увеличивает
    /// peerVerifiedCount и не открывает гейт повторно.
    private func recordDuplicatePeerEnvelope(_ envelope: NXCallKeyEnvelope,
                                             epoch: UInt64) {
        recordPeerVerifiedEvent(envelope, epoch: epoch, result: "duplicate")
        recordHandshake(.peerEnvelopeVerified, epoch: epoch, detail: "duplicate")
    }

    /// Ошибки проверки конверта: часть повторяема (sync + bounded resend),
    /// часть терминальна. Ни один путь не включает plaintext-фолбэк.
    private func handleCallKeyAcceptError(_ error: Error) {
        guard phase == .connecting || phase == .active else { return }
        let currentCallID = session?.callID ?? ""
        let currentChatID = (session?.chatID?.isEmpty == false) ? session?.chatID : installedE2EEGroupID
        guard let keyError = error as? NXCallKeyError else {
            recordHandshake(.peerEnvelopeRejected, epoch: installedE2EEKeyEpoch,
                            detail: "проверка: \(error.localizedDescription)")
            NexusDiagnostics.record(.nxekPeerRejected, result: "rejected", fields: [
                .callID: currentCallID,
                .chatID: currentChatID ?? "",
                .epoch: String(installedE2EEKeyEpoch),
                .errorClass: "accept_error",
                .reason: error.localizedDescription,
                .role: handshakeRole
            ])
            noteHandshakeRejection("не удалось проверить конверт: \(error.localizedDescription)")
            return
        }
        recordHandshake(.peerEnvelopeRejected, epoch: installedE2EEKeyEpoch,
                        detail: "\(keyError)")
        NexusDiagnostics.record(.nxekPeerRejected, result: "rejected", fields: [
            .callID: currentCallID,
            .chatID: currentChatID ?? "",
            .epoch: String(installedE2EEKeyEpoch),
            .errorClass: Self.keyErrorClass(keyError),
            .reason: keyError.localizedDescription,
            .role: handshakeRole
        ])
        switch keyError {
        case .epochMismatch(_, let current):
            // Устройство уже на другой эпохе: это ротация, а не повтор.
            beginEpochRotation(triggeredByPeerEpoch: current)
        case .envelopeMismatch:
            noteHandshakeRejection("конверт собеседника не совпал с этим звонком/группой/эпохой")
        case .confirmationFailed:
            noteHandshakeRejection("подтверждение ключа собеседника не совпало")
        case .envelopeMalformed:
            noteHandshakeRejection("повреждённый конверт ключа")
        case .alreadyUsed, .keyReused:
            e2eeFailure("E2EE handshake: \(keyError.localizedDescription)")
        default:
            e2eeFailure("E2EE handshake: \(keyError.localizedDescription)")
        }
    }

    /// Короткий класс ошибки проверки NXEK для журнала (без текста ошибки).
    private static func keyErrorClass(_ error: NXCallKeyError) -> String {
        switch error {
        case .groupUnavailable: return "group_unavailable"
        case .noConfirmedPeer: return "no_confirmed_peer"
        case .inactiveMember: return "inactive_member"
        case .invalidIdentifier: return "invalid_identifier"
        case .epochMismatch: return "epoch_mismatch"
        case .alreadyUsed: return "already_used"
        case .envelopeMalformed: return "envelope_malformed"
        case .envelopeMismatch: return "envelope_mismatch"
        case .confirmationFailed: return "confirmation_failed"
        case .keyReused: return "key_reused"
        case .core: return "core"
        }
    }

    /// Повторяемое отклонение handshake: MLS-синхронизация + повтор конверта,
    /// но не больше трёх раз, иначе терминальный провал. Ключ и байты не
    /// логируются, только класс причины.
    private func noteHandshakeRejection(_ detail: String) {
        handshakeRejectionCount += 1
        NXCallLog.error("call key: \(detail) (attempt \(handshakeRejectionCount)/3)")
        if handshakeRejectionCount >= 3 {
            e2eeFailure("E2EE handshake: \(detail). Повторные попытки не подтвердили ключ.")
            return
        }
        // Свой конверт мог не дойти: повтор отправки для той же эпохи безопасен
        // и ограничен счётчиком (idempotency проверяется на стороне MLS).
        if let current = session, let callID = current.callID, !callID.isEmpty {
            let chatID = (current.chatID?.isEmpty == false) ? current.chatID : installedE2EEGroupID
            if let chatID, !chatID.isEmpty {
                sendCallKeyEnvelope(chatID: chatID, callID: callID,
                                    expectedEpoch: installedE2EEKeyEpoch, force: true)
            }
        }
    }

    /// Хук MLSChat: MLS-эпоха группы реально сменилась (commit/welcome/join).
    /// Пока звонок соединяется или идёт, ключ обязан ротироваться: продолжать
    /// медиа на старом ключе нельзя (docs/calls/E2EE.md §5.5).
    func handleMLSEpochChanged(chatId: String, epoch: UInt64) {
        guard phase == .connecting || phase == .active,
              let current = session, current.chatID == chatId,
              keyProvider != nil, e2eeKeyConfigured else { return }
        if epoch == installedE2EEKeyEpoch {
            // Эпоха та же: hook мог прийти после re-join; повтор конверта
            // безопасен, но ключ не меняется.
            if confirmedPeerE2EEKeyEpoch != installedE2EEKeyEpoch,
               let callID = current.callID, !callID.isEmpty {
                sendCallKeyEnvelope(chatID: chatId, callID: callID,
                                    expectedEpoch: installedE2EEKeyEpoch, force: true)
            }
            return
        }
        guard epoch > installedE2EEKeyEpoch else { return }
        NXCallLog.info("call e2ee: MLS epoch changed \(installedE2EEKeyEpoch) -> \(epoch); rotating")
        beginEpochRotation(triggeredByPeerEpoch: epoch)
    }

    /// Запускает (или схлопывает в одну) ротацию ключа на новую MLS-эпоху.
    private func beginEpochRotation(triggeredByPeerEpoch: UInt64) {
        guard phase == .connecting || phase == .active,
              keyProvider != nil,
              let current = session,
              let callID = current.callID, !callID.isEmpty,
              let chatID = current.chatID, !chatID.isEmpty else { return }
        if rotationTask != nil {
            // Пока идёт ротация, запоминаем последнюю запрошенную эпоху:
            // после завершения текущей проверим, не отстали ли снова.
            rotationPendingEpoch = max(rotationPendingEpoch ?? 0, triggeredByPeerEpoch)
            return
        }
        recordHandshake(.rotationStarted, epoch: triggeredByPeerEpoch,
                        detail: "установлена \(installedE2EEKeyEpoch)")
        NexusDiagnostics.record(.e2eeRotationStarted, result: "started", fields: [
            .callID: session?.callID ?? "",
            .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
            .epoch: String(triggeredByPeerEpoch),
            .stage: "установлена \(installedE2EEKeyEpoch)",
            .role: handshakeRole
        ])
        rotationTask = Task { [weak self] in
            guard let self else { return }
            await self.performEpochRotation(chatID: chatID, callID: callID)
            guard !Task.isCancelled else { return }
            self.rotationTask = nil
            if let pending = self.rotationPendingEpoch {
                self.rotationPendingEpoch = nil
                if pending > self.installedE2EEKeyEpoch,
                   self.phase == .connecting || self.phase == .active {
                    self.beginEpochRotation(triggeredByPeerEpoch: pending)
                }
            }
        }
    }

    /// Ротация: вывести ключ новой эпохи, отправить конверт, установить ключ в
    /// живой медиа-SDK, сбросить подтверждение и ждать peer + SDK. Любая ошибка
    /// (включая отсутствие поддержки ротации в SDK) — терминальный fail-closed:
    /// старый ключ не остаётся в работе.
    private func performEpochRotation(chatID: String, callID: String) async {
        guard let keyProvider else { return }
        let retries = 3
        let retryDelay = min(1.0, max(0.05, e2eeConfirmationTimeout / 8))
        var material: NXCallKeyMaterial?
        var lastError: Error?
        for attempt in 0..<retries {
            if Task.isCancelled { return }
            do {
                let exported = try keyProvider.exportCallKeyMaterial(
                    groupId: chatID, callId: callID, expectedEpoch: nil)
                if exported.epoch != installedE2EEKeyEpoch {
                    material = exported
                    break
                }
                // MLS-коммит ещё не применён локально: подождём и повторим.
                exported.zeroize()
            } catch {
                lastError = error
            }
            if attempt < retries - 1 {
                try? await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
            }
        }
        guard let material else {
            if let lastError {
                recordHandshake(.rotationFailed, epoch: installedE2EEKeyEpoch,
                                detail: lastError.localizedDescription)
        NexusDiagnostics.record(.e2eeRotationFailed, result: "key_unavailable", fields: [
            .callID: session?.callID ?? "",
            .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
            .epoch: String(installedE2EEKeyEpoch),
                    .errorClass: "key_unavailable",
                    .reason: lastError.localizedDescription,
                    .role: handshakeRole
                ], level: .error)
                e2eeFailure("E2EE rotation: ключ новой эпохи недоступен: \(lastError.localizedDescription)")
                return
            }
            // Локальный MLS-коммит ещё не применён: эпоха на устройстве пока
            // старая. Не рвём звонок сразу — ждём синхронизации MLS (хук
            // эпохи придёт после process/join) в пределах общего таймаута.
            NXCallLog.error("call e2ee: MLS epoch has not advanced locally yet; waiting for sync")
            // Это отдельный класс отказа: собеседник ушёл на новую эпоху, а
            // локальный MLS ещё не применил commit. Именно он чаще всего
            // выглядит как «handshake timeout», поэтому фиксируем его явно.
            recordHandshake(.rotationWaitingLocalMLS, epoch: installedE2EEKeyEpoch,
                            detail: "локальная эпоха ещё не сменилась")
            if phase == .connecting {
                handshakeTimeoutTask?.cancel()
                handshakeTimeoutTask = nil
                armE2EEHandshakeTimeout()
            } else {
                if rotationTimeoutTask == nil { armE2EERotationTimeout() }
            }
            return
        }
        guard phase == .connecting || phase == .active,
              session?.callID == callID, session?.chatID == chatID else {
            material.zeroize()
            return
        }
        let newEpoch = material.epoch
        var newKey = material.copyRawKeyAndZeroize()
        // Новый ключ становится установленным только вместе с конвертом и SDK.
        installedE2EEKeyEpoch = newEpoch
        confirmedPeerE2EEKeyEpoch = nil
        sdkE2EEConfirmed = false
        lastE2EEStateDetail = "rotation-pending"
        // Пока SDK получает новый ключ, старые кадры в полёте дают
        // decryption_failed: это ожидаемое окно, а не сломанное шифрование.
        e2eeRotationGrace = true
        sentCallKeyEnvelopeEpochs.removeAll()
        envelopeSendTimes.removeAll()
        updateSession { $0.isE2EE = false }
        // 1) Конверт новой эпохи: собеседник должен подтвердить именно её.
        sendCallKeyEnvelope(chatID: chatID, callID: callID, expectedEpoch: newEpoch)
        if phase == .failed || phase == .ended || phase == .idle {
            newKey.resetBytes(in: 0..<newKey.count)
            return
        }
        // 2) Живой медиа-SDK получает новый ключ; старый не остаётся.
        if let media {
            if session?.media.isConnected == true {
                do {
                    try await media.updateE2EEKey(newKey)
                    newKey.resetBytes(in: 0..<newKey.count)
                    if media.isE2EEActive { sdkE2EEConfirmed = true }
                    recordHandshake(.rotationApplied, epoch: newEpoch)
        NexusDiagnostics.record(.e2eeRotationApplied, result: "ok", fields: [
            .callID: session?.callID ?? "",
            .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
            .epoch: String(newEpoch),
                        .role: handshakeRole
                    ])
                } catch {
                    newKey.resetBytes(in: 0..<newKey.count)
                    e2eeRotationGrace = false
                    recordHandshake(.rotationFailed, epoch: newEpoch,
                                    detail: error.localizedDescription)
        NexusDiagnostics.record(.e2eeRotationFailed, result: "sdk_rejected", fields: [
            .callID: session?.callID ?? "",
            .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
            .epoch: String(newEpoch),
                        .errorClass: "sdk_rejected",
                        .reason: error.localizedDescription,
                        .role: handshakeRole
                    ], level: .error)
                    e2eeFailure("E2EE rotation: SDK не принял новый ключ: \(error.localizedDescription)")
                    return
                }
            } else {
                // Медиа ещё подключается: доустановим ключ сразу после connect.
                wipePendingMediaE2EEKey()
                pendingMediaE2EEKey = newKey
            }
        } else {
            // Медиа ещё не создано: при connect ключ выведется заново.
            newKey.resetBytes(in: 0..<newKey.count)
        }
        reevaluateE2EEGate()
        guard session?.isE2EE != true else { return }
        // 3) Подтверждение ротации ограничено по времени: висеть на
        // неподтверждённом ключе нельзя.
        if phase == .connecting {
            handshakeTimeoutTask?.cancel()
            handshakeTimeoutTask = nil
            armE2EEHandshakeTimeout()
        } else {
            if rotationTimeoutTask == nil { armE2EERotationTimeout() }
        }
    }

    /// Ограниченное ожидание подтверждения ротации (peer-конверт новой эпохи
    /// + E2EEState.ok). Не подтвердили — терминальный провал.
    private func armE2EERotationTimeout() {
        guard session?.isE2EE != true else { return }
        rotationTimeoutTask?.cancel()
        let timeout = max(0.2, e2eeConfirmationTimeout)
        rotationTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard let self, !Task.isCancelled,
                  self.phase == .connecting || self.phase == .active,
                  self.session?.isE2EE != true else { return }
            self.rotationTimeoutTask = nil
            let snapshot = self.e2eeGateSnapshot()
            self.recordHandshake(.rotationTimedOut,
                                 epoch: snapshot.installedEpoch,
                                 detail: snapshot.diagnosticSummary)
            NexusDiagnostics.record(.e2eeRotationTimedOut, result: "timeout", fields: [
                .callID: self.session?.callID ?? "",
                .chatID: self.session?.chatID ?? "",
                .epoch: String(snapshot.installedEpoch),
                .missing: snapshot.nextMissingStage,
                .reason: snapshot.missingText,
                .role: snapshot.role
            ], level: .error)
            self.e2eeFailure("E2EE rotation failed: за \(Int(timeout.rounded())) с не подтверждено: "
                + "\(snapshot.missingText). Диагностика: \(snapshot.diagnosticSummary). "
                + "Продолжение на старом ключе запрещено.")
        }
    }

    /// Новый ключ, полученный при ротации во время connect, устанавливается в
    /// SDK сразу после подключения: connect мог уйти со старой эпохой.
    private func applyPendingE2EEKeyUpdate(_ client: any NXCallMediaClient) async {
        guard var key = pendingMediaE2EEKey else { return }
        pendingMediaE2EEKey = nil
        e2eeRotationGrace = true
        do {
            try await client.updateE2EEKey(key)
            key.resetBytes(in: 0..<key.count)
            if client.isE2EEActive { sdkE2EEConfirmed = true }
            recordHandshake(.rotationApplied, epoch: installedE2EEKeyEpoch,
                            detail: "после connect")
            NexusDiagnostics.record(.e2eeRotationApplied, result: "ok", fields: [
                .callID: session?.callID ?? "",
                .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
                .epoch: String(installedE2EEKeyEpoch),
                .stage: "после connect",
                .role: handshakeRole
            ])
            reevaluateE2EEGate()
        } catch {
            key.resetBytes(in: 0..<key.count)
            guard media === client else { return }
            e2eeRotationGrace = false
            recordHandshake(.rotationFailed, epoch: installedE2EEKeyEpoch,
                            detail: error.localizedDescription)
            NexusDiagnostics.record(.e2eeRotationFailed, result: "sdk_rejected", fields: [
                .callID: session?.callID ?? "",
                .chatID: (session?.chatID ?? installedE2EEGroupID) ?? "",
                .epoch: String(installedE2EEKeyEpoch),
                .errorClass: "sdk_rejected_after_connect",
                .reason: error.localizedDescription,
                .role: handshakeRole
            ], level: .error)
            e2eeFailure("E2EE rotation: SDK не принял новый ключ после connect: \(error.localizedDescription)")
        }
    }

    /// Строит NXEK-конверт для эпохи и отдаёт его MLS-транспорту через
    /// callKeySender. Первый раз — ровно один на эпоху; `force` — ограниченное
    /// восстановление (после отклонённого конверта, reconnect/foreground), но
    /// не больше 4 отправок на эпоху и не чаще раза в 2 секунды. Ошибка сборки
    /// или отправки — терминальный fail-closed: без конверта peer не подтвердит
    /// ключ.
    private func sendCallKeyEnvelope(chatID: String, callID: String,
                                     expectedEpoch: UInt64, force: Bool = false) {
        guard let keyProvider else {
            // Легаси-замыкание: handshake невозможен по построению. Это не
            // ошибка отправки, но и не «E2EE»: гейт останется закрыт.
            recordHandshake(.envelopeSendFailed, epoch: expectedEpoch,
                            detail: "провайдер ключа отсутствует")
            NexusDiagnostics.record(.nxekSendFailed, result: "failed", fields: [
                .callID: callID,
                .chatID: chatID,
                .epoch: String(expectedEpoch),
                .errorClass: "key_provider_missing",
                .role: handshakeRole
            ], level: .error)
            return
        }
        // Первый конверт эпохи уходит ровно один раз: дедуп по эпохе.
        if !force, sentCallKeyEnvelopeEpochs.contains(expectedEpoch) { return }
        guard canSendCallKeyEnvelope(epoch: expectedEpoch, force: force) else {
            if force {
                NXCallLog.error("call key: recovery resend suppressed for epoch \(expectedEpoch)")
                let attempts = (envelopeSendTimes[expectedEpoch] ?? []).count
                NexusDiagnostics.record(.nxekResendSuppressed, result: "suppressed", fields: [
                    .callID: callID,
                    .chatID: chatID,
                    .epoch: String(expectedEpoch),
                    .attempt: String(attempts),
                    .role: handshakeRole
                ])
            }
            return
        }
        let bytes: Data
        do {
            bytes = try keyProvider.callKeyEnvelope(groupId: chatID,
                                                    callId: callID,
                                                    expectedEpoch: expectedEpoch)
        } catch {
            recordHandshake(.envelopeSendFailed, epoch: expectedEpoch,
                            detail: "сборка: \(error.localizedDescription)")
            NexusDiagnostics.record(.nxekSendFailed, result: "failed", fields: [
                .callID: callID,
                .chatID: chatID,
                .epoch: String(expectedEpoch),
                .errorClass: "envelope_build",
                .reason: error.localizedDescription,
                .role: handshakeRole
            ], level: .error)
            e2eeFailure("E2EE handshake: не удалось собрать конверт ключа: \(error.localizedDescription)")
            return
        }
        guard !bytes.isEmpty else {
            recordHandshake(.envelopeSendFailed, epoch: expectedEpoch,
                            detail: "пустой конверт")
            NexusDiagnostics.record(.nxekSendFailed, result: "failed", fields: [
                .callID: callID,
                .chatID: chatID,
                .epoch: String(expectedEpoch),
                .errorClass: "empty_envelope",
                .role: handshakeRole
            ], level: .error)
            e2eeFailure("E2EE handshake: криптоядро вернуло пустой конверт ключа.")
            return
        }
        let attemptNumber = (envelopeSendTimes[expectedEpoch] ?? []).count + 1
        recordHandshake(.envelopeGenerated, epoch: expectedEpoch,
                        detail: force ? "recovery" : "initial")
        sentCallKeyEnvelopeEpochs.insert(expectedEpoch)
        sentCallKeyEnvelopeCount += 1
        envelopeSendTimes[expectedEpoch, default: []].append(Date())
        guard let sender = callKeySender else {
            // Отправлять нечем: peer не получит подтверждение, гейт не
            // откроется, звонок упадёт по handshake-таймауту (fail closed).
            // «Сервер принял» при этом остаётся 0, и таймаут явно назовёт
            // причину «callKeySender не вызван».
            var discarded = bytes
            discarded.resetBytes(in: 0..<discarded.count)
            recordHandshake(.envelopeSendFailed, epoch: expectedEpoch,
                            detail: "callKeySender не настроен")
            NexusDiagnostics.record(.nxekSendFailed, result: "failed", fields: [
                .callID: callID,
                .chatID: chatID,
                .epoch: String(expectedEpoch),
                .errorClass: "sender_not_configured",
                .attempt: String(attemptNumber),
                .role: handshakeRole
            ], level: .error)
            NXCallLog.error("call key: callKeySender is not configured; handshake cannot complete")
            return
        }
        senderInvokedCount += 1
        recordHandshake(.envelopeSendStarted, epoch: expectedEpoch,
                        detail: force ? "recovery" : "initial")
        let sendRole = handshakeRole
        NexusDiagnostics.record(.nxekSendStarted, result: "ok", fields: [
            .callID: callID,
            .chatID: chatID,
            .epoch: String(expectedEpoch),
            .attempt: String(attemptNumber),
            .direction: "out",
            .role: sendRole
        ])
        Task { [weak self] in
            // Байты конверта живут только на время отправки и затираются после.
            var envelopeBytes = bytes
            defer {
                if !envelopeBytes.isEmpty {
                    envelopeBytes.resetBytes(in: 0..<envelopeBytes.count)
                }
            }
            do {
                try await sender(envelopeBytes, chatID)
                // Сервер принял отправку — фиксируем независимо от того,
                // успел ли звонок остаться живым: иначе диагностика теряла бы
                // факт доставки при гонке с завершением.
                NexusDiagnostics.record(.nxekServerAccepted, result: "ok", fields: [
                    .callID: callID,
                    .chatID: chatID,
                    .epoch: String(expectedEpoch),
                    .attempt: String(attemptNumber),
                    .direction: "out",
                    .role: sendRole
                ])
                guard let self, self.session?.callID == callID,
                      self.phase == .connecting || self.phase == .active else { return }
                self.envelopeServerAcceptedCount += 1
                self.recordHandshake(.envelopeSendAccepted, epoch: expectedEpoch)
                // Пока peer-подтверждения нет, ограниченно повторяем отправку:
                // один потерянный/неприменённый конверт не должен ждать
                // таймаута молча (<=4 попыток на эпоху, интервал 2 с).
                self.scheduleHandshakeRetry(expectedEpoch: expectedEpoch)
            } catch {
                NexusDiagnostics.record(.nxekSendFailed, result: "failed", fields: [
                    .callID: callID,
                    .chatID: chatID,
                    .epoch: String(expectedEpoch),
                    .attempt: String(attemptNumber),
                    .errorClass: "sender",
                    .reason: error.localizedDescription,
                    .direction: "out",
                    .role: sendRole
                ], level: .error)
                guard let self,
                      self.phase == .connecting || self.phase == .active,
                      self.session?.callID == callID else { return }
                self.recordHandshake(.envelopeSendFailed, epoch: expectedEpoch,
                                     detail: "sender: \(error.localizedDescription)")
                self.e2eeFailure("E2EE handshake: конверт ключа не отправлен: \(error.localizedDescription)")
            }
        }
    }

    /// Ограниченный повтор NXEK текущей эпохи, пока гейт не подтверждён.
    ///
    /// Раньше первый конверт уходил один раз, а восстановление случалось
    /// только по внешнему поводу (отклонение/смена эпохи/reconnect). Если
    /// единственный конверт терялся или не применялся у собеседника, звонок
    /// молча висел до handshake-таймаута с «sent=1, received=0». Теперь, пока
    /// peer не подтвердил эпоху, отправка повторяется не чаще раза в
    /// `envelopeResendInterval` и не больше `maxEnvelopeSendsPerEpoch` раз
    /// (идемпотентность обеспечивает MLS/сервер; байты не логируются).
    private func scheduleHandshakeRetry(expectedEpoch: UInt64) {
        handshakeRetryTask?.cancel()
        handshakeRetryTask = nil
        guard callKeySender != nil, keyProvider != nil, e2eeKeyConfigured,
              phase == .connecting || phase == .active,
              installedE2EEKeyEpoch == expectedEpoch,
              confirmedPeerE2EEKeyEpoch != installedE2EEKeyEpoch,
              session?.isE2EE != true else { return }
        let interval = max(0.05, envelopeResendInterval)
        handshakeRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.handshakeRetryTask = nil
            self.retryHandshakeIfNeeded(expectedEpoch: expectedEpoch)
        }
    }

    /// Один шаг ограниченного повтора: та же эпоха, тот же конверт, не чаще
    /// интервала и не больше лимита попыток. Отправка идёт через тот же
    /// `sendCallKeyEnvelope(force: true)`, поэтому дедуп/идемпотентность и
    /// zeroize байтов не дублируются.
    private func retryHandshakeIfNeeded(expectedEpoch: UInt64) {
        guard callKeySender != nil, keyProvider != nil, e2eeKeyConfigured,
              phase == .connecting || phase == .active,
              installedE2EEKeyEpoch == expectedEpoch,
              confirmedPeerE2EEKeyEpoch != installedE2EEKeyEpoch,
              session?.isE2EE != true,
              let callID = session?.callID, !callID.isEmpty else { return }
        let chatID = (session?.chatID?.isEmpty == false) ? session?.chatID : installedE2EEGroupID
        guard let chatID, !chatID.isEmpty else { return }
        let times = envelopeSendTimes[expectedEpoch] ?? []
        guard times.count < maxEnvelopeSendsPerEpoch else { return }
        let interval = max(0.05, envelopeResendInterval)
        if let last = times.last, Date().timeIntervalSince(last) < interval {
            // Таймер мог сработать чуть раньше интервала: пробуем ещё раз
            // после его окончания.
            scheduleHandshakeRetry(expectedEpoch: expectedEpoch)
            return
        }
        sendCallKeyEnvelope(chatID: chatID, callID: callID,
                            expectedEpoch: expectedEpoch, force: true)
        if (envelopeSendTimes[expectedEpoch] ?? []).count == times.count {
            // Отправка подавлена (лимит/интервал/состояние) — не теряем окно.
            scheduleHandshakeRetry(expectedEpoch: expectedEpoch)
        }
    }

    /// Повторная отправка конверта текущей эпохи (bounded, idempotent) и
    /// переоценка гейта. Нужна после reconnect/возврата из фона: WS-событие
    /// могло потеряться, а «неподтверждённое E2EE» нельзя запомнить как
    /// активное. Здесь повтор — всегда recovery: без него дедуп «раз на эпоху»
    /// не дал бы повторной отправке случиться, и гейт не открылся бы никогда
    /// (видимый симптом — E2EE handshake timeout). Частоту ограничивает
    /// canSendCallKeyEnvelope (<=4 на эпоху, не чаще раза в 2 секунды).
    private func ensureE2EEHandshake() {
        guard e2eeKeyConfigured, phase == .connecting || phase == .active,
              let current = session,
              let callID = current.callID, !callID.isEmpty else { return }
        let chatID = (current.chatID?.isEmpty == false) ? current.chatID : installedE2EEGroupID
        guard let chatID, !chatID.isEmpty else { return }
        if keyProvider != nil,
           confirmedPeerE2EEKeyEpoch != installedE2EEKeyEpoch {
            sendCallKeyEnvelope(chatID: chatID, callID: callID,
                                expectedEpoch: installedE2EEKeyEpoch,
                                force: true)
        }
        reevaluateE2EEGate()
    }

    // MARK: - Ранние NXEK-конверты

    private func earlyCallKeyEnvelopeKey(callID: String, groupID: String) -> String {
        callID + "|" + groupID
    }

    /// Конверт пришёл раньше, чем сервис узнал сессию/поднял ключ. Очередь
    /// ограничена общим числом (16), на звонок (4) и TTL (15 c); при
    /// вытеснении байты envelope затираются.
    private func enqueueEarlyCallKeyEnvelope(_ bytes: Data,
                                             envelope: NXCallKeyEnvelope,
                                             counted: Bool) {
        pruneEarlyCallKeyEnvelopes()
        let key = earlyCallKeyEnvelopeKey(callID: envelope.callId,
                                          groupID: envelope.groupId)
        var queue = earlyCallKeyEnvelopes[key] ?? []
        // At-least-once: точный дубль не плодит копию (байты сравниваются).
        if let last = queue.last, last.envelope == envelope, last.bytes == bytes { return }
        if queue.count >= 4 {
            var dropped = queue.removeFirst()
            earlyCallKeyEnvelopeCount = max(0, earlyCallKeyEnvelopeCount - 1)
            if !dropped.bytes.isEmpty {
                dropped.bytes.resetBytes(in: 0..<dropped.bytes.count)
            }
        }
        queue.append(NXCallEarlyKeyEnvelope(bytes: bytes,
                                            envelope: envelope,
                                            receivedAt: Date(),
                                            counted: counted))
        earlyCallKeyEnvelopes[key] = queue
        earlyCallKeyEnvelopeCount += 1
        evictOldestEarlyCallKeyEnvelopeIfNeeded()
    }

    /// Удаляет истёкшие конверты и затирает их байты.
    private func pruneEarlyCallKeyEnvelopes(now: Date = Date()) {
        for key in Array(earlyCallKeyEnvelopes.keys) {
            guard let queue = earlyCallKeyEnvelopes[key] else { continue }
            earlyCallKeyEnvelopes.removeValue(forKey: key)
            var kept: [NXCallEarlyKeyEnvelope] = []
            for var item in queue {
                if item.isExpired(now: now, ttl: earlyCallKeyEnvelopeTTL) {
                    earlyCallKeyEnvelopeCount = max(0, earlyCallKeyEnvelopeCount - 1)
                    // Ранний конверт этого звонка, не доживший до старта медиа:
                    // без счётчика такой провал неотличим от «собеседник не
                    // отправил конверт» (early queue TTL vs handshake timeout).
                    if item.envelope.callId == session?.callID {
                        expiredEarlyEnvelopeCount += 1
                    }
                    NexusDiagnostics.record(.nxekEarlyExpired, result: "expired", fields: [
                        .callID: item.envelope.callId,
                        .groupID: item.envelope.groupId,
                        .epoch: String(item.envelope.epoch),
                        .errorClass: "early_queue_ttl",
                        .role: handshakeRole
                    ])
                    if !item.bytes.isEmpty {
                        item.bytes.resetBytes(in: 0..<item.bytes.count)
                    }
                } else {
                    kept.append(item)
                }
            }
            if !kept.isEmpty { earlyCallKeyEnvelopes[key] = kept }
        }
    }

    /// Общий предел очереди: вытесняем самый старый конверт, затирая байты.
    private func evictOldestEarlyCallKeyEnvelopeIfNeeded() {
        while earlyCallKeyEnvelopeCount > maxEarlyCallKeyEnvelopes {
            var oldestKey: String?
            var oldestDate = Date.distantFuture
            for (key, queue) in earlyCallKeyEnvelopes {
                guard let first = queue.first else { continue }
                if first.receivedAt < oldestDate {
                    oldestDate = first.receivedAt
                    oldestKey = key
                }
            }
            guard let victim = oldestKey,
                  var queue = earlyCallKeyEnvelopes[victim],
                  !queue.isEmpty else { break }
            var dropped = queue.removeFirst()
            earlyCallKeyEnvelopeCount = max(0, earlyCallKeyEnvelopeCount - 1)
            if queue.isEmpty {
                earlyCallKeyEnvelopes.removeValue(forKey: victim)
            } else {
                earlyCallKeyEnvelopes[victim] = queue
            }
            if !dropped.bytes.isEmpty {
                dropped.bytes.resetBytes(in: 0..<dropped.bytes.count)
            }
        }
    }

    /// Старт сессии/медиа: конверты, пришедшие заранее, теперь можно проверить.
    /// Забираем очередь этого callID целиком (даже если groupId в REST-ответе
    /// успел разойтись с envelope — эпоха важнее строки группы), обрабатываем
    /// по одному; терминальный провал прерывает дренаж.
    private func drainEarlyCallKeyEnvelopes(callID: String, groupID: String) {
        pruneEarlyCallKeyEnvelopes()
        let prefix = callID + "|"
        var queue: [NXCallEarlyKeyEnvelope] = []
        for (key, items) in Array(earlyCallKeyEnvelopes) where key.hasPrefix(prefix) {
            earlyCallKeyEnvelopes.removeValue(forKey: key)
            earlyCallKeyEnvelopeCount = max(0, earlyCallKeyEnvelopeCount - items.count)
            queue.append(contentsOf: items)
        }
        guard !queue.isEmpty else { return }
        _ = groupID // параметр оставлен для читаемости вызова и логов
        queue.sort { $0.receivedAt < $1.receivedAt }
        recordHandshake(.earlyEnvelopeDrained, epoch: installedE2EEKeyEpoch,
                        detail: "\(queue.count)")
        NexusDiagnostics.record(.nxekEarlyDrained, result: "ok", fields: [
            .callID: callID,
            .chatID: groupID,
            .groupID: groupID,
            .epoch: String(installedE2EEKeyEpoch),
            .count: String(queue.count),
            .role: handshakeRole
        ])
        for var item in queue {
            // Конверт, пришедший до call.invite (сессии ещё не было), не
            // проходил через счётчики handleCallKeyPayload. Учитываем его
            // здесь: иначе таймаут показывал бы «received=0» при реально
            // дошедшем и проверенном NXEK.
            if !item.counted, item.envelope.callId == callID {
                handlerCalledCount += 1
                receivedPeerEnvelopeCount += 1
                recordHandshake(.peerEnvelopeReceived, epoch: item.envelope.epoch,
                                detail: "drained")
            }
            processCallKeyEnvelope(item.bytes, envelope: item.envelope)
            if !item.bytes.isEmpty {
                item.bytes.resetBytes(in: 0..<item.bytes.count)
            }
            if phase == .failed || phase == .ended || phase == .idle { break }
        }
    }

    /// Стирает всю раннюю очередь (терминальный переход/сброс): конверты
    /// старого звонка не должны переехать в следующий.
    private func wipeEarlyCallKeyEnvelopes() {
        for key in Array(earlyCallKeyEnvelopes.keys) {
            guard var queue = earlyCallKeyEnvelopes[key] else { continue }
            earlyCallKeyEnvelopes.removeValue(forKey: key)
            for index in queue.indices {
                if !queue[index].bytes.isEmpty {
                    queue[index].bytes.resetBytes(in: 0..<queue[index].bytes.count)
                }
            }
            queue.removeAll()
        }
        earlyCallKeyEnvelopeCount = 0
    }

    private func wipePendingMediaE2EEKey() {
        guard pendingMediaE2EEKey != nil else { return }
        if var key = pendingMediaE2EEKey {
            pendingMediaE2EEKey = nil
            key.withUnsafeMutableBytes { raw in
                _ = raw.initializeMemory(as: UInt8.self, repeating: 0)
            }
        }
    }

    /// Терминальный переход: handshake/ротация не могут продолжаться, ранняя
    /// очередь и pending-ключ стираются. Вызывается после retire.
    private func clearE2EELifecycleForTerminal() {
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
        handshakeRetryTask?.cancel()
        handshakeRetryTask = nil
        rotationTask?.cancel()
        rotationTask = nil
        rotationTimeoutTask?.cancel()
        rotationTimeoutTask = nil
        rotationPendingEpoch = nil
        wipePendingMediaE2EEKey()
        wipeEarlyCallKeyEnvelopes()
        sentCallKeyEnvelopeEpochs.removeAll()
        envelopeSendTimes.removeAll()
        confirmedPeerE2EEKeyEpoch = nil
        sdkE2EEConfirmed = false
        handshakeRejectionCount = 0
        e2eeRotationGrace = false
        gateWasOpen = false
    }
}

#if canImport(Combine)
// Только Apple-сборка (модуль приложения): SwiftUI-наблюдение остаётся
// прежним. В Skip/Android Combine нет — UI подписывается на
// NXCallStateObserving через addStateListener.
extension NXCallService: ObservableObject {}
#endif
