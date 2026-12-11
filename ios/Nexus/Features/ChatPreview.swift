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
        Array((session.messages[item.id] ?? []).suffix(20))
    }

    /// Цвета пузырей этого чата: предпросмотр обязан выглядеть так же, как
    /// сама переписка, иначе после выбора своего цвета он врёт.
    private var style: NXBubbleStyle {
        backgrounds.config(for: item.id).bubbleStyle
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if messages.isEmpty {
                    ContentUnavailableView("Пока нет сообщений",
                                           systemImage: "bubble.left.and.bubble.right",
                                           description: Text("Откройте чат, чтобы начать переписку."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(messages) { message in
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
