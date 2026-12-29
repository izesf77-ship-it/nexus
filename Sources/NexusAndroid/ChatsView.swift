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
import NexusCallCore

struct ChatsView: View {
    let session: Session
    @Environment(\.nx) var p
    @State private var showCreateMenu = false
    @State private var showNewGroup = false
    @State var showNewChat = false
    @State var showContacts = false

    @Binding var query: String
    @Binding var localQuery: String
    @State private var peopleMode = false
    private var localTerm: String { localQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var showingResults: Bool { !peopleMode && !localTerm.isEmpty }
    @Binding var unreadOnly: Bool
    let openResult: (String, String) -> Void
    @State private var profileChat: APIChat?
    @State private var actionChat: APIChat?
    @State private var showActions = false
    @State private var found: [APIUser] = []
    @State private var completedQuery = ""
    @State private var searchFailed = false
    @State private var retry = 0
    @State private var revealed: String?
    @State private var readPending = false
    @State private var readFailed = false

    private func matchingPeople(in visibleChats: [APIChat]) -> [APIUser] {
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

    private var localResults: some View {
        let term = NXChatFilter(localTerm, unreadOnly: false)
        let titles = session.inbox.filter {
            term.matches(title: $0.displayTitle, username: $0.peer?.username, unread: $0.unreadCount)
        }.map(\.id)
        return NXLocalSearchPanel(owner: session.me?.id ?? "", query: localTerm,
            revision: session.searchRevision, chats: session.localSearchChats(), titles: titles,
            accent: p.accent, ink: p.text, secondary: p.textSecondary, open: openResult)
    }

    private var subtitle: String {
        let all = session.inbox
        let count = all.count
        guard count > 0 else { return "Личные диалоги" }
        let unread = session.unreadTotal
        let title = String(count) + " " + RussianPlural.of(count, "диалог", "диалога", "диалогов")
        guard unread > 0 else { return title }
        return title + " · " + String(unread) + " " + RussianPlural.of(unread, "новое", "новых", "новых")
    }

    private var filter: NXChatFilter { NXChatFilter((peopleMode || unreadOnly) ? query : "", unreadOnly: unreadOnly) }

    // The official system channel stays hidden, as in the iOS chat list.
    @State private var selectedFolder: String?
    private var folderMembers: Set<String>? {
        guard !showingResults, !peopleMode, query.isEmpty,
              let id = selectedFolder, let folder = session.daily.value.folders.first(where: { $0.id == id })
        else { return nil }
        return Set(folder.chats)
    }

    private var visibleChats: [APIChat] {
        let current = filter
        let ids = folderMembers
        if current.query.isEmpty && !current.unreadOnly && ids == nil { return session.inbox }
        return session.inbox.filter {
            (ids?.contains($0.id) ?? true) &&
            current.matches(title: $0.displayTitle, username: $0.peer?.username, unread: $0.unreadCount)
        }
    }

    var body: some View {
        let items = visibleChats
        let people = matchingPeople(in: items)
        return NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                p.card.ignoresSafeArea()

                VStack(spacing: 0) {
                    header
                    searchBar
                    if !showingResults && query.isEmpty && !peopleMode {
                        NXDailyBar(store:session.daily,
                            chats:session.inbox.map { NXDailyChat(id:$0.id,title:$0.displayTitle,canTime:!$0.isOfficial) },
                            accent:p.accent, selected:$selectedFolder)
                    }
                    if !showingResults && query.isEmpty && !unreadOnly && folderMembers == nil {
                        PersonalShortcuts(api: session.api, saved: session.chats.first { $0.isSaved },
                                          accent: p.accent) { chat in
                            Task {
                                guard chat.createdBy == session.me?.id else { return }
                                if !session.chats.contains(where: { $0.id == chat.id }) { session.chats.insert(chat, at: 0) }
                                await session.open(chat)
                            }
                        }
                    }
                    if showingResults {
                        localResults
                    } else {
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
                            ProgressView("Ищем людей…").padding(8)
                        } else if searchFailed && filter.searchesPeople {
                            Button("Повторить поиск людей") { retry += 1 }.foregroundStyle(p.accent)
                        }
                        if items.isEmpty && people.isEmpty && filter.searchesPeople && completedQuery != filter.query {
                            Spacer()
                        } else if items.isEmpty && people.isEmpty {
                            emptyState
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            list(items, people: people)
                        }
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
                    NXListActions(session: session, chat: actionChat, onClose: { showActions = false },
                                  onProfile: { showActions = false; profileChat = actionChat })
                }
            }
            .confirmationDialog("Создать", isPresented: $showCreateMenu, titleVisibility: .visible) {
                Button("Новый чат") { showNewChat = true }
                Button("Новая группа") { showNewGroup = true }
                Button("Отмена", role: .cancel) {}
            }
            .sheet(isPresented: $showNewGroup) { NewGroupView(session: session) }
            .sheet(item: $profileChat) { target in
                if target.type == "group" {
                    NXGroupRoster(session: session, chat: target) { profileChat = nil }
                } else if let peer = target.peer {
                    NXChatPeer(session: session, peer: peer, status: "", close: { profileChat = nil },
                               library: nil, call: { kind in
                        profileChat = nil
                        guard session.chats.contains(where: { $0.id == target.id }),
                              AndroidCallCenter.shared.canStartCalls else { return }
                        NXCallService.shared.startCall(chat: target, kind: kind)
                    }, message: { profileChat = nil; Task { await session.open(target) } })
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
        HStack {
            Button {
                AndroidBridge.tapFeedback()
                showContacts = true
            } label: {
                Image(systemName: "person.2")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(p.accent)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Контакты")
            Spacer()
            Text("Чаты")
                .font(p.font(21, weight: .bold))
                .foregroundStyle(p.text)
                .accessibilityLabel(Text("Чаты, " + subtitle))
            Spacer()
            Button {
                AndroidBridge.tapFeedback()
                showCreateMenu = true
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(p.accentText)
                    .frame(width: 38, height: 38)
                    .background(p.accentSolid, in: Circle())
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Создать чат или группу")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            if peopleMode || unreadOnly {
                NXSheetSearch(query: $query, placeholder: unreadOnly ? "В непрочитанных" : "Имя или @username")
            } else {
                NXSheetSearch(query: $localQuery, placeholder: "Чаты и сообщения")
            }
            if !unreadOnly {
                Button {
                    query = ""
                    localQuery = ""
                    peopleMode.toggle()
                } label: {
                    Text(peopleMode ? "Назад" : "Люди").font(.subheadline.weight(.semibold))
                        .foregroundStyle(p.accent).frame(minWidth: 48, minHeight: 44)
                }.buttonStyle(.plain)
            }
            Button { AndroidBridge.tapFeedback(); query = ""; localQuery = ""; peopleMode = false; unreadOnly.toggle() } label: {
                Image(systemName: "nx.filter")
                    .font(.system(size: 22))
                    .foregroundStyle(unreadOnly ? p.accentText : p.accent)
                    .frame(width: 44, height: 44)
                    .background(unreadOnly ? p.accentSolid : p.field, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(unreadOnly ? "Показать все чаты" : "Только непрочитанные"))
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func list(_ items: [APIChat], people: [APIUser]) -> some View {
        return List {
            ForEach(items) { chat in
                swipeRow(chat)
                    .listRowSeparator(.hidden)
                    .listRowBackground(rowBackground(pinned: chat.pinned == true, last: chat.id == items.last?.id))
            }
            if !people.isEmpty {
                Text("Люди").font(.headline).foregroundStyle(p.textSecondary).listRowBackground(p.bg)
                ForEach(people) { user in
                    Button {
                        Task { await session.startChat(with: user) }
                    } label: {
                        HStack(spacing: 12) {
                            NXAvatar(name: user.displayName, size: 56, url: user.avatarURL)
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
            Color.clear.frame(height: 76)
                .listRowBackground(p.card)
                .listRowSeparator(.hidden)
                .accessibilityHidden(true)
        }
        .refreshable { await session.reloadChats() }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func rowBackground(pinned: Bool, last: Bool) -> some View {
        p.card.overlay { if pinned { p.accentSoft } }
            .overlay(alignment: .bottom) {
                if !last { Rectangle().fill(p.hairline).frame(height: 0.6).padding(.leading, 84) }
            }
    }

    private func swipeRow(_ chat: APIChat) -> some View {
        let width: CGFloat = (chat.unreadCount > 0 ? 80 : 0) + (chat.isOfficial ? 0 : 64)
        let open = revealed == chat.id && width > 0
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
                    if !chat.isOfficial {
                        Button {
                            UIPasteboard.general.string = chat.displayTitle
                            AndroidBridge.tapFeedback()
                            revealed = nil
                        } label: {
                            quickAction("Имя", "doc.on.doc", 64)
                        }.accessibilityLabel("Скопировать имя")
                    }
                }.buttonStyle(.plain)
            }
            // Skip combines tap and hold only on the same view. A separate
            // parent hold recognizer can consume a quick tap on the title.
            row(chat)
                .onTapGesture { openRow(chat) }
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
            revealed = dx < 0 && width > 0 ? chat.id : nil
        })
    }

    private func quickAction(_ title: String, _ symbol: String, _ width: CGFloat) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 17))
            Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1)
        }.foregroundStyle(p.accent).frame(width: width, height: 58)
            .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 12))
    }

    private func openRow(_ chat: APIChat) {
        if revealed != nil { revealed = nil; return }
        AndroidBridge.tapFeedback()
        Task { await session.open(chat) }
    }

    func row(_ chat: APIChat) -> some View {
        HStack(spacing: 12) {
            Button {
                if revealed != nil { revealed = nil; return }
                if chat.isSaved || chat.isOfficial || (chat.peer == nil && chat.type != "group") { openRow(chat) }
                else { AndroidBridge.tapFeedback(); profileChat = chat }
            } label: {
                if chat.isSaved {
                    Image(systemName: "nx.bookmark").font(.title2).foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                        .background(LinearGradient(colors: [Color(hex: 0x55C6FA), Color(hex: 0x2965E9)],
                                                   startPoint: .top, endPoint: .bottom), in: Circle())
                } else if chat.isOfficial {
                    ZStack(alignment: .bottomTrailing) {
                        NXBrandMark(size: 56)
                        NXVerifiedBadge(size: 14.5)
                            .padding(1.5).background(p.bg, in: Circle())
                            .offset(x: 3, y: 3)
                    }
                } else {
                    NXAvatar(name: chat.displayTitle, size: 56, url: chat.peer?.avatarURL)
                }
            }.buttonStyle(.plain)
                .accessibilityLabel(Text(chat.isSaved ? "Открыть Избранное" : chat.isOfficial ? "Открыть NEXUS" : "Профиль " + chat.displayTitle))
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Text(chat.displayTitle)
                            .font(p.font(17, weight: .semibold))
                            .foregroundStyle(p.text)
                            .lineLimit(1)
                        if chat.isOfficial || (chat.peer?.verified ?? false) {
                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                        }
                    }
                    Spacer(minLength: 4)
                    if chat.pinned == true {
                        Image(systemName: "pin.fill").foregroundStyle(p.textTertiary)
                            .font(.system(size: 10, weight: .semibold)).rotationEffect(.degrees(45)).accessibilityLabel("Закреплён")
                    }
                    if chat.isMuted {
                        Image(systemName: "bell.slash").foregroundStyle(p.textTertiary)
                            .font(.system(size: 10, weight: .semibold)).accessibilityLabel("Без звука")
                    }
                    if let stamp = chat.lastMessage?.createdAt, let date = DateParsing.date(from: stamp) {
                        Text(NXDate.listStamp(date))
                            .font(.system(size: 12, weight: chat.unreadCount > 0 ? .semibold : .regular))
                            .foregroundStyle(chat.unreadCount > 0 ? p.accent : p.textTertiary)
                    }
                }
                HStack(spacing: 6) {
                    if let draft = session.draftTexts[chat.id] {
                        Text("Черновик").font(.system(size: 13, weight: .medium)).foregroundStyle(p.danger)
                        Text(draft).font(.system(size: 14)).foregroundStyle(p.textSecondary).lineLimit(1)
                    } else {
                        Text(preview(chat)).font(p.font(15))
                            .foregroundStyle(chat.unreadCount > 0 ? p.text : p.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if chat.unreadCount > 0 {
                        Text(chat.unreadCount > 99 ? "99+" : String(chat.unreadCount))
                            .font(p.font(12.5, weight: .semibold)).foregroundStyle(p.accentText)
                            .padding(.horizontal, 6.5).frame(minWidth: 21, minHeight: 21)
                            .background(chat.isMuted ? p.textSecondary : p.accentSolid, in: Capsule())
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .background(Color.clear)
        }
        .padding(.vertical, 2)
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
            Text(emptyMessage)
                .font(.system(size: 15))
                .foregroundStyle(p.textSecondary)
                .multilineTextAlignment(.center)
            Button {
                if session.chatListFailed {
                    Task { await session.reloadChats() }
                } else if unreadOnly {
                    query = ""
                    unreadOnly = false
                } else {
                    showNewChat = true
                }
            } label: {
                Text(session.chatListFailed ? "Повторить" : (unreadOnly ? "Показать все чаты" : (filter.query.isEmpty ? "Начать диалог" : "Найти людей")))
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

    private var emptyMessage: String {
        if session.chatListFailed { return "Проверьте подключение и попробуйте ещё раз." }
        if unreadOnly { return "Включён фильтр непрочитанных чатов." }
        if filter.query.isEmpty { return "Чтобы начать новый диалог, найдите собеседника по @username." }
        if !filter.searchesPeople { return "Введите хотя бы три символа имени пользователя." }
        return "Проверьте название чата или начало @username."
    }

    private var emptyTitle: String {
        if session.chatListFailed { return "Нет связи" }
        if !filter.query.isEmpty { return "Совпадений нет" }
        return unreadOnly ? "Всё прочитано" : "Пока тихо"
    }

    private func preview(_ chat: APIChat) -> String {
        guard let message = chat.lastMessage else { return chat.isOfficial ? "Уведомления безопасности" : "Нет сообщений" }
        if message.deletedAt != nil { return "Сообщение удалено" }
        if chat.isOfficial { return message.systemCard?.title ?? "Уведомления безопасности" }
        if let text = message.payload["text"]?.stringValue, !text.isEmpty { return text }
        return session.cachedPreview(for: message) ?? "Новое сообщение"
    }

}

struct NXListActions: View {
    let session: Session
    let chat: APIChat
    let onClose: () -> Void
    let onProfile: () -> Void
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
            if let peer = chat.peer, !chat.isSaved, !chat.isOfficial {
                Button("Профиль", action: onProfile).foregroundStyle(p.text).accountCard(p)
                if !peer.username.isEmpty {
                    Button("Скопировать @" + peer.username) {
                        UIPasteboard.general.string = "@" + peer.username
                        AndroidBridge.tapFeedback()
                        onClose()
                    }.foregroundStyle(p.text).accountCard(p)
                }
            }
            if !chat.isOfficial {
                Button("Скопировать имя") {
                    UIPasteboard.general.string = chat.displayTitle
                    onClose()
                }.foregroundStyle(p.text).accountCard(p)
            }
            action(chat.pinned == true ? "Открепить" : "Закрепить", pin: true)
            action(chat.isMuted ? "Включить звук" : "Без звука на 8 часов", pin: false)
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
    private var p: NXPalette { palette.chatColors(style) }

    var body: some View {
        let messages = session.previewMessages(chat.id)
        return VStack(spacing: 0) {
            HStack {
                Button(action: close) { NXToolbarLabel(title: "Закрыть") }.buttonStyle(.plain)
                Text(chat.displayTitle).font(.system(size: 16, weight: .semibold)).foregroundStyle(p.text)
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.horizontal, 14).padding(.vertical, 10).background(p.bg)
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
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up").rotationEffect(.degrees(45))
                        Text("Открыть чат")
                    }.font(.system(size: 14, weight: .semibold))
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
                Text(NXDate.timeString(message.createdAt)).font(.system(size: 9.5))
                    .foregroundStyle(mine ? p.bubbleOutText.opacity(0.72) : p.bubbleInText.opacity(0.56))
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
