//
//  AndroidCallScreen.swift
//  NexusAndroid
//
//  Единственная поверхность звонка на Android. Висит поверх RootView, пока
//  общий NXCallService не вернётся в idle:
//    * входящий звонок (WS call.invite) — «Ответить»/«Отклонить»;
//    * исходящий — «Вызываем…» + «Отменить»;
//    * connecting/active — статус, таймер и кнопки mute/speaker/camera/flip/end;
//    * ended/failed — терминальная карточка с настоящей причиной.
//
//  Никакой собственной фазы/таймера/сервера здесь нет: фаза и сессия — это
//  копия состояния NXCallService из AndroidCallCenter (@Observable-адаптер над
//  NXCallStateObserving). Видео на Android рисует родной
//  `LiveKitCallActivity` (SurfaceViewRenderer), который открывается медиа-
//  клиентом на connecting: пока он на экране, эта карточка под ним и не нужна.
//
//  E2EE в подписи честная: «E2EE» показывается только когда общий сервис
//  подтвердил шифрование (session.isE2EE = SDK E2EEState.OK И верифицированный
//  NXEK-конверт собеседника для установленной эпохи), а не когда ключ просто
//  передали.
//

import Foundation
import SwiftUI
import NexusCore
import NexusCallCore

// Keep call content readable even when a custom chat theme changes its foreground.
private extension NXPalette {
    var callText: Color { Color(hex: isDark ? 0xF4F6FB : 0x0E1220) }
    var callSecondary: Color { Color(hex: isDark ? 0x9AA4B8 : 0x5B6478) }
    var callControl: Color { Color(hex: isDark ? 0x1B2433 : 0xFFFFFF) }
}

struct NXCallScreen: View {
    @Environment(\.nx) var p
    private var calls: AndroidCallCenter { .shared }

