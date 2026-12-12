//
//  AndroidLiveKitCallClient.swift
//  NexusAndroid
//
//  Медиа-транспорт звонка на Android для общего состояния звонка NXCallService.
//
//  ЧТО ЭТО И ЧЕМ НЕ ЯВЛЯЕТСЯ
//  -------------------------
//  Это аналог `NXLiveKitNativeClient` из ios/Nexus/Features/Calls/LiveKitClient.swift
//  (та же роль: «медиаканал одного звонка»), а не второй state machine. Своих
//  фаз звонка (outgoing/incoming/connecting/active/ended/failed), таймеров,
//  server/WS-логики здесь нет и быть не должно: единственный владелец фазы —
//  `NXCallService`. Класс только:
//    1. запускает настоящий Android-экран звонка (`AndroidLiveKit.launchCall` →
//       Kotlin `LiveKitBridge` → `LiveKitCallActivity` + LiveKit Room);
//    2. возвращает в `NXCallService` те же колбэки, что iOS-адаптер:
//       `onStateChange`, `onRemoteVideoChanged`, `onLocalVideoChanged`,
//       `onE2EEStateChange` (+ `onCallEnded` для терминального события);
//    3. пробрасывает управление: микрофон/камера/flip/динамик/disconnect.
//
//  Почему это отдельный файл, а не подкласс iOS-адаптера: `NXCallService`,
//  `NXLiveKitCallClient` и `NXCallMediaState` лежат в ios/Nexus/Features/Calls/**
//  и в Android-таргет не входят (см. Package.swift: NexusCore перечисляет только
//  ios/Nexus/Core, а NexusAndroid — Sources/NexusAndroid). Пока Calls-файлы не
//  добавлены в общий таргет, адаптер держит ровно ту же форму API, чтобы порт был
//  заменой типа, а не переписыванием. Карта соответствия:
//
//    NXLiveKitCallClient (iOS)   →  здесь
//    onStateChange(NXCallMediaState) → onStateChange(AndroidCallMediaState),
//                                      case-в-case (см. enum ниже)
//    onRemoteVideoChanged        →  onRemoteVideoChanged
//    onLocalVideoChanged         →  onLocalVideoChanged
//    onE2EEStateChange           →  onE2EEStateChange (true только после E2EEState.OK)
//    connect(url:token:videoEnabled:e2eeKey:) → тот же метод
//    disconnect/setMicrophone/setCamera/flipCamera/setSpeaker → те же методы
//    remoteVideoView/localVideoView → nil: видео рисует Activity (см. ниже)
//
//  Отличие, которое придётся учесть при подключении общего Calls-слоя на
//  Android: `NXLiveKitCallClient.connect` не передаёт `callID`, а Android-мосту
//  он нужен (привязка MLS-ключа и фильтр событий). Наименьшее изменение
//  контракта — фабрика вида `NXLiveKitClientFactory.make(callID:)` (или
//  добавление `callID` в `connect`); до этого клиент создаётся с `callID`.
//
//  Видео: SurfaceViewRenderer живёт в android-иерархии View, SwiftUI в Skip Fuse
//  не умеет его встраивать. Поэтому `remoteVideoView()/localVideoView()` тут
//  возвращают nil, а видео показывает сам `LiveKitCallActivity` на весь экран;
//  `hasRemoteVideo/hasLocalVideo` говорят UI, есть ли трек. Это не заглушка:
//  это и есть реальный путь отрисовки видео на Android.
//
//  E2EE: connect без 32-байтного ключа бросает ошибку и НЕ открывает экран
//  (fail closed). `isE2EEActive` выставляется только по событию `e2ee`
//  (Kotlin: E2EEState.OK), а не по факту передачи ключа.
//

import Foundation
import SwiftUI

/// Состояние медиаканала. Точное зеркало `NXCallMediaState`
/// (ios/Nexus/Features/Calls/CallModels.swift): те же имена case'ов, чтобы при
/// переносе Calls-слоя в общий таргет замена была механической.
enum AndroidCallMediaState: Equatable {
    /// Медиа ещё не начинали поднимать (адаптер создан, connect не звали).
    case pending
    /// Звонок невозможен по платформенной причине; строка — причина для UI.
    case unavailable(String)
    /// Комната/экран звонка поднимаются, медиа ещё не подтверждено.
    case connecting
    /// LiveKit Room подключён: можно активировать звонок в NXCallService.
    case connected
    /// Медиа не поднялось или потеряно; строка — реальная причина.
    case failed(String)

