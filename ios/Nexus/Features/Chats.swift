//
//  Chats.swift
//  NEXUS
//
//  Список переписок: заголовок, поиск, карточки диалогов, пустое состояние.
//

import SwiftUI
import UIKit

struct ChatsTab: View {
    @EnvironmentObject private var session: AppSession

    @State private var query = ""
    @State private var showNewChat = false
    @State private var pendingChat: APIChat?
    @State private var openChat = false

    private var filtered: [ChatItem] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return session.chats }
        return session.chats.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                NXColor.bg.ignoresSafeArea()

                VStack(spacing: 0) {
                    header

                    if session.chats.isEmpty && session.isLoadingChats {
                        NXChatSkeleton()
                        Spacer(minLength: 0)
                    } else if session.chats.isEmpty {
                        NXEmptyState(
                            icon: "bubble.left.and.bubble.right",
                            title: "Пока тихо",
                            message: "Найдите человека по username — переписка сразу шифруется на этом устройстве.",
                            actionTitle: "Начать диалог"
                        ) {
                            showNewChat = true
                        }
                    } else if filtered.isEmpty {
                        NXEmptyState(icon: "magnifyingglass",
                                     title: "Ничего не найдено",
                                     message: "Попробуйте другое имя или username.")
                    } else {
                        list
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $openChat) {
                if let chat = pendingChat {
                    ChatView(chat: chat)
                }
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
            .task {
                if session.chats.isEmpty {
                    await session.refreshChats()
                }
            }
        }
    }

    private var header: some View {
        VStack(spacing: 14) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Чаты")
                        .font(NXFont.largeTitle)
                        .foregroundStyle(NXColor.text)
                    Text(subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(NXColor.textSecondary)
                }

                Spacer()

                NXGlassButton(systemName: "square.and.pencil") {
                    Haptics.tap()
                    showNewChat = true
                }
            }

            NXSearchField(text: $query, placeholder: "Поиск по чатам")
        }
        .padding(.horizontal, NXMetric.screenPadding)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }

    private var subtitle: String {
        let total = session.chats.count
        if total == 0 { return "Личные диалоги" }
        let unread = session.chats.reduce(0) { $0 + $1.unread }
        return unread > 0 ? "\(total) диалогов · \(unread) новых" : "\(total) диалогов"
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(filtered) { item in
                    Button {
                        guard let chat = session.chatModels[item.id] else { return }
                        Haptics.tap()
                        pendingChat = chat
                        openChat = true
                    } label: {
                        ChatRow(item: item)
                    }
                    .buttonStyle(ChatRowButtonStyle())
                    .contextMenu {
                        Button {
                            UIPasteboard.general.string = item.title
                        } label: {
                            Label("Скопировать имя", systemImage: "doc.on.doc")
                        }
                    }
                }
            }
            .padding(.horizontal, NXMetric.screenPadding)
            .padding(.bottom, 110)
        }
        .scrollIndicators(.hidden)
        .refreshable {
            await session.refreshChats()
        }
    }
}

struct ChatRow: View {
    let item: ChatItem

    var body: some View {
        HStack(spacing: 13) {
            AvatarView(name: item.title, size: 52, online: false)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.title)
                        .font(NXFont.chatName)
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if let date = item.date {
                        Text(NXDate.listStamp(date))
                            .font(.system(size: 11.5, weight: item.unread > 0 ? .semibold : .regular))
                            .foregroundStyle(item.unread > 0 ? NXColor.accent : NXColor.textTertiary)
                    }
                }

                HStack(spacing: 8) {
                    Text(item.preview)
                        .font(NXFont.preview)
                        .foregroundStyle(item.unread > 0 ? NXColor.textSecondary : NXColor.textTertiary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if item.unread > 0 {
                        NXBadge(count: item.unread)
                    }
                }
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 12)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(NXColor.separator, lineWidth: 1)
        }
        .contentShape(Rectangle())
    }
}

struct ChatRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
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
                NXColor.bg.ignoresSafeArea()

                VStack(spacing: 14) {
                    NXSearchField(text: $query, placeholder: "Имя или @username")
                        .padding(.horizontal, NXMetric.screenPadding)

                    content
                }
                .padding(.top, 10)
            }
            .navigationTitle("Новый диалог")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(NXColor.accent)
                }
            }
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
            .padding(.top, 50)
            Spacer()
        } else if results.isEmpty {
            NXEmptyState(
                icon: "person.badge.plus",
                title: query.count < 3 ? "Кого найти?" : "Никого не нашли",
                message: query.count < 3
                    ? "Введите минимум 3 символа username."
                    : "Проверьте написание или попросите собеседника создать аккаунт."
            )
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(results) { user in
                        Button {
                            Task { await start(user) }
                        } label: {
                            userRow(user)
                        }
                        .buttonStyle(ChatRowButtonStyle())
                        .disabled(starting != nil)
                    }
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
        }
    }

    private func userRow(_ user: APIUser) -> some View {
        HStack(spacing: 13) {
            AvatarView(name: user.displayName.isEmpty ? user.username : user.displayName, size: 46)

            VStack(alignment: .leading, spacing: 2) {
                Text(user.displayName.isEmpty ? user.username : user.displayName)
                    .font(NXFont.chatName)
                    .foregroundStyle(NXColor.text)
                    .lineLimit(1)
                Text("@\(user.username)")
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
            }

            Spacer()

            if starting == user.id {
                ProgressView().tint(NXColor.accent)
            } else {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                    .frame(width: 30, height: 30)
                    .background(NXColor.accentSoft, in: Circle())
            }
        }
        .padding(12)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(NXColor.separator, lineWidth: 1)
        }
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
