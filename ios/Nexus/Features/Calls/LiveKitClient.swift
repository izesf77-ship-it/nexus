//
//  LiveKitClient.swift
//  NEXUS
//
//  iOS-адаптер медиаканала звонка к официальному LiveKit Swift SDK.
//
//  Общий контракт медиаканала — `NXCallMediaClient` из
//  ios/Nexus/CallsCore/NXCallPlatform.swift: один и тот же протокол
//  используют общий слой звонка (NXCallService) и Android-мост, поэтому
//  `connect` получает серверный `callID`, а `updateE2EEKey` умеет ротацию
//  MLS-эпохи на живом звонке. Этот файл остаётся iOS-слоем:
//  Room/VideoView/AVAudioSession — Apple-only.
//
//  Конформанс к общему протоколу здесь НАМЕРЕННО не объявлен: его связывает
//  app-only сборка платформы
//  ios/Nexus/CallsCore/PlatformIOS/NXCallPlatformIOS.swift (этого сборочного
//  файла нет в Package.swift). Так один и тот же тип не получает конформанс
//  дважды. Мост shim сейчас принимает `connect(...,callID:)` и пробрасывает
//  его в 4-аргументный connect ниже: iOS привязывает MLS-ключ по сырым байтам,
//  а не по callID (см. CallsCore/README.md). Когда shim будет перенесён в
//  адаптеры, конформанс и callID переедут сюда без изменения поведения.
//
//  SDK ставится только в iOS-приложение: ios/project.yml, пакет
//  https://github.com/livekit/client-sdk-swift, точный пин 2.21.0 (последний
//  стабильный релиз, CI самого SDK гоняет его на Xcode 27; минимальная
//  платформа SDK — iOS 13). Корневой Package.swift — Skip-пакет, который
//  собирается и под Android: LiveKit там оказаться не может, потому что
//  тянет бинарный LiveKitWebRTC/RustLiveKitFFI и Apple-only API.
//
//  Здесь:
//    * NXUnavailableLiveKitClient — честная заглушка для сборки без SDK:
//      каждый connect бросает ошибку с причиной, никакой имитации медиа;
//    * NXLiveKitNativeClient — настоящий адаптер (Room/VideoView/
//      localParticipant, микрофон/камера/динамик, E2EE + ротация ключа),
//      скомпилированный только при `canImport(LiveKit)`;
//    * NXLiveKitClientFactory — диагностика сборки (линкован ли SDK).
//
//  E2EE: SDK поддерживает insertable-streams шифрование. Connect принимает
//  общий ключ (Data) от слоя звонка и в этом случае создаёт Room с
//  EncryptionOptions + BaseKeyProvider(shared key). Ключ не логируется и не
//  хранится в состоянии звонка: он живёт в провайдере ровно до
//  disconnect/ротации. Слой звонка обязан передать ключ и не подключаться
//  без него (fail closed), поэтому plaintext-медиа здесь не появляется.
//

import AVFoundation
import Combine
import Foundation
import SwiftUI

#if canImport(LiveKit)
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

/// Чистая политика переключения камеры. Вынесена из `NXLiveKitNativeClient`,
/// чтобы переходы front → back → front и откат при ошибке можно было проверить
/// тестом без LiveKit-комнаты и реальной камеры.
///
/// Правило одно: позиция меняется ТОЛЬКО при подтверждённом успехе, когда
/// устройство действительно сообщило запрошенную позицию. UI (зеркало и
/// `isFrontCamera`) переключает NXCallService уже после успешного возврата
/// `flipCamera()`, поэтому ошибка не должна оставлять «наполовину
/// повёрнутое» состояние.
enum NXLiveKitCameraFlip {
    /// Следующая позиция для переключения. nil — текущая позиция неизвестна
    /// (`.unspecified`), переключать нечего.
    static func target(from position: AVCaptureDevice.Position) -> AVCaptureDevice.Position? {
        switch position {
        case .front: return .back
        case .back: return .front
        default: return nil
        }
    }

    /// Итоговая позиция после попытки переключения: подтверждённая устройством
    /// запрошенная позиция либо прежняя. `reported == nil` и любое расхождение
    /// с запросом — не успех.
    static func resolve(current: AVCaptureDevice.Position,
                        requested: AVCaptureDevice.Position,
                        reported: AVCaptureDevice.Position?) -> AVCaptureDevice.Position {
        guard let reported, reported == requested else { return current }
        return reported
    }
}

/// Заглушка для сборки без LiveKit. Ничего не изображает: connect сразу
/// бросает ошибку с точной причиной, поэтому UI не может показать «говорите»,
/// когда медиа физически нет.
///
/// Конформанс к NXCallMediaClient объявляет не этот файл, а app-only сборка
/// платформы (PlatformIOS/NXCallPlatformIOS.swift): см. заголовок файла.
@MainActor
final class NXUnavailableLiveKitClient {
    /// Текст, который видит человек. Должен совпадать с ios/CALLS.md.
    static let reason = "LiveKit Swift SDK не подключён к этой сборке: медиаканал недоступен, звонок невозможен. Подробности — ios/CALLS.md."

