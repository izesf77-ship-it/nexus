//
//  AndroidLiveKitCallClient.swift
//  NexusAndroid
//
//  Медиаканал одного Android-звонка для ОБЩЕГО состояния звонка NXCallService
//  (ios/Nexus/CallsCore, SwiftPM target NexusCallCore).
//
//  ЧТО ЭТО И ЧЕМ НЕ ЯВЛЯЕТСЯ
//  -------------------------
//  Это Android-реализация общего протокола `NXCallMediaClient` — ровно того же,
//  которому на iOS соответствует `NXLiveKitNativeClient`. Своих фаз звонка
//  (outgoing/incoming/connecting/active/ended/failed), таймеров, server/WS-
//  логики здесь нет и быть не должно: единственный владелец фазы —
//  `NXCallService`. Класс только:
//    1. запускает настоящий Android-экран звонка (`AndroidLiveKit.launchCall` →
//       Kotlin `LiveKitBridge` → `LiveKitCallActivity` + LiveKit Room);
//    2. возвращает в сервис колбэки медиаканала: `onStateChange`,
//       `onRemoteVideoChanged`, `onLocalVideoChanged`, `onE2EEStateChange`;
//    3. пробрасывает управление: микрофон/камера/flip/disconnect.
//
//  Состояние медиаканала — общий `NXCallMediaState`, E2EE-подтверждение — общий
//  `NXCallE2EEState`. Своих enum-зеркал здесь больше нет: дубликат состояния —
//  это второй источник истины.
//
//  Платформенные хуки, которых нет в общем протоколе (мост остаётся в
//  AndroidCallPlatform.swift):
//    * `onCallEnded(reason:message:)` — родной экран звонка (кнопка «завершить»,
//      back, разрыв комнаты) закрылся сам. Общий сервис должен выполнить
//      терминальный переход через `systemEnd`, иначе карточка звонка повиснет.
//    * `onAudioRouteChanged`/`onAudioInterruption` — фактический маршрут звука
//      (AudioSwitch: speaker/earpiece/Bluetooth/наушники) и системный
//      аудиофокус из Kotlin; сервис обновляет `audioRoute`/`isAudioInterrupted`.
//
//  Видео: SurfaceViewRenderer живёт в android-иерархии View, SwiftUI в Skip Fuse
//  не умеет его встраивать. Поэтому видео показывает сам
//  `LiveKitCallActivity` на весь экран, а `hasRemoteVideo/hasLocalVideo` говорят
//  общему сервису, есть ли трек.
//
//  E2EE: connect без 32-байтного ключа бросает ошибку и НЕ открывает экран
//  (fail closed). `isE2EEActive` выставляется только по событию `e2ee`
//  (Kotlin: E2EEState.OK), а не по факту передачи ключа.
//

import Foundation
import NexusCallCore
#if os(Android)
import SkipFuse
#endif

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
/// акторе, как у NXCallService.
@MainActor
final class AndroidLiveKitCallClient: NXCallMediaClient {

    /// Идентификатор звонка нужен до connect: к нему привязан E2EE-ключ
    /// (MLS exporter), и по нему фильтруются события чужого звонка.
    let callID: String
    /// Имя собеседника для заголовка Android-экрана.
    var displayName: String = ""

    // MARK: - NXCallMediaClient

    var onStateChange: (@MainActor (NXCallMediaState) -> Void)?
    var onRemoteVideoChanged: (@MainActor () -> Void)?
    var onLocalVideoChanged: (@MainActor () -> Void)?
    var onE2EEStateChange: (@MainActor (NXCallE2EEState) -> Void)?

    private(set) var isE2EEActive = false
    private(set) var hasRemoteVideo = false
    private(set) var hasLocalVideo = false

    // MARK: - Платформенные хуки (см. шапку)

    /// Терминальное событие Android-экрана: причина и текст из Kotlin
    /// (`user`, `remote`, `activity_closed`, `e2ee`, `connect`, `disconnected`…).
    var onCallEnded: (@MainActor (String, String?) -> Void)?
    /// Фактический маршрут звука из Kotlin AudioSwitch.
    var onAudioRouteChanged: (@MainActor (NXCallAudioRoute) -> Void)?
    /// Системный аудиофокус: GSM-звонок/другой плеер приостановил звук.
    var onAudioInterruption: (@MainActor (NXCallAudioInterruption) -> Void)?

    // Наблюдаемое состояние — только для UI/интеграции, не фаза звонка.
    private(set) var remoteParticipantCount = 0
    private(set) var isMicrophoneEnabled = false
    private(set) var isCameraEnabled = false
    private(set) var isSpeakerEnabled = true
    private(set) var isFrontCamera = true
    private(set) var isVideoCall = false
    private(set) var audioRoute: NXCallAudioRoute = .unknown

