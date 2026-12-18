//
//  ChatsView.swift
//  NexusAndroid
//
//  Список чатов. Данные приходят из того же `APIClient`, что и на iOS: это не
//  копия, а один и тот же файл `ios/Nexus/Core/API.swift`, собранный в модуль
//  NexusCore.
//

import SwiftUI
import Foundation
import NexusCore

struct ChatsView: View {
    let session: Session
    @Environment(\.nx) var p
    @State var showNewChat = false
    @State var showContacts = false

    @State private var query = ""
    @State private var unreadOnly = false
    @State private var actionChat: APIChat?
    @State private var showActions = false

    private var filter: NXChatFilter { NXChatFilter(query, unreadOnly: unreadOnly) }

    /// Channels are temporarily hidden from the UI (including the official
    /// system channel). The server data and MLS state stay untouched.
    private var visibleChats: [APIChat] {
        let current = filter
        return session.chats.filter {
            $0.type != "system" && !$0.isOfficial &&
                current.matches(title: $0.displayTitle, username: $0.peer?.username, unread: $0.unreadCount)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                p.bg.ignoresSafeArea()

                VStack(spacing: 0) {
                    header
                    searchBar
                    if query.isEmpty && !unreadOnly {
                        PersonalShortcuts(api: session.api, saved: session.chats.first { $0.isSaved },
                                          accent: p.accent) { chat in
                            Task {
                                guard chat.createdBy == session.me?.id else { return }
                                if !session.chats.contains(where: { $0.id == chat.id }) { session.chats.insert(chat, at: 0) }
                                await session.open(chat)
                            }
                        }
                    }
                    if session.chatListFailed {
                        HStack {
                            Text("Не удалось обновить чаты").foregroundStyle(p.textSecondary)
                            Spacer()
                            Button("Повторить") { Task { await session.reloadChats() } }
                                .foregroundStyle(p.accent)
                        }
                        .font(.system(size: 14))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                    if visibleChats.isEmpty {
                        emptyState
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        list
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showActions) {
                if let actionChat {
                    NXListActions(session: session, chat: actionChat) { showActions = false }
                }
            }
            .sheet(isPresented: $showNewChat) {
                NewChatView(session: session, query: query)
            }
            .sheet(isPresented: $showContacts) {
                NXContactsScreen(session: session) { showContacts = false }
            }
        }
    }

    private var header: some View {
        let total = session.chats.filter { !$0.isOfficial && $0.type != "system" }.count
        return HStack(spacing: 8) {
            NXLaunchMark(size: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text("Чаты").font(.system(size: 28, weight: .bold)).foregroundStyle(p.text)
                Text(String(total) + " " + RussianPlural.of(total, "диалог", "диалога", "диалогов"))
                    .font(.system(size: 13)).foregroundStyle(p.textSecondary)
            }
            Spacer(minLength: 2)
            headerButton("arrow.clockwise", "Обновить") { Task { await session.reloadChats() } }
            headerButton("person.2", "Контакты") { showContacts = true }
            headerButton("square.and.pencil", "Новый чат или группа") { showNewChat = true }
        }.padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func headerButton(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).foregroundStyle(p.accent)
                .frame(width: 44, height: 44).background(p.card, in: Circle())
        }.buttonStyle(.plain).accessibilityLabel(Text(label))
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(p.textSecondary)
                TextField(unreadOnly ? "В непрочитанных" : "Имя или @username", text: $query)
                    .textFieldStyle(.plain)
                    .foregroundStyle(p.text)
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(p.textSecondary)
                            .frame(width: 40, height: 48)
                    }
                    .accessibilityLabel("Очистить поиск")
                }
            }
            .padding(.leading, 14)
            .frame(height: 48)
            .background(p.field, in: RoundedRectangle(cornerRadius: 15))
            Button { unreadOnly.toggle() } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 22))
                    .foregroundStyle(unreadOnly ? p.accentText : p.accent)
                    .frame(width: 48, height: 48)
                    .background(unreadOnly ? p.accentSolid : p.field, in: RoundedRectangle(cornerRadius: 15))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(unreadOnly ? "Показать все чаты" : "Только непрочитанные"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    var list: some View {
        List {
            ForEach(visibleChats) { chat in
                row(chat)
                    .background(p.bg)
                    .onTapGesture { Task { await session.open(chat) } }
                    .onLongPressGesture(minimumDuration: 0.45) {
                        actionChat = chat
                        showActions = true
                    }
                    .listRowBackground(p.bg)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    func row(_ chat: APIChat) -> some View {
        HStack(spacing: 12) {
            if chat.isSaved {
                Image(systemName: "bookmark.fill").font(.title2).foregroundStyle(.white)
                    .frame(width: 52, height: 52).background(p.accent, in: Circle())
            } else {
                NXAvatar(name: chat.displayTitle, size: 52, url: chat.peer?.avatarURL)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Text(chat.displayTitle)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(p.text)
                            .lineLimit(1)
                        if chat.isOfficial || (chat.peer?.verified ?? false) {
                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                        }
                    }
                    Spacer(minLength: 4)
                    if chat.pinned == true {
                        Image(systemName: "pin.fill").foregroundStyle(p.textSecondary)
                            .font(.system(size: 12)).accessibilityLabel("Закреплён")
                    }
                    if chat.isMuted {
                        Image(systemName: "bell.slash").foregroundStyle(p.textSecondary)
                            .font(.system(size: 12)).accessibilityLabel("Без звука")
                    }
                    if let stamp = chat.lastMessage?.createdAt, let date = DateParsing.date(from: stamp) {
                        Text(Self.timeLabel(date))
                            .font(.system(size: 12))
                            .foregroundStyle(chat.unreadCount > 0 && !chat.isMuted ? p.accent : p.textSecondary)
                    }
                }
                HStack(spacing: 6) {
                    Text(preview(chat))
                        .font(.system(size: 14))
                        .foregroundStyle(p.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if chat.unreadCount > 0 {
                        Text("\(chat.unreadCount)")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(chat.isMuted ? p.text : p.accentText)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(chat.isMuted ? p.field : p.accentSolid, in: Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: unreadOnly ? "checkmark.circle" : "bubble.left.and.bubble.right")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(p.accent)
                .frame(width: 72, height: 72)
                .background(p.accentSoft, in: Circle())
            Text(emptyTitle)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(p.text)
            Text(unreadOnly ? "Включён фильтр непрочитанных чатов." : "Чтобы начать новый диалог, найдите собеседника по @username.")
                .font(.system(size: 15))
                .foregroundStyle(p.textSecondary)
                .multilineTextAlignment(.center)
            Button {
                if unreadOnly {
                    query = ""
                    unreadOnly = false
                } else {
                    showNewChat = true
                }
            } label: {
                Text(unreadOnly ? "Показать все чаты" : (filter.query.isEmpty ? "Начать диалог" : "Найти людей"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(p.accentText)
                    .padding(.horizontal, 20)
                    .frame(height: 48)
                    .background(p.accentSolid, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 24)
    }

    private var emptyTitle: String {
        if session.chatListFailed { return "Список не обновлён" }
        if !filter.query.isEmpty { return "Совпадений в чатах нет" }
        return unreadOnly ? "Всё прочитано" : "Пока нет чатов"
    }

    private func preview(_ chat: APIChat) -> String {
        guard let message = chat.lastMessage else { return "Нет сообщений" }
        if message.deletedAt != nil { return "Сообщение удалено" }
        if let text = message.payload["text"]?.stringValue, !text.isEmpty { return text }
        return session.cachedPreview(for: message) ?? "Новое сообщение"
    }

    private static func timeLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "d MMM"
        formatter.locale = Locale(identifier: "ru_RU")
        return formatter.string(from: date)
    }
}

struct NXListActions: View {
    let session: Session
    let chat: APIChat
    let onClose: () -> Void
    @Environment(\.nx) private var p
    @State private var busy = false
    @State private var failed = false

    var body: some View {
        NXPanel(chat.displayTitle, close: onClose) {
            if busy { ProgressView() }
            if failed { Text("Не удалось обновить чат").foregroundStyle(p.danger) }
            action(chat.pinned == true ? "Открепить" : "Закрепить", pin: true)
            action(chat.isMuted ? "Включить уведомления" : "Без звука на 8 часов", pin: false)
            if chat.unreadCount > 0 { action("Отметить прочитанным", pin: nil) }
        }
    }

    private func action(_ label: String, pin: Bool?) -> some View {
        Button {
            Task { @MainActor in
                guard !busy else { return }
                busy = true
                failed = false
                defer { busy = false }
                do {
                    if let pin { try await session.updatePreference(chat, pin: pin) }
                    else { try await session.markFromList(chat) }
                    onClose()
                } catch { failed = true }
            }
        } label: {
            Text(label).foregroundStyle(p.text).accountCard(p)
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}
