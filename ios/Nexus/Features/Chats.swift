//
//  Chats.swift
//  NEXUS
//
//  Список переписок: заголовок с брендом, поиск, нативный групповой список,
//  свайпы и контекстные действия. Все данные — из session.chats; никаких
//  демонстрационных строк здесь нет.
//

import SwiftUI
import UIKit

struct ChatsTab: View {
    @EnvironmentObject private var session: AppSession

    @State private var query = ""
    @State private var localQuery = ""
    @State private var selectedMessage: String?
    @State private var peopleMode = false
    private var localTerm: String { localQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var showingResults: Bool { !peopleMode && !localTerm.isEmpty }
    @State private var unreadOnly = false
    @State private var resultsFor: NXChatFilter?
    @State private var foundPeople: [APIUser] = []
    @State private var searchFailed = false
    @State private var retrySearch = 0

    private var filter: NXChatFilter { NXChatFilter((peopleMode || unreadOnly) ? query : "", unreadOnly: unreadOnly) }
    private var people: [APIUser] { resultsFor == filter ? foundPeople : [] }
    @State private var showNewChat = false
    @State private var showNewGroup = false
    @State private var showCreateMenu = false
    @State private var deleteTarget: ChatItem?
    @State private var showContacts = false
    @State private var pendingChat: APIChat?
    @State private var openChat = false
    @State private var profileItem: ChatItem?
    @State private var previewItem: ChatItem?

    @State private var selectedFolder: String?
    private var folderMembers: Set<String>? {
        guard !showingResults, !peopleMode, query.isEmpty,
              let id = selectedFolder, let folder = session.daily.value.folders.first(where: { $0.id == id })
        else { return nil }
        return Set(folder.chats)
    }

    private var visibleChats: [ChatItem] {
        guard let ids = folderMembers else { return session.inbox }
        return session.inbox.filter { ids.contains($0.id) }
    }

    private struct SearchRequest: Equatable {
        let filter: NXChatFilter
        let retry: Int
    }

    private var filtered: [ChatItem] {
        let current = filter
        return visibleChats.filter {
            current.matches(title: $0.title, username: $0.peerUsername, unread: $0.unread)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                NXColor.card.ignoresSafeArea()

                VStack(spacing: 0) {
                    header
                    if !showingResults && query.isEmpty && !peopleMode {
                        NXDailyBar(store:session.daily,
                            chats:session.inbox.map { NXDailyChat(id:$0.id,title:$0.title,canTime:!$0.official) },
                            accent:NXColor.accent, selected:$selectedFolder)
                    }
                    if !showingResults && query.isEmpty && !unreadOnly && folderMembers == nil {
                        PersonalShortcuts(api: session.api, saved: session.chatModels.values.first { $0.isSaved },
                                          accent: NXColor.accent) { chat in
                            guard chat.createdBy == session.userId else { return }
                            pendingChat = chat
                            openChat = true
                            Task { await session.refreshChats() }
                        }
                    }

                    if showingResults {
                        localResults
                    } else {
                        content
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $openChat) {
                if let chat = pendingChat {
                    // Официальный канал — отдельный экран: в нём нет композера
                    // и нет MLS. Ветка стоит здесь, а не внутри ChatView,
                    // чтобы обычный диалог не мог отрисоваться как канал.
                    if chat.isOfficial {
                        SystemChatView(chat: chat)
                    } else {
                        ChatView(chat: chat, focusID: selectedMessage)
                    }
                }
            }
            .onChange(of: openChat) { _, open in if !open { selectedMessage = nil } }
            .sheet(item: $profileItem) { item in
                UserProfileView(userID: item.peerId,
                                fallbackName: item.title,
                                fallbackUsername: item.peerUsername ?? "",
                                official: item.official,
                                fallbackVerified: item.verified) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        open(item)
                    }
                }
            }
            .sheet(item: $previewItem) { item in
                ChatPreviewSheet(item: item) {
                    previewItem = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        open(item)
                    }
                }
            }
            .sheet(isPresented: $showContacts) {
                ContactsTab { showContacts = false }
                    .environmentObject(session)
            }
            .sheet(isPresented: $showNewChat) {
                NewChatView { chat in
                    pendingChat = chat
                    showNewChat = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        openChat = true
                    }
                }
            }
            .sheet(isPresented: $showNewGroup) {
                NewGroupView { chat in
                    pendingChat = chat
                    showNewGroup = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        openChat = true
                    }
                }
            }
            .confirmationDialog("Создать", isPresented: $showCreateMenu, titleVisibility: .visible) {
                Button("Новый чат") { showNewChat = true }
                Button("Новая группа") { showNewGroup = true }
                Button("Отмена", role: .cancel) {}
            }
            .confirmationDialog("Удалить чат?",
                                isPresented: Binding(get: { deleteTarget != nil },
                                                     set: { if !$0 { deleteTarget = nil } }),
                                titleVisibility: .visible) {
                Button("Удалить", role: .destructive) {
                    if let item = deleteTarget, let model = session.chatModels[item.id] {
                        Task { _ = await session.leave(model) }
                    }
                    deleteTarget = nil
                }
                Button("Отмена", role: .cancel) { deleteTarget = nil }
            } message: {
                Text(deleteTarget?.official == true
                     ? "Официальный канал удалить нельзя."
                     : "Чат исчезнет из списка, история на этом устройстве удалится. У собеседника переписка останется.")
            }
            .task {
                if visibleChats.isEmpty {
                    await session.refreshChats()
                }
                consumePendingChat()
            }
            .task(id: SearchRequest(filter: filter, retry: retrySearch)) {
                let current = filter
                resultsFor = nil
                foundPeople = []
                searchFailed = false
                guard current.searchesPeople else { return }
                do {
                    try await Task.sleep(nanoseconds: 280_000_000)
                    try Task.checkCancellation()
                    let users = try await session.api.searchUsers(current.query)
                    guard !Task.isCancelled, current == filter else { return }
                    foundPeople = users.filter { $0.id != session.userId && $0.official != true }
                } catch {
                    guard !Task.isCancelled, current == filter else { return }
                    searchFailed = true
                }
                resultsFor = current
            }
            .onChange(of: session.pendingChat?.id) { _, _ in
                consumePendingChat()
            }
        }
    }

    // MARK: Шапка

    private var header: some View {
        VStack(spacing: 8) {
            HStack {
                Button {
                    Haptics.tap()
                    showContacts = true
                } label: {
                    Image(systemName: "person.2")
                        .font(.system(size: 21, weight: .medium))
                        .foregroundStyle(NXColor.accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Контакты")
                Spacer()
                Text("Чаты")
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(NXColor.text)
                    .accessibilityValue(Text(subtitle))
                Spacer()
                Button {
                    Haptics.tap()
                    showCreateMenu = true
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(NXColor.accentText)
                        .frame(width: 38, height: 38)
                        .background(NXColor.accentSolid, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Создать чат или группу")
            }
            HStack(spacing: 8) {
                if peopleMode || unreadOnly {
                    NXSearchField(text: $query, placeholder: unreadOnly ? "В непрочитанных" : "Имя или @username")
                } else {
                    NXSearchField(text: $localQuery, placeholder: "Чаты и сообщения")
                }
                if !unreadOnly {
                    Button {
                        query = ""
                        localQuery = ""
                        peopleMode.toggle()
                    } label: {
                        Text(peopleMode ? "Назад" : "Люди").font(.subheadline.weight(.semibold))
                            .foregroundStyle(NXColor.accent).frame(minWidth: 48, minHeight: 44)
                    }.buttonStyle(.plain)
                }
                Button {
                    Haptics.tap()
                    query = ""; localQuery = ""; peopleMode = false; unreadOnly.toggle()
                } label: {
                    Image(systemName: unreadOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .font(.system(size: 23, weight: .medium))
                        .foregroundStyle(unreadOnly ? NXColor.accentText : NXColor.accent)
                        .frame(width: 44, height: 44)
                        .background(unreadOnly ? NXColor.accentSolid : NXColor.field, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(unreadOnly ? "Показать все чаты" : "Только непрочитанные")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }

    private var localResults: some View {
        let term = NXChatFilter(localTerm, unreadOnly: false)
        let titles = visibleChats.filter {
            term.matches(title: $0.title, username: $0.peerUsername, unread: $0.unread)
        }.map(\.id)
        return NXLocalSearchPanel(owner: session.userId ?? "", query: localTerm,
            revision: session.searchRevision, chats: session.localSearchChats(), titles: titles,
            accent: NXColor.accent, ink: NXColor.text, secondary: NXColor.textSecondary) { id, message in
            guard let item = visibleChats.first(where: { $0.id == id }) else { return }
            dismissKeyboard()
            selectedMessage = message.isEmpty ? nil : message
            open(item)
        }
    }

    private var subtitle: String {
        let total = visibleChats.count
        if total == 0 { return "Личные диалоги" }
        let unread = visibleChats.reduce(0) { $0 + $1.unread }
        // Раньше здесь стояло «\(total) диалогов» без согласования. С
        // появлением официального канала у каждого аккаунта есть минимум один
        // чат, поэтому «1 диалогов» видел бы каждый новый пользователь.
        let dialogs = RussianPlural.of(total, "диалог", "диалога", "диалогов")
        guard unread > 0 else { return "\(total) \(dialogs)" }
        let fresh = RussianPlural.of(unread, "новое", "новых", "новых")
        return "\(total) \(dialogs) · \(unread) \(fresh)"
    }

    // MARK: Содержимое

    @ViewBuilder
    private var content: some View {
        if unreadOnly && filtered.isEmpty {
            NXEmptyState(icon: "checkmark.circle",
                         title: filter.query.isEmpty ? "Всё прочитано" : "Совпадений нет",
                         message: "Включён фильтр непрочитанных чатов.",
                         actionTitle: "Показать все чаты") {
                unreadOnly = false
                query = ""
            }
        } else if filtered.isEmpty && filter.searchesPeople && resultsFor != filter {
            ProgressView("Ищем людей…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filtered.isEmpty && filter.searchesPeople && searchFailed {
            NXEmptyState(icon: "wifi.exclamationmark", title: "Поиск недоступен",
                         message: "Проверьте подключение и попробуйте ещё раз.",
                         actionTitle: "Повторить") { retrySearch += 1 }
        } else if visibleChats.isEmpty && filter.query.isEmpty && session.isLoadingChats {
            ScrollView {
                NXChatSkeleton()
                    .padding(.top, 4)
            }
            .scrollIndicators(.hidden)
        } else if visibleChats.isEmpty && filter.query.isEmpty {
            if let error = session.error, !error.isEmpty {
                NXEmptyState(icon: "wifi.exclamationmark",
                             title: "Нет связи",
                             message: error,
                             actionTitle: "Повторить") {
                    Task { await session.refreshChats() }
                }
            } else {
                NXEmptyState(
                    icon: "bubble.left.and.bubble.right",
                    title: "Пока тихо",
                    message: "Найдите человека по username — переписка сразу шифруется на этом устройстве.",
                    actionTitle: "Начать диалог"
                ) {
                    showNewChat = true
                }
                .padding(.bottom, 60)
            }
        } else if filtered.isEmpty && people.isEmpty {
            NXEmptyState(icon: "magnifyingglass",
                         title: "Ничего не найдено",
                         message: filter.query.count < 3 ? "Введите хотя бы три символа имени пользователя." : "Проверьте название чата или начало @username.")
                .padding(.bottom, 60)
        } else {
            list
        }
    }

    private var list: some View {
        List {
            if !people.isEmpty {
                Section("Люди") {
                    ForEach(people) { user in
                        Button {
                            Task {
                                if let chat = await session.startChat(with: user) {
                                    pendingChat = chat
                                    openChat = true
                                }
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Circle()
                                    .fill(NXColor.accentSoft)
                                    .frame(width: 40, height: 40)
                                    .overlay {
                                        Text(String(user.displayName.prefix(1)))
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundStyle(NXColor.accent)
                                    }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(user.displayName)
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(NXColor.text)
                                    Text("@\(user.username)")
                                        .font(.system(size: 12))
                                        .foregroundStyle(NXColor.textSecondary)
                                }
                                Spacer()
                                Image(systemName: "bubble.left")
                                    .foregroundStyle(NXColor.accent)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Section {
                ForEach(filtered) { item in
                    ChatRow(item: item, saved: session.chatModels[item.id]?.isSaved == true,
                            onOpen: { open(item) },
                            onProfile: { profileItem = item })
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                    .listRowBackground(item.pinned ? NXColor.accentSoft : NXColor.card)
                    .listRowSeparatorTint(NXColor.hairline)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if item.unread > 0 {
                            Button {
                                markRead(item)
                            } label: {
                                Label("Прочитано", systemImage: "checkmark.circle")
                            }
                            .tint(NXColor.accentSolid)
                        }
                        // У официального канала нет человека за именем —
                        // копировать «@nexus» в буфер как контакт незачем.
                        if !item.official {
                            Button {
                                UIPasteboard.general.string = item.title
                                Haptics.tap()
                            } label: {
                                Label("Имя", systemImage: "doc.on.doc")
                            }
                            .tint(NXColor.textSecondary)
                        }
                    }
                    .contextMenu {
                        Button {
                            previewItem = item
                        } label: {
                            Label("Предпросмотр", systemImage: "eye")
                        }
                        if item.peerId != nil && !item.official && session.chatModels[item.id]?.isSaved != true {
                            Button {
                                profileItem = item
                            } label: {
                                Label("Профиль", systemImage: "person.crop.circle")
                            }
                        }
                        Button {
                            open(item)
                        } label: {
                            Label("Открыть", systemImage: "bubble.left")
                        }
                        if item.unread > 0 {
                            Button {
                                markRead(item)
                            } label: {
                                Label("Отметить прочитанным", systemImage: "checkmark.circle")
                            }
                        }
                        if let model = session.chatModels[item.id] {
                            Button {
                                Task { await session.togglePin(model) }
                            } label: {
                                Label(model.pinned == true ? "Открепить" : "Закрепить",
                                      systemImage: model.pinned == true ? "pin.slash" : "pin")
                            }
                            Button {
                                Task { await session.toggleMute(model) }
                            } label: {
                                Label(model.isMuted ? "Включить звук" : "Без звука на 8 часов",
                                      systemImage: model.isMuted ? "bell" : "bell.slash")
                            }
                        }
                        if !item.official, let username = item.peerUsername, !username.isEmpty {
                            Button {
                                UIPasteboard.general.string = "@" + username
                                Haptics.tap()
                            } label: {
                                Label("Скопировать @\(username)", systemImage: "at")
                            }
                        }
                        if !item.official && session.chatModels[item.id]?.isSaved != true {
                            Button(role: .destructive) {
                                deleteTarget = item
                            } label: {
                                Label("Удалить чат", systemImage: "trash")
                            }
                        }
                    } preview: {
                        ChatPeekCard(item: item, session: session)
                    }
                    .accessibilityAction(named: Text("Предпросмотр")) {
                        previewItem = item
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .contentMargins(.bottom, 96, for: .scrollContent)
        .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
        .refreshable {
            await session.refreshChats()
        }
    }

    /// Тап по свободному месту списка убирает клавиатуру, но не мешает
    /// кнопке строки открыть чат: жест идёт одновременно с ней.
    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
    }

    private func open(_ item: ChatItem) {
        guard let chat = session.chatModels[item.id] else { return }
        Haptics.tap()
        pendingChat = chat
        openChat = true
    }

    /// Чат, пришедший по ссылке-приглашению. Сессия выставляет его один раз,
    /// поэтому сразу забираем и очищаем — иначе повторный вход в чаты снова
    /// открывал бы тот же диалог.
    private func consumePendingChat() {
        guard let chat = session.pendingChat, chat.isInboxChat else {
            session.pendingChat = nil
            return
        }
        session.pendingChat = nil
        pendingChat = chat
        openChat = true
    }

    private func markRead(_ item: ChatItem) {
        guard let chat = session.chatModels[item.id] else { return }
        Haptics.tap()
        Task { await session.markRead(chat) }
    }
}

// MARK: - Строка

struct ChatRow: View {
    let item: ChatItem
    let saved: Bool
    let onOpen: () -> Void
    let onProfile: () -> Void

    private var hasUnread: Bool { item.unread > 0 }

    /// Голосом имя и галочка должны читаться одной фразой: иначе VoiceOver
    /// произносит «Подтверждённый аккаунт» отдельным элементом после превью.
    private var accessibilityTitle: String {
        let status = item.official ? "официальный аккаунт"
            : (item.verified ? "подтверждённый аккаунт" : "")
        return status.isEmpty
            ? "\(item.title). \(item.preview)"
            : "\(item.title), \(status). \(item.preview)"
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: saved || item.official ? onOpen : onProfile) {
                Group {
                    if saved {
                        Image(systemName: "bookmark.fill").font(.title2).foregroundStyle(.white)
                            .frame(width: 56, height: 56).background(LinearGradient(colors: [Color(hex: 0x55C6FA), Color(hex: 0x2965E9)], startPoint: .top, endPoint: .bottom), in: Circle())
                    } else if item.official {
                        NXOfficialAvatar(size: 56)
                    } else {
                        AvatarView(name: item.title, size: 56, url: item.peerAvatar)
                    }
                }
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(saved ? "Открыть Избранное" : item.official ? "Открыть NEXUS" : "Профиль \(item.title)")

            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(item.title)
                                .font(NXFont.chatName)
                                .foregroundStyle(NXColor.text)
                                .lineLimit(1)

                            if item.official || item.verified {
                                NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                            }
                        }

                        Spacer(minLength: 4)

                        if item.pinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(NXColor.textTertiary)
                                .rotationEffect(.degrees(45))
                        }
                        if item.muted {
                            Image(systemName: "bell.slash.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(NXColor.textTertiary)
                        }

                        if let date = item.date {
                            Text(NXDate.listStamp(date))
                                .font(.system(size: 12, weight: hasUnread ? .semibold : .regular))
                                .foregroundStyle(hasUnread ? NXColor.accent : NXColor.textTertiary)
                        }
                    }

                    HStack(spacing: 8) {
                        Text(item.preview)
                            .font(NXFont.preview)
                            .foregroundStyle(hasUnread ? NXColor.text : NXColor.textSecondary)
                            .lineLimit(1)

                        Spacer(minLength: 6)

                        if hasUnread {
                            NXBadge(count: item.unread, muted: item.muted)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityTitle)
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

struct ChatRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.72 : 1)
            .animation(NXMotion.enabled(NXMotion.quick), value: configuration.isPressed)
    }
}

// MARK: - Новый чат

struct NewChatView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    var onCreate: (APIChat) -> Void

    @State private var query = ""
    @State private var results: [APIUser] = []
    @State private var isSearching = false
    @State private var starting: String?

    init(onCreate: @escaping (APIChat) -> Void) {
        self.onCreate = onCreate
    }

    var body: some View {
        NavigationStack {
            ZStack {
                NXScreenBackground()

                VStack(spacing: 14) {
                    NXSearchField(text: $query, placeholder: "Имя или @username")
                        .padding(.horizontal, NXMetric.screenPadding)

                    content
                }
                .padding(.top, 6)
            }
            .navigationTitle("Новый диалог")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
            .presentationDragIndicator(.visible)
            .task(id: query) {
                await search()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if isSearching && results.isEmpty {
            VStack(spacing: 12) {
                ProgressView().tint(NXColor.accent)
                Text("Ищем людей…")
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
            }
            .padding(.top, 60)
            Spacer()
        } else if results.isEmpty {
            NXEmptyState(
                icon: "person.badge.plus",
                title: query.count < 3 ? "Кого найти?" : "Никого не нашли",
                message: query.count < 3
                    ? "Введите минимум 3 символа username."
                    : "Проверьте написание или попросите собеседника создать аккаунт."
            )
            .padding(.bottom, 40)
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { pair in
                        Button {
                            Task { await start(pair.element) }
                        } label: {
                            userRow(pair.element)
                        }
                        .buttonStyle(ChatRowButtonStyle())
                        .disabled(starting != nil)

                        if pair.offset < results.count - 1 {
                            NXDivider(leading: 60)
                        }
                    }
                }
                .background(NXColor.card, in: RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous)
                        .stroke(NXColor.hairline, lineWidth: 1)
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(TapGesture().onEnded {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                to: nil, from: nil, for: nil)
            })
        }
    }

    private func userRow(_ user: APIUser) -> some View {
        HStack(spacing: 12) {
            AvatarView(name: user.displayName.isEmpty ? user.username : user.displayName,
                       size: 44, url: user.avatarURL)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(user.displayName.isEmpty ? user.username : user.displayName)
                        .font(NXFont.chatName)
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)
                    if user.verified == true {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                    }
                }
                Text("@\(user.username)")
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
            }

            Spacer()

            if starting == user.id {
                ProgressView().tint(NXColor.accent)
            } else {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                    .frame(width: 30, height: 30)
                    .background(NXColor.accentSoft, in: Circle())
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 66)
        .contentShape(Rectangle())
    }

    private func search() async {
        let value = query.trimmingCharacters(in: .whitespaces)
        guard value.count >= 3 else {
            results = []
            isSearching = false
            return
        }
        try? await Task.sleep(nanoseconds: 280_000_000)
        if Task.isCancelled { return }

        isSearching = true
        let found = await session.searchUsers(value)
        if !Task.isCancelled {
            results = found
            isSearching = false
        }
    }

    private func start(_ user: APIUser) async {
        Haptics.tap()
        starting = user.id
        if let chat = await session.startChat(with: user) {
            onCreate(chat)
        }
        starting = nil
    }
}
