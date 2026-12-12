//
//  CallAudioSession.swift
//  NEXUS
//
//  Единственный владелец AVAudioSession на время звонка. CallKit активирует
//  и деактивирует сессию сам, поэтому LiveKit SDK переводится в ручной режим:
//    * AVAudioSession категорию/режим настраиваем мы, а не SDK;
//    * аудиодвижок LiveKit разрешён только внутри окна
//      provider(_:didActivate:) … provider(_:didDeactivate:) —
//      NXCallAudioEngineBridge.setEngineAvailable(.default/.none);
//    * без системного экрана (CallKit недоступен или отчёт не удался) сессию
//      активируем сами и так же сами освобождаем.
//
//  Почему это важно: если SDK сам активирует сессию раньше CallKit, звук
//  звонка глохнет или уходит в разговорный динамик мимо системного экрана,
//  а на заблокированном устройстве звонок может остаться без звука вовсе.
//  Схема взята из README LiveKit 2.21.0 («Integration with CallKit») и
//  примера livekit-examples/swift-example-collection/callkit.
//
//  Класс работает только на главном потоке (как и CallKit): все методы
//  вызываются с main, уведомления AVAudioSession доставляются на main queue.
//

import Foundation

/// Что сервис звонка ждёт от аудиосеанса. Протокол существует ради тестов:
/// машину звонка можно прогнать без CallKit, AVAudioSession и живого LiveKit.
/// На платформах без AVFoundation остаётся no-op реализация с тем же API.
@MainActor
protocol NXCallAudioSessionDriving: AnyObject {
    /// Живое окно CallKit (didActivate…didDeactivate).
    var isCallKitAudioActive: Bool { get }
    /// Аудиосессия активирована и LiveKit-движку разрешено играть/писать:
    /// либо окном CallKit, либо ручной активацией без системного экрана.
    var isMediaAudioReady: Bool { get }
    var currentRoute: NXCallAudioRoute { get }
    var onRouteChange: (@MainActor (NXCallAudioRoute) -> Void)? { get set }
    var onInterruption: (@MainActor (NXCallAudioInterruption) -> Void)? { get set }

    /// Настраивает категорию/режим до отчёта CallKit. Не активирует сессию.
    func prepareForCall(isVideo: Bool)
    /// CallKit активировал сессию: только здесь разрешаем движок LiveKit.
    func callKitDidActivate(isVideo: Bool)
    /// CallKit забрал сессию (конец звонка или прерывание).
    func callKitDidDeactivate()
    /// Резервный путь без активного CallKit: настраиваем и активируем сессию
    /// сами, движок разрешаем; при ошибке бросаем — звонок не изображаем.
    func activateForMedia(isVideo: Bool) throws
    /// Освобождает сессию, если её активировал сам сервис; сессию,
    /// активированную CallKit, освобождает система.
    func deactivateForMedia()
    @discardableResult func refreshRoute() -> NXCallAudioRoute
    /// Переключение динамик/разговорный динамик/внешнее устройство.
    /// Возвращает фактический маршрут после переключения.
    @discardableResult func setSpeaker(enabled: Bool) throws -> NXCallAudioRoute
}

#if canImport(AVFoundation) && canImport(CallKit) && os(iOS)

import AVFoundation
import CallKit

@MainActor
final class NXCallAudioSession: NXCallAudioSessionDriving {
    static let shared = NXCallAudioSession()

    private(set) var isCallKitAudioActive = false
    private(set) var currentRoute: NXCallAudioRoute = .receiver
    var onRouteChange: (@MainActor (NXCallAudioRoute) -> Void)?
    var onInterruption: (@MainActor (NXCallAudioInterruption) -> Void)?

    private let session = AVAudioSession.sharedInstance()
    /// Вид текущего звонка: от него зависит маршрут по умолчанию
    /// (видео — динамик, аудио — разговорный динамик).
    private var isVideo = false
    /// Сессию активировал сам сервис, а не CallKit.
    private var manuallyActivated = false
    /// Пользователь явно попросил динамик; внешнее устройство при подключении
    /// всё равно важнее принудительного динамика.
    private var wantsSpeaker = false
    /// Защита от рекурсии: overrideOutputAudioPort сам присылает routeChange.
    private var isAdjustingRoute = false
    private var observers: [NSObjectProtocol] = []
    private var observersInstalled = false

    private init() {}

    var isMediaAudioReady: Bool { isCallKitAudioActive || manuallyActivated }

    // MARK: - Подготовка и активация

    func prepareForCall(isVideo: Bool) {
        self.isVideo = isVideo
        installObserversIfNeeded()
        // Переводим SDK в ручной режим ДО первого connect: иначе LiveKit сам
        // активирует сессию и сломает тайминг окна CallKit. Движок при этом
        // обязан молчать, пока окно не открылось; если он уже разрешён
        // (повторный prepare во время живого звонка), не гасим звук.
        NXCallAudioEngineBridge.prepareForApplicationManagedSession()
        if !isMediaAudioReady {
            NXCallAudioEngineBridge.setEngineAvailable(false)
        }
        configureCategory()
        updateRoute(notify: true)
    }

