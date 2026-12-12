//
//  LiveKitClient.swift
//  NEXUS
//
//  Абстракция медиаканала звонка + адаптер LiveKit.
//
//  Почему SDK не подключён к сборке прямо сейчас — ios/CALLS.md, раздел
//  «LiveKit». Коротко: LiveKit Swift SDK ставится только в iOS-приложение
//  (ios/project.yml, SwiftPM) и не может быть добавлен в корневой
//  Package.swift, потому что это Skip-пакет, который собирается ещё и под
//  Android: бинарный LiveKitWebRTC/XCFramework и CallKit-зависимости Android
//  ломают. Без Xcode и без пина версии добавлять пакет в единственный путь
//  сборки iOS-приложения — значит сломать сборку всем, не проверив ни строки.
//
//  Поэтому здесь:
//    * NXLiveKitCallClient — протокол, которым пользуется CallService;
//    * NXUnavailableLiveKitClient — честная заглушка: каждый connect бросает
//      ошибку с причиной, никакой имитации медиа;
//    * NXLiveKitNativeClient — настоящий адаптер, скомпилированный только при
//      `canImport(LiveKit)`. Он использает документированный API SDK v2
//      (Room/VideoView/localParticipant), но требует пина версии и проверки
//      на macOS-раннере; до этого он не участвует в сборке.
//
//  E2EE: сервер звонков в этой итерации не выдаёт прикладной ключ, поэтому
//  медиа защищено только DTLS-SRTP транспорта. UI обязан говорить это прямо
//  (см. CallScreens: «E2EE нет»), а не обещать сквозное шифрование звонка.
//

import Combine
import Foundation
import SwiftUI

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

    func connect(url: URL, token: String, videoEnabled: Bool) async throws
    func disconnect() async
    func setMicrophone(enabled: Bool) async throws
    func setCamera(enabled: Bool) async throws
    func flipCamera() async throws
    /// Маршрут звука: динамик или наушники/разговорный. Требует живого
    /// аудиосеанса, поэтому вызывается только после connect.
    func setSpeaker(enabled: Bool) async throws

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

    func connect(url: URL, token: String, videoEnabled: Bool) async throws {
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

    func setSpeaker(enabled: Bool) async throws {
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
}

// MARK: - Настоящий LiveKit (только при подключённом SDK)

#if canImport(LiveKit)
import AVFoundation
import LiveKit

/// Мост для SwiftUI: SDK отдаёт UIKit `VideoView`, а экраны звонка — SwiftUI.
/// Ссылку на трек держим в наблюдаемом боксе: делегат SDK приходит со своего
/// потока, а `VideoView.track` обязан меняться на главном.
@MainActor
final class NXLiveKitTrackBox: ObservableObject {
    @Published var remoteTrack: VideoTrack?
    @Published var localTrack: VideoTrack?
}

private struct NXLiveKitVideoView: UIViewRepresentable {
    @ObservedObject var box: NXLiveKitTrackBox
    var local: Bool

    func makeUIView(context: Context) -> VideoView {
        let view = VideoView()
        view.isEnabled = true
        return view
    }

    func updateUIView(_ view: VideoView, context: Context) {
        view.track = local ? box.localTrack : box.remoteTrack
    }
}

/// Адаптер LiveKit SDK v2. Включается только при `canImport(LiveKit)`: пока
/// пакет не добавлен в ios/project.yml (см. ios/CALLS.md), этот код не
/// компилируется и не влияет на сборку. Использованы только документированные
/// в README SDK вызовы; при подключении пакета версию нужно запинить и
/// прогнать сборку на macOS-раннере.
@MainActor
final class NXLiveKitNativeClient: NSObject, NXLiveKitCallClient {
    var onStateChange: (@MainActor (NXCallMediaState) -> Void)?
    var onRemoteVideoChanged: (@MainActor () -> Void)?
    var onLocalVideoChanged: (@MainActor () -> Void)?

    private let box = NXLiveKitTrackBox()
    private var room: Room?
    private var remoteView: AnyView?
    private var localView: AnyView?

    func connect(url: URL, token: String, videoEnabled: Bool) async throws {
        guard room == nil else { return }
        onStateChange?(.connecting)
        let room = Room(delegate: self)
        self.room = room
        do {
            try await room.connect(url: url.absoluteString, token: token)
        } catch {
            self.room = nil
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
        if videoEnabled {
            do {
                try await room.localParticipant.setCamera(enabled: true)
                await refreshLocalVideo()
            } catch {
                // Камера не поднялась — это ещё не повод терять аудиозвонок,
                // но и молчать нельзя: сообщаем реальную причину.
                onStateChange?(.connected)
                NXCallMediaLog.error("camera publish: \(error.localizedDescription)")
                box.localTrack = nil
                onLocalVideoChanged?()
                return
            }
        }
        onStateChange?(.connected)
    }

    func disconnect() async {
        await room?.disconnect()
        room = nil
        box.remoteTrack = nil
        box.localTrack = nil
        onRemoteVideoChanged?()
        onLocalVideoChanged?()
    }

    func setMicrophone(enabled: Bool) async throws {
        guard let room = room else { throw NXCallMediaError.failed("LiveKit-комната не подключена") }
        try await room.localParticipant.setMicrophone(enabled: enabled)
    }

    func setCamera(enabled: Bool) async throws {
        guard let room = room else { throw NXCallMediaError.failed("LiveKit-комната не подключена") }
        try await room.localParticipant.setCamera(enabled: enabled)
        await refreshLocalVideo()
    }

    func flipCamera() async throws {
        guard let room = room else { throw NXCallMediaError.failed("LiveKit-комната не подключена") }
        // В SDK v2 позиция камеры задаётся через capture options: сначала
        // выключаем текущую публикацию, затем публикуем с другой камерой.
        try await room.localParticipant.setCamera(enabled: false)
        let options = CameraCaptureOptions(position: .back)
        try await room.localParticipant.setCamera(enabled: true, captureOptions: options)
        await refreshLocalVideo()
    }

    func setSpeaker(enabled: Bool) async throws {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.overrideOutputAudioPort(enabled ? .speaker : .none)
        } catch {
            throw NXCallMediaError.failed("Не удалось переключить звук: \(error.localizedDescription)")
        }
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

    private func refreshLocalVideo() async {
        box.localTrack = room?.localParticipant.localVideoTracks.first?.track as? VideoTrack
        onLocalVideoChanged?()
    }
}

extension NXLiveKitNativeClient: RoomDelegate {
    nonisolated func room(_ room: Room, participant: RemoteParticipant,
                          didSubscribeTrack publication: RemoteTrackPublication) {
        guard let track = publication.track as? VideoTrack else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.box.remoteTrack = track
            self.onRemoteVideoChanged?()
        }
    }

    nonisolated func room(_ room: Room, participant: LocalParticipant,
                          didPublishTrack publication: LocalTrackPublication) {
        guard let track = publication.track as? VideoTrack else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.box.localTrack = track
            self.onLocalVideoChanged?()
        }
    }

    nonisolated func room(_ room: Room, didUpdateConnectionState connectionState: ConnectionState,
                          from oldValue: ConnectionState) {
        guard connectionState == .disconnected else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.onStateChange?(.failed("Соединение с LiveKit потеряно"))
        }
    }
}

/// Лог медиаканала: отдельный namespace, чтобы не смешивать с сетевым логом
/// приложения и не логировать токены.
enum NXCallMediaLog {
    static func error(_ message: String) {
        NexusLog.error("call-media: \(message)")
    }
}
#endif
