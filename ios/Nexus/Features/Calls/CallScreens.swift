//
//  CallScreens.swift
//  NEXUS
//
//  Экраны звонка поверх всего приложения: входящий, исходящий/соединение,
//  активный аудио- и видеозвонок, карточка завершения и настоящая ошибка.
//
//  Правила оформления те же, что у остального приложения (NXColor/NXFont),
//  но палитра звонка отдельная: это модальный слой, ему нужен контраст.
//  Экраны адаптируются к светлой/тёмной теме и к iPhone/iPad (regular size
//  class): на iPad крупнее аватар, шире ряд управления и больше локальное
//  превью.
//
//  Экран ничего не придумывает: если медиа нет, вместо «говорите» будет
//  либо ошибка (фаза failed), либо явная плашка. Таймер длительности
//  появляется только после реального подключения медиа.
//

import SwiftUI

// MARK: - Палитра

private enum CallPalette {
    static let bgTop = Color.nx(light: 0xE2EEFF, dark: 0x0B182B)
    static let bgBottom = Color.nx(light: 0xE7E6FA, dark: 0x191932)
    static let text = Color.nx(light: 0x0E1220, dark: 0xF4F6FB)
    static let textSecondary = Color.nx(light: 0x5B6478, dark: 0x9AA4B8)
    static let control = Color.nx(light: 0xFFFFFF, dark: 0x1B2433)
    static let controlStroke = Color.nx(light: 0x10131C, dark: 0xF5F7FB).opacity(0.08)
    static let end = NXColor.danger
    static let accept = Color.nx(light: 0x14A06A, dark: 0x35D07F)
    static let overlayText = Color.white
}

// MARK: - Медиа: что на самом деле защищает звонок

/// Подпись о шифровании медиа. «E2EE» появляется только после того, как SDK
/// подтвердил шифрование трека (E2EEState.ok): передача ключа сама по себе
/// ещё не доказывает, что медиа шифруется. Пока сервер ключ не выдаёт,
/// подпись честно говорит «E2EE нет».
private func callMediaSecurityLabel(_ session: NXCallSession?) -> String {
    session?.isE2EE == true
        ? "Медиа: WebRTC DTLS-SRTP + E2EE (общий ключ)"
        : "Медиа: WebRTC DTLS-SRTP, E2EE нет"
}

/// Единственная точка, через которую экраны получают профиль собеседника.
/// Gate не отдаёт self-профиль (ошибка «принимающий видит себя звонящим»),
/// держит подтверждённого инициатора через accept/end и показывает нейтральную
/// подпись, пока личность не доказана. Экраны не имеют права читать
/// `session.peer` напрямую.
private extension NXCallIdentityGate {
    func displayPeer(for session: NXCallSession?) -> NXCallPeer {
        peerForDisplay(session?.peer,
                       callID: session?.callID,
                       isCaller: session?.isCaller ?? false)
    }
}

// MARK: - Экран

struct CallScreen: View {
    @ObservedObject private var calls = NXCallService.shared
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var isPad: Bool { sizeClass == .regular }

    var body: some View {
        ZStack {
            CallBackdrop(isVideo: calls.session?.isVideo == true,
                         phase: calls.phase)
                .ignoresSafeArea()

            switch calls.phase {
            case .idle:
                EmptyView()
            case .incoming:
                CallIncomingScreen(isPad: isPad)
            case .outgoing, .connecting:
                CallOutgoingScreen(isPad: isPad)
            case .active:
                CallActiveScreen(isPad: isPad)
            case .ended:
                CallEndedScreen(isPad: isPad)
            case .failed:
                CallFailureScreen(isPad: isPad)
            }
        }
        .statusBarHidden(true)
    }
}

// MARK: - Фон

private struct CallBackdrop: View {
    let isVideo: Bool
    let phase: NXCallPhase

    var body: some View {
        ZStack {
            if isVideo && (phase == .active || phase == .connecting) {
                // Видео всегда смотрится на чёрном: цветной фон вокруг
                // видеокадра — это «дизайн поверх человека», так не делаем.
                Color.black
            } else {
                LinearGradient(colors: [CallPalette.bgTop, CallPalette.bgBottom],
                               startPoint: .top,
                               endPoint: .bottom)
                RadialGradient(colors: [NXColor.accent.opacity(0.24), .clear],
                               center: .topLeading,
                               startRadius: 10,
                               endRadius: 520)
            }
        }
    }
}

// MARK: - Общие детали

