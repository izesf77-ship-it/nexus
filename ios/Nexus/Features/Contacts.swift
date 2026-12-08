//
//  Contacts.swift
//  NEXUS
//
//  Контакты — это люди, с которыми уже есть диалог, плюс поиск по username.
//  Отдельной адресной книги нет: сервер не получает доступ к контактам
//  телефона, и это осознанное решение. Поиск идёт через /v1/users/search,
//  локальной имитации здесь нет.
//

import SwiftUI
import UIKit

struct ContactsTab: View {
    /// Контакты больше не вкладка: их открывают из списка чатов шитом.
    /// В шите нужна кнопка закрытия, во вкладке она была бы лишней.
    var onClose: (() -> Void)? = nil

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
        let avatar: String?
        let verified: Bool
        let chat: APIChat
    }

    private var contacts: [Contact] {
        var seen = Set<String>()
        var list: [Contact] = []
        for chat in session.chats {
            // Официальный канал — не человек: он живёт в списке чатов и не
            // должен попадать в адресную книгу или в свайп «написать».
            guard !chat.official else { continue }
            guard let peerId = chat.peerId, !seen.contains(peerId),
                  let model = session.chatModels[chat.id] else { continue }
            seen.insert(peerId)
            list.append(Contact(id: peerId,
                                name: chat.title,
                                username: chat.peerUsername ?? "",
                                avatar: model.peer?.avatarURL,
                                verified: model.peer?.verified ?? false,
                                chat: model))
        }
        return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var filtered: [Contact] {
        let value = query.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return contacts }
        return contacts.filter {
            $0.name.localizedCaseInsensitiveContains(value) || $0.username.localizedCaseInsensitiveContains(value)
        }
    }

    private var isSearchMode: Bool { query.trimmingCharacters(in: .whitespaces).count >= 3 }

    var body: some View {
        NavigationStack {
            ZStack {
                NXScreenBackground()

                VStack(spacing: 0) {
                    header

                    content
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

    private var header: some View {
        VStack(spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Контакты")
                        .font(NXFont.largeTitle)
                        .tracking(-0.4)
                        .foregroundStyle(NXColor.text)
                    Text(contacts.isEmpty ? "Люди из ваших диалогов" : "\(contacts.count) человек")
                        .font(.system(size: 12.5))
                        .foregroundStyle(NXColor.textSecondary)
                }
                Spacer()

                if let onClose {
                    NXGlassButton(systemName: "xmark", tint: NXColor.textSecondary) {
                        onClose()
                    }
                    .accessibilityLabel("Закрыть")
                }
            }

            NXSearchField(text: $query, placeholder: "Имя или @username")
        }
        .padding(.horizontal, NXMetric.screenPadding)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var content: some View {
        if isSearchMode {
            searchContent
        } else if contacts.isEmpty {
            NXEmptyState(icon: "person.2",
                         title: "Пока никого",
                         message: "Здесь появятся люди, с которыми вы переписываетесь. Начните с поиска по username.")
                .padding(.bottom, 60)
        } else if filtered.isEmpty {
            NXEmptyState(icon: "magnifyingglass",
                         title: "Ничего не найдено",
                         message: "Попробуйте другое имя или username.")
                .padding(.bottom, 60)
        } else {
            List {
                Section {
                    ForEach(filtered) { contact in
                        Button {
                            Haptics.tap()
                            pendingChat = contact.chat
                            openChat = true
                        } label: {
                            contactRow(contact)
                        }
                        .buttonStyle(ChatRowButtonStyle())
                        .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
                        .listRowBackground(NXColor.card)
                        .listRowSeparatorTint(NXColor.hairline)
                        .contextMenu {
                            Button {
                                UIPasteboard.general.string = "@" + contact.username
                                Haptics.tap()
                            } label: {
                                Label("Скопировать @\(contact.username)", systemImage: "at")
                            }
                        }
                    }
                } header: {
                    Text("Люди в диалогах")
                        .font(NXFont.sectionTitle)
                        .foregroundStyle(NXColor.textTertiary)
                        .textCase(nil)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .contentMargins(.bottom, 96, for: .scrollContent)
            .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
            .refreshable { await session.refreshChats() }
        }
    }

    @ViewBuilder
    private var searchContent: some View {
        if isSearching && results.isEmpty {
            VStack(spacing: 10) {
                ProgressView().tint(NXColor.accent)
                Text("Ищем в NEXUS…")
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
            }
            .padding(.top, 60)
            Spacer()
        } else if results.isEmpty {
            NXEmptyState(icon: "person.badge.plus",
                         title: "Никого не нашли",
                         message: "Проверьте username: он состоит из латиницы, цифр и _.")
                .padding(.bottom, 60)
        } else {
            List {
                Section {
                    ForEach(results) { user in
                        Button {
                            Task { await start(user) }
                        } label: {
                            searchRow(user)
                        }
                        .buttonStyle(ChatRowButtonStyle())
                        .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
                        .listRowBackground(NXColor.card)
                        .listRowSeparatorTint(NXColor.hairline)
                    }
                } header: {
                    Text("Найдено в NEXUS")
                        .font(NXFont.sectionTitle)
                        .foregroundStyle(NXColor.textTertiary)
                        .textCase(nil)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .contentMargins(.bottom, 96, for: .scrollContent)
            .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
        }
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
    }

    private func contactRow(_ contact: Contact) -> some View {
        HStack(spacing: 12) {
            AvatarView(name: contact.name, size: 46, url: contact.avatar)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(contact.name)
                        .font(NXFont.chatName)
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)
                    if contact.verified {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                    }
                }
                Text("@\(contact.username)")
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
            }
            Spacer()
            Image(systemName: "bubble.left")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(NXColor.accent)
                .frame(width: 32, height: 32)
                .background(NXColor.accentSoft, in: Circle())
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private func searchRow(_ user: APIUser) -> some View {
        HStack(spacing: 12) {
            AvatarView(name: user.displayName.isEmpty ? user.username : user.displayName,
                       size: 46, url: user.avatarURL)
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
            Image(systemName: "arrow.up.right")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(NXColor.accent)
                .frame(width: 30, height: 30)
                .background(NXColor.accentSoft, in: Circle())
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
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