    var isConnected: Bool { self == .connected }
}

/// Ошибка медиаканала Android. Как `NXCallMediaError` на iOS: не маскируется
/// под «звонок идёт», а объясняет, почему медиа нет.
enum AndroidLiveKitCallError: LocalizedError, Equatable {
    case unavailable(String)
    case e2eeKeyMissing
    case launchFailed(String)
    case notConnected

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return reason
        case .e2eeKeyMissing:
            return "E2EE-ключ звонка недоступен: незашифрованный звонок запрещён."
        case .launchFailed(let reason): return reason
        case .notConnected: return "Медиаканал не подключён."
        }
    }
}

/// Медиаканал одного Android-звонка. Все методы и колбэки — на главном
/// акторе, как у NXCallService/NXLiveKitCallClient на iOS.
@MainActor
final class AndroidLiveKitCallClient {

    /// Идентификатор звонка нужен до connect: к нему привязан E2EE-ключ
    /// (MLS exporter), и по нему фильтруются события чужого звонка.
    let callID: String
    /// Имя собеседника для заголовка Android-экрана.
    var displayName: String = ""

    // Колбэки — 1:1 с NXLiveKitCallClient (см. карту в шапке файла).
    var onStateChange: ((AndroidCallMediaState) -> Void)?
    var onRemoteVideoChanged: (() -> Void)?
    var onLocalVideoChanged: (() -> Void)?
    var onE2EEStateChange: ((Bool) -> Void)?
    /// Терминальное событие Android-экрана: причина и текст из Kotlin
    /// (`user`, `remote`, `activity_closed`, `e2ee`, `connect`, `disconnected`…).
    /// При подключении к NXCallService это мапится в
    /// `finishEnded(status:reason:local:)` (normal hangup) или `mediaFailure`
    /// (провал connect/E2EE), а не в «вторую фазу звонка».
    var onCallEnded: ((String, String?) -> Void)?

    // Наблюдаемое состояние — только для UI/интеграции, не фаза звонка.
    private(set) var isE2EEActive = false
    private(set) var hasRemoteVideo = false
    private(set) var hasLocalVideo = false
    private(set) var remoteParticipantCount = 0
    private(set) var isMicrophoneEnabled = false
    private(set) var isCameraEnabled = false
    private(set) var isSpeakerEnabled = true
    private(set) var isFrontCamera = true
    private(set) var isVideoCall = false

    private var videoEnabled = false
    private var connectStarted = false
    private var didConnectOnce = false
    private var ended = false
    private var lastReportedState: AndroidCallMediaState = .pending
    private var lastReportedE2EE = false
    private var pumpTask: Task<Void, Never>?

    init(callID: String) {
        self.callID = callID
    }

    // Без deinit: pump-задача держит self слабо и на следующей итерации (≤200 мс)
    // выходит сама, если клиент уже освобождён.

    // MARK: - Жизненный цикл

    /// Поднимает настоящий Android-экран звонка. Бросает ошибку до открытия
    /// экрана, если нет SDK/LiveKit-классов, callID или E2EE-ключа: комната
    /// без E2EE не создаётся (fail closed), «тихого» DTLS-звонка нет.
    func connect(url: URL, token: String, videoEnabled: Bool, e2eeKey: Data?) async throws {
        guard !connectStarted else { return }
        guard !url.absoluteString.isEmpty, !token.isEmpty, !callID.isEmpty else {
            throw AndroidLiveKitCallError.launchFailed("Не переданы параметры LiveKit-звонка.")
        }
        guard AndroidLiveKit.isAvailable() else {
            throw AndroidLiveKitCallError.unavailable(
                "LiveKit Android SDK не подключён к этой сборке: медиаканал недоступен."
            )
        }
        guard let e2eeKey, e2eeKey.count == AndroidLiveKitE2EE.keyBytes else {
            throw AndroidLiveKitCallError.e2eeKeyMissing
        }
        connectStarted = true
        self.videoEnabled = videoEnabled
        isVideoCall = videoEnabled
        report(.connecting)
        let launched = AndroidLiveKit.launchCall(
            url: url.absoluteString,
            token: token,
            callID: callID,
            video: videoEnabled,
            microphone: true,
            camera: videoEnabled,
            displayName: displayName,
            e2eeKey: e2eeKey
        )
        guard launched else {
            // Kotlin уже положил в очередь error/ended с настоящей причиной;
            // вытаскиваем её, чтобы UI сказал правду, а не «не удалось».
            let reason = drainLaunchFailureReason()
            report(.failed(reason))
            throw AndroidLiveKitCallError.launchFailed(reason)
        }
        startEventPump()
    }