private struct CallCaption: View {
    let text: String
    var color: Color = CallPalette.textSecondary

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 11.5, weight: .semibold))
            .tracking(1.4)
            .foregroundStyle(color)
            .multilineTextAlignment(.center)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }
}

private struct CallCircleControl: View {
    let icon: String
    let title: String
    var tint: Color = CallPalette.control
    var foreground: Color = CallPalette.text
    var size: CGFloat = 64
    var enabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(tint)
                    Circle()
                        .stroke(CallPalette.controlStroke, lineWidth: 1)
                    Image(systemName: icon)
                        .font(.system(size: size * 0.36, weight: .semibold))
                        .foregroundStyle(foreground)
                }
                .frame(width: size, height: size)
                .shadow(color: Color.black.opacity(0.09), radius: 8, y: 4)
                .opacity(enabled ? 1 : 0.55)

                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(CallPalette.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(minWidth: size + 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

private struct CallControlRow: View {
    let isPad: Bool
    let content: AnyView

    init(isPad: Bool, @ViewBuilder content: () -> some View) {
        self.isPad = isPad
        self.content = AnyView(content())
    }

    var body: some View {
        content
            .frame(maxWidth: isPad ? 560 : .infinity)
            .padding(.horizontal, isPad ? 0 : 14)
    }
}

/// Плашка честного пояснения: нет медиа, не удалось переключить микрофон и
/// т.п. Не заменяет экран ошибки, а дополняет живой звонок.
private struct CallNotice: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
            Text(text)
                .font(.system(size: 12.5, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(CallPalette.text)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(CallPalette.controlStroke, lineWidth: 1)
        }
        .padding(.horizontal, 20)
    }
}

/// Аватар с мягким «дыханием» для входящего/исходящего.
private struct CallAvatar: View {
    let peer: NXCallPeer
    let size: CGFloat
    var pulsing: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animate = false

    var body: some View {
        ZStack {
            if pulsing && NXSettings.animations && !reduceMotion {
                Circle()
                    .fill(NXColor.accent.opacity(0.16))
                    .frame(width: size * 1.18, height: size * 1.18)
                    .scaleEffect(animate ? 1.06 : 0.94)
                    .opacity(animate ? 0.5 : 0.9)
                    .animation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true),
                               value: animate)
            }

            // Пока личность не подтверждена, аватар нейтральный: инициалы
            // чужого (или собственного) профиля сюда попасть не должны.
            AvatarView(name: peer.isKnownName ? peer.displayName : "",
                       size: size,
                       url: peer.isKnownName ? peer.avatarURL : nil)
                .overlay { Circle().stroke(Color.white.opacity(0.64), lineWidth: 3) }
                .shadow(color: NXColor.accent.opacity(0.24), radius: 20, y: 10)
        }
        .onAppear { animate = true }
    }
}

private struct CallPeerTitle: View {
    let peer: NXCallPeer
    var unknownTitle: String = "Входящий звонок"

    private var title: String {
        peer.isKnownName ? peer.displayName : unknownTitle
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(CallPalette.text)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                if peer.verified {
                    NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 26))
                }
            }
            if let handle = peer.handle, peer.isKnownName {
                Text(handle)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(CallPalette.textSecondary)
            }
        }
        .padding(.horizontal, 24)
    }
}

/// Показывает реальное состояние медиа: «подключаем», «только сигналинг»
/// и т.п. В активном звонке медиа уже подключено, поэтому там этой строки нет.
private struct CallMediaLine: View {
    let media: NXCallMediaState

    var body: some View {
        if let label = media.shortLabel {
            HStack(spacing: 6) {
                if media == .connecting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(CallPalette.textSecondary)
                }
                Text(label)
                    .font(.system(size: 12.5))
                    .foregroundStyle(CallPalette.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }
            .padding(.horizontal, 24)
        }
    }
}

// MARK: - Входящий

private struct CallIncomingScreen: View {
    @ObservedObject private var calls = NXCallService.shared
    /// Профиль звонящего: только подтверждённый инициатор, никогда self.
    @ObservedObject private var identity = NXCallIdentityGate.shared
    let isPad: Bool