    func callKitDidActivate(isVideo: Bool) {
        self.isVideo = isVideo
        isCallKitAudioActive = true
        manuallyActivated = false
        installObserversIfNeeded()
        configureCategory()
        NXCallAudioEngineBridge.setEngineAvailable(true)
        applyDefaultRoute()
        updateRoute(notify: true)
    }

    func callKitDidDeactivate() {
        isCallKitAudioActive = false
        manuallyActivated = false
        wantsSpeaker = false
        NXCallAudioEngineBridge.setEngineAvailable(false)
        NXCallAudioEngineBridge.setSpeakerPreferred(false)
        // CallKit уже деактивировал сессию; повторный setActive(false) Apple
        // делать не рекомендует. Достаточно снять наш override маршрута.
        try? session.overrideOutputAudioPort(.none)
        updateRoute(notify: true)
    }

    func activateForMedia(isVideo: Bool) throws {
        self.isVideo = isVideo
        installObserversIfNeeded()
        NXCallAudioEngineBridge.prepareForApplicationManagedSession()
        configureCategory()
        if !isCallKitAudioActive {
            try session.setActive(true)
            manuallyActivated = true
        }
        NXCallAudioEngineBridge.setEngineAvailable(true)
        applyDefaultRoute()
        updateRoute(notify: true)
    }

    func deactivateForMedia() {
        NXCallAudioEngineBridge.setEngineAvailable(false)
        NXCallAudioEngineBridge.setSpeakerPreferred(false)
        wantsSpeaker = false
        try? session.overrideOutputAudioPort(.none)
        if manuallyActivated {
            manuallyActivated = false
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
        }
        updateRoute(notify: true)
    }

    // MARK: - Маршрут

    @discardableResult
    func refreshRoute() -> NXCallAudioRoute {
        updateRoute(notify: false)
        return currentRoute
    }

    @discardableResult
    func setSpeaker(enabled: Bool) throws -> NXCallAudioRoute {
        guard isMediaAudioReady else {
            throw NXCallMediaError.failed("Аудиосеанс ещё не активирован: переключать маршрут нечего.")
        }
        do {
            try session.overrideOutputAudioPort(enabled ? .speaker : .none)
        } catch {
            throw NXCallMediaError.failed("Не удалось переключить маршрут звука: \(error.localizedDescription)")
        }
        wantsSpeaker = enabled
        NXCallAudioEngineBridge.setSpeakerPreferred(enabled)
        updateRoute(notify: true)
        return currentRoute
    }

    /// Маршрут по умолчанию: видео — динамик, аудио — разговорный динамик.
    /// Подключённая гарнитура важнее: если внешнее устройство уже есть,
    /// принудительный динамик не включаем, иначе человек не услышит звонок
    /// там, где ожидает.
    private func applyDefaultRoute() {
        guard isMediaAudioReady else { return }
        let external = mappedRoute().isExternal
        let wantSpeaker = !external && isVideo
        wantsSpeaker = wantSpeaker
        isAdjustingRoute = true
        do {
            try session.overrideOutputAudioPort(wantSpeaker ? .speaker : .none)
        } catch {
            NXCallLog.error("call audio route: \(error.localizedDescription)")
        }
        isAdjustingRoute = false
        NXCallAudioEngineBridge.setSpeakerPreferred(wantSpeaker)
    }

    private func configureCategory() {
        do {
            // .voiceChat включает эхоподавление/AGC — это звонок, а не плеер.
            // .defaultToSpeaker не ставим: маршрут выбираем override-ом, иначе
            // вернуть разговорный динамик видеозвонка было бы невозможно.
            try session.setCategory(.playAndRecord,
                                    mode: .voiceChat,
                                    options: [.allowBluetoothHFP])
        } catch {
            NXCallLog.error("call audio category: \(error.localizedDescription)")
        }
    }

    private func mappedRoute() -> NXCallAudioRoute {
        Self.route(for: session.currentRoute.outputs.first?.portType)
    }

    private func updateRoute(notify: Bool) {
        currentRoute = mappedRoute()
        if notify { onRouteChange?(currentRoute) }
    }

    private static func route(for portType: AVAudioSession.Port?) -> NXCallAudioRoute {
        guard let portType else { return .unknown }
        switch portType {
        case .builtInReceiver: return .receiver
        case .builtInSpeaker: return .speaker
        case .bluetoothHFP, .bluetoothLE, .bluetoothA2DP: return .bluetooth
        case .headphones, .headsetMic: return .headphones
        case .carAudio: return .carAudio
        default: return .unknown
        }
    }

