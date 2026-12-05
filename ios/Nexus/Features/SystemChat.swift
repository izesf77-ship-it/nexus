//
//  SystemChat.swift
//  NEXUS
//
//  Официальный канал NEXUS: единственный аккаунт с подтверждённой сервером
//  идентичностью. Здесь нет композера и нет расшифровки MLS — сообщения
//  пишет сервер, и карточки говорят об этом прямо. Кнопки ведут на реальные
//  экраны безопасности.
//

import SwiftUI
import UIKit

// MARK: - Официальная личность

/// Галочка «подтверждено сервером». Живёт рядом с каналом, а не в дизайн-
/// системе, потому что означает не украшение, а факт: этот аккаунт нельзя
/// зарегистрировать, и никто, кроме сервера, не может от его имени писать.
/// Клиент её только рисует — из имени собеседника она не выводится никогда.
struct NXVerifiedBadge: View {
    var size: CGFloat = 12

    var body: some View {
        Image(systemName: "checkmark.seal.fill")
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(NXColor.accentText, NXColor.accentSolid)
            .accessibilityLabel("Подтверждённый аккаунт")
    }
}

/// Аватар официального канала: фирменный знак вместо инициала. Квадратная
/// плитка в кругу аватаров — единственное место, где форма отличается, и это
/// намеренно: официальный аккаунт не человек.
struct NXOfficialAvatar: View {
    var size: CGFloat = 50
    var badge: Bool = true

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            NexusMark(size: size)

            if badge {
                NXVerifiedBadge(size: size * 0.26)
                    .padding(1.5)
                    .background(Circle().fill(NXColor.bg))
                    .offset(x: size * 0.06, y: size * 0.06)
            }
        }
        .frame(width: size, height: size)
    }
}

/// «NEXUS ✓» одной строкой — для шапок и строк списка.
struct NXOfficialName: View {
    var font: Font = .system(size: 15.5, weight: .semibold)
    var badgeSize: CGFloat = 11
    var text: String = "NEXUS"

    var body: some View {
        HStack(spacing: 4) {
            Text(text)
                .font(font)
                .foregroundStyle(NXColor.text)
            NXVerifiedBadge(size: badgeSize)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(text), официальный аккаунт")
    }
}

struct SystemChatView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    let chat: APIChat

    @State private var isLoading = true
    @State private var destination: Destination?
    @State private var showProfile = false

    private enum Destination: String, Identifiable {
        case sessions, security, email
        var id: String { rawValue }
    }

    private var items: [ChatMessage] { session.messages[chat.id] ?? [] }

    var body: some View {
        ZStack {
            background

            VStack(spacing: 0) {
                header
                transcript
                readOnlyFooter
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        // Канал занимает экран так же, как диалог: плавающая панель вкладок
        // иначе легла бы поверх подвала «ответить нельзя».
        .preference(key: NXChatOpenKey.self, value: true)
        .task {
            await session.loadMessages(for: chat)
            isLoading = false
        }
        .sheet(isPresented: $showProfile) {
            UserProfileView(userID: chat.peer?.id,
                            fallbackName: "NEXUS",
                            fallbackUsername: chat.peer?.username ?? "nexus",
                            official: true)
        }
        .sheet(item: $destination) { target in
            NavigationStack {
                Group {
                    switch target {
                    case .sessions: DevicesView()
                    case .security: SecurityCenterView()
                    case .email: EmailSettingsView()
                    }
                }
                // Экраны настройки не знают, что их открыли листом: без
                // явной кнопки лист закрывается только свайпом.
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Готово") { destination = nil }
                    }
                }
            }
        }
    }

    // MARK: Фон

    private var background: some View {
        ZStack {
            NXColor.bg.ignoresSafeArea()
            RadialGradient(colors: [NXColor.accent.opacity(0.13), .clear],
                           center: .top, startRadius: 10, endRadius: 420)
                .ignoresSafeArea()
        }
    }

    // MARK: Шапка

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay { Circle().stroke(NXColor.hairline, lineWidth: 1) }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Назад")

