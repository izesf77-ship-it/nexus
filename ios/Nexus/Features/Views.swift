//
//  Views.swift
//  NEXUS
//
//  Экраны: онбординг, список чатов, диалог, новый чат, настройки, устройства.
//  Светлая тема по умолчанию; тёмная — в настройках.
//

import SwiftUI
import UIKit

// MARK: - Поля ввода

struct NXField: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(NXColor.textSecondary)

            Group {
                if secure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .font(NXFont.body)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(.horizontal, 14)
            .frame(height: 50)
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(NXColor.separator, lineWidth: 1)
            }
        }
    }
}

// MARK: - Онбординг

struct OnboardingView: View {
    @EnvironmentObject private var session: AppSession

    @State private var username = ""
    @State private var recoveryKey = ""
    @State private var showRecovery = false

    private var canCreate: Bool { username.trimmingCharacters(in: .whitespaces).count >= 5 }
    private var canSignIn: Bool { canCreate && !recoveryKey.isEmpty }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Spacer(minLength: 48)

                NexusMark(size: 58)

                Text("NEXUS")
                    .font(.system(size: 32, weight: .bold))
                    .tracking(-0.6)
                    .foregroundStyle(NXColor.text)
                    .padding(.top, 20)

                Text("Приватный мессенджер.\nСервер не видит ваши сообщения.")
                    .font(.system(size: 16))
                    .foregroundStyle(NXColor.textSecondary)
                    .lineSpacing(3)
                    .padding(.top, 8)

                VStack(spacing: 14) {
                    NXField(title: "Username", placeholder: "например, anna", text: $username)
                    NXField(title: "Recovery key", placeholder: "только для входа", text: $recoveryKey, secure: true)
                }
                .padding(.top, 32)

                if let error = session.error {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 14))
                        Text(error)
                            .font(.system(size: 13.5))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(NXColor.danger)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(NXColor.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.top, 14)
                }

                VStack(spacing: 10) {
                    Button("Создать аккаунт") {
                        Task { await session.createAccount(username: username.lowercased()) }
                    }
                    .buttonStyle(PrimaryButtonStyle(enabled: canCreate))
                    .disabled(!canCreate || session.isWorking)

                    Button("Войти по recovery key") {
                        Task { await session.signIn(username: username.lowercased(), recoveryKey: recoveryKey) }
                    }
                    .buttonStyle(SecondaryButtonStyle(enabled: canSignIn))
                    .disabled(!canSignIn || session.isWorking)
                }
                .padding(.top, 22)

                if session.isWorking {
                    HStack(spacing: 8) {
                        ProgressView().tint(NXColor.accent)
                        Text("Соединяемся…")
                            .font(NXFont.caption)
                            .foregroundStyle(NXColor.textSecondary)
                    }
                    .padding(.top, 16)
                }

                Text("Ключ шифрования создаётся на этом устройстве и не покидает его. Восстановить аккаунт без recovery key невозможно.")
                    .font(.system(size: 12))
                    .foregroundStyle(NXColor.textTertiary)
                    .lineSpacing(2)
                    .padding(.top, 28)

                Spacer(minLength: 24)
            }
            .padding(.horizontal, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(NXColor.bg.ignoresSafeArea())
        .onChange(of: session.pendingRecovery) { _, value in
            if value != nil { showRecovery = true }
        }
        .sheet(isPresented: $showRecovery) {
            RecoveryKeySheet(key: session.pendingRecovery ?? "") { showRecovery = false }
        }
    }
}

