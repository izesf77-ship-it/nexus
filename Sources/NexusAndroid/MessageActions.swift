import Foundation
import NexusCore

enum NXMessageActions {
    static func canDelete(_ message: ChatMessage, chatID: String, owner: String?) -> Bool {
        guard let owner, !owner.isEmpty else { return false }
        return message.senderId == owner && message.chatId == chatID && !message.isDeleted
            && message.system == nil && message.status != .sending
    }

    static func retryIndex(_ id: String, in messages: [ChatMessage], chatID: String, owner: String?) -> Int? {
        messages.firstIndex {
            $0.id == id && $0.status == .failed && canDelete($0, chatID: chatID, owner: owner)
        }
    }

    static func confirm(_ sent: ChatMessage, replacing pending: String, in messages: inout [ChatMessage]) {
        if messages.contains(where: { $0.id == sent.id && $0.id != pending }) {
            messages.removeAll { $0.id == pending }
        } else if let index = messages.firstIndex(where: { $0.id == pending }) {
            messages[index] = sent
        } else {
            messages.append(sent)
        }
        messages.sort { $0.seq < $1.seq }
    }
}
