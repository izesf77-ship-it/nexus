import Foundation
import Observation
import NexusCore

/// Ephemeral events use the same transport and labels as the iOS app.
/// They never enter message history or advance a message acknowledgement.
@Observable
final class AndroidPresence {
    private var socket: PresenceClient?
    private var activeID: UUID?
    private(set) var peers: [String: NXPresence] = [:]
    private(set) var typing: [String: NXTyping] = [:]
    private var outgoing: (chat: String, kind: String, sent: Date)?
    private var lastKeystroke = Date.distantPast
    private var renewal: Task<Void, Never>?

    @MainActor func run(api: APIClient, owner: String) async {
        guard !Task.isCancelled else { return }
        stop()
        let id = UUID()
        activeID = id
        let client = PresenceClient(api: api)
        socket = client
        client.start { [weak self] frame in
            guard let self, self.activeID == id, let user = frame.userId,
                  user != owner, !user.isEmpty else { return }
            let status = frame.status?.lowercased()
            self.peers[user] = NXPresence(online: status == "online" || status == "active",
                lastSeenAt: DateParsing.date(from: frame.lastSeenAt), coarse: frame.lastSeenCoarse,
                expiresAt: DateParsing.date(from: frame.expiresAt) ?? Date().addingTimeInterval(60),
                receivedAt: Date())
        } onTyping: { [weak self] frame in
            guard let self, self.activeID == id else { return }
            self.receive(frame, owner: owner)
        } onConnectionChange: { [weak self] connected in
            guard let self, self.activeID == id, !connected else { return }
            self.peers = [:]
            self.typing = [:]
        }
        while !Task.isCancelled && activeID == id {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard activeID == id else { return }
            expire(now: Date())
        }
        if activeID == id { stop() }
    }

    func receive(_ frame: PresenceFrame, owner: String) {
        guard let chat = frame.chatId, !chat.isEmpty, let user = frame.userId,
              !user.isEmpty, user != owner else { return }
        if frame.isTypingStop {
            if typing[chat]?.userID == user { typing[chat] = nil }
            return
        }
        let kind: String
        switch frame.kind?.lowercased() {
        case "voice", "voice_note", "recording": kind = "voice"
        case "photo", "image", "upload": kind = "photo"
        default: kind = "text"
        }
        let deadline = DateParsing.date(from: frame.expiresAt) ?? Date().addingTimeInterval(6)
        guard deadline > Date() else { return }
        typing[chat] = NXTyping(userID: user, voice: kind == "voice", kind: kind, expiresAt: deadline)
    }

    func expire(now: Date) {
        for (chat, action) in typing where action.expiresAt <= now { typing[chat] = nil }
        for (id, info) in peers where (info.expiresAt ?? .distantFuture) <= now { peers[id] = nil }
    }

    @MainActor func update(chat: String?, kind: String?) {
        guard let chat, let socket else { return }
        guard let kind else {
            guard outgoing?.chat == chat else { return }
            end()
            return
        }
        if outgoing?.chat != chat || outgoing?.kind != kind { end() }
        if let current = outgoing, kind != "text", current.kind == kind { return }
        let now = Date()
        if outgoing == nil || now.timeIntervalSince(outgoing?.sent ?? .distantPast) >= 3 {
            socket.sendTyping(chatID: chat, kind: kind)
            outgoing = (chat, kind, now)
        }
        // Each burst of text shares one expiry task. Do not cancel and
        // recreate a Swift task for every keyboard event.
        if kind == "text" {
            lastKeystroke = now
            if renewal != nil { return }
        }
        renewal = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let delay = kind == "text" ? min(4.0, max(0.01, 4 + (self?.lastKeystroke.timeIntervalSinceNow ?? 0))) : 4
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
                guard let self, self.outgoing?.chat == chat, self.outgoing?.kind == kind else { return }
                if kind == "text" {
                    if self.lastKeystroke.timeIntervalSinceNow > -4 { continue }
                    self.end()
                    return
                }
                self.socket?.sendTyping(chatID: chat, kind: kind)
            }
        }
    }

    @MainActor func endPhoto(chat: String?) {
        if outgoing?.kind == "photo", outgoing?.chat == chat { end() }
    }

    @MainActor private func end() {
        renewal?.cancel()
        renewal = nil
        if let current = outgoing { socket?.stopTyping(chatID: current.chat) }
        outgoing = nil
    }

    @MainActor func stop() {
        activeID = nil
        end()
        socket?.stop()
        socket = nil
        peers = [:]
        typing = [:]
    }
}