    private var session: NXCallSession? { calls.session }
    private var displayPeer: NXCallPeer { identity.displayPeer(for: session) }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)

            VStack(spacing: 18) {
                CallCaption(text: incomingCaption)

                CallAvatar(peer: displayPeer,
                           size: isPad ? 168 : 124,
                           pulsing: true)

                CallPeerTitle(peer: displayPeer,
                              unknownTitle: "Входящий звонок")

                if let notice = session?.notice {
                    CallNotice(text: notice)
                }

                CallMediaLine(media: session?.media ?? .pending)
            }

            Spacer(minLength: 24)

            CallControlRow(isPad: isPad) {
                HStack(spacing: isPad ? 72 : 40) {
                    CallCircleControl(icon: "phone.down.fill",
                                      title: "Отклонить",
                                      tint: CallPalette.end,
                                      foreground: .white,
                                      size: isPad ? 74 : 64,
                                      enabled: !calls.isWorking) {
                        Haptics.tap()
                        calls.rejectIncoming()
                    }

                    CallCircleControl(icon: session?.isVideo == true ? "video.fill" : "phone.fill",
                                      title: "Ответить",
                                      tint: CallPalette.accept,
                                      foreground: .white,
                                      size: isPad ? 74 : 64,
                                      enabled: !calls.isWorking) {
                        Haptics.success()
                        calls.acceptIncoming()
                    }
                }
            }

            if calls.isWorking {
                ProgressView()
                    .tint(CallPalette.textSecondary)
                    .padding(.top, 14)
            } else if let remaining = ringRemaining {
                Text("Истекает через \(remaining) с")
                    .font(.system(size: 11.5))
                    .foregroundStyle(CallPalette.textSecondary)
                    .padding(.top, 14)
            }

            Text(callMediaSecurityLabel(session))
                .font(.system(size: 10.5))
                .foregroundStyle(CallPalette.textSecondary.opacity(0.85))
                .padding(.top, 12)
                .padding(.bottom, 22)
        }
        .padding(.horizontal, 16)
    }

    private var incomingCaption: String {
        session?.isVideo == true ? "Входящий видеозвонок" : "Входящий аудиозвонок"
    }

    private var ringRemaining: Int? {
        guard let deadline = session?.ringExpiresAt else { return nil }
        let seconds = Int(deadline.timeIntervalSinceNow.rounded(.up))
        guard seconds > 0 else { return nil }
        return min(seconds, 30)
    }
}

// MARK: - Исходящий / соединение

private struct CallOutgoingScreen: View {
    @ObservedObject private var calls = NXCallService.shared
    @ObservedObject private var identity = NXCallIdentityGate.shared
    let isPad: Bool

    private var session: NXCallSession? { calls.session }
    private var isConnecting: Bool { calls.phase == .connecting }
    /// На другом конце — вызываемый. Нейтральная подпись, пока профиль не
    /// подтверждён; self-профиль сюда не попадает.
    private var displayPeer: NXCallPeer { identity.displayPeer(for: session) }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)

            VStack(spacing: 18) {
                CallCaption(text: isConnecting ? "Соединяем" : outgoingCaption)

                CallAvatar(peer: displayPeer,
                           size: isPad ? 168 : 124,
                           pulsing: !isConnecting)

                CallPeerTitle(peer: displayPeer,
                              unknownTitle: "Звонок")

                HStack(spacing: 8) {
                    if calls.isWorking || isConnecting {
                        ProgressView()
                            .controlSize(.small)
                            .tint(CallPalette.textSecondary)
                    }
                    Text(statusText)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(CallPalette.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 24)

                if isConnecting {
                    CallMediaLine(media: session?.media ?? .pending)
                }

                if let notice = session?.notice {
                    CallNotice(text: notice)
                }
            }

            Spacer(minLength: 24)

            CallControlRow(isPad: isPad) {
                CallCircleControl(icon: "phone.down.fill",
                                  title: isConnecting ? "Завершить" : "Отменить",
                                  tint: CallPalette.end,
                                  foreground: .white,
                                  size: isPad ? 74 : 64,
                                  enabled: !calls.isWorking) {
                    Haptics.tap()
                    if isConnecting {
                        calls.endActiveCall()
                    } else {
                        calls.cancelOutgoing()
                    }
                }
            }

            Text(callMediaSecurityLabel(session))
                .font(.system(size: 10.5))
                .foregroundStyle(CallPalette.textSecondary.opacity(0.85))
                .padding(.top, 22)
                .padding(.bottom, 22)
        }
        .padding(.horizontal, 16)
    }

    private var outgoingCaption: String {
        session?.isVideo == true ? "Исходящий видеозвонок" : "Исходящий аудиозвонок"
    }

    private var statusText: String {
        if isConnecting { return "Собеседник принял звонок, поднимаем медиа" }
        if calls.isWorking { return "Создаём звонок на сервере…" }
        if session?.callID == nil { return "Соединяемся с сервером…" }
        return "Вызываем…"
    }
}

