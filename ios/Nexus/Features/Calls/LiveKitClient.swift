//
//  LiveKitClient.swift
//  NEXUS
//
//  Абстракция медиаканала звонка + адаптер официального LiveKit Swift SDK.
//
//  SDK ставится только в iOS-приложение: ios/project.yml, пакет
//  https://github.com/livekit/client-sdk-swift, точный пин 2.21.0 (последний
//  стабильный релиз, CI самого SDK гоняет его на Xcode 27; минимальная
//  платформа SDK — iOS 13). Корневой Package.swift — Skip-пакет, который
//  собирается и под Android: LiveKit там оказаться не может, потому что
//  тянет бинарный LiveKitWebRTC/RustLiveKitFFI и Apple-only API.
//
//  Здесь:
//    * NXLiveKitCallClient — протокол, которым пользуется CallService;
//    * NXUnavailableLiveKitClient — честная заглушка для сборки без SDK:
//      каждый connect бросает ошибку с причиной, никакой имитации медиа;
//    * NXLiveKitNativeClient — настоящий адаптер (Room/VideoView/
//      localParticipant, микрофон/камера/динамик, E2EE), скомпилированный
//      только при `canImport(LiveKit)`.
//
//  E2EE: SDK поддерживает insertable-streams шифрование. Connect принимает
//  необязательный общий ключ (Data) от слоя звонка и в этом случае создаёт
//  Room с EncryptionOptions + BaseKeyProvider(shared key). Ключ не логируется
//  и не хранится в состоянии звонка: он живёт в провайдере ровно до
//  disconnect. Сервер звонков в этой итерации прикладной ключ ещё не выдаёт
//  (APICallLiveKit = url/token/room/identity), поэтому по умолчанию ключа нет
//  и медиа защищено только DTLS-SRTP транспорта — UI говорит это прямо.
//

import Combine
import Foundation
import SwiftUI

#if canImport(LiveKit)
import AVFoundation
import LiveKit
#endif

/// Ошибка медиаканала. Не маскируется под «звонок идёт»: если connect не
/// удался, CallService завершает звонок на сервере и показывает причину.
enum NXCallMediaError: LocalizedError, Equatable {
    case unavailable(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return reason
        case .failed(let reason): return reason
        }
    }
}

/// Медиаканал одного звонка. Реализации обязаны быть безопасны при вызове
/// с главного потока; UI получает видео через `remoteVideoView()`.
@MainActor
protocol NXLiveKitCallClient: AnyObject {
    /// Состояние соединения для UI. Вызывается при изменении.
    var onStateChange: (@MainActor (NXCallMediaState) -> Void)? { get set }
    /// Удалённое видео появилось/пропало: UI должен перерисовать область.
    var onRemoteVideoChanged: (@MainActor () -> Void)? { get set }
    /// Локальное превью изменилось (камера включена/повёрнута).
    var onLocalVideoChanged: (@MainActor () -> Void)? { get set }
    /// Подтверждение прикладного E2EE от SDK. `.active` выставляется только
    /// после E2EEState.ok, `.failed` — когда SDK прямо сказал, что шифрование
    /// трека не работает. Сервис звонка обязан прекратить такой звонок:
    /// «наверное, зашифровано» — не E2EE.
    var onE2EEStateChange: (@MainActor (NXCallE2EEState) -> Void)? { get set }
    /// Шифрует ли SDK медиа на уровне приложения прямо сейчас.
    var isE2EEActive: Bool { get }

    /// `e2eeKey` — общий ключ звонка от слоя звонка (nil — E2EE не
    /// включается, только DTLS-SRTP). Необязательный: сервер пока не выдаёт
    /// ключ, но проводка готова и проверяется тестом.
    func connect(url: URL, token: String, videoEnabled: Bool, e2eeKey: Data?) async throws
    func disconnect() async
    func setMicrophone(enabled: Bool) async throws
    func setCamera(enabled: Bool) async throws
    func flipCamera() async throws