    /// Завершает звонок (кнопка/уход экрана → пользователь → endCall).
    /// Событие `ended` после этого не переотправляется: disconnect — это уже
    /// терминальное действие вызывающей стороны.
    func disconnect() async {
        pumpTask?.cancel()
        pumpTask = nil
        ended = true
        _ = AndroidLiveKit.endCall()
        hasRemoteVideo = false
        hasLocalVideo = false
    }

    /// Текущее состояние комнаты: idle | connecting | connected | reconnecting |
    /// disconnected. Диагностика; фаза звонка — у NXCallService.
    var roomState: String { AndroidLiveKit.roomState() }

    // MARK: - Управление медиа

    func setMicrophone(enabled: Bool) async throws {
        guard connectStarted, !ended, AndroidLiveKit.setMicrophoneEnabled(enabled) else {
            throw AndroidLiveKitCallError.notConnected
        }
    }

    func setCamera(enabled: Bool) async throws {
        guard connectStarted, !ended, AndroidLiveKit.setCameraEnabled(enabled) else {
            throw AndroidLiveKitCallError.notConnected
        }
    }

    func flipCamera() async throws {
        guard connectStarted, !ended, AndroidLiveKit.switchCamera() else {
            throw AndroidLiveKitCallError.notConnected
        }
    }

    func setSpeaker(enabled: Bool) async throws {
        guard connectStarted, !ended, AndroidLiveKit.setSpeakerEnabled(enabled) else {
            throw AndroidLiveKitCallError.notConnected
        }
    }

    /// Ротация E2EE-ключа живого звонка (сменилась MLS-эпоха). Пересоздавать
    /// экран/Room не нужно: Kotlin ставит новый ключ в тот же frame cryptor.
    /// Бросает ошибку, если ключ не принят — вызывающий call flow обязан
    /// завершить звонок, а не продолжать со старым ключом (fail closed).
    func rotateE2EEKey(_ key: Data) throws {
        guard connectStarted, !ended else { throw AndroidLiveKitCallError.notConnected }
        guard key.count == AndroidLiveKitE2EE.keyBytes else {
            throw AndroidLiveKitCallError.e2eeKeyMissing
        }
        guard AndroidLiveKit.setE2EEKey(key) else {
            throw AndroidLiveKitCallError.launchFailed(
                "LiveKit SDK не принял E2EE-ключ новой MLS-эпохи: звонок должен быть завершён."
            )
        }
    }

    // MARK: - Видео

    /// Android-видео рисует Activity, а не SwiftUI; см. шапку файла.
    /// nil здесь — честный контракт, а не «видео не работает».
    func remoteVideoView() -> AnyView? { nil }
    func localVideoView() -> AnyView? { nil }

    // MARK: - События