// MARK: - Активный звонок

private struct CallActiveScreen: View {
    @ObservedObject private var calls = NXCallService.shared
    let isPad: Bool

    private var session: NXCallSession? { calls.session }

    var body: some View {
        if session?.isVideo == true {
            CallActiveVideoScreen(isPad: isPad, session: session)
        } else {
            CallActiveAudioScreen(isPad: isPad, session: session)
        }
    }
}

private struct CallActiveAudioScreen: View {
    @ObservedObject private var calls = NXCallService.shared
    @ObservedObject private var identity = NXCallIdentityGate.shared
    let isPad: Bool
    let session: NXCallSession?

    /// Инициатор для входящего и вызываемый для исходящего — через gate, чтобы
    /// accept/end не подменили звонящего и self-профиль не появился.
    private var displayPeer: NXCallPeer { identity.displayPeer(for: session) }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)

            CallCaption(text: "Звонок идёт")

            CallAvatar(peer: displayPeer,
                       size: isPad ? 180 : 132,
                       pulsing: false)
                .padding(.top, 26)

            CallPeerTitle(peer: displayPeer,
                          unknownTitle: session?.isCaller == false ? "Входящий звонок" : "Звонок")
                .padding(.top, 20)

            Text(timerText)
                .font(.system(size: isPad ? 40 : 32, weight: .medium, design: .monospaced))
                .foregroundStyle(CallPalette.text)
                .tracking(1)
                .padding(.top, 10)
                .accessibilityLabel("Длительность звонка")

            if let notice = session?.notice {
                CallNotice(text: notice)
                    .padding(.top, 16)
            }

            Spacer(minLength: 24)

            CallControlRow(isPad: isPad) {
                HStack(spacing: isPad ? 46 : 30) {
                    CallCircleControl(icon: muted ? "mic.slash.fill" : "mic.fill",
                                      title: muted ? "Включить микрофон" : "Микрофон",
                                      tint: muted ? CallPalette.text : CallPalette.control,
                                      foreground: muted ? CallPalette.bgTop : CallPalette.text,
                                      size: isPad ? 70 : 60,
                                      enabled: calls.mediaConnected) {
                        calls.toggleMute()
                    }

                    CallCircleControl(icon: speakerIcon,
                                      title: speakerTitle,
                                      tint: speaker ? NXColor.accent.opacity(0.22) : CallPalette.control,
                                      foreground: CallPalette.text,
                                      size: isPad ? 70 : 60,
                                      enabled: calls.mediaConnected) {
                        calls.toggleSpeaker()
                    }

                    CallCircleControl(icon: "phone.down.fill",
                                      title: "Завершить",
                                      tint: CallPalette.end,
                                      foreground: .white,
                                      size: isPad ? 70 : 60,
                                      enabled: !calls.isWorking) {
                        Haptics.tap()
                        calls.endActiveCall()
                    }
                }
            }

            Text(callMediaSecurityLabel(session))
                .font(.system(size: 10.5))
                .foregroundStyle(CallPalette.textSecondary.opacity(0.85))
                .padding(.top, 22)
                .padding(.bottom, 22)
        }
        .padding(.horizontal, 16)
    }

    private var muted: Bool { session?.isMuted ?? false }
    private var speaker: Bool { session?.audioRoute == .speaker }
    private var route: NXCallAudioRoute { session?.audioRoute ?? .unknown }

    /// Кнопка показывает фактический маршрут: Bluetooth/наушники — не
    /// «выключенный динамик», а отдельное устройство вывода.
    private var speakerIcon: String {
        switch route {
        case .speaker: return "speaker.wave.3.fill"
        case .receiver: return "speaker.slash.fill"
        case .bluetooth, .headphones: return "headphones"
        case .carAudio: return "car.fill"
        case .unknown: return "speaker.wave.2.fill"
        }
    }

    private var speakerTitle: String { route.shortTitle }

    private var timerText: String {
        let seconds = session?.duration() ?? calls.elapsed
        return NXCallText.duration(seconds)
    }
}

private struct CallActiveVideoScreen: View {
    @ObservedObject private var calls = NXCallService.shared
    @ObservedObject private var identity = NXCallIdentityGate.shared
    let isPad: Bool
    let session: NXCallSession?

    private var displayPeer: NXCallPeer { identity.displayPeer(for: session) }

