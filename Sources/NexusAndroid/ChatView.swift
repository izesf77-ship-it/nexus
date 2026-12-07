//
//  ChatView.swift
//  NexusAndroid
//
//  Экран переписки. Пузыри, время, «часики» у неподтверждённого сообщения и
//  ошибка у неотправленного — всё рисуется по состоянию Session, а текст
//  приходит уже расшифрованным: MLS живёт в общем слое.
//
//  Действия с сообщением открываются тапом по пузырю: на Android нет
//  контекстного меню по долгому нажатию в том виде, к которому привыкли на
//  iOS, а панель снизу одинаково работает и мышью, и пальцем. Ответ, реакция,
//  правка и удаление уходят теми же запросами, что и на iOS: сервер видит
//  только новый MLS-конверт.
//

import SwiftUI
import NexusCore

struct ChatView: View {
    let session: Session
    let chat: APIChat
    @Environment(\.nx) var p
    @FocusState var composerFocused: Bool

    @State var forwardMessage: ChatMessage?
    @State var showForward = false

    /// Набор реакций тот же, что на iOS: шесть самых употребимых эмодзи.
    /// Полный пикер здесь не нужен — он превратил бы панель в клавиатуру.
    static let reactions = ["👍", "❤️", "🔥", "😂", "😮", "🙏"]

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                p.bg.ignoresSafeArea()

                VStack(spacing: 0) {
                    messageList
                    if !isSystem {
                        Divider().overlay(p.hairline)
                        composerArea
                    }
                }

