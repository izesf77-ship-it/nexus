import Foundation
import SwiftUI
import NexusCore

struct NXReportSheet: View {
    let session: Session
    let messageID: String
    let onClose: () -> Void
    @Environment(\.nx) private var p
    @State private var category = ""
    @State private var busy = false
    @State private var sent = false
    @State private var failed = false

    var body: some View {
        NXPanel("Жалоба", close: onClose) {
            if sent {
                Text("Жалоба отправлена").foregroundStyle(p.accent)
            } else {
                Text("Отправим номер сообщения и причину жалобы. Текст переписки не передаётся.")
                    .foregroundStyle(p.textSecondary)
                option("Спам", "spam")
                option("Оскорбления", "abuse")
                option("Выдаёт себя за другого", "impersonation")
                option("Мошенничество", "scam")
                option("Другое", "other")
                if failed { Text("Не удалось подтвердить отправку").foregroundStyle(p.danger) }
                if busy { ProgressView() }
                Button("Отправить жалобу") { Task { await submit() } }
                    .foregroundStyle(p.danger).disabled(category.isEmpty || busy)
            }
        }
    }

    private func option(_ title: String, _ key: String) -> some View {
        NXChoice(title: title, selected: category == key) { category = key }.disabled(busy)
    }

    @MainActor private func submit() async {
        guard !busy, !sent, !category.isEmpty, !messageID.isEmpty else { return }
        busy = true
        failed = false
        defer { busy = false }
        do {
            try await session.api.report(messageId: messageID, category: category)
            sent = true
        } catch { failed = true }
    }
}

struct NXGroupRoster: View {
    let session: Session
    let chat: APIChat
    let onClose: () -> Void
    @Environment(\.nx) private var p
    @State private var members: [APIChatMember] = []
    @State private var title = ""
    @State private var query = ""
    @State private var busy = false
    @State private var problem: String?
    @State private var selected: String?
    @State private var adding = false
    @State private var results: [APIUser] = []
    @State private var searching = false
    @State private var searchFailed = false

    private var manager: Bool {
        members.first(where: { $0.userId == session.me?.id })?.canManage == true
    }
    private var term: String { NXChatFilter(query, unreadOnly: false).query }
    private var clean: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var visible: [APIChatMember] {
        let filter = NXChatFilter(query, unreadOnly: false)
        return members.filter { filter.matches(title: $0.title, username: $0.username, unread: 0) }
    }

    var body: some View {
        NXPanel("Участники", close: onClose) {
            if let problem {
                Text(problem).foregroundStyle(p.danger)
                Button("Обновить список") { Task { await reload() } }.disabled(busy)
            }
            if busy { ProgressView() }
            if manager {
                HStack {
                    TextField("Название группы", text: $title).accountCard(p)
                    Button("Сохранить") { Task { await rename() } }
                        .foregroundStyle(p.accent)
                        .disabled(clean.isEmpty || clean == chat.displayTitle || busy)
                }
                Button(adding ? "К списку участников" : "Добавить участника") {
                    query = ""
                    selected = nil
                    adding.toggle()
                }.foregroundStyle(p.accent).disabled(busy)
            }
            TextField(adding ? "@username" : "Поиск по участникам", text: $query)
                .textInputAutocapitalization(.never).autocorrectionDisabled(true).accountCard(p)
            if adding && manager {
                if searching { ProgressView() }
                if searchFailed { Text("Поиск недоступен").foregroundStyle(p.danger) }
                if !searching && results.isEmpty && !searchFailed {
                    Text(term.count < 3 ? "Введите минимум три символа" : "Новых участников не найдено")
                        .foregroundStyle(p.textSecondary)
                }
                ForEach(results) { user in
                    VStack(alignment: .leading, spacing: 10) {
                        Text("@\(user.username)")
                        Button("Добавить в группу") { Task { await change(user.id, add: true) } }
                            .foregroundStyle(p.accent).disabled(busy)
                    }.accountCard(p)
                }
            } else {
                ForEach(visible) { member in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            NXAvatar(name: member.title, size: 44, url: member.avatarURL)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(member.title).lineLimit(1)
                                Text("@" + member.username).foregroundStyle(p.textSecondary)
                                    .font(.system(size: 13))
                            }
                            if member.isVerified { NXVerifiedBadge() }
                            Spacer()
                            if member.canManage {
                                Text(member.isOwner ? "Владелец" : "Админ")
                                    .font(.system(size: 12)).foregroundStyle(p.accent)
                            }
                        }
                        if manager && !member.isOwner && member.userId != session.me?.id {
                            if selected == member.id {
                                HStack {
                                    Button("Отмена") { selected = nil }
                                    Spacer()
                                    Button("Удалить из группы") { Task { await change(member.id, add: false) } }
                                        .foregroundStyle(p.danger)
                                }.disabled(busy)
                            } else {
                                Button("Исключить…") { selected = member.id }.disabled(busy)
                                    .foregroundStyle(p.danger)
                            }
                        }
                    }.accountCard(p)
                }
            }
            if !chat.isSaved {
                NXLeaveAction(session: session, chat: chat, onClose: onClose).disabled(busy)
            }
        }
        .task {
            title = chat.displayTitle
            await reload()
        }
        .task(id: term) { await search() }
    }

    @MainActor private func search() async {
        results = []
        searchFailed = false
        let value = term
        searching = adding && value.count >= 3
        guard searching else { return }
        do {
            try await Task.sleep(nanoseconds: 300_000_000)
            let found = try await session.api.searchUsers(value)
            guard !Task.isCancelled, term == value else { return }
            let existing = Set(members.map(\.userId))
            results = found.filter { !$0.id.isEmpty && !existing.contains($0.id) && $0.official != true }
        } catch {
            guard !Task.isCancelled, term == value else { return }
            searchFailed = true
        }
        searching = false
    }

    @MainActor private func reload() async {
        guard !busy else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do { members = try await session.api.chatMembers(chatId: chat.id) }
        catch { problem = "Не удалось обновить список участников." }
    }

    @MainActor private func rename() async {
        guard manager, !busy, !clean.isEmpty else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do {
            let updated = try await session.api.renameChat(chatId: chat.id, title: clean)
            guard session.openChat?.id == chat.id else { return }
            session.openChat = updated
            title = updated.displayTitle
            await session.reloadChats()
        } catch { problem = "Не удалось изменить название." }
    }

    @MainActor private func change(_ userID: String, add: Bool) async {
        guard manager, !busy else { return }
        busy = true
        problem = nil
        do {
            try await session.changeGroup(chat, userID: userID, adding: add)
            adding = false
            selected = nil
            query = ""
            busy = false
            await reload()
        } catch {
            busy = false
            problem = (error as? GroupUpdateError)?.errorDescription ?? "Не удалось подтвердить изменение. Обновите список перед повтором."
        }
    }
}