    var body: some View {
        ZStack {
            remoteLayer

            // Затемнение сверху и снизу: текст и кнопки должны читаться на
            // любом видеокадре, а не только на тёмном.
            LinearGradient(colors: [Color.black.opacity(0.55),
                                    Color.black.opacity(0.12),
                                    Color.black.opacity(0.12),
                                    Color.black.opacity(0.72)],
                           startPoint: .top,
                           endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)

                if let notice = session?.notice {
                    CallNotice(text: notice)
                        .padding(.bottom, 12)
                }

                controls
                Text(callMediaSecurityLabel(session))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.white.opacity(0.62))
                    .padding(.top, 14)
                    .padding(.bottom, 18)
            }
            .padding(.horizontal, isPad ? 28 : 14)

            localPreview
        }
    }

    // MARK: Видео

    private var remoteLayer: some View {
        Group {
            if let remote = calls.remoteVideoView() {
                remote
            } else {
                placeholder
            }
        }
        .ignoresSafeArea()
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x191932), Color(hex: 0x0B1220)],
                           startPoint: .topLeading,
                           endPoint: .bottomTrailing)
            VStack(spacing: 16) {
                AvatarView(name: displayPeer.isKnownName ? displayPeer.displayName : "NEXUS",
                           size: isPad ? 140 : 108,
                           url: displayPeer.isKnownName ? displayPeer.avatarURL : nil)
                Text(remoteHint)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 30)
            }
        }
    }

    private var remoteHint: String {
        calls.hasRemoteVideo ? "Видео подключается…" : "Ожидаем видео собеседника"
    }

    private var localPreview: some View {
        VStack {
            HStack {
                Spacer()
                if let local = calls.localVideoView() {
                    local
                        .frame(width: isPad ? 220 : 112, height: isPad ? 168 : 150)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(Color.white.opacity(0.28), lineWidth: 1)
                        }
                        .shadow(color: Color.black.opacity(0.35), radius: 16, x: 0, y: 8)
                        .scaleEffect(x: (session?.isFrontCamera ?? true) ? -1 : 1, y: 1)
                        .padding(.top, isPad ? 74 : 56)
                        .padding(.trailing, isPad ? 20 : 14)
                } else if session?.isCameraOn == true {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                        .overlay {
                            VStack(spacing: 6) {
                                Image(systemName: "video.slash")
                                    .font(.system(size: 18, weight: .semibold))
                                Text("Нет камеры")
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                            .foregroundStyle(Color.white.opacity(0.6))
                        }
                        .frame(width: isPad ? 220 : 112, height: isPad ? 168 : 150)
                        .padding(.top, isPad ? 74 : 56)
                        .padding(.trailing, isPad ? 20 : 14)
                }
            }
            Spacer()
        }
    }

    // MARK: Верх и низ

    private var topBar: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(displayPeer.isKnownName ? displayPeer.displayName : "Звонок")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(CallPalette.overlayText)
                        .lineLimit(1)
                    if displayPeer.verified, displayPeer.isKnownName {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                    }
                }
                HStack(spacing: 6) {
                    Circle()
                        .fill(CallPalette.accept)
                        .frame(width: 6, height: 6)
                    Text(timerText)
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.85))
                }
            }
            Spacer(minLength: 8)
            if calls.mediaConnected {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.6))
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(NXColor.warning)
            }
        }
        .padding(.horizontal, isPad ? 0 : 4)
        .padding(.top, isPad ? 22 : 10)
    }

    private var controls: some View {
        HStack(spacing: isPad ? 40 : 26) {
            CallCircleControl(icon: "arrow.triangle.2.circlepath.camera",
                              title: "Повернуть",
                              tint: Color.white.opacity(0.16),
                              foreground: .white,
                              size: isPad ? 66 : 56,
                              enabled: calls.mediaConnected) {
                calls.flipCamera()
            }

            CallCircleControl(icon: (session?.isMuted ?? false) ? "mic.slash.fill" : "mic.fill",
                              title: (session?.isMuted ?? false) ? "Включить микрофон" : "Микрофон",
                              tint: (session?.isMuted ?? false) ? Color.white : Color.white.opacity(0.16),
                              foreground: (session?.isMuted ?? false) ? Color.black : Color.white,
                              size: isPad ? 66 : 56,
                              enabled: calls.mediaConnected) {
                calls.toggleMute()
            }

            CallCircleControl(icon: (session?.isCameraOn ?? true) ? "video.fill" : "video.slash.fill",
                              title: (session?.isCameraOn ?? true) ? "Камера" : "Включить камеру",
                              tint: (session?.isCameraOn ?? true) ? Color.white.opacity(0.16) : Color.white,
                              foreground: (session?.isCameraOn ?? true) ? Color.white : Color.black,
                              size: isPad ? 66 : 56,
                              enabled: calls.mediaConnected) {
                calls.toggleCamera()
            }

            CallCircleControl(icon: "phone.down.fill",
                              title: "Завершить",
                              tint: CallPalette.end,
                              foreground: .white,
                              size: isPad ? 66 : 56,
                              enabled: !calls.isWorking) {
                Haptics.tap()
                calls.endActiveCall()
            }
        }
        .frame(maxWidth: isPad ? 620 : .infinity)
    }

    private var timerText: String {
        let seconds = session?.duration() ?? calls.elapsed
        return NXCallText.duration(seconds)
    }
}