    // MARK: - Наблюдения

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main) { [weak self] notification in
                // Значения вытаскиваем сразу: Notification не обязан пережить
                // переход на main-актора.
                let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
                Task { @MainActor in
                    self?.handleInterruption(typeRaw: typeRaw, optionsRaw: optionsRaw)
                }
            })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main) { [weak self] notification in
                let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                Task { @MainActor in
                    self?.handleRouteChange(reasonRaw: reasonRaw)
                }
            })
        // Медиасервисы iOS могут быть перезапущены (очень редко): без
        // обработки сессия осталась бы в прежнем состоянии, а звука не было.
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main) { [weak self] _ in
                Task { @MainActor in self?.recoverAfterMediaServicesReset() }
            })
    }

    private func handleInterruption(typeRaw: UInt?, optionsRaw: UInt?) {
        guard let typeRaw,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            onInterruption?(.began)
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw ?? 0)
            let shouldResume = options.contains(.shouldResume)
            if shouldResume, manuallyActivated {
                // Без CallKit сессию возвращаем сами; с CallKit её вернёт
                // система и вызовет provider(_:didActivate:).
                do {
                    try session.setActive(true)
                } catch {
                    NXCallLog.error("call audio resume: \(error.localizedDescription)")
                }
                NXCallAudioEngineBridge.setEngineAvailable(true)
            }
            updateRoute(notify: true)
            onInterruption?(.ended(shouldResume: shouldResume))
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reasonRaw: UInt?) {
        guard isMediaAudioReady else {
            updateRoute(notify: true)
            return
        }
        let reason: AVAudioSession.RouteChangeReason? = reasonRaw.flatMap {
            AVAudioSession.RouteChangeReason(rawValue: $0)
        }
        let previous = currentRoute
        let mapped = mappedRoute()
        if !isAdjustingRoute {
            // Подключили гарнитуру/наушники — система важнее нашего
            // принудительного динамика. Bluetooth определяется и по доступным
            // входам: при активном override его нет в currentRoute.
            let yieldedToExternal = mapped.isExternal
                || (reason == .newDeviceAvailable && hasExternalInput())
            if yieldedToExternal {
                if wantsSpeaker {
                    wantsSpeaker = false
                    isAdjustingRoute = true
                    try? session.overrideOutputAudioPort(.none)
                    isAdjustingRoute = false
                }
            } else if reason == .oldDeviceUnavailable, previous.isExternal {
                // Вынули наушники / отключили гарнитуру: возвращаем внятный
                // маршрут по умолчанию, а не «в никуда».
                wantsSpeaker = isVideo
                isAdjustingRoute = true
                do {
                    try session.overrideOutputAudioPort(isVideo ? .speaker : .none)
                } catch {
                    NXCallLog.error("call audio route fallback: \(error.localizedDescription)")
                }
                isAdjustingRoute = false
            }
        }
        updateRoute(notify: true)
    }

    /// Есть ли внешнее устройство ввода (Bluetooth/проводная гарнитура/авто).
    /// Нужно, чтобы подключение гарнитуры забирало звук у принудительного
    /// динамика так же, как это делает обычный телефонный звонок.
    private func hasExternalInput() -> Bool {
        (session.availableInputs ?? []).contains { input in
            switch input.portType {
            case .bluetoothHFP, .bluetoothLE, .headphones, .headsetMic, .carAudio:
                return true
            default:
                return false
            }
        }
    }

    private func recoverAfterMediaServicesReset() {
        guard isMediaAudioReady else { return }
        configureCategory()
        NXCallAudioEngineBridge.setEngineAvailable(true)
        applyDefaultRoute()
        updateRoute(notify: true)
    }
}

#else

/// Платформа без AVFoundation/CallKit (Skip/Android, урезанные сборки).
/// Методы действительно ничего не делают, но и не выдают себя за звук:
/// сервис звонка на такой платформе не сможет поднять медиа и завершит его
/// честной ошибкой.
@MainActor
final class NXCallAudioSession: NXCallAudioSessionDriving {
    static let shared = NXCallAudioSession()

    private(set) var isCallKitAudioActive = false
    var isMediaAudioReady: Bool { false }
    private(set) var currentRoute: NXCallAudioRoute = .unknown
    var onRouteChange: (@MainActor (NXCallAudioRoute) -> Void)?
    var onInterruption: (@MainActor (NXCallAudioInterruption) -> Void)?

    private init() {}

    func prepareForCall(isVideo: Bool) {}
    func callKitDidActivate(isVideo: Bool) {}
    func callKitDidDeactivate() {}

    func activateForMedia(isVideo: Bool) throws {
        throw NXCallMediaError.unavailable("AVAudioSession недоступен на этой платформе: аудиозвонок невозможен.")
    }

    func deactivateForMedia() {}
    @discardableResult func refreshRoute() -> NXCallAudioRoute { .unknown }
    @discardableResult func setSpeaker(enabled: Bool) throws -> NXCallAudioRoute {
        throw NXCallMediaError.unavailable("Маршрут звука недоступен на этой платформе.")
    }
}

#endif