private struct RecoveryKeySheet: View {
    let key: String
    var onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "key.horizontal.fill")
                .font(.system(size: 26))
                .foregroundStyle(NXColor.accent)
                .padding(.top, 8)

            Text("Сохраните recovery key")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(NXColor.text)

            Text("Он показывается один раз. Без него и без этого устройства доступ к аккаунту будет потерян.")
                .font(NXFont.body)
                .foregroundStyle(NXColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(key)
                .font(.system(size: 15, design: .monospaced))
                .foregroundStyle(NXColor.text)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(NXColor.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .textSelection(.enabled)

            Button("Скопировать") {
                UIPasteboard.general.string = key
                Haptics.success()
            }
            .buttonStyle(SecondaryButtonStyle())

            Button("Я сохранил ключ", action: onDone)
                .buttonStyle(PrimaryButtonStyle())

            Spacer(minLength: 0)
        }
        .padding(24)
        .background(NXColor.bg.ignoresSafeArea())
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Список чатов

struct ChatsView: View {
    @EnvironmentObject private var session: AppSession

    @State private var query = ""
    @State private var showNewChat = false
    @State private var showSettings = false
    @State private var pendingChat: APIChat?
    @State private var openPendingChat = false

    private var filtered: [ChatItem] {
        guard !query.isEmpty else { return session.chats }
        return session.chats.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                NXColor.bg.ignoresSafeArea()

                VStack(spacing: 0) {
                    header

                    if session.chats.isEmpty && !session.isLoadingChats {
                        EmptyStateView(
                            icon: "bubble.left.and.bubble.right",
                            title: "Пока нет чатов",
                            message: "Найдите человека по username — переписка сразу шифруется на вашем устройстве.",
                            actionTitle: "Начать диалог"
                        ) {
                            showNewChat = true
                        }
                    } else {
                        list
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $openPendingChat) {
                if let chat = pendingChat {
                    ChatView(chat: chat)
                }
            }
            .sheet(isPresented: $showNewChat) {
                NewChatView { chat in
                    pendingChat = chat
                    showNewChat = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        openPendingChat = true
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
            }
            .task {
                if session.chats.isEmpty {
                    await session.refreshChats()
                }
            }
            .alert("Ошибка", isPresented: Binding(
                get: { session.error != nil },
                set: { if !$0 { session.error = nil } }
            )) {
                Button("OK", role: .cancel) { session.error = nil }
            } message: {
                Text(session.error ?? "")
            }
        }
    }

    private var header: some View {
        VStack(spacing: 10) {
            HStack(alignment: .center) {
                Text("Чаты")
                    .font(NXFont.largeTitle)
                    .foregroundStyle(NXColor.text)

                Spacer()

                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 19, weight: .regular))
                        .foregroundStyle(NXColor.accent)
                        .frame(width: 38, height: 38)
                        .background(NXColor.field, in: Circle())
                }
                .buttonStyle(.plain)

                Button {
                    showNewChat = true
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(NXColor.accentSolid, in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)

            SearchField(text: $query)
                .padding(.horizontal, 16)
        }
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(NXColor.bg)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(filtered) { item in
                    if let chat = session.chatModels[item.id] {
                        NavigationLink {
                            ChatView(chat: chat)
                        } label: {
                            ChatRowView(item: item)
                        }
                        .buttonStyle(.plain)
                    } else {
                        ChatRowView(item: item)
                    }

                    Divider()
                        .overlay(NXColor.separator)
                        .padding(.leading, 82)
                }
            }
            .padding(.bottom, 24)
        }
        .refreshable {
            await session.refreshChats()
        }
    }
}

struct ChatRowView: View {
    let item: ChatItem

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(name: item.title)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.title)
                        .font(NXFont.chatName)
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if let date = item.date {
                        Text(NXDate.listStamp(date))
                            .font(NXFont.caption)
                            .foregroundStyle(NXColor.textTertiary)
                    }
                }

                HStack(spacing: 8) {
                    Text(item.preview)
                        .font(NXFont.preview)
                        .foregroundStyle(NXColor.textSecondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if item.unread > 0 {
                        UnreadBadge(count: item.unread)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: NXMetric.rowHeight)
        .contentShape(Rectangle())
    }
}

// MARK: - Диалог