    func remoteVideoView() -> AnyView?
    func localVideoView() -> AnyView?
    /// Появился ли удалённый видеотрек. Нужно UI, чтобы отличить «видео
    /// ещё не пришло» от «видео выключено».
    var hasRemoteVideo: Bool { get }
    var hasLocalVideo: Bool { get }
}

/// Заглушка для сборки без LiveKit. Ничего не изображает: connect сразу
/// бросает ошибку с точной причиной, поэтому UI не может показать «говорите»,
/// когда медиа физически нет.
@MainActor
final class NXUnavailableLiveKitClient: NXLiveKitCallClient {
    /// Текст, который видит человек. Должен совпадать с ios/CALLS.md.
    static let reason = "LiveKit Swift SDK не подключён к этой сборке: медиаканал недоступен, звонок невозможен. Подробности — ios/CALLS.md."

    var onStateChange: (@MainActor (NXCallMediaState) -> Void)?
    var onRemoteVideoChanged: (@MainActor () -> Void)?
    var onLocalVideoChanged: (@MainActor () -> Void)?
    var onE2EEStateChange: (@MainActor (NXCallE2EEState) -> Void)?

    var isE2EEActive: Bool { false }

    func connect(url: URL, token: String, videoEnabled: Bool, e2eeKey: Data?) async throws {
        // Ключ не спасает сборку без SDK: E2EE — часть SDK, а не наша
        // надстройка. Ошибка та же, что и без ключа, без выдумок.
        throw NXCallMediaError.unavailable(Self.reason)
    }

    func disconnect() async {}
    func setMicrophone(enabled: Bool) async throws {
        throw NXCallMediaError.unavailable(Self.reason)
    }

    func setCamera(enabled: Bool) async throws {
        throw NXCallMediaError.unavailable(Self.reason)
    }

    func flipCamera() async throws {
        throw NXCallMediaError.unavailable(Self.reason)
    }

    func remoteVideoView() -> AnyView? { nil }
    func localVideoView() -> AnyView? { nil }
    var hasRemoteVideo: Bool { false }
    var hasLocalVideo: Bool { false }
}

/// Фабрика: единственное место, где решается, есть ли настоящее медиа.
@MainActor
enum NXLiveKitClientFactory {
    static func make() -> NXLiveKitCallClient {
        #if canImport(LiveKit)
        return NXLiveKitNativeClient()
        #else
        return NXUnavailableLiveKitClient()
        #endif
    }

    /// Для экрана ошибки/диагностики: есть ли SDK в этой сборке.
    static var isLinked: Bool {
        #if canImport(LiveKit)
        return true
        #else
        return false
        #endif
    }

    /// Версия влинкованного SDK. Пин из ios/project.yml проверяется тестом
    /// `CallTests.testLiveKitSDKIsLinkedIntoTheIOSBuild`: сборка, в которой
    /// резолв пакета молча потерялся, упала бы в заглушку и «тихо без медиа».
    static var linkedSDKVersion: String? {
        #if canImport(LiveKit)
        return LiveKitSDK.version
        #else
        return nil
        #endif
    }
}

/// Мост «LiveKit ↔ CallKit» для аудио. Пока SDK управляет AVAudioSession сам,
/// он активирует её раньше окна CallKit, и звук звонка ломается. Поэтому
/// аудиосессией владеет NXCallAudioSession, а SDK переводится в ручной режим:
///    * `isAutomaticConfigurationEnabled = false` — категорию задаём мы;
///    * `setEngineAvailability(.none)` на подготовке, `.default` — только в
///      provider(_:didActivate:), `.none` — в provider(_:didDeactivate:).
/// API проверены по исходникам LiveKit 2.21.0: AudioManager.shared,
/// AudioManager.shared.audioSession, AudioEngineAvailability.default/.none;
/// setEngineAvailability — throwing.
@MainActor
enum NXCallAudioEngineBridge {
    /// Вызывается до первого connect/LiveKit-комнаты. Идемпотентно.
    static func prepareForApplicationManagedSession() {
        #if canImport(LiveKit)
        AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = false
        #endif
    }

