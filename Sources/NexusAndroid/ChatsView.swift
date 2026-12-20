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
    @State private var showCreateMenu = false
    @State private var showNewGroup = false
    @State var showNewChat = false
    @State var showContacts = false

    @Binding var query: String
    @Binding var unreadOnly: Bool
    @State private var actionChat: APIChat?
    @State private var showActions = false
    @State private var found: [APIUser] = []
    @State private var completedQuery = ""
    @State private var searchFailed = false
    @State private var retry = 0
    @State private var revealed: String?
    @State private var readPending = false
    @State private var readFailed = false

    private var people: [APIUser] {
        guard filter.searchesPeople, completedQuery == filter.query else { return [] }
        let existing = Set(visibleChats.compactMap { $0.peer?.id })
        return found.filter { !existing.contains($0.id) }
    }

    @MainActor private func searchPeople() async {
        let term = filter.query
        found = []
        completedQuery = ""
        searchFailed = false
        guard filter.searchesPeople else { return }
        do {
            try await Task.sleep(nanoseconds: 300_000_000)
            try Task.checkCancellation()
            let users = try await session.api.searchUsers(term)
            guard !Task.isCancelled, filter.query == term else { return }
            found = users.filter { $0.official != true && $0.id != NXSystemIdentity.userID && $0.id != session.me?.id }
        } catch {
            guard !Task.isCancelled, term == filter.query else { return }
            searchFailed = true
        }
        completedQuery = term
    }

    private var subtitle: String {
        let all = session.chats.filter { !$0.isOfficial && $0.type != "system" }
        let count = all.count
        guard count > 0 else { return "Личные диалоги" }
        let unread = all.reduce(0) { $0 + $1.unreadCount }
        let title = String(count) + " " + RussianPlural.of(count, "диалог", "диалога", "диалогов")
        guard unread > 0 else { return title }
        return title + " · " + String(unread) + " " + RussianPlural.of(unread, "новое", "новых", "новых")
    }

    private var filter: NXChatFilter { NXChatFilter(query, unreadOnly: unreadOnly) }

    // The official system channel stays hidden, as in the iOS chat list.
    private var visibleChats: [APIChat] {
        let current = filter
        let matches = session.chats.filter {
            $0.type != "system" && !$0.isOfficial &&
                current.matches(title: $0.displayTitle, username: $0.peer?.username, unread: $0.unreadCount)
        }
        return matches.filter { $0.isSaved } + matches.filter { !$0.isSaved }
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
                    if filter.searchesPeople && completedQuery != filter.query {
                        ProgressView().padding(8)
                    } else if searchFailed && filter.searchesPeople {
                        Button("Повторить поиск людей") { retry += 1 }.foregroundStyle(p.accent)
                    }
                    if visibleChats.isEmpty && people.isEmpty && filter.searchesPeople && completedQuery != filter.query {
                        Spacer()
                    } else if visibleChats.isEmpty && people.isEmpty {
                        emptyState
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        list
                            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .padding(.horizontal, 16)
                    }
                }
            }
            .task(id: String(retry) + ":" + (filter.searchesPeople ? filter.query : "")) { await searchPeople() }
            .toolbar(.hidden, for: .navigationBar)
            .onChange(of: query) { _, _ in revealed = nil }
            .onChange(of: unreadOnly) { _, _ in revealed = nil }
            .alert("Не удалось отметить чат прочитанным", isPresented: $readFailed) {
                Button("Закрыть", role: .cancel) {}
            }
            .sheet(isPresented: $showActions) {
                if let actionChat {
                    NXListActions(session: session, chat: actionChat) { showActions = false }
                }
            }
            .confirmationDialog("Создать", isPresented: $showCreateMenu, titleVisibility: .visible) {
                Button("Новый чат") { showNewChat = true }
                Button("Новая группа") { showNewGroup = true }
                Button("Отмена", role: .cancel) {}
            }
            .sheet(isPresented: $showNewGroup) { NewGroupView(session: session) }
            .sheet(isPresented: $showNewChat) {
                NewChatView(session: session, query: query)
            }
            .sheet(isPresented: $showContacts) {
                NXContactsScreen(session: session) { showContacts = false }
            }
        }
    }

    private var header: some View {
        return HStack(spacing: 8) {
            NXBrandMark(size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("Чаты").font(.system(size: 32, weight: .bold)).tracking(-0.4).foregroundStyle(p.text)
                Text(subtitle).lineLimit(1).minimumScaleFactor(0.75)
                    .font(.system(size: 13)).foregroundStyle(p.textSecondary)
            }
            Spacer(minLength: 2)
            headerButton("person.2", "Контакты") { showContacts = true }
            headerButton("square.and.pencil", "Создать чат или группу") { showCreateMenu = true }
        }.padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 14)
    }

    private func headerButton(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).foregroundStyle(icon == "person.2" ? p.textSecondary : p.accent)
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
                            .frame(width: 40, height: 44)
                    }
                    .accessibilityLabel("Очистить поиск")
                }
            }
            .padding(.leading, 14)
            .frame(minHeight: 56)
            .background(p.field, in: RoundedRectangle(cornerRadius: 13))
            Button { unreadOnly.toggle() } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 22))
                    .foregroundStyle(unreadOnly ? p.accentText : p.accent)
                    .frame(width: 50, height: 56)
                    .background(unreadOnly ? p.accentSolid : p.field, in: RoundedRectangle(cornerRadius: 13))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(unreadOnly ? "Показать все чаты" : "Только непрочитанные"))
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }

    var list: some View {
        List {
            ForEach(visibleChats) { chat in
                swipeRow(chat).listRowBackground(p.card)
            }
            if !people.isEmpty {
                Text("Люди").font(.headline).foregroundStyle(p.textSecondary).listRowBackground(p.bg)
                ForEach(people) { user in
                    Button {
                        Task { await session.startChat(with: user) }
                    } label: {
                        HStack(spacing: 12) {
                            NXAvatar(name: user.displayName, size: 50, url: user.avatarURL)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(user.displayName.isEmpty ? user.username : user.displayName)
                                    .font(.headline).foregroundStyle(p.text).lineLimit(1)
                                Text("@" + user.username).foregroundStyle(p.textSecondary).font(.subheadline)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(p.textSecondary)
                        }.padding(.vertical, 6)
                    }.buttonStyle(.plain).listRowBackground(p.card)
                }
            }
        }
        .refreshable { await session.reloadChats() }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func swipeRow(_ chat: APIChat) -> some View {
        let open = revealed == chat.id
        let width: CGFloat = chat.unreadCount > 0 ? 144 : 64
        return ZStack(alignment: .trailing) {
            if open {
                HStack(spacing: 0) {
                    if chat.unreadCount > 0 {
                        Button {
                            guard !readPending else { return }
                            readPending = true
                            revealed = nil
                            Task { @MainActor in
                                defer { readPending = false }
                                do { try await session.markFromList(chat) }
                                catch { readFailed = true }
                            }
                        } label: {
                            quickAction("Прочитано", "checkmark.circle", 80)
                        }.disabled(readPending)
                    }
                    Button {
                        UIPasteboard.general.string = chat.displayTitle
                        revealed = nil
                    } label: {
                        quickAction("Имя", "doc.on.doc", 64)
                    }.accessibilityLabel("Скопировать имя")
                }.buttonStyle(.plain)
            }
            row(chat)
                .background(p.card)
                .onTapGesture {
                    if revealed != nil { revealed = nil }
                    else { Task { await session.open(chat) } }
                }
                .onLongPressGesture(minimumDuration: 0.45) {
                    revealed = nil
                    actionChat = chat
                    showActions = true
                }
                .offset(x: open ? -width : 0)
        }
        .clipped()
        .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { value in
            let dx = value.translation.width
            let dy = value.translation.height
            guard abs(dx) >= 44, abs(dx) > abs(dy) * 1.6 else { return }
            // A swipe only reveals actions. Copying or reading requires a tap.
            revealed = dx < 0 ? chat.id : nil
        })
    }

    private func quickAction(_ title: String, _ symbol: String, _ width: CGFloat) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 17))
            Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1)
        }.foregroundStyle(p.accent).frame(width: width, height: 58)
            .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 12))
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
                    if let draft = session.draftTexts[chat.id] {
                        Text("Черновик").font(.system(size: 13, weight: .medium)).foregroundStyle(p.danger)
                        Text(draft).font(.system(size: 14)).foregroundStyle(p.textSecondary).lineLimit(1)
                    } else {
                        Text(preview(chat)).font(.system(size: 14)).foregroundStyle(p.textSecondary).lineLimit(2)
                    }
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
    @State private var preview = false

    var body: some View {
        if preview {
            NXCachedPreview(session: session, chat: chat, close: onClose)
        } else {
            actions
        }
    }

    private var actions: some View {
        NXPanel(chat.displayTitle, close: onClose) {
            if busy { ProgressView() }
            if failed { Text("Не удалось обновить чат").foregroundStyle(p.danger) }
            Button("Предпросмотр") { preview = true }.foregroundStyle(p.accent).accountCard(p)
            Button("Открыть") {
                onClose()
                Task { await session.open(chat) }
            }.foregroundStyle(p.accent).accountCard(p)
            Button("Скопировать имя") {
                UIPasteboard.general.string = chat.displayTitle
                onClose()
            }.foregroundStyle(p.text).accountCard(p)
            action(chat.pinned == true ? "Открепить" : "Закрепить", pin: true)
            action(chat.isMuted ? "Включить уведомления" : "Без звука на 8 часов", pin: false)
            if chat.unreadCount > 0 { action("Отметить прочитанным", pin: nil) }
            if !chat.isSaved && !chat.isOfficial && chat.type != "system" {
                NXLeaveAction(session: session, chat: chat, onClose: onClose).disabled(busy)
            }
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

/// Uses only already decrypted messages. Never enters the read-receipt path.
struct NXCachedPreview: View {
    let session: Session
    let chat: APIChat
    let close: () -> Void
    @Environment(\.nx) private var palette
    @State private var style = AndroidChatStyle()
    private var p: NXPalette { palette.chatColors(style.colors) }

    var body: some View {
        let messages = session.previewMessages(chat.id)
        return VStack(spacing: 0) {
            HStack {
                Button("Закрыть", action: close).foregroundStyle(p.accent)
                Spacer()
                Text(chat.displayTitle).font(.headline).foregroundStyle(p.text).lineLimit(1)
                Spacer()
            }.padding(14).background(p.card)
            if messages.isEmpty {
                VStack(spacing: 8) {
                    Text("Пока нет сообщений").font(.headline).foregroundStyle(p.text)
                    Text("Откройте чат, чтобы начать переписку.").font(.subheadline).foregroundStyle(p.textSecondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(messages) { message in
                            previewBubble(message, mine: message.senderId == session.me?.id)
                        }
                    }.padding(14)
                }.frame(maxHeight: .infinity)
            }
            HStack(spacing: 10) {
                if chat.unreadCount > 0 {
                    Text(String(chat.unreadCount) + " непрочитанных")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(p.textSecondary)
                }
                Spacer()
                Button {
                    close()
                    Task { await session.open(chat) }
                } label: {
                    Text("Открыть чат").font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(p.accentText).padding(.horizontal, 16).frame(height: 44)
                        .background(p.accentSolid, in: Capsule())
                }.buttonStyle(.plain)
            }.padding(14).background(p.card)
        }.background(p.bg)
        .task(id: chat.id) { style = session.style(for: chat.id) }
    }

    private func previewBubble(_ message: ChatMessage, mine: Bool) -> some View {
        HStack {
            if mine { Spacer(minLength: 40) }
            VStack(alignment: .leading, spacing: 2) {
                Text(message.isDeleted ? "Сообщение удалено" : message.previewText)
                    .font(.system(size: 14)).foregroundStyle(mine ? p.bubbleOutText : p.bubbleInText)
                Text(ChatView.time(message.createdAt)).font(.system(size: 9.5))
                    .foregroundStyle(mine ? p.bubbleOutText.opacity(0.76) : p.textTertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(p.bubbleFill(mine: mine), in: RoundedRectangle(cornerRadius: 13))
            if !mine { Spacer(minLength: 40) }
        }
    }
}

struct NXLeaveAction: View {
    let session: Session
    let chat: APIChat
    let onClose: () -> Void
    @Environment(\.nx) private var p
    @State private var confirming = false
    @State private var deleting = false
    @State private var failed = false

    var body: some View {
        let title = chat.type == "group" ? "Выйти из группы" : "Удалить чат"
        return VStack(alignment: .leading, spacing: 12) {
            if confirming {
                Text(chat.type == "group" ? "Вы перестанете получать сообщения группы. История будет удалена с устройства." : "Диалог исчезнет из вашего списка. У собеседника переписка останется.")
                    .font(.subheadline).foregroundStyle(p.text)
                if failed { Text("Не удалось завершить действие. Проверьте соединение и повторите.").foregroundStyle(p.danger) }
                HStack {
                    Button("Отмена") { confirming = false; failed = false }.foregroundStyle(p.accent)
                    Spacer()
                    if deleting { ProgressView() }
                    Button(title) {
                        Task { @MainActor in
                            guard !deleting else { return }
                            deleting = true
                            defer { deleting = false }
                            do {
                                try await session.leaveConversation(chat)
                                onClose()
                            } catch { failed = true }
                        }
                    }.foregroundStyle(p.danger)
                }.disabled(deleting).frame(minHeight: 44)
            } else {
                Button(title) { confirming = true }.foregroundStyle(p.danger).frame(minHeight: 44)
            }
        }.accountCard(p)
    }
}