    var body: some View {
        if calls.isPresenting {
            ZStack {
                LinearGradient(colors: [Color(hex: p.isDark ? 0x0B182B : 0xE2EEFF),
                                        Color(hex: p.isDark ? 0x191932 : 0xE7E6FA)],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea().onTapGesture {}
                RadialGradient(colors: [p.accent.opacity(0.24), .clear],
                               center: .topLeading, startRadius: 10, endRadius: 520).ignoresSafeArea()
                GeometryReader { geometry in
                    ScrollView {
                        content.padding(.horizontal, 18).padding(.vertical, 16)
                            .frame(maxWidth: 420)
                            .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                    }
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch calls.phase {
        case .incoming: AndroidIncomingCallCard()
        case .outgoing, .connecting: AndroidRingingCallCard()
        case .active: AndroidActiveCallCard()
        case .ended, .failed: AndroidCallTerminalCard()
        case .idle: EmptyView()
        }
    }
}

struct AndroidCallSecurity: View {
    private var calls: AndroidCallCenter { .shared }
    @Environment(\.nx) var p

    var body: some View {
        Text(calls.session?.isE2EE == true
             ? "Медиа: WebRTC DTLS-SRTP + E2EE (общий ключ)"
             : "Медиа: WebRTC DTLS-SRTP, E2EE не подтверждён")
            .font(.system(size: 10.5))
            .foregroundStyle(p.callSecondary)
            .multilineTextAlignment(.center)
    }
}

/// Display only. The shared service still owns expiry and rejection.
struct RingCountdown: View {
    let deadline: Date
    @Environment(\.nx) var p
    @State private var now = Date()

    var body: some View {
        let seconds = min(30, Int(deadline.timeIntervalSince(now).rounded(.up)))
        return Group {
            if seconds > 0 {
                Text("Истекает через \(seconds) с").font(.system(size: 11.5)).foregroundStyle(p.callSecondary)
            }
        }.task(id: deadline) {
            now = Date()
            while now < deadline && !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                now = Date()
            }
        }
    }
}

// MARK: - Входящий звонок

struct AndroidIncomingCallCard: View {
    @Environment(\.nx) var p
    private var calls: AndroidCallCenter { .shared }

    var body: some View {
        VStack(spacing: 16) {
            Text(calls.session?.isVideo == true ? "Входящий видеозвонок" : "Входящий звонок")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(p.callSecondary)

            AndroidCallAvatar(size: 124)

            AndroidCallPeerTitle()

            if let notice = calls.session?.notice {
                Text(notice).font(.system(size: 12.5)).foregroundStyle(p.callSecondary)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 46) {
                AndroidCallAction(icon: "phone.down.fill", title: "Отклонить",
                                  tint: p.danger) {
                    calls.reject()
                }
                AndroidCallAction(icon: "phone.fill", title: "Ответить",
                                  tint: p.online) {
                    calls.accept()
                }
            }
            .padding(.top, 28).disabled(calls.isWorking)
            if calls.isWorking {
                ProgressView().tint(p.callSecondary)
            } else if let deadline = calls.session?.ringExpiresAt {
                RingCountdown(deadline: deadline)
            }
            AndroidCallSecurity()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Исходящий / соединение

struct AndroidRingingCallCard: View {
    @Environment(\.nx) var p
    private var calls: AndroidCallCenter { .shared }

    var body: some View {
        VStack(spacing: 14) {
            Text(calls.session?.isVideo == true ? "Видеозвонок" : "Аудиозвонок")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(p.callSecondary)

            AndroidCallAvatar(size: 124)
            AndroidCallPeerTitle()

            Text(statusText)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(p.callText)
                .multilineTextAlignment(.center)

            if let media = calls.session?.media.shortLabel {
                Text(media)
                    .font(.system(size: 12))
                    .foregroundStyle(p.callSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10)
            }
            if let notice = calls.session?.notice {
                Text(notice)
                    .font(.system(size: 12))
                    .foregroundStyle(p.callSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10)
            }

            AndroidCallAction(icon: "phone.down.fill",
                              title: calls.phase == .outgoing ? "Отменить" : "Завершить",
                              tint: p.danger) {
                calls.hangup()
            }
            .padding(.top, 28).disabled(calls.isWorking)
            AndroidCallSecurity()
        }
        .frame(maxWidth: .infinity)
    }

    private var statusText: String {
        guard let session = calls.session else { return "Соединяемся…" }
        return NXCallText.ringingStatus(session, phase: calls.phase)
    }
}

// MARK: - Активный звонок

struct AndroidActiveCallCard: View {
    @Environment(\.nx) var p
    private var calls: AndroidCallCenter { .shared }

    var body: some View {
        VStack(spacing: 14) {
            AndroidCallAvatar(size: 132)
            AndroidCallPeerTitle()

            Text(NXCallText.duration(calls.elapsed))
                .font(.system(size: 32, weight: .medium, design: .monospaced))
                .accessibilityLabel("Длительность звонка")
                .foregroundStyle(p.callText)

            if let notice = calls.session?.notice {
                Text(notice)
                    .font(.system(size: 12))
                    .foregroundStyle(p.callSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }

            HStack(spacing: calls.session?.isVideo == true ? 6 : 18) {
                AndroidCallToggle(icon: calls.isMuted ? "mic.slash.fill" : "mic.fill",
                                  title: calls.isMuted ? "Микрофон выкл." : "Микрофон",
                                  active: !calls.isMuted) {
                    calls.toggleMute()
                }
                AndroidCallToggle(icon: "speaker.wave.2.fill",
                                  title: calls.session?.audioRoute.shortTitle ?? "Звук",
                                  active: calls.isSpeakerOn) {
                    calls.toggleSpeaker()
                }
                if calls.session?.isVideo == true {
                    AndroidCallToggle(icon: calls.isCameraOn ? "video.fill" : "video.slash.fill",
                                      title: "Камера",
                                      active: calls.isCameraOn) {
                        calls.toggleCamera()
                    }
                    AndroidCallToggle(icon: "arrow.triangle.2.circlepath.camera",
                                      title: "Повернуть",
                                      active: true) {
                        calls.flipCamera()
                    }
                }
            }
            .padding(.top, 2)

            AndroidCallAction(icon: "phone.down.fill", title: "Завершить",
                              tint: p.danger) {
                calls.hangup()
            }
            .padding(.top, 12).disabled(calls.isWorking)
            AndroidCallSecurity()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Терминальная карточка

struct AndroidCallTerminalCard: View {
    @Environment(\.nx) var p
    private var calls: AndroidCallCenter { .shared }

    var body: some View {
        VStack(spacing: 12) {
            if calls.phase == .failed {
                Text(calls.failure?.title ?? "Звонок не удался")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(p.callText)
                    .multilineTextAlignment(.center)
                Text(calls.failure?.message ?? "Звонок завершён с ошибкой.")
                    .font(.system(size: 13))
                    .foregroundStyle(p.callSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 6)
            } else {
                Text(endTitle)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(p.callText)
                    .multilineTextAlignment(.center)
                if let subtitle = endSubtitle {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(p.callSecondary)
                }
            }

            if calls.canRetry {
                Button {
                    calls.retry()
                } label: {
                    Text("Повторить")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(p.accentText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }

            Button {
                calls.dismiss()
            } label: {
                Text("Закрыть")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(p.callText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(p.callControl, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
    }

    private var endTitle: String {
        guard let session = calls.session else { return "Звонок завершён" }
        return NXCallText.endTitle(session)
    }

    private var endSubtitle: String? {
        guard let session = calls.session else { return nil }
        return NXCallText.endSubtitle(session)
    }
}

// MARK: - Общие части

struct AndroidCallAvatar: View {
    var size: CGFloat = 82
    private var calls: AndroidCallCenter { .shared }

    var body: some View {
        NXAvatar(name: calls.peerName, size: size, url: calls.peerAvatarURL)
            .overlay { Circle().stroke(Color.white.opacity(0.64), lineWidth: 3) }
            .shadow(color: Color.black.opacity(0.14), radius: 20, y: 10)
    }
}

struct AndroidCallPeerTitle: View {
    @Environment(\.nx) var p
    private var calls: AndroidCallCenter { .shared }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 5) {
                Text(calls.peerName)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(p.callText)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                if calls.peerVerified {
                    NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 26))
                }
            }
            if let handle = calls.peerHandle {
                Text(handle)
                    .font(.system(size: 13))
                    .foregroundStyle(p.callSecondary)
            }
        }
    }
}

/// Круглая кнопка действия звонка (ответить/отклонить/завершить).
struct AndroidCallAction: View {
    @Environment(\.nx) var p
    let icon: String
    let title: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        VStack(spacing: 7) {
            Button(action: action) {
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 64)
                    .background(tint, in: Circle())
                    .shadow(color: Color.black.opacity(0.09), radius: 8, y: 4)
            }
            .buttonStyle(.plain).accessibilityLabel(Text(title))
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(p.callSecondary)
        }
    }
}

/// Кнопка-toggle звонка (микрофон/динамик/камера/поворот).
struct AndroidCallToggle: View {
    @Environment(\.nx) var p
    let icon: String
    let title: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Button(action: action) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(active ? p.callText : p.callSecondary)
                    .frame(width: 56, height: 56)
                    .background(active ? p.callControl : p.callText.opacity(0.08), in: Circle())
                    .shadow(color: Color.black.opacity(active ? 0.09 : 0), radius: 8, y: 4)
            }
            .buttonStyle(.plain).accessibilityLabel(Text(title))
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(p.callSecondary)
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: 78)
    }
}