// MARK: - Завершено

private struct CallEndedScreen: View {
    @ObservedObject private var calls = NXCallService.shared
    let isPad: Bool

    private var session: NXCallSession? { calls.session }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 16) {
                ZStack {
                    Circle()
                        .fill(NXColor.accentSoft)
                    Image(systemName: icon)
                        .font(.system(size: isPad ? 34 : 28, weight: .semibold))
                        .foregroundStyle(NXColor.accent)
                }
                .frame(width: isPad ? 96 : 76, height: isPad ? 96 : 76)

                Text(NXCallText.endTitle(session ?? placeholderSession))
                    .font(.system(size: isPad ? 26 : 22, weight: .bold))
                    .foregroundStyle(CallPalette.text)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                if let subtitle = subtitle {
                    Text(subtitle)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(CallPalette.textSecondary)
                }
            }

            Spacer()

            Button {
                calls.dismiss()
            } label: {
                Text("Закрыть")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(CallPalette.text)
                    .frame(maxWidth: isPad ? 380 : .infinity)
                    .frame(height: 52)
                    .background(CallPalette.control,
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(CallPalette.controlStroke, lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .padding(.bottom, 22)
        }
    }

    private var icon: String {
        let isCaller = session?.isCaller ?? true
        switch (session?.endReason ?? "").lowercased() {
        case "timeout": return isCaller ? "phone.arrow.up.right" : "phone.arrow.down.left"
        case "declined": return "phone.down"
        case "canceled", "cancelled": return "phone.down"
        case "busy": return "phone.down"
        default: return "phone.down"
        }
    }

    private var subtitle: String? {
        if let duration = NXCallText.endSubtitle(session ?? placeholderSession) {
            return duration
        }
        return session?.isCaller == false ? "Входящий звонок" : nil
    }

    /// Нужен только если карточка осталась без session (защита от гонки при
    /// dismiss): не показываем пустой экран.
    private var placeholderSession: NXCallSession {
        NXCallSession(chatID: nil, kind: .audio, peer: NXCallPeer(name: ""), isCaller: true)
    }
}

// MARK: - Ошибка

private struct CallFailureScreen: View {
    @ObservedObject private var calls = NXCallService.shared
    let isPad: Bool

    private var failure: NXCallFailure {
        calls.failure ?? NXCallFailure(title: "Звонок не удался",
                                       message: "Сервер не подтвердил звонок.",
                                       retryable: false)
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 16) {
                NXIconTile(systemName: "phone.down.circle",
                           tint: NXColor.danger,
                           size: isPad ? 96 : 80)

                Text(failure.title)
                    .font(.system(size: isPad ? 26 : 22, weight: .bold))
                    .foregroundStyle(CallPalette.text)
                    .multilineTextAlignment(.center)

                Text(failure.message)
                    .font(.system(size: 14))
                    .foregroundStyle(CallPalette.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 28)
            }

            Spacer()

            VStack(spacing: 10) {
                if failure.retryable && calls.canRetry {
                    Button {
                        Haptics.tap()
                        calls.retry()
                    } label: {
                        Text("Повторить")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: isPad ? 380 : .infinity)
                            .frame(height: 52)
                            .background(NXColor.accent,
                                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    calls.dismiss()
                } label: {
                    Text("Закрыть")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(CallPalette.text)
                        .frame(maxWidth: isPad ? 380 : .infinity)
                        .frame(height: 52)
                        .background(CallPalette.control,
                                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(CallPalette.controlStroke, lineWidth: 1)
                        }
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 22)
        }
    }
}
