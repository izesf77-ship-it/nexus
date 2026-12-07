//
//  ChatView.swift
//  NexusAndroid
//
//  Экран переписки. Пузыри, время, «часики» у неподтверждённого сообщения и
//  ошибка у неотправленного — всё рисуется по состоянию Session, а текст
//  приходит уже расшифрованным: MLS живёт в общем слое.
//

import SwiftUI
import NexusCore

struct ChatView: View {
    let session: Session
    let chat: APIChat
    @Environment(\.nx) var p
    @FocusState var composerFocused: Bool

    var body: some View {
        NavigationStack {
            ZStack {
                p.bg.ignoresSafeArea()

                VStack(spacing: 0) {
                    messageList
                    if !isSystem {
                        Divider().overlay(p.hairline)
                        composerBar
                    }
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
                    Text(message.text.isEmpty ? "…" : message.text)
                        .font(.system(size: 15, weight: message.system != nil ? .semibold : .regular))
                        .foregroundStyle(mine ? p.bubbleOutText : p.text)
                        .fixedSize(horizontal: false, vertical: true)
                    if let body = message.system?.body, !body.isEmpty {
                        Text(body)
                            .font(.system(size: 13.5))
                            .foregroundStyle(p.textSecondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 4) {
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
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(mine ? p.bubbleOut : p.bubbleIn)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            if !mine { Spacer(minLength: 48) }
        }
    }

    // MARK: - Ввод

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
                Image(systemName: "arrow.up")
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
        .background(p.card)
    }

    var canSend: Bool {
        !session.isSending
            && !session.composer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