    /// Разрешение аудиодвижку работать. Включается только внутри окна
    /// CallKit (или при ручной активации сессии без системного экрана).
    static func setEngineAvailable(_ available: Bool) {
        #if canImport(LiveKit)
        do {
            try AudioManager.shared.setEngineAvailability(available ? .default : .none)
        } catch {
            // Причина в лог, без ключей/токенов: звук не поднялся — это увидит
            // и человек (через сервис звонка), и CI-лог.
            NXCallMediaLog.error("engine availability \(available ? "default" : "none"): \(error.localizedDescription)")
        }
        #endif
    }

    /// Предпочтение динамика внутри SDK. Сам маршрут выставляет
    /// NXCallAudioSession через overrideOutputAudioPort, но флаг держим
    /// согласованным: SDK использует его при выборе конфигурации аудиосессии.
    static func setSpeakerPreferred(_ preferred: Bool) {
        #if canImport(LiveKit)
        AudioManager.shared.isSpeakerOutputPreferred = preferred
        #endif
    }
}

// MARK: - Настоящий LiveKit (только при подключённом SDK)

#if canImport(LiveKit)

/// Мост для SwiftUI: SDK отдаёт UIKit `VideoView`, а экраны звонка — SwiftUI.
/// Ссылку на трек держим в наблюдаемом боксе: делегат SDK приходит со своего
/// потока, а `VideoView.track` обязан меняться на главном.
@MainActor
final class NXLiveKitTrackBox: ObservableObject {
    @Published var remoteTrack: VideoTrack?
    @Published var localTrack: VideoTrack?
}

/// Обёртка над UIKit `VideoView`. Зеркалирование локального превью делает
/// CallScreens (`.scaleEffect(x: -1)` для фронтальной камеры), поэтому SDK
/// зеркалить второй раз не должен: иначе картинка становится «незеркальной».
private struct NXLiveKitVideoView: UIViewRepresentable {
    @ObservedObject var box: NXLiveKitTrackBox
    var local: Bool

    func makeUIView(context: Context) -> VideoView {
        let view = VideoView()
        view.layoutMode = .fill
        view.mirrorMode = .off
        view.isEnabled = true
        return view
    }

    func updateUIView(_ view: VideoView, context: Context) {
        let track = local ? box.localTrack : box.remoteTrack
        if view.track !== track {
            view.track = track
        }
    }
}

/// Адаптер LiveKit Swift SDK 2.21.0. Проверен по исходникам тега (не по
/// README): Room(delegate:connectOptions:roomOptions:),
/// room.connect(url:token:connectOptions:roomOptions:),
/// localParticipant.setMicrophone(enabled:captureOptions:publishOptions:) /
/// setCamera(enabled:captureOptions:publishOptions:),
/// CameraCaptureOptions(position:), VideoView.track/isEnabled/mirrorMode,
/// RoomDelegate (включая reconnect-события и E2EEState),
/// EncryptionOptions/BaseKeyProvider.
@MainActor
final class NXLiveKitNativeClient: NSObject, NXLiveKitCallClient {
    var onStateChange: (@MainActor (NXCallMediaState) -> Void)?
    var onRemoteVideoChanged: (@MainActor () -> Void)?
    var onLocalVideoChanged: (@MainActor () -> Void)?
    var onE2EEStateChange: (@MainActor (NXCallE2EEState) -> Void)?

    private let box = NXLiveKitTrackBox()
    private var room: Room?
    private var remoteView: AnyView?
    private var localView: AnyView?

    /// Ключ-провайдер живёт столько же, сколько звонок: RoomOptions держит его
    /// сам, но явная ссылка делает владение ключом видимым и обнуляемым в
    /// disconnect().
    private var e2eeKeyProvider: BaseKeyProvider?
    /// true только после E2EEState.ok от SDK (трек реально шифруется).
    private var e2eeActive = false
    /// Успешный первый connect. По нему отличаем «потеряли соединение» от
    /// «первый connect не удался» (последний приходит исключением connect()).
    private var didConnectOnce = false
    /// Текущая позиция камеры: flipCamera() переключает её, а не всегда
    /// ставит заднюю.
    private var cameraPosition: AVCaptureDevice.Position = .front