                if let target = session.actionTarget {
                    actionOverlay(target)
                }
            }
            .navigationTitle(chat.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        session.closeChat()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(p.accent)
                    }
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text(chat.displayTitle)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(p.text)
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(p.textSecondary)
                    }
                }
            }
            .task {
                await session.loadMessages(for: chat)
            }
            .sheet(isPresented: $showForward) {
                if let message = forwardMessage {
                    ForwardPicker(session: session, message: message) {
                        showForward = false
                    }
                }
            }
        }
    }

    var subtitle: String {
        if isSystem { return "официальный канал" }
        if let count = chat.memberCount, count > 1 {
            return "\(count) участников"
        }
        return chat.peer.map { "@\($0.username)" } ?? "личный чат"
    }

    var isSystem: Bool { chat.type == "system" }

    // MARK: - Лента

    var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    if session.isLoadingMessages {
                        ProgressView()
                            .tint(p.accent)
                            .padding(.top, 24)
                    }
                    ForEach(session.messages) { message in
                        bubble(message)
                            .id(message.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .onChange(of: session.messages.count) { _, _ in
                if let last = session.messages.last {
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    func bubble(_ message: ChatMessage) -> some View {
        let mine = message.senderId == session.me?.id
        return HStack {
            if mine { Spacer(minLength: 48) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 3) {
                if let forwarded = message.forwardedFrom, !forwarded.isEmpty {
                    Text("Переслано от \(forwarded)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(mine ? p.bubbleOutText.opacity(0.75) : p.textSecondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    if let quoted = quotedMessage(for: message) {
                        quoteBlock(quoted, mine: mine)
                    } else if message.replyTo != nil {
                        Text("Ответ на сообщение")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(mine ? p.bubbleOutText.opacity(0.7) : p.textTertiary)
                    }
                    if !message.text.isEmpty {
                        Text(message.text)
                            .font(.system(size: 15, weight: message.system != nil ? .semibold : .regular))
                            .foregroundStyle(mine ? p.bubbleOutText : p.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let body = message.system?.body, !body.isEmpty {
                        Text(body)
                            .font(.system(size: 13.5))
                            .foregroundStyle(p.textSecondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 4) {
                    if message.editedAt != nil {
                        Text("изм.")
                            .font(.system(size: 10))
                            .foregroundStyle(mine ? p.bubbleOutText.opacity(0.7) : p.textTertiary)
                    }
                    Text(Self.time(message.createdAt))
                        .font(.system(size: 10))
                        .foregroundStyle(mine ? p.bubbleOutText.opacity(0.7) : p.textTertiary)
                    if message.status == .sending {
                        Image(systemName: "clock")
                            .font(.system(size: 9))
                            .foregroundStyle(p.bubbleOutText.opacity(0.7))
                    }
                    if message.status == .failed {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(p.danger)
                    }
                }
                if !message.chips.isEmpty {
                    chips(message, mine: mine)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(mine ? p.bubbleOut : p.bubbleIn)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .onTapGesture {
                guard !isSystem else { return }
                composerFocused = false
                session.actionTarget = message
            }
            if !mine { Spacer(minLength: 48) }
        }
    }

    /// Цитата внутри пузыря. Имя автора берётся из состояния, а не из текста
    /// сообщения: сервер его не знает, а группа — знает.
    func quoteBlock(_ quoted: ChatMessage, mine: Bool) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(mine ? p.bubbleOutText.opacity(0.55) : p.accent)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.senderName(for: quoted))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(mine ? p.bubbleOutText.opacity(0.9) : p.accent)
                    .lineLimit(1)
                Text(quoted.previewText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(mine ? p.bubbleOutText.opacity(0.75) : p.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .padding(.trailing, 4)
    }

    func chips(_ message: ChatMessage, mine: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(message.chips, id: \.emoji) { chip in
                Button {
                    Task { await session.react(message, emoji: chip.emoji) }
                } label: {
                    HStack(spacing: 3) {
                        Text(chip.emoji)
                            .font(.system(size: 12))
                        Text("\(chip.count)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(p.text)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(chip.me ? p.accentSoft : p.field)
                    .overlay(alignment: .center) {
                        Capsule().stroke(chip.me ? p.accent.opacity(0.5) : p.hairline, lineWidth: 1)
                    }
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    func quotedMessage(for message: ChatMessage) -> ChatMessage? {
        guard let id = message.replyTo else { return nil }
        return session.messages.first { $0.id == id }
    }

    // MARK: - Ввод

    var composerArea: some View {
        VStack(spacing: 0) {
            if let target = session.replyTarget {
                contextBar(icon: "arrowshape.turn.up.left",
                           title: "Ответ · \(session.senderName(for: target))",
                           text: target.previewText) {
                    session.cancelReply()
                }
            }
            if let editing = session.editing {
                contextBar(icon: "pencil", title: "Правка", text: editing.text) {
                    session.cancelEdit()
                }
            }
            composerBar
        }
        .background(p.card)
    }

    func contextBar(icon: String, title: String, text: String,
                    onClose: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(p.accent)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(p.accent)
                    .lineLimit(1)
                Text(text.isEmpty ? "Вложение" : text)
                    .font(.system(size: 12))
                    .foregroundStyle(p.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(p.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(p.field, in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .overlay(alignment: .top) {
            Rectangle().fill(p.hairline).frame(height: 1)
        }
    }

    var composerBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Сообщение", text: Binding(
                get: { session.composer },
                set: { session.composer = $0 }
            ), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .foregroundStyle(p.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(p.field)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                // SkipUI принимает только целое число строк.
                .lineLimit(5)
                .focused($composerFocused)

            Button {
                Task { await session.send() }
            } label: {
                Image(systemName: session.editing == nil ? "arrow.up" : "checkmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(canSend ? p.accentSolid : p.textTertiary.opacity(0.4))
                    .clipShape(Circle())
            }
            .disabled(!canSend)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    var canSend: Bool {
        !session.isSending
            && !session.composer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Панель действий

    func actionOverlay(_ message: ChatMessage) -> some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.42)
                .ignoresSafeArea()
                .onTapGesture { session.actionTarget = nil }

            actionPanel(message)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func actionPanel(_ message: ChatMessage) -> some View {
        let mine = message.senderId == session.me?.id
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(Self.reactions, id: \.self) { emoji in
                    Button {
                        Task { await session.react(message, emoji: emoji) }
                    } label: {
                        Text(emoji)
                            .font(.system(size: 21))
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(isMine(message, emoji) ? p.accentSoft : p.field)
                            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider().overlay(p.hairline)

            actionRow("arrowshape.turn.up.left", "Ответить", false) {
                session.beginReply(message)
            }
            if !message.text.isEmpty {
                actionRow("doc.on.doc", "Копировать", false) {
                    UIPasteboard.general.string = message.text
                    session.actionTarget = nil
                }
                actionRow("arrowshape.turn.up.right", "Переслать", false) {
                    session.actionTarget = nil
                    forwardMessage = message
                    showForward = true
                }
            }
            if mine, message.media == nil, !message.isDeleted {
                actionRow("pencil", "Изменить", false) {
                    session.beginEdit(message)
                }
            }
            if mine {
                actionRow("trash", "Удалить", true) {
                    Task { await session.delete(message) }
                }
            }

            Divider().overlay(p.hairline)

            Button {
                session.actionTarget = nil
            } label: {
                Text("Отмена")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(p.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
            }
            .buttonStyle(.plain)
        }
        .background(p.card)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    func isMine(_ message: ChatMessage, _ emoji: String) -> Bool {
        message.chips.contains { $0.me && $0.emoji == emoji }
    }

    func actionRow(_ icon: String, _ title: String, _ destructive: Bool,
                   _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundStyle(destructive ? p.danger : p.textSecondary)
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(destructive ? p.danger : p.text)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(p.card)
        }
        .buttonStyle(.plain)
    }

    static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

/// Выбор чата для пересылки. Показываем только то, что уже есть в списке:
/// пересылка в новый чат — это два действия подряд, и делать их одним экраном
/// значит гадать, какой из них человек не подтвердил.
struct ForwardPicker: View {
    let session: Session
    let message: ChatMessage
    let onClose: () -> Void
    @Environment(\.nx) var p
    @State var busy = false

    var body: some View {
        NavigationStack {
            ZStack {
                p.bg.ignoresSafeArea()
                List {
                    ForEach(targets) { chat in
                        Button {
                            guard !busy else { return }
                            busy = true
                            Task {
                                await session.forward(message, to: chat)
                                onClose()
                            }
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle().fill(chat.isOfficial ? Color.clear : p.accentSoft)
                                    if chat.isOfficial {
                                        Circle().fill(NXPalette.brandGradient)
                                    }
                                    Text(initials(chat.displayTitle))
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(chat.isOfficial ? Color.white : p.accent)
                                }
                                .frame(width: 40, height: 40)

                                Text(chat.displayTitle)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(p.text)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(p.bg)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Переслать")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button("Отмена", action: onClose)
                        .foregroundStyle(p.accent)
                }
            }
        }
    }

    /// Текущий чат исключён: пересылка в него самого — это копия, а не пересылка.
    var targets: [APIChat] {
        session.chats.filter { $0.id != session.openChat?.id && $0.type != "system" }
    }

    func initials(_ title: String) -> String {
        let letters = title.split(separator: " ").prefix(2).compactMap { $0.first }
        let value = String(letters).uppercased()
        return value.isEmpty ? "?" : value
    }
}
