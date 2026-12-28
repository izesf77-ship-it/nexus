import Foundation

/// Local sends survive navigation within a session. They never enter REST
/// history, advance the read cursor or trigger an unsolicited retry.
final class NXLocalOutbox<Row: Identifiable> where Row.ID == String {
    private let lock = NSLock()
    private var rows: [String: [Row]] = [:]

    func enqueue(_ row: Row, in chat: String) {
        lock.lock()
        defer { lock.unlock() }
        guard rows[chat]?.contains(where: { $0.id == row.id }) != true else { return }
        rows[chat, default: []].append(row)
    }

    /// Never recreate a cancelled or already confirmed send from late progress.
    func update(_ id: String, in chat: String, _ apply: (inout Row) -> Void) -> Row? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = rows[chat]?.firstIndex(where: { $0.id == id }) else { return nil }
        guard var row = rows[chat]?[index] else { return nil }
        apply(&row)
        rows[chat]?[index] = row
        return row
    }

    func merged(with history: [Row], in chat: String) -> [Row] {
        lock.lock()
        let local = rows[chat] ?? []
        lock.unlock()
        guard !local.isEmpty else { return history }
        let known = Set(history.map(\.id))
        return history + local.filter { !known.contains($0.id) }
    }

    @discardableResult
    func remove(_ id: String, in chat: String) -> Row? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = rows[chat]?.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = rows[chat]?.remove(at: index)
        if rows[chat]?.isEmpty == true { rows[chat] = nil }
        return removed
    }

    func discard(chat: String) -> [Row] {
        lock.lock()
        defer { lock.unlock() }
        return rows.removeValue(forKey: chat) ?? []
    }

    @discardableResult func clear() -> [Row] {
        lock.lock()
        defer { lock.unlock() }
        defer { rows.removeAll() }
        return rows.values.flatMap { $0 }
    }
}