    private func startEventPump() {
        pumpTask?.cancel()
        pumpTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.drainOnce()
                if self.ended { return }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    private func drainOnce() {
        let events = AndroidLiveKit.drainEvents()
        for event in events {
            // События другого звонка (устаревшие в очереди) не должны попасть
            // в это состояние: очередь общая на процесс.
            if let eventCallID = event.callID, !eventCallID.isEmpty, eventCallID != callID {
                continue
            }
            handle(event)
            if ended { return }
        }
    }

    private func handle(_ event: AndroidLiveKitEvent) {
        switch event.type {
        case "state":
            applyState(event)
        case "error":
            // Ошибка сама по себе фазу не меняет: терминальный `ended` придёт
            // следом от Activity/сессии. До первого connected показываем текст.
            if !didConnectOnce, let message = event.message, !message.isEmpty {
                report(.failed(message))
            }
        case "e2ee":
            let active = event.active ?? false
            isE2EEActive = active
            if active || lastReportedE2EE {
                lastReportedE2EE = active
                onE2EEStateChange?(active)
            }
        case "microphone":
            isMicrophoneEnabled = event.enabled ?? false
        case "camera":
            let enabled = event.enabled ?? false
            isCameraEnabled = enabled
            let local = enabled && videoEnabled
            if local != hasLocalVideo {
                hasLocalVideo = local
                onLocalVideoChanged?()
            }
        case "cameraSwitched":
            isFrontCamera = event.front ?? isFrontCamera
            onLocalVideoChanged?()
        case "speaker":
            isSpeakerEnabled = event.enabled ?? false
        case "participants":
            remoteParticipantCount = event.remote ?? remoteParticipantCount
        case "remoteVideo":
            let active = event.active ?? false
            if active != hasRemoteVideo {
                hasRemoteVideo = active
                onRemoteVideoChanged?()
            }
        case "ended":
            applyEnded(event)
        default:
            // speaking/poll-события UI-уровня: у NXCallService для них нет
            // колбэков медиаканала — молча пропускаем, а не выдумываем фазу.
            break
        }
    }

    private func applyState(_ event: AndroidLiveKitEvent) {
        guard let state = event.state else { return }
        switch state {
        case "connecting":
            report(.connecting)
        case "connected":
            // Первый successful connect = медиа готово (NXCallService перейдёт
            // из connecting в active). Reconnected после обрыва — тоже
            // connected, но фазу не активирует повторно.
            if !didConnectOnce || lastReportedState != .connected {
                didConnectOnce = true
                report(.connected)
            }
        case "reconnecting":
            // Медиа временно недоступно, но звонок не завершён: NXCallService
            // держит сессию, UI показывает «Переподключение…».
            report(.connecting)
        case "disconnected":
            // Комната закрылась. Причина есть уже в этом событии (`reason` в
            // state), поэтому терминальное состояние фиксируем здесь же: даже
            // если `ended` потеряется, звонок не останется «висеть».
            terminate(reason: event.reason ?? "disconnected", message: event.message)
        default:
            break
        }
    }

    private func applyEnded(_ event: AndroidLiveKitEvent) {
        terminate(reason: event.reason ?? "ended", message: event.message)
    }

    /// Единственная точка терминального перехода медиаканала: повторный вызов
    /// (state disconnected + ended в одной пачке) игнорируется. NXCallService
    /// получает ровно один `onCallEnded` и/или `failed` до первого connect.
    private func terminate(reason: String, message: String?) {
        guard !ended else { return }
        ended = true
        pumpTask?.cancel()
        pumpTask = nil
        if !didConnectOnce {
            // Connect не состоялся: NXCallService должен уйти в mediaFailure,
            // а не «активировать» звонок.
            report(.failed(message ?? reasonText(reason)))
        }
        onCallEnded?(reason, message)
    }

    private func report(_ state: AndroidCallMediaState) {
        lastReportedState = state
        onStateChange?(state)
    }

    /// Достаёт причину из очереди после неудачного launchCall (ошибка и
    /// `ended` кладутся туда и раньше нас никто их не заберёт).
    private func drainLaunchFailureReason() -> String {
        var reason = "LiveKit-звонок не запустился."
        for event in AndroidLiveKit.drainEvents() {
            if let eventCallID = event.callID, !eventCallID.isEmpty, eventCallID != callID { continue }
            if let message = event.message, !message.isEmpty { reason = message }
            if event.type == "ended" {
                if let text = event.message, !text.isEmpty { reason = text }
            }
            if event.type == "state", let state = event.state, state == "disconnected" {
                break
            }
        }
        return reason
    }

    /// Человеческие причины Android-экрана для connect-провала.
    private func reasonText(_ reason: String) -> String {
        switch reason {
        case "e2ee_key_missing", "e2ee":
            return "E2EE-ключ звонка недоступен: незашифрованный звонок запрещён."
        case "permission":
            return "Нет доступа к микрофону или камере: звонок невозможен."
        case "connect", "error":
            return "Не удалось подключиться к LiveKit."
        case "bad_args":
            return "Не переданы параметры LiveKit-звонка."
        default:
            return reason
        }
    }
}
