import Foundation

/// A snapshot of the current account's visible conversations, never an index on disk.
protocol NXSearchRow {
    var id: String { get }
    var chatId: String { get }
    var createdAt: Date { get }
    var text: String { get }
    var searchable: Bool { get }
    var hasCaption: Bool { get }
    var searchAuthor: String? { get }
}
extension NXSearchRow { var searchAuthor: String? { nil } }
struct NXSearchChat<Row: NXSearchRow> {
    let id: String
    let title: String
    let saved: Bool
    let rows: [Row]
}
struct NXSearchHit: Identifiable {
    let chat: String
    let title: String
    let message: String
    let date: Date
    let caption: Bool
    let author: String?
    let before: String
    let match: String
    let after: String
    var id: String { String(chat.utf8.count) + ":" + chat + message }
}

enum NXLocalSearch {
    // Never submit message text to the directory. Only a complete @handle
    // or an explicit one-shot search for the displayed username may leave.
    static func handle(_ input: String, confirmed: Bool = false) -> String? {
        let term = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard confirmed || term.hasPrefix("@") else { return nil }
        let value = term.hasPrefix("@") ? String(term.dropFirst()) : term
        guard (3...32).contains(value.utf8.count),
              value.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || $0 == 95 || $0 == 45 || $0 == 46 }) else { return nil }
        return value.lowercased()
    }

    static func find<Row>(_ text: String, chats: [NXSearchChat<Row>], savedOnly: Bool) -> [NXSearchHit] {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        var results: [NXSearchHit] = []
        for chat in chats where !savedOnly || chat.saved {
            var seen = Set<String>()
            for row in chat.rows.reversed() {
                if Task.isCancelled { return [] }
                guard row.chatId == chat.id, seen.insert(row.id).inserted, row.searchable,
                      let range = row.text.range(of: term, options: [.caseInsensitive, .widthInsensitive],
                                                 locale: Locale(identifier: "ru_RU")) else { continue }
                let left = row.text[..<range.lowerBound]
                let right = row.text[range.upperBound...]
                let start = left.suffix(28)
                let end = right.prefix(68)
                results.append(NXSearchHit(chat: chat.id, title: chat.title, message: row.id,
                    date: row.createdAt, caption: row.hasCaption, author: row.searchAuthor,
                    before: (start.startIndex == left.startIndex ? "" : "…") + String(start),
                    match: String(row.text[range]), after: String(end) + (end.endIndex == right.endIndex ? "" : "…")))
            }
        }
        return results.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }
}