struct ChatView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss
    let chat: APIChat

    @State private var draft = ""
    @State private var isLoading = true
    @FocusState private var inputFocused: Bool

    private var items: [ChatMessage] { session.messages[chat.id] ?? [] }
    private var canSend: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    init(chat: APIChat) {
        self.chat = chat
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    if isLoading && items.isEmpty {
                        skeleton
                    }

                    ForEach(Array(items.enumerated()), id: \.element.id) { pair in
                        messageRow(pair.element, at: pair.offset)
                    }

                    Color.clear
                        .frame(height: 1)
                        .id("bottom")
                }
                .padding(.vertical, 10)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: items.count) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                // Новое сообщение при открытом чате считается прочитанным.
                Task { await session.markRead(chat) }
            }
            .onChange(of: isLoading) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onAppear {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
        .background(NXColor.chatBg.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(NXColor.accent)
                }
            }
            ToolbarItem(placement: .principal) {
                HStack(spacing: 9) {
                    AvatarView(name: chat.displayTitle, size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(chat.displayTitle)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(NXColor.text)
                            .lineLimit(1)
                        Text("сквозное шифрование")
                            .font(.system(size: 11.5))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                }
            }
        }
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(NXColor.bg, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .task {
            draft = Drafts.text(for: chat.id)
            await session.loadMessages(for: chat)
            isLoading = false
        }
        .onChange(of: draft) { _, value in
            Drafts.save(value, for: chat.id)
        }
        .alert("Ошибка", isPresented: Binding(
            get: { session.error != nil },
            set: { if !$0 { session.error = nil } }
        )) {
            Button("OK", role: .cancel) { session.error = nil }
        } message: {
            Text(session.error ?? "")
        }
    }

    private func messageRow(_ message: ChatMessage, at index: Int) -> some View {
        let previous = index > 0 ? items[index - 1] : nil
        let next = index + 1 < items.count ? items[index + 1] : nil

        let showsDay = previous.map { !Calendar.current.isDate($0.createdAt, inSameDayAs: message.createdAt) } ?? true
        let sameSenderBefore = previous.map { $0.senderId == message.senderId } ?? false
        let closeBefore = previous.map { message.createdAt.timeIntervalSince($0.createdAt) < 300 } ?? false
        let sameSenderAfter = next.map { $0.senderId == message.senderId } ?? false
        let closeAfter = next.map { $0.createdAt.timeIntervalSince(message.createdAt) < 300 } ?? false

        return VStack(spacing: 0) {
            if showsDay {
                Text(NXDate.dayHeader(message.createdAt))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(NXColor.textSecondary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 4)
                    .background(NXColor.card.opacity(0.85), in: Capsule())
                    .padding(.vertical, 8)
            }

            MessageRow(
                message: message,
                isOutgoing: message.senderId == session.userId,
                isFirst: showsDay || !sameSenderBefore || !closeBefore,
                isLast: !sameSenderAfter || !closeAfter,
                onRetry: { Task { await session.retry(message, in: chat) } }
            )
            .padding(.top, showsDay || !sameSenderBefore || !closeBefore ? 8 : 2)
            .onAppear {
                if index == 0 {
                    Task { await session.loadOlder(for: chat) }
                }
            }
        }
    }

    private var skeleton: some View {
        VStack(spacing: 10) {
            ForEach(0..<6, id: \.self) { index in
                HStack {
                    if index % 2 == 0 { Spacer() }
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(NXColor.card.opacity(0.7))
                        .frame(width: index % 3 == 0 ? 220 : 160, height: 40)
                    if index % 2 != 0 { Spacer() }
                }
                .padding(.horizontal, 12)
            }
        }
        .padding(.top, 20)
        .redacted(reason: .placeholder)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Сообщение", text: $draft, axis: .vertical)
                .font(NXFont.message)
                .lineLimit(1...5)
                .focused($inputFocused)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(NXColor.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(NXColor.separator, lineWidth: 1)
                }

            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(canSend ? NXColor.accentSolid : NXColor.textTertiary.opacity(0.4), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .animation(.easeOut(duration: 0.15), value: canSend)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(NXColor.separator).frame(height: 0.5)
        }
    }

    private func send() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = ""
        Drafts.clear(chat.id)
        Task { await session.send(text, to: chat) }
    }
}

