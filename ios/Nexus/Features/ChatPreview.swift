import SwiftUI

/// Предпросмотр переписки по долгому нажатию. Намеренно НЕ вызывает
/// markRead/read receipt и не меняет счётчик непрочитанных: это только
/// просмотр, открытие чата остаётся отдельным действием.
struct ChatPreviewSheet: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var backgrounds = ChatBackgroundStore.shared

    let item: ChatItem
    let onOpen: () -> Void

    private var messages: [ChatMessage] {
        session.previewMessages(for: item.id)
    }

    /// Цвета пузырей этого чата: предпросмотр обязан выглядеть так же, как
    /// сама переписка, иначе после выбора своего цвета он врёт.
    private var style: NXBubbleStyle {
        backgrounds.config(for: item.id).bubbleStyle
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                let history = messages
                if history.isEmpty {
                    ContentUnavailableView(item.unread > 0 ? "Нет локальной истории" : "Пока нет сообщений",
                                           systemImage: "bubble.left.and.bubble.right",
                                           description: Text(item.unread > 0 ? "Сообщения ещё не загружены на это устройство." : "Откройте чат, чтобы начать переписку."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(history) { message in
                                HStack {
                                    if message.senderId == session.userId { Spacer(minLength: 40) }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(message.previewText)
                                            .font(.system(size: 14))
                                            .foregroundStyle(message.senderId == session.userId
                                                             ? style.outgoingText : style.incomingText)
                                        Text(NXDate.timeString(message.createdAt))
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(message.senderId == session.userId
                                                             ? style.outgoingMeta : style.incomingTertiary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(
                                        message.senderId == session.userId
                                        ? style.outgoingFill : style.incomingFill,
                                        in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                                    if message.senderId != session.userId { Spacer(minLength: 40) }
                                }
                            }
                        }
                        .padding(14)
                    }
                    .defaultScrollAnchor(.bottom)
                }

                HStack(spacing: 10) {
                    if item.unread > 0 {
                        Text("\(item.unread) непрочитанных")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                    Spacer()
                    Button {
                        dismiss()
                        onOpen()
                    } label: {
                        Label("Открыть чат", systemImage: "arrow.up.right")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(NXColor.accentSolid)
                }
                .padding(14)
                .background(.ultraThinMaterial)
            }
            .background(NXColor.bg)
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
    }
}

enum ChatPreviewHistory {
    // An explicitly empty live list must not resurrect stale cached messages.
    static func latest(chatID: String, live: [ChatMessage]?, cached: @autoclosure () -> [ChatMessage]) -> [ChatMessage] {
        let source = live ?? cached()
        return Array(source.reversed().lazy.filter { $0.chatId == chatID }.prefix(20).reversed())
    }
}

/// Native peek appears immediately above the actions on long press.
struct ChatPeekCard: View {
    let item: ChatItem
    @ObservedObject var session: AppSession

    var body: some View {
        let recent = Array(session.previewMessages(for: item.id).suffix(3))
        VStack(alignment: .leading, spacing: 10) {
            Text(item.title).font(.headline).lineLimit(1)
            if recent.isEmpty {
                Text(item.preview).font(.subheadline).foregroundStyle(NXColor.textSecondary).lineLimit(3)
            } else {
                ForEach(recent) { message in
                    let mine = message.senderId == session.userId
                    Text(message.previewText)
                        .font(.subheadline)
                        .lineLimit(3)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(mine ? NXColor.accent.opacity(0.14) : NXColor.card,
                                    in: RoundedRectangle(cornerRadius: 13))
                        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
                }
            }
        }
        .foregroundStyle(NXColor.text)
        .padding(14)
        .frame(width: 290)
        .background(NXColor.bg)
    }
}