    private var videoEnabled = false
    private var connectStarted = false
    private var didConnectOnce = false
    private var ended = false
    private var lastReportedState: NXCallMediaState = .pending
    private var pumpTask: Task<Void, Never>?

    /// Результат настоящего переключения камеры из Kotlin
    /// (`cameraSwitched` / `cameraSwitchFailed`).
    private enum CameraSwitchOutcome: Sendable {
        case switched
        case failed(String)
    }

    /// Пока ждём подтверждения из Kotlin, второй запрос отклоняется, а
    /// `isFrontCamera`/зеркало не меняются: NXCallService переключит их только
    /// после успешного возврата `flipCamera()`.
    private var cameraSwitchWaiter: CheckedContinuation<CameraSwitchOutcome, Never>?
    private var cameraSwitchTimeoutTask: Task<Void, Never>?
    private static let cameraSwitchTimeoutNanos: UInt64 = 6_000_000_000

    init(callID: String) {
        self.callID = callID
    }

    // Без deinit: pump-задача держит self слабо и на следующей итерации (≤200 мс)
    // выходит сама, если клиент уже освобождён.

    // MARK: - Жизненный цикл

    /// Поднимает настоящий Android-экран звонка. Бросает ошибку до открытия
    /// экрана, если нет SDK/LiveKit-классов, callID или E2EE-ключа: комната
    /// без E2EE не создаётся (fail closed), «тихого» DTLS-звонка нет.
    ///
    /// `callID` приходит и в init (фабрика), и в connect (общий протокол):
    /// расхождение — ошибка, а не повод подключиться не к тому звонку.
    func connect(url: URL, token: String, videoEnabled: Bool, callID: String,
                 e2eeKey: Data?) async throws {
        guard !connectStarted else { return }
        guard callID == self.callID else {
            throw AndroidLiveKitCallError.launchFailed(
                "Медиаканал создан для другого звонка: подключение отменено."
            )
        }
        guard !url.absoluteString.isEmpty, !token.isEmpty, !self.callID.isEmpty else {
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
        finishCameraSwitch(.failed("Звонок завершён."))
        pumpTask?.cancel()
        pumpTask = nil
        ended = true
        // Ключ кадра больше не действует: общий сервис не должен продолжать
        // считать этот медиаканал E2EE-подтверждённым после завершения.
        clearE2EEState()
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
        guard connectStarted, !ended else { throw AndroidLiveKitCallError.notConnected }
        guard cameraSwitchWaiter == nil else {
            throw AndroidLiveKitCallError.launchFailed("Переключение камеры уже выполняется.")
        }
        // Kotlin принимает запрос и отвечает событием только после настоящего
        // CameraSwitchHandler.onCameraSwitchDone (или cameraSwitchFailed).
        // Возврат из этого метода = камера действительно сменилась.
        guard AndroidLiveKit.switchCamera() else {
            throw AndroidLiveKitCallError.notConnected
        }
        let outcome: CameraSwitchOutcome = await withCheckedContinuation { continuation in
            cameraSwitchWaiter = continuation
            cameraSwitchTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.cameraSwitchTimeoutNanos)
                guard let self, !Task.isCancelled else { return }
                self.finishCameraSwitch(.failed("Камера не подтвердила переключение. Попробуйте ещё раз."))
            }
        }
        if case .failed(let message) = outcome {
            throw AndroidLiveKitCallError.launchFailed(message)
        }
    }

    /// Единственная точка завершения ожидания переключения камеры. Повторный
    /// вызов (таймаут после события или событие после таймаута) безопасен.
    private func finishCameraSwitch(_ outcome: CameraSwitchOutcome) {
        cameraSwitchTimeoutTask?.cancel()
        cameraSwitchTimeoutTask = nil
        guard let waiter = cameraSwitchWaiter else { return }
        cameraSwitchWaiter = nil
        waiter.resume(returning: outcome)
    }

    /// Ротация E2EE-ключа живого звонка (сменилась MLS-эпоха). Пересоздавать
    /// экран/Room не нужно: Kotlin ставит новый ключ в тот же frame cryptor.
    /// Бросает ошибку, если ключ не принят — вызывающий call flow обязан
    /// завершить звонок, а не продолжать со старым ключом (fail closed).
    ///
    /// Имя `rotateE2EEKey` сохранено как публичный Android-фасад ротации
    /// (`Android/scripts/verify-livekit-apk.sh` проверяет именно его); общий
    /// протокол называет ту же операцию `updateE2EEKey(_:)`.
    func rotateE2EEKey(_ key: Data) throws {
        guard connectStarted, !ended else { throw AndroidLiveKitCallError.notConnected }
        guard key.count == AndroidLiveKitE2EE.keyBytes else {
            throw AndroidLiveKitCallError.e2eeKeyMissing
        }
        var copy = key
        defer {
            if !copy.isEmpty { copy.resetBytes(in: 0..<copy.count) }
        }
        guard AndroidLiveKit.setE2EEKey(copy) else {
            throw AndroidLiveKitCallError.launchFailed(
                "LiveKit SDK не принял E2EE-ключ новой MLS-эпохи: звонок должен быть завершён."
            )
        }
    }

    /// `NXCallMediaClient.updateE2EEKey(_:)`: та же ротация, но через общий
    /// протокол (async throws), чтобы сервис мог позвать её при смене эпохи.
    func updateE2EEKey(_ key: Data) async throws {
        try rotateE2EEKey(key)
    }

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
            onE2EEStateChange?(active ? .active : .inactive)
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
            finishCameraSwitch(.switched)
        case "cameraSwitchFailed":
            // Зеркало и isFrontCamera не трогаем: переключение не состоялось.
            finishCameraSwitch(.failed(event.message ?? "Не удалось переключить камеру."))
        case "speaker":
            isSpeakerEnabled = event.enabled ?? false
            let route: NXCallAudioRoute = isSpeakerEnabled ? .speaker : .receiver
            if route != audioRoute {
                audioRoute = route
                onAudioRouteChanged?(route)
            }
        case "audioRoute":
            isSpeakerEnabled = event.route == "speaker"
            let route = Self.route(from: event.route)
            if route != audioRoute {
                audioRoute = route
                onAudioRouteChanged?(route)
            }
        case "audioFocus":
            if event.focused ?? false {
                onAudioInterruption?(.ended(shouldResume: true))
            } else {
                onAudioInterruption?(.began)
            }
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

    /// Причины, при которых звонок не состоялся (или сломался) и общий сервис
    /// обязан уйти в mediaFailure с честным текстом, а не в «разговор завершён».
    private static let hardFailureReasons: Set<String> = [
        "e2ee", "e2ee_key_missing", "connect", "error", "permission",
        "sdk_init", "sdk_unavailable", "bad_args", "no_context", "activity_launch",
    ]

    /// Единственная точка терминального перехода медиаканала: повторный вызов
    /// (state disconnected + ended в одной пачке) игнорируется. NXCallService
    /// получает либо `failed` (если медиа не поднялось/сломалось), либо ровно
    /// один `onCallEnded` для нормального завершения.
    private func terminate(reason: String, message: String?) {
        guard !ended else { return }
        ended = true
        finishCameraSwitch(.failed("Звонок завершён."))
        pumpTask?.cancel()
        pumpTask = nil
        // Kotlin уже затирает ключ в finishSession(); здесь снимаем
        // подтверждение E2EE, чтобы UI не показал «E2EE» на терминальной
        // карточке и сервис не считал канал защищённым.
        clearE2EEState()
        if !didConnectOnce || Self.hardFailureReasons.contains(reason) {
            // Connect не состоялся или E2EE сломалось: сервис должен уйти в
            // mediaFailure, а не «активировать» звонок.
            report(.failed(message ?? reasonText(reason)))
            return
        }
        onCallEnded?(reason, message)
    }

    /// Снимает подтверждение E2EE ровно один раз. Пока SDK не прислал
    /// E2EEState.OK, `isE2EEActive` и так false — лишнего события не шлём.
    private func clearE2EEState() {
        guard isE2EEActive else { return }
        isE2EEActive = false
        onE2EEStateChange?(.inactive)
    }

    private func report(_ state: NXCallMediaState) {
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
        case "sdk_init", "sdk_unavailable", "no_context", "activity_launch":
            return "Android-медиа звонка не запустилось: \(reason)."
        case "disconnected", "room_deleted", "server_shutdown":
            return "Соединение с LiveKit прервано."
        case "participant_removed":
            return "Устройство отключено от звонка."
        default:
            return reason
        }
    }

    /// Строка маршрута из Kotlin (`LiveKitBridge.audioRoute()`) → общий enum.
    /// Незнакомый маршрут — `.unknown`, а не выдуманный динамик.
    static func route(from raw: String?) -> NXCallAudioRoute {
        switch (raw ?? "").lowercased() {
        case "speaker", "speakerphone": return .speaker
        case "earpiece", "receiver": return .receiver
        case "bluetooth", "bluetooth_headset": return .bluetooth
        case "headphones", "wired", "wired_headset": return .headphones
        case "car", "car_audio": return .carAudio
        default: return .unknown
        }
    }
}
