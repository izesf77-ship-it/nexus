//
//  Contacts.swift
//  NEXUS
//
//  Контакты — это люди, с которыми уже есть диалог, плюс поиск по username.
//  Отдельной адресной книги нет: сервер не получает доступ к контактам
//  телефона, и это осознанное решение.
//

import SwiftUI

struct ContactsTab: View {
    @EnvironmentObject private var session: AppSession

    @State private var query = ""
    @State private var results: [APIUser] = []
    @State private var isSearching = false
    @State private var pendingChat: APIChat?
    @State private var openChat = false

    private struct Contact: Identifiable {
        let id: String
        let name: String
        let username: String
        let chat: APIChat
    }

    private var contacts: [Contact] {
        var seen = Set<String>()
        var list: [Contact] = []
        for chat in session.chats {
            guard let peerId = chat.peerId, !seen.contains(peerId),
                  let model = session.chatModels[chat.id] else { continue }
            seen.insert(peerId)
            list.append(Contact(id: peerId,
                                name: chat.title,
                                username: chat.peerUsername ?? "",
                                chat: model))
        }
        return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var filtered: [Contact] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return contacts }
        return contacts.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.username.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                NXColor.bg.ignoresSafeArea()

                VStack(spacing: 0) {
                    header

                    if query.count >= 3 {
                        searchResults
                    } else if contacts.isEmpty {
                        NXEmptyState(icon: "person.2",
                                     title: "Пока никого",
                                     message: "Здесь появятся люди, с которыми вы переписываетесь. Начните с поиска по username.")
                            .padding(.bottom, 60)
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
            .task(id: query) {
                await search()
            }
        }
    }

    private func search() async {
        let value = query.trimmingCharacters(in: .whitespaces)
        guard value.count >= 3 else {
            results = []
            isSearching = false
            return
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        if Task.isCancelled { return }

        isSearching = true
        let found = await session.searchUsers(value)
        if !Task.isCancelled {
            results = found
            isSearching = false
        }
    }

    private var header: some View {
        VStack(spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Контакты")
                        .font(NXFont.largeTitle)
                        .foregroundStyle(NXColor.text)
                    Text(contacts.isEmpty ? "Люди из ваших диалогов" : "\(contacts.count) человек")
                        .font(.system(size: 12.5))
                        .foregroundStyle(NXColor.textSecondary)
                }
                Spacer()
            }

            NXSearchField(text: $query, placeholder: "Имя или @username")
        }
        .padding(.horizontal, NXMetric.screenPadding)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(filtered) { contact in
                    Button {
                        Haptics.tap()
                        pendingChat = contact.chat
                        openChat = true
                    } label: {
                        HStack(spacing: 13) {
                            AvatarView(name: contact.name, size: 48)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(contact.name)
                                    .font(NXFont.chatName)
                                    .foregroundStyle(NXColor.text)
                                    .lineLimit(1)
                                Text("@\(contact.username)")
                                    .font(NXFont.caption)
                                    .foregroundStyle(NXColor.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "bubble.left")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(NXColor.accent)
                                .frame(width: 34, height: 34)
                                .background(NXColor.accentSoft, in: Circle())
                        }
                        .padding(12)
                        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(NXColor.separator, lineWidth: 1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(ChatRowButtonStyle())
                }
            }
            .padding(.horizontal, NXMetric.screenPadding)
            .padding(.bottom, 110)
        }
        .scrollIndicators(.hidden)
        .refreshable { await session.refreshChats() }
    }

    @ViewBuilder
    private var searchResults: some View {
        if isSearching && results.isEmpty {
            VStack(spacing: 10) {
                ProgressView().tint(NXColor.accent)
                Text("Ищем…").font(NXFont.caption).foregroundStyle(NXColor.textSecondary)
            }
            .padding(.top, 50)
            Spacer()
        } else if results.isEmpty {
            NXEmptyState(icon: "person.badge.plus",
                         title: "Никого не нашли",
                         message: "Проверьте username: он состоит из латиницы, цифр и _.")
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(results) { user in
                        Button {
                            Task { await start(user) }
                        } label: {
                            HStack(spacing: 13) {
                                AvatarView(name: user.displayName.isEmpty ? user.username : user.displayName,
                                           size: 48)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(user.displayName.isEmpty ? user.username : user.displayName)
                                        .font(NXFont.chatName)
                                        .foregroundStyle(NXColor.text)
                                    Text("@\(user.username)")
                                        .font(NXFont.caption)
                                        .foregroundStyle(NXColor.textSecondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(NXColor.accent)
                                    .frame(width: 32, height: 32)
                                    .background(NXColor.accentSoft, in: Circle())
                            }
                            .padding(12)
                            .background(NXColor.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .stroke(NXColor.separator, lineWidth: 1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(ChatRowButtonStyle())
                    }
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.bottom, 110)
            }
            .scrollIndicators(.hidden)
        }
    }

    private func start(_ user: APIUser) async {
        Haptics.tap()
        if let chat = await session.startChat(with: user) {
            query = ""
            results = []
            pendingChat = chat
            openChat = true
        }
    }
}
