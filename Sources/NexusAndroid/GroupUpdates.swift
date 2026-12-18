import Foundation
import NexusCore

enum GroupUpdateError: LocalizedError {
    case unavailable, noKey, pending, notAllowed
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Состав группы пока не синхронизирован. Обновите список."
        case .noKey: return "Нет доступного ключа устройства. Попросите собеседника открыть NEXUS."
        case .pending: return "Сначала повторите незавершённое изменение состава."
        case .notAllowed: return "У вас нет прав на это действие."
        }
    }
}

/// One coordinator per sign-in. Keep unacknowledged commits so a retry does
/// not advance the local MLS epoch for the same operation twice.
final class AndroidGroupUpdates {
    private struct Pending {
        let user: String
        let adding: Bool
        let clientID = UUID().uuidString.lowercased()
        let commit: String
        let welcome: String
    }

    private var active = Set<String>()
    private var pending: [String: Pending] = [:]

    @MainActor
    func change(_ target: APIChat, user: String, adding: Bool, owner: String,
                api: APIClient, core: MLSChat, crypto: CryptoBridge,
                leaving: Bool = false, current: () -> Bool) async throws {
        let id = target.id
        guard target.type == "group", !target.isSaved, leaving ? (user == owner && !adding) : user != owner, !user.isEmpty, user != NXSystemIdentity.userID,
              active.insert(id).inserted else { throw GroupUpdateError.notAllowed }
        defer { active.remove(id) }
        let roster = try await api.chatMembers(chatId: id)
        guard current(), roster.contains(where: { $0.userId == owner && (leaving || $0.canManage) }) else {
            throw GroupUpdateError.notAllowed
        }
        // The roster update can succeed before the HTTP response is lost.
        // Confirm the exact commit before clearing the pending operation.
        if let prior = pending[id], prior.adding, roster.contains(where: { $0.userId == prior.user }) {
            let recent = try await api.messages(chatId: id, limit: 50)
            guard current(), recent.messages.contains(where: {
                $0.type == "mls_commit" && $0.payload["commit"]?.stringValue == prior.commit
            }) else { throw GroupUpdateError.unavailable }
            pending[id] = nil
            if prior.user == user && adding { return }
        }
        let member = roster.first { $0.userId == user }
        if let prior = pending[id], prior.user != user || prior.adding != adding {
            throw GroupUpdateError.pending
        }
        if adding {
            guard member == nil else { throw GroupUpdateError.unavailable }
            if pending[id] == nil {
                try await core.ensureGroup(for: target)
                guard current() else { throw CancellationError() }
                let package = try await api.keyPackageWithDevice(userId: user)
                guard current() else { throw CancellationError() }
                let leaves = try crypto.memberLeavesStrict(groupId: id)
                guard !leaves.contains(where: { $0.identity == package.deviceId }) else {
                    throw GroupUpdateError.unavailable
                }
                let previous = crypto.epoch(groupId: id)
                guard let addition = crypto.addMember(groupId: id, keyPackage: package.package) else {
                    throw GroupUpdateError.noKey
                }
                pending[id] = Pending(user: user, adding: true, commit: addition.commit.base64EncodedString(),
                                      welcome: addition.welcome.base64EncodedString())
                MLSChat.notifyEpochChanged(chatId: id, previous: previous, current: crypto.epoch(groupId: id))
            }
            guard let item = pending[id] else { throw GroupUpdateError.unavailable }
            _ = try await api.addChatMember(chatId: id, userId: user, commit: item.commit, welcome: item.welcome)
            pending[id] = nil
        } else {
            guard let member, leaving || !member.isOwner else { throw GroupUpdateError.unavailable }
            if leaving && crypto.epoch(groupId: id) == nil && pending[id] == nil {
                try await api.deleteChat(chatId: id, commit: nil)
                return
            }
            guard let devices = member.deviceIds, crypto.epoch(groupId: id) != nil else {
                throw GroupUpdateError.unavailable
            }
            // The local MLS committer cannot remove its own leaf. End local
            // membership through DELETE, after retiring the other devices.
            let ids = Set(devices.filter { !leaving || $0 != crypto.deviceId })
            // Read fresh indices after every commit. Stop on any crypto or transport failure.
            while current() {
                if let item = pending[id] {
                    _ = try await api.sendEnvelope(chatId: id, clientMsgId: item.clientID, type: "mls_commit",
                                                   payload: CommitPayload(commit: item.commit, welcome: ""))
                    pending[id] = nil
                    continue
                }
                let leaves = try crypto.memberLeavesStrict(groupId: id)
                guard let leaf = leaves.first(where: { ids.contains($0.identity) }) else { break }
                let previous = crypto.epoch(groupId: id)
                guard let commit = crypto.removeMember(groupId: id, leafIndex: leaf.leafIndex) else {
                    throw GroupUpdateError.unavailable
                }
                pending[id] = Pending(user: user, adding: false, commit: commit.base64EncodedString(), welcome: "")
                MLSChat.notifyEpochChanged(chatId: id, previous: previous, current: crypto.epoch(groupId: id))
            }
            guard current() else { throw CancellationError() }
            if leaving {
                try await api.deleteChat(chatId: id, commit: nil)
            } else {
                try await api.removeChatMember(chatId: id, userId: user, commit: nil)
            }
        }
    }
}