            Button {
                showProfile = true
            } label: {
                HStack(spacing: 10) {
                    NXOfficialAvatar(size: 38)

                    VStack(alignment: .leading, spacing: 1) {
                        NXOfficialName()
                        Text("официальный аккаунт")
                            .font(.system(size: 10.5))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Профиль NEXUS")

            Spacer(minLength: 4)

            Menu {
                Button {
                    destination = .security
                } label: {
                    Label("Центр безопасности", systemImage: "shield.lefthalf.filled")
                }
                Button {
                    destination = .sessions
                } label: {
                    Label("Активные сеансы", systemImage: "iphone.gen3")
                }
                Button {
                    destination = .email
                } label: {
                    Label("Почта аккаунта", systemImage: "envelope")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay { Circle().stroke(NXColor.hairline, lineWidth: 1) }
            }
            .accessibilityLabel("Действия")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle().fill(NXColor.hairline).frame(height: 0.6)
        }
    }

    // MARK: Лента

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    intro

                    if isLoading && items.isEmpty {
                        ProgressView()
                            .tint(NXColor.accent)
                            .padding(.top, 40)
                    } else if items.isEmpty && !isLoading {
                        emptyState
                    }

                    ForEach(Array(items.enumerated()), id: \.element.id) { pair in
                        row(pair.element, at: pair.offset)
                    }

                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 12)
            }
            .scrollDismissesKeyboard(.never)
            .scrollIndicators(.hidden)
            .onChange(of: items.count) { _, _ in
                withAnimation(NXMotion.enabled(.easeOut(duration: 0.2))) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                Task { await session.markRead(chat) }
            }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private var intro: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 10, weight: .bold))
                Text("Официальный канал")
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(1.1)
                    .textCase(.uppercase)
            }
            .foregroundStyle(NXColor.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(NXColor.accentSoft, in: Capsule())

            Text("Уведомления о входах, устройствах и безопасности аккаунта. Писать в этот чат нельзя — его сообщения создаёт сервер NEXUS.")
                .font(.system(size: 12))
                .foregroundStyle(NXColor.textTertiary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .frame(maxWidth: 320)
        }
        .padding(.top, 8)
        .padding(.bottom, 18)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "bell.badge")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(NXColor.accent)
            Text("Пока нет уведомлений")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(NXColor.text)
            Text("Здесь появятся сообщения о новых входах и изменениях безопасности.")
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
        }
        .padding(.top, 30)
    }

    @ViewBuilder
    private func row(_ message: ChatMessage, at index: Int) -> some View {
        let previous = index > 0 ? items[index - 1] : nil
        let showsDay = previous.map { !Calendar.current.isDate($0.createdAt, inSameDayAs: message.createdAt) } ?? true

        VStack(spacing: 0) {
            if showsDay {
                Text(NXDate.dayHeader(message.createdAt))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(NXColor.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay { Capsule().stroke(NXColor.hairline, lineWidth: 1) }
                    .padding(.vertical, 12)
            }

            if let card = message.system {
                SystemEventCard(card: card, at: message.createdAt) { type in
                    switch type {
                    case "sessions": destination = .sessions
                    case "security": destination = .security
                    case "email": destination = .email
                    case "link":
                        if let url = card.linkURL { UIApplication.shared.open(url) }
                    default: break
                    }
                }
                .padding(.vertical, 5)
                .transition(.opacity.combined(with: .offset(y: 6)))
            }
        }
    }

    // MARK: Подвал

    private var readOnlyFooter: some View {
        HStack(spacing: 8) {
            // Не замок: в мессенджере замок означает сквозное шифрование, а
            // здесь его нет и быть не может — текст пишет сервер.
            Image(systemName: "bell.fill")
                .font(.system(size: 10, weight: .semibold))
            Text("Официальный канал NEXUS · ответить нельзя")
                .font(.system(size: 11.5, weight: .medium))
        }
        .foregroundStyle(NXColor.textTertiary)
        .frame(maxWidth: .infinity)
        .frame(height: 42)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(NXColor.hairline).frame(height: 0.6)
        }
    }
}

// MARK: - Карточка события

struct SystemEventCard: View {
    let card: SystemCard
    let at: Date
    var onAction: (String) -> Void

    private var look: (icon: String, tint: Color, label: String) {
        switch card.kind {
        case "welcome":
            return ("sparkles", NXColor.accent, "Добро пожаловать")
        case "login_new_device":
            return ("iphone.gen3", NXColor.accent, "Вход")
        case "session_ended":
            return ("rectangle.portrait.and.arrow.right", NXColor.warning, "Сеанс")
        case "device_revoked":
            return ("lock.slash.fill", NXColor.warning, "Устройство")
        case "email_change_requested", "email_changed":
            return ("envelope.badge", NXColor.accent, "Почта")
        case "account_recovered":
            return ("key.fill", NXColor.danger, "Восстановление")
        case "recovery_key_rotated":
            return ("key.horizontal.fill", NXColor.accent, "Ключ доступа")
        case "security_changed":
            return ("shield.lefthalf.filled", NXColor.accent, "Безопасность")
        case "announcement":
            return ("megaphone.fill", NXColor.accent, "Объявление")
        default:
            return ("bell.fill", NXColor.textSecondary, "NEXUS")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: look.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(look.tint)
                    .frame(width: 32, height: 32)
                    .background(look.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(look.label)
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(1.2)
                        .textCase(.uppercase)
                        .foregroundStyle(look.tint)
                    Text(card.title)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(NXColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 6)

                Text(NXDate.timeString(at))
                    .font(.system(size: 10.5))
                    .foregroundStyle(NXColor.textTertiary)
                    .padding(.top, 2)
            }

            Text(card.body)
                .font(.system(size: 13.5))
                .foregroundStyle(NXColor.textSecondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)

            if let fields = card.fields, !fields.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(fields.enumerated()), id: \.element.id) { pair in
                        if pair.offset > 0 {
                            Rectangle().fill(NXColor.hairline).frame(height: 1)
                        }
                        HStack(alignment: .top, spacing: 10) {
                            Text(pair.element.label)
                                .font(.system(size: 12.5))
                                .foregroundStyle(NXColor.textTertiary)
                                .frame(width: 112, alignment: .leading)
                            Text(pair.element.value)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(NXColor.text)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 8)
                    }
                }
                .padding(.top, 10)
            }

            if let action = card.action {
                Button {
                    Haptics.tap()
                    onAction(action.type)
                } label: {
                    HStack(spacing: 6) {
                        Text(action.label)
                            .font(.system(size: 13, weight: .semibold))
                        Image(systemName: action.type == "link" ? "arrow.up.right" : "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(NXColor.accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.top, 12)
            }
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(NXColor.hairline, lineWidth: 1)
        }
    }
}