    var onStateChange: (@MainActor (NXCallMediaState) -> Void)?
    var onRemoteVideoChanged: (@MainActor () -> Void)?
    var onLocalVideoChanged: (@MainActor () -> Void)?
    var onE2EEStateChange: (@MainActor (NXCallE2EEState) -> Void)?

    var isE2EEActive: Bool { false }

    /// Точка входа моста shim (PlatformIOS/NXCallPlatformIOS.swift): общий
    /// NXCallMediaClient.connect(...,callID:) приходит сюда. iOS привязывает
    /// MLS-ключ по сырым байтам e2eeKey, а не по callID, поэтому callID в
    /// заглушке не используется; подпись сохраняется ради моста.
    func connect(url: URL, token: String, videoEnabled: Bool, e2eeKey: Data?) async throws {
        // Ключ не спасает сборку без SDK: E2EE — часть SDK, а не наша
        // надстройка. Ошибка та же, что и без ключа, без выдумок.
        throw NXCallMediaError.unavailable(Self.reason)
    }

    /// Ротация E2EE-ключа в сборке без SDK физически невозможна: честная
    /// ошибка вместо «старое медиа теперь под новым ключом».
    func updateE2EEKey(_ key: Data) async throws {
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

/// Диагностика сборки медиаканала: влинкован ли LiveKit SDK. Сам выбор
/// «настоящий клиент или честная заглушка» делает app-only сборка платформы
/// (PlatformIOS/NXCallPlatformIOS.swift, NXCallIOSMedia.make(callID:)): у неё
/// есть callID и общий протокол, а здесь дублировать вторую фабрику нельзя.
@MainActor
enum NXLiveKitClientFactory {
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
/// EncryptionOptions/BaseKeyProvider, BaseKeyProvider.setKey(keyData:).
///
/// Конформанс к NXCallMediaClient (как и видео-мост) добавляет app-only сборка
/// платформы; здесь — реализация методов, включая ротацию E2EE-ключа.
@MainActor
final class NXLiveKitNativeClient: NSObject {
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
    /// ставит заднюю. Всегда синхронизируется с фактическим устройством
    /// (`CameraCapturer.position`), а не только с намерением.
    private var cameraPosition: AVCaptureDevice.Position = .front

    var isE2EEActive: Bool { e2eeActive }

    /// Поднимает медиаканал. Точка входа моста shim
    /// (PlatformIOS/NXCallPlatformIOS.swift): общий
    /// NXCallMediaClient.connect(...,callID:) пробрасывается сюда.
    /// На iOS callID не участвует в соединении: MLS-ключ привязывается
    /// сырыми байтами `e2eeKey`; параметр нужен общему контракту (Android).
    /// После переноса конформанса сюда shim перестанет быть нужен.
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
                // Устройство могло открыть другую камеру (например, на нём нет
                // фронтальной). Держим намерение = факту, иначе следующий
                // flipCamera()/повторное включение выберут не ту позицию.
                syncCameraPositionFromTrack()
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

    // MARK: - Ротация E2EE-ключа

    /// Ротация E2EE-ключа живого звонка (сменилась MLS-эпоха). Новый материал
    /// пишется в тот же BaseKeyProvider (shared key, индекс 0), комната НЕ
    /// пересоздаётся и звонок не прерывается.
    ///
    /// SDK 2.21.0: `BaseKeyProvider.setKey(keyData:)` в shared-key режиме
    /// копирует байты и делает `index` текущим (KeyProvider.swift,
    /// setKey(keyData:participantId:index:)); отдельного throwing-API нет,
    /// поэтому fail-closed здесь — это проверки состояния до записи: пустой
    /// ключ, комната без E2EE-провайдера или уже отключённая комната дают
    /// ошибку, а не тихий откат на старый ключ.
    ///
    /// После записи SDK пришлёт новое E2EEState.ok уже под новый ключ; до этого
    /// не выдаём E2EE активным (isE2EEActive = false, состояние .inactive).
    /// Короткий обрыв расшифровки в полёте — ожидаемое окно ротации, решение о
    /// судьбе звонка принимает общий слой (см. docs/calls/E2EE.md §7.3).
    func updateE2EEKey(_ key: Data) async throws {
        guard !key.isEmpty else {
            throw NXCallMediaError.failed("E2EE: пустой ключ ротации. Звонок не переключён на незашифрованное медиа.")
        }
        guard room != nil else {
            throw NXCallMediaError.failed("E2EE: комната не подключена — ротировать ключ нечего.")
        }
        guard let provider = e2eeKeyProvider else {
            // Connect без ключа не создаёт провайдер: такую комнату нельзя
            // «дошифровать» на лету, это было бы выдачей DTLS-медиа за E2EE.
            throw NXCallMediaError.failed("E2EE: провайдер ключа не создан — ротация невозможна.")
        }
        // Копию ключа стираем сразу после передачи SDK; в лог/состояние
        // звонка байты не попадают.
        var keyBytes = key
        defer {
            if !keyBytes.isEmpty { keyBytes.resetBytes(in: 0..<keyBytes.count) }
        }
        provider.setKey(keyData: keyBytes)
        e2eeActive = false
        onE2EEStateChange?(.inactive)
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
        cameraPosition = .front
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
            syncCameraPositionFromTrack()
            await refreshLocalVideo()
        } else {
            try await room.localParticipant.setCamera(enabled: false)
            box.localTrack = nil
            onLocalVideoChanged?()
        }
    }

    func flipCamera() async throws {
        guard let room else { throw NXCallMediaError.failed("LiveKit-комната не подключена") }
        // Переключаем камеру внутри уже опубликованного трека. Прежний путь
        // setCamera(false) → setCamera(true, captureOptions:) не работает:
        // при существующей camera-публикации SDK только mute/unmute-ит её и
        // игнорирует новые captureOptions (LocalParticipant.setCamera,
        // LiveKit Swift 2.21.0), поэтому позиция камеры не менялась.
        guard let publication = room.localParticipant.localVideoTracks.first(where: {
            $0.source == .camera
        }), let track = publication.track as? LocalVideoTrack else {
            throw NXCallMediaError.failed("Камера не опубликована: переключать нечего")
        }
        // Выключенная камера (muted) не должна «переворачиваться» запуском
        // захвата в фоне: железо камеры ожило бы, а UI всё ещё показывал
        // «камера выключена». Честная ошибка, состояние не меняется.
        guard !publication.isMuted else {
            throw NXCallMediaError.failed("Камера выключена — включите её, чтобы перевернуть")
        }
        guard let capturer = track.capturer as? CameraCapturer else {
            throw NXCallMediaError.failed("Камера не управляется CameraCapturer: переключение недоступно")
        }
        // Позицию берём у фактического устройства: после reconnect или
        // выбора камеры по умолчанию кэш мог разойтись с реальностью.
        let current = capturer.position
        guard let target = NXLiveKitCameraFlip.target(from: current) else {
            throw NXCallMediaError.failed("Текущая позиция камеры неизвестна: переключение невозможно")
        }
        do {
            // CameraCapturer.set(cameraPosition:) перезапускает захват на
            // устройстве нужной позиции. Публикация, sender и frame cryptor
            // остаются прежними: аудио и E2EE не затрагиваются, звонок не
            // прерывается.
            let switched = try await capturer.set(cameraPosition: target)
            guard switched else {
                throw NXCallMediaError.failed("Камера не переключилась")
            }
            // Успех подтверждаем фактом: устройство должно сообщить новую
            // позицию. Иначе cameraPosition/зеркало не меняем.
            let confirmed = NXLiveKitCameraFlip.resolve(current: current,
                                                        requested: target,
                                                        reported: capturer.position)
            guard confirmed == target else {
                throw NXCallMediaError.failed("Камера осталась в прежней позиции")
            }
            cameraPosition = confirmed
        } catch let error as NXCallMediaError {
            throw error
        } catch {
            throw NXCallMediaError.failed("Не удалось повернуть камеру: \(error.localizedDescription)")
        }
        // Трек тот же, но превью должно перерисоваться/получить сигнал
        // onLocalVideoChanged; публикация не пересоздаётся.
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

    /// Синхронизирует `cameraPosition` с фактическим устройством камеры.
    /// Вызывается после публикации/включения камеры: SDK мог выбрать другую
    /// позицию, если запрошенной камеры на устройстве нет.
    private func syncCameraPositionFromTrack() {
        guard let room,
              let track = room.localParticipant.localVideoTracks
                .first(where: { $0.source == .camera })?
                .track as? LocalVideoTrack,
              let capturer = track.capturer as? CameraCapturer else { return }
        let actual = capturer.position
        if actual == .front || actual == .back {
            cameraPosition = actual
        }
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
        case .ok, .key_ratcheted:
            Task { @MainActor [weak self] in
                guard let self, room === self.room, !self.e2eeActive else { return }
                self.e2eeActive = true
                self.onE2EEStateChange?(.active)
            }
        case .missing_key, .encryption_failed, .decryption_failed, .internal_error:
            // Только имя состояния и сторона публикации: ни ключа, ни key
            // material в лог не попадает. Сторона важна для диагностики:
            // локальный encryptor и удалённый decryptor ломаются по-разному.
            let scope = trackPublication is LocalTrackPublication ? "local" : "remote"
            let reason = "\(state.toString()) (\(scope))"
            NXCallMediaLog.error("e2ee state: \(reason)")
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
