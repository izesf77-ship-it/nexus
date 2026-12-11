import Foundation
import SwiftUI

/// Текст сообщения с поддержкой markdown: **жирный**, _курсив_, `код`,
/// ~~зачёркнутый~~, ссылки `[текст](url)` и голые URL. Сервер по-прежнему
/// хранит только шифротекст; разбор происходит на устройстве.
struct NXMessageText: View {
    let text: String
    let isOutgoing: Bool

    var body: some View {
        Group {
            if let parsed {
                Text(parsed)
                    .tint(isOutgoing ? NXColor.bubbleOutText : NXColor.accent)
            } else {
                Text(text)
            }
        }
        .font(NXFont.message)
        .foregroundStyle(isOutgoing ? NXColor.bubbleOutText : NXColor.text)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var parsed: AttributedString? {
        let source = NXMessageMarkdown.linkify(text)
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        options.failurePolicy = .returnPartiallyParsedIfPossible
        return try? AttributedString(markdown: source, options: options)
    }
}

enum NXMessageMarkdown {
    /// Markdown понимает `<https://…>` как autolink, но не голый URL.
    /// Оборачиваем только те ссылки, которые ещё не стоят в разметке.
    static func linkify(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?<![<\(\[])(https?://[^\s<>]+)"#,
            options: []) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(
            in: text, options: [], range: range, withTemplate: "<$1>")
    }
}