    var isE2EEActive: Bool { e2eeActive }

    func connect(url: URL, token: String, videoEnabled: Bool, e2eeKey: Data?) async throws {
        guard room == nil else { return }
        // Медиа поднимается только после того, как NXCallAudioSession
        // перевела SDK в ручной режим и CallKit активировал аудиосессию.
        // Повторный вызов идемпотентен; страхует от сборки, где сервис не
        // успел вызвать prepareForCall до connect.
        NXCallAudioEngineBridge.prepareForApplicationManagedSession()
        onStateChange?(.connecting)

        // Пустой ключ — это не E2EE, а ошибка конфигурации: молча уйти в
        // plaintext после того, как слой звонка попросил E2EE, нельзя.
        if let e2eeKey, e2eeKey.isEmpty {
            let reason = "E2EE: пустой ключ звонка, медиа не поднято."
            onStateChange?(.failed(reason))
            throw NXCallMediaError.failed(reason)
        }

        let roomOptions = makeRoomOptions(e2eeKey: e2eeKey)
        let room = Room(delegate: self, roomOptions: roomOptions)
        self.room = room
        do {
            try await room.connect(url: url.absoluteString, token: token)
        } catch {
            self.room = nil
            e2eeKeyProvider = nil
            let reason = "LiveKit не подключился: \(error.localizedDescription)"
            onStateChange?(.failed(reason))
            throw NXCallMediaError.failed(reason)
        }
        // Микрофон включаем всегда: аудиозвонок — это и есть звонок. Камеру —
        // только у видеозвонка, и только после явного согласия человека
        // (он нажал «видеозвонок»).
        do {
            try await room.localParticipant.setMicrophone(enabled: true)
        } catch {
            await disconnect()
            let reason = "Микрофон недоступен: \(error.localizedDescription)"
            onStateChange?(.failed(reason))
            throw NXCallMediaError.failed(reason)
        }
        // Маршрут по умолчанию (динамик для видео, разговорный динамик для
        // аудио) выставляет NXCallAudioSession в окне CallKit: SDK в ручном
        // режиме AVAudioSession сам маршрут больше не выбирает.
        if videoEnabled {
            do {
                try await room.localParticipant.setCamera(
                    enabled: true,
                    captureOptions: CameraCaptureOptions(position: cameraPosition)
                )
                await refreshLocalVideo()
            } catch {
                // Камера не поднялась — это ещё не повод терять аудиозвонок,
                // но и молчать нельзя: сообщаем реальную причину.
                NXCallMediaLog.error("camera publish: \(error.localizedDescription)")
                box.localTrack = nil
                onLocalVideoChanged?()
            }
        }
        didConnectOnce = true
        onStateChange?(.connected)
    }

    /// Собирает RoomOptions. Без ключа — обычная комната (DTLS-SRTP).
    ///
    /// E2EE API 2.21.0: `E2EEOptions` объявлен deprecated, актуальный —
    /// `EncryptionOptions`. Он шифрует и медиа, и data-каналы; для звонка
    /// это только плюс, но все участники звонка обязаны включить E2EE с тем
    /// же key material, иначе медиа не расшифруется. Поэтому включаем только
    /// когда слой звонка реально передал ключ.
    private func makeRoomOptions(e2eeKey: Data?) -> RoomOptions {
        guard let e2eeKey else {
            e2eeKeyProvider = nil
            return RoomOptions()
        }
        // BaseKeyProvider(isSharedKey:) — режим общего ключа: key material
        // приходит извне (сигналинг звонка), сервер LiveKit его не видит.
        let provider = BaseKeyProvider(isSharedKey: true)
        // Копию ключа стираем сразу после передачи SDK. Сам ключ нигде не
        // логируется и не кладётся в NXCallSession.
        var keyBytes = e2eeKey
        provider.setKey(keyData: keyBytes)
        keyBytes.resetBytes(in: 0..<keyBytes.count)
        e2eeKeyProvider = provider
        return RoomOptions(encryptionOptions: EncryptionOptions(keyProvider: provider))
    }