struct MessageRow: View {
    let message: ChatMessage
    let isOutgoing: Bool
    let isFirst: Bool
    let isLast: Bool
    let onRetry: () -> Void

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            if isOutgoing { Spacer(minLength: 52) }

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .bottom, spacing: 6) {
                    Text(message.text)
                        .font(NXFont.message)
                        .foregroundStyle(isOutgoing ? Color.white : NXColor.text)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 3) {
                        Text(NXDate.timeString(message.createdAt))
                        statusIcon
                    }
                    .font(NXFont.meta)
                    .foregroundStyle(isOutgoing ? Color.white.opacity(0.75) : NXColor.textTertiary)
                    .padding(.bottom, 1)
                }

                if message.status == .failed {
                    Button(action: onRetry) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                            Text("Не отправлено · повторить")
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(NXColor.danger)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.init(top: 7, leading: 11, bottom: 8, trailing: 11))
            .frame(maxWidth: NXMetric.bubbleMaxWidth, alignment: .leading)
            .background {
                BubbleBackground(isOutgoing: isOutgoing, isFirstInGroup: isFirst, isLastInGroup: isLast)
            }
            .contextMenu {
                Button {
                    UIPasteboard.general.string = message.text
                    Haptics.tap()
                } label: {
                    Label("Копировать", systemImage: "doc.on.doc")
                }
                if message.status == .failed {
                    Button {
                        onRetry()
                    } label: {
                        Label("Отправить ещё раз", systemImage: "arrow.clockwise")
                    }
                }
            }

            if !isOutgoing { Spacer(minLength: 52) }
        }
        .padding(.horizontal, 12)
    }

    @ViewBuilder
    private var statusIcon: some View {
        if isOutgoing {
            switch message.status {
            case .sending:
                Image(systemName: "clock")
                    .font(.system(size: 9, weight: .semibold))
            case .sent:
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 10, weight: .bold))
            }
        }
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

    init(onCreate: @escaping (APIChat) -> Void) {
        self.onCreate = onCreate
    }

    var body: some View {
        NavigationStack {
            ZStack {
                NXColor.bg.ignoresSafeArea()

                VStack(spacing: 12) {
                    SearchField(text: $query, placeholder: "Имя или username")
                        .padding(.horizontal, 16)

                    if isSearching && results.isEmpty {
                        ProgressView().tint(NXColor.accent).padding(.top, 40)
                        Spacer()
                    } else if results.isEmpty {
                        EmptyStateView(
                            icon: "person.badge.plus",
                            title: query.count < 3 ? "Кого найти?" : "Никого не нашли",
                            message: query.count < 3
                                ? "Введите минимум 3 символа username."
                                : "Проверьте написание или попросите собеседника создать аккаунт."
                        )
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(results) { user in
                                    Button {
                                        Task { await start(user) }
                                    } label: {
                                        userRow(user)
                                    }
                                    .buttonStyle(.plain)

                                    Divider()
                                        .overlay(NXColor.separator)
                                        .padding(.leading, 72)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Новый чат")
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

    private func userRow(_ user: APIUser) -> some View {
        HStack(spacing: 12) {
            AvatarView(name: user.displayName.isEmpty ? user.username : user.displayName, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(user.displayName.isEmpty ? user.username : user.displayName)
                    .font(NXFont.chatName)
                    .foregroundStyle(NXColor.text)
                Text("@\(user.username)")
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(NXColor.textTertiary)
        }
        .padding(.horizontal, 16)
        .frame(height: 64)
        .contentShape(Rectangle())
    }

    private func search() async {
        let value = query.trimmingCharacters(in: .whitespaces)
        guard value.count >= 3 else {
            results = []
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
            onCreate(chat)
        }
    }
}

// MARK: - Настройки

struct SettingsView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearance") private var appearance = "light"

    @State private var showDevices = false

    init() {}

    private var version: String {
        "\(BuildStamp.version) (\(BuildStamp.build))"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    profileCard
                    appearanceCard
                    securityCard
                    aboutCard
                    signOutButton
                }
                .padding(16)
            }
            .background(NXColor.bg.ignoresSafeArea())
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                        .foregroundStyle(NXColor.accent)
                }
            }
            .navigationDestination(isPresented: $showDevices) {
                DevicesView()
            }
        }
    }

    private var profileCard: some View {
        HStack(spacing: 14) {
            AvatarView(name: session.myName, size: 60)
            VStack(alignment: .leading, spacing: 3) {
                Text(session.myName)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                if let me = session.me {
                    Text("@\(me.username)")
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                }
                Text("Ключи хранятся только на устройстве")
                    .font(.system(size: 11.5))
                    .foregroundStyle(NXColor.textTertiary)
            }
            Spacer()
        }
        .padding(16)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(NXColor.separator, lineWidth: 1)
        }
    }

    private var appearanceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Оформление")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(NXColor.textSecondary)

            HStack(spacing: 8) {
                themeButton("Светлая", value: "light", icon: "sun.max")
                themeButton("Тёмная", value: "dark", icon: "moon")
                themeButton("Система", value: "system", icon: "circle.lefthalf.filled")
            }
        }
        .padding(16)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(NXColor.separator, lineWidth: 1)
        }
    }

    private func themeButton(_ title: String, value: String, icon: String) -> some View {
        let selected = appearance == value
        return Button {
            appearance = value
            Haptics.tap()
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 56)
            .foregroundStyle(selected ? Color.white : NXColor.textSecondary)
            .background(
                selected ? NXColor.accentSolid : NXColor.field,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private var securityCard: some View {
        Button {
            showDevices = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 18))
                    .foregroundStyle(NXColor.accent)
                    .frame(width: 34, height: 34)
                    .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("Устройства и сессии")
                        .font(NXFont.body)
                        .foregroundStyle(NXColor.text)
                    Text("Отозвать чужой вход")
                        .font(.system(size: 12))
                        .foregroundStyle(NXColor.textSecondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NXColor.textTertiary)
            }
            .padding(16)
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(NXColor.separator, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    private var aboutCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("О приложении")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(NXColor.textSecondary)

            row("Версия", BuildStamp.version)
            Divider().overlay(NXColor.separator)
            row("Сборка", BuildStamp.build)
            Divider().overlay(NXColor.separator)
            row("Канал", BuildStamp.channel)
            Divider().overlay(NXColor.separator)
            row("Коммит", BuildStamp.commitShort)
            Divider().overlay(NXColor.separator)
            row("Собрано", BuildStamp.date)
            Divider().overlay(NXColor.separator)
            row("Конфигурация", BuildStamp.configuration)
            Divider().overlay(NXColor.separator)
            row("Bundle ID", BuildStamp.bundleID)
            Divider().overlay(NXColor.separator)
            row("Шифрование", "MLS (OpenMLS)")
            Divider().overlay(NXColor.separator)
            row("Сервер видит", "только шифротекст")

            Button {
                UIPasteboard.general.string = BuildStamp.report
                Haptics.tap()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Скопировать сведения о сборке")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .foregroundStyle(NXColor.accent)
                .frame(maxWidth: .infinity)
                .frame(height: 38)
                .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
        }
        .padding(16)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(NXColor.separator, lineWidth: 1)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(NXFont.body)
                .foregroundStyle(NXColor.text)
            Spacer(minLength: 8)
            Text(value)
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
    }

    private var signOutButton: some View {
        Button {
            Task { await session.signOut(); dismiss() }
        } label: {
            Text("Выйти из аккаунта")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(NXColor.danger)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(NXColor.separator, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .padding(.top, 4)
    }
}

// MARK: - Устройства

struct DevicesView: View {
    @EnvironmentObject private var session: AppSession

    @State private var devices: [APIDevice] = []
    @State private var isLoading = true
    @State private var pendingRevoke: APIDevice?

    init() {}

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if isLoading {
                    ProgressView().tint(NXColor.accent).padding(.top, 40)
                } else if devices.isEmpty {
                    EmptyStateView(icon: "iphone.slash",
                                   title: "Нет устройств",
                                   message: "Список появится, когда вы войдёте с другого устройства.")
                } else {
                    VStack(spacing: 0) {
                        ForEach(devices) { device in
                            deviceRow(device)
                            if device.id != devices.last?.id {
                                Divider().overlay(NXColor.separator).padding(.leading, 62)
                            }
                        }
                    }
                    .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(NXColor.separator, lineWidth: 1)
                    }
                    .padding(16)
                }
            }
        }
        .background(NXColor.bg.ignoresSafeArea())
        .navigationTitle("Устройства")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            devices = await session.devices()
            isLoading = false
        }
        .confirmationDialog(
            "Отозвать устройство?",
            isPresented: Binding(
                get: { pendingRevoke != nil },
                set: { if !$0 { pendingRevoke = nil } }
            ),
            presenting: pendingRevoke
        ) { device in
            Button("Отозвать", role: .destructive) {
                Task {
                    await session.revoke(device)
                    devices = await session.devices()
                }
            }
            Button("Отмена", role: .cancel) { pendingRevoke = nil }
        } message: { device in
            Text("«\(device.name)» потеряет доступ к новым сообщениям.")
        }
    }

    private func deviceRow(_ device: APIDevice) -> some View {
        HStack(spacing: 12) {
            Image(systemName: device.platform == "ios" ? "iphone" : "desktopcomputer")
                .font(.system(size: 17))
                .foregroundStyle(NXColor.accent)
                .frame(width: 34, height: 34)
                .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(NXFont.body)
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)

                    if device.isRevoked {
                        Text("отозвано")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(NXColor.danger)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(NXColor.danger.opacity(0.1), in: Capsule())
                    } else if device.trusted == true {
                        Text("доверенное")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(NXColor.online)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(NXColor.online.opacity(0.12), in: Capsule())
                    }
                }

                Text(String(device.id.prefix(10)) + "…")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(NXColor.textTertiary)
            }

            Spacer()

            if !device.isRevoked {
                Button {
                    pendingRevoke = device
                } label: {
                    Image(systemName: "xmark.circle")
                        .font(.system(size: 18))
                        .foregroundStyle(NXColor.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 64)
    }
}
