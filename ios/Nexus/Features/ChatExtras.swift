import SwiftUI

/// Компактная панель эмодзи над полем ввода — как в Telegram. Нажатие
/// вставляет символ в черновик, ничего не отправляя само по себе.
struct EmojiPanel: View {
    let onPick: (String) -> Void
    let onClose: () -> Void

    private let groups: [(String, [String])] = [
        ("Часто используемые", ["😀","😂","🥰","😍","🤩","😎","😘","😜","🤔","🙃","😴","🥳","😭","😡","🤯","🥺","👍","👎","❤️","🔥","🎉","💯","🙏","👏"]),
        ("Смайлы", ["😊","😇","🙂","😉","😌","😔","😢","😤","😱","🤗","🤭","🤫","😬","😮","😲","😳","🥹","😅","😆","😁","😃","😄","😋","😛"]),
        ("Жесты и люди", ["🤝","✌️","🤞","🤟","🤘","👌","🫶","💪","🙌","👋","🫡","🤙","👀","🧠","🫀","👶","🧑‍💻","🕺","💃","🚶"]),
        ("Символы", ["✅","❌","⚠️","⭐️","🌟","✨","💬","📌","📎","🔒","🔑","⚡️","💡","🎵","☕️","🍕","⚽️","🚀","🌍","🌙"]),
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Эмодзи").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(NXColor.textSecondary)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(NXColor.textSecondary)
                        .frame(width: 34, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Скрыть эмодзи")
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(groups, id: \.0) { group in
                        Text(group.0)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(NXColor.textTertiary)
                            .padding(.horizontal, 14)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 8), spacing: 4) {
                            ForEach(group.1, id: \.self) { emoji in
                                Button {
                                    onPick(emoji)
                                } label: {
                                    Text(emoji).font(.system(size: 26))
                                        .frame(maxWidth: .infinity, minHeight: 38)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 10)
                    }
                }
                .padding(.bottom, 10)
            }
            .frame(height: 232)
        }
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(NXColor.hairline).frame(height: 0.6)
        }
    }
}

/// Панель вложений в стиле Telegram: крупные цветные кружки с подписями.
/// Панель встроена в экран, поэтому не конфликтует с системными пикерами.
struct AttachmentPanel: View {
    let onPhotos: () -> Void
    let onCamera: () -> Void
    let onFile: () -> Void
    let onVideoNote: () -> Void
    let onStickers: () -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            item("Фото", "photo.on.rectangle", 0x3E9BFF, onPhotos)
            item("Камера", "camera.fill", 0x34C759, onCamera)
            item("Файл", "doc.fill", 0xFF9F0A, onFile)
            item("Кружок", "video.circle.fill", 0xFF375F, onVideoNote)
            item("Стикеры", "face.smiling.inverse", 0xAF52DE, onStickers)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(NXColor.hairline).frame(height: 0.6)
        }
    }

    private func item(_ title: String, _ icon: String, _ color: UInt32, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Color(hex: color), in: Circle())
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(NXColor.text)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }
}