    func disconnect() async {
        // Ссылку обнуляем до await: поздние колбэки SDK от уже отключаемой
        // комнаты не должны выглядеть как «соединение потеряно».
        let room = self.room
        self.room = nil
        await room?.disconnect()
        e2eeKeyProvider = nil
        e2eeActive = false
        didConnectOnce = false
        box.remoteTrack = nil
        box.localTrack = nil
        onRemoteVideoChanged?()
        onLocalVideoChanged?()
        onE2EEStateChange?(.inactive)
    }

    func setMicrophone(enabled: Bool) async throws {
        guard let room else { throw NXCallMediaError.failed("LiveKit-комната не подключена") }
        try await room.localParticipant.setMicrophone(enabled: enabled)
    }

    func setCamera(enabled: Bool) async throws {
        guard let room else { throw NXCallMediaError.failed("LiveKit-комната не подключена") }
        if enabled {
            try await room.localParticipant.setCamera(
                enabled: true,
                captureOptions: CameraCaptureOptions(position: cameraPosition)
            )
            await refreshLocalVideo()
        } else {
            try await room.localParticipant.setCamera(enabled: false)
            box.localTrack = nil
            onLocalVideoChanged?()
        }
    }

    func flipCamera() async throws {
        guard let room else { throw NXCallMediaError.failed("LiveKit-комната не подключена") }
        // В SDK v2 позиция камеры задаётся через capture options: сначала
        // выключаем текущую публикацию, затем публикуем с другой камерой.
        let previous = cameraPosition
        cameraPosition = previous == .front ? .back : .front
        do {
            try await room.localParticipant.setCamera(enabled: false)
            try await room.localParticipant.setCamera(
                enabled: true,
                captureOptions: CameraCaptureOptions(position: cameraPosition)
            )
        } catch {
            // Не оставляем состояние камеры «наполовину повёрнутым»: если
            // новая позиция не поднялась, возвращаем прежнюю.
            cameraPosition = previous
            throw NXCallMediaError.failed("Не удалось повернуть камеру: \(error.localizedDescription)")
        }
        await refreshLocalVideo()
    }

    func remoteVideoView() -> AnyView? {
        if remoteView == nil {
            remoteView = AnyView(NXLiveKitVideoView(box: box, local: false))
        }
        return remoteView
    }

    func localVideoView() -> AnyView? {
        if localView == nil {
            localView = AnyView(NXLiveKitVideoView(box: box, local: true))
        }
        return localView
    }

    var hasRemoteVideo: Bool { box.remoteTrack != nil }
    var hasLocalVideo: Bool { box.localTrack != nil }

    /// Перечитывает локальный видео-трек после publish/unpublish. Скрытые
    /// (muted) публикации не считаем живым видео.
    private func refreshLocalVideo() async {
        guard let room else {
            box.localTrack = nil
            onLocalVideoChanged?()
            return
        }
        let track = room.localParticipant.localVideoTracks
            .first(where: { !$0.isMuted })?
            .track as? VideoTrack
        box.localTrack = track
        onLocalVideoChanged?()
    }
}

extension NXLiveKitNativeClient: RoomDelegate {
    // MARK: Видео собеседника

    nonisolated func room(_ room: Room, participant: RemoteParticipant,
                          didSubscribeTrack publication: RemoteTrackPublication) {
        guard let track = publication.track as? VideoTrack else { return }
        Task { @MainActor [weak self] in
            guard let self, room === self.room else { return }
            self.box.remoteTrack = track
            self.onRemoteVideoChanged?()
        }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant,
                          didUnsubscribeTrack publication: RemoteTrackPublication) {
        // В личном звонке один собеседник и один видеотрек: любая отписка от
        // видео означает «удалённого видео больше нет».
        Task { @MainActor [weak self] in
            guard let self, room === self.room else { return }
            self.box.remoteTrack = nil
            self.onRemoteVideoChanged?()
        }
    }

