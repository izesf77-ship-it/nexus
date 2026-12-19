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

import SwiftUI
import NexusCore
import NexusCallCore

/// Карточка звонка поверх всего приложения.
struct NXCallScreen: View {
    @Environment(\.nx) var p
    private var calls: AndroidCallCenter { .shared }

    var body: some View {
        if calls.isPresenting {
            ZStack {
                Color.black.opacity(0.55)
                    .ignoresSafeArea()
                    .onTapGesture { /* фон не закрывает звонок: только кнопки */ }

                GeometryReader { geometry in
                    Group {
                        switch calls.phase {
                        case .incoming:
                            AndroidIncomingCallCard()
                        case .outgoing, .connecting:
                            AndroidRingingCallCard()
                        case .active:
                            AndroidActiveCallCard()
                        case .ended, .failed:
                            AndroidCallTerminalCard()
                        case .idle:
                            EmptyView()
                        }
                    }
                    .padding(.horizontal, max(20, (geometry.size.width - 380) / 2))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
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
                .foregroundStyle(p.textSecondary)

            AndroidCallAvatar(size: 82)

            AndroidCallPeerTitle()

            Text("Без общего MLS-ключа медиа не поднимается; E2EE подтвердится после проверки обеих сторон.")
                .font(.system(size: 11.5))
                .foregroundStyle(p.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)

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
            .padding(.top, 4)
        }
        .padding(22)
        .frame(maxWidth: .infinity)
        .background(p.card, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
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
                .foregroundStyle(p.textSecondary)

            AndroidCallAvatar(size: 82)
            AndroidCallPeerTitle()

            Text(statusText)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(p.text)
                .multilineTextAlignment(.center)

            if let media = calls.session?.media.shortLabel {
                Text(media)
                    .font(.system(size: 12))
                    .foregroundStyle(p.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10)
            }
            if let notice = calls.session?.notice {
                Text(notice)
                    .font(.system(size: 12))
                    .foregroundStyle(p.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10)
            }

            AndroidCallAction(icon: "phone.down.fill",
                              title: calls.phase == .outgoing ? "Отменить" : "Завершить",
                              tint: p.danger) {
                calls.hangup()
            }
            .padding(.top, 6)
        }
        .padding(22)
        .frame(maxWidth: .infinity)
        .background(p.card, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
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
            AndroidCallAvatar(size: 76)
            AndroidCallPeerTitle()

            Text(NXCallText.duration(calls.elapsed))
                .font(.system(size: 30, weight: .light, design: .monospaced))
                .foregroundStyle(p.text)

            Text(securityLabel)
                .font(.system(size: 11.5))
                .foregroundStyle(calls.isE2EE ? p.online : p.textTertiary)

            if let notice = calls.session?.notice {
                Text(notice)
                    .font(.system(size: 12))
                    .foregroundStyle(p.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }

            HStack(spacing: 18) {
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
                                      title: "Поворот",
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
            .padding(.top, 4)
        }
        .padding(22)
        .frame(maxWidth: .infinity)
        .background(p.card, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private var securityLabel: String {
        calls.isE2EE
            ? "Медиа: WebRTC + E2EE (общий MLS-ключ)"
            : "Медиа: WebRTC, E2EE не подтверждён"
    }
}

// MARK: - Терминальная карточка

struct AndroidCallTerminalCard: View {
    @Environment(\.nx) var p
    private var calls: AndroidCallCenter { .shared }

    var body: some View {
        VStack(spacing: 12) {
            if calls.phase == .failed {
                Text(calls.failure?.title ?? "Не удалось позвонить")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(p.text)
                    .multilineTextAlignment(.center)
                Text(calls.failure?.message ?? "Звонок завершён с ошибкой.")
                    .font(.system(size: 13))
                    .foregroundStyle(p.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 6)
            } else {
                Text(endTitle)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(p.text)
                    .multilineTextAlignment(.center)
                if let subtitle = endSubtitle {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(p.textSecondary)
                }
            }

            if calls.canRetry {
                Button {
                    calls.retry()
                } label: {
                    Text("Повторить")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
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
                    .foregroundStyle(p.accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(22)
        .frame(maxWidth: .infinity)
        .background(p.card, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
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
    }
}

struct AndroidCallPeerTitle: View {
    @Environment(\.nx) var p
    private var calls: AndroidCallCenter { .shared }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 5) {
                Text(calls.peerName)
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(p.text)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                if calls.peerVerified {
                    NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 21))
                }
            }
            if let handle = calls.peerHandle {
                Text(handle)
                    .font(.system(size: 13))
                    .foregroundStyle(p.textSecondary)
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
                    .frame(width: 62, height: 62)
                    .background(tint, in: Circle())
            }
            .buttonStyle(.plain)
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(p.textSecondary)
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
                    .foregroundStyle(active ? p.accent : p.textSecondary)
                    .frame(width: 52, height: 52)
                    .background(active ? p.accentSoft : p.field, in: Circle())
            }
            .buttonStyle(.plain)
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(p.textTertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: 78)
    }
}