    nonisolated func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        Task { @MainActor [weak self] in
            guard let self, room === self.room else { return }
            self.box.remoteTrack = nil
            self.onRemoteVideoChanged?()
        }
    }

    // MARK: Своё видео

    nonisolated func room(_ room: Room, participant: LocalParticipant,
                          didPublishTrack publication: LocalTrackPublication) {
        guard let track = publication.track as? VideoTrack else { return }
        Task { @MainActor [weak self] in
            guard let self, room === self.room else { return }
            self.box.localTrack = track
            self.onLocalVideoChanged?()
        }
    }

    nonisolated func room(_ room: Room, participant: LocalParticipant,
                          didUnpublishTrack publication: LocalTrackPublication) {
        Task { @MainActor [weak self] in
            guard let self, room === self.room else { return }
            await self.refreshLocalVideo()
        }
    }

    // MARK: Соединение / переподключение

    nonisolated func room(_ room: Room, didUpdateConnectionState connectionState: ConnectionState,
                          from oldConnectionState: ConnectionState) {
        switch connectionState {
        case .reconnecting:
            Task { @MainActor [weak self] in
                guard let self, room === self.room, self.didConnectOnce else { return }
                self.onStateChange?(.connecting)
            }
        case .connected:
            Task { @MainActor [weak self] in
                // Первый успешный connect сообщает connect(); здесь — только
                // восстановление после обрыва, чтобы не активировать звонок дважды.
                guard let self, room === self.room, self.didConnectOnce else { return }
                self.onStateChange?(.connected)
            }
        case .disconnected:
            Task { @MainActor [weak self] in
                guard let self, room === self.room, self.didConnectOnce else { return }
                self.didConnectOnce = false
                self.onStateChange?(.failed("Соединение с LiveKit потеряно"))
            }
        default:
            break
        }
    }

    /// Быстрое переподключение (ReconnectMode.quick) не приходит через
    /// didUpdateConnectionState, поэтому UI узнаёт о нём отсюда.
    nonisolated func room(_ room: Room, didStartReconnectWithMode reconnectMode: ReconnectMode) {
        Task { @MainActor [weak self] in
            guard let self, room === self.room, self.didConnectOnce else { return }
            self.onStateChange?(.connecting)
        }
    }

    nonisolated func room(_ room: Room, didCompleteReconnectWithMode reconnectMode: ReconnectMode) {
        Task { @MainActor [weak self] in
            guard let self, room === self.room, self.didConnectOnce else { return }
            self.onStateChange?(.connected)
        }
    }

    /// Финальный обрыв (все попытки reconnect исчерпаны). Первый неудачный
    /// connect сюда не относится — он приходит исключением connect().
    nonisolated func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        Task { @MainActor [weak self] in
            guard let self, room === self.room, self.didConnectOnce else { return }
            self.didConnectOnce = false
            let suffix = error.map { ": \($0.localizedDescription)" } ?? ""
            self.onStateChange?(.failed("Соединение с LiveKit потеряно" + suffix))
        }
    }

    // MARK: E2EE

    nonisolated func room(_ room: Room, trackPublication: TrackPublication,
                          didUpdateE2EEState state: E2EEState) {
        switch state {
        case .ok:
            Task { @MainActor [weak self] in
                guard let self, room === self.room, !self.e2eeActive else { return }
                self.e2eeActive = true
                self.onE2EEStateChange?(.active)
            }
        case .missing_key, .encryption_failed, .decryption_failed:
            // Только имя состояния: ни ключа, ни key material в лог не попадает.
            NXCallMediaLog.error("e2ee state: \(state.toString())")
            let reason = state.toString()
            Task { @MainActor [weak self] in
                guard let self, room === self.room else { return }
                self.e2eeActive = false
                // Пока трек ни разу не подтверждался, SDK может присылать
                // промежуточные состояния при публикации: сервис сам отличит
                // «ещё не подтверждено» от «шифрование сломалось».
                self.onE2EEStateChange?(.failed(reason))
            }
        default:
            break
        }
    }
}

/// Лог медиаканала: отдельный namespace, чтобы не смешивать с сетевым логом
/// приложения и не логировать токены/ключи.
enum NXCallMediaLog {
    static func error(_ message: String) {
        NexusLog.error("call-media: \(message)")
    }
}
#endif
