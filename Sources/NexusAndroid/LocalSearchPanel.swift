import Foundation
import SwiftUI
#if canImport(NexusCore)
import NexusCore
#endif

extension ChatMessage: NXSearchRow {
    var searchable: Bool { status == .sent && !isDeleted && system == nil }
    var hasCaption: Bool { media != nil }
    var searchAuthor: String? { senderId }
}

/// One scroll surface, two independent lookups. A directory outage never
/// hides the local conversation list or delays searching decrypted rows.
struct NXLocalSearchPanel: View {
    let owner: String
    let query: String
    let revision: Int
    let chats: [NXSearchChat<ChatMessage>]
    let titles: [String]
    let models: [String: APIChat]
    let api: APIClient
    let start: (APIUser) -> Void
    let accent: Color
    let ink: Color
    let secondary: Color
    let open: (String, String) -> Void
    @State private var scope = 0
    @State private var scopeOpen = false
    @State private var expanded = false
    @State private var globalExpanded = false
    @State private var hits: [NXSearchHit] = []
    @State private var completed: Request?
    @State private var limit = 40
    @State private var confirmed: String?
    @State private var people: [APIUser] = []
    @State private var finished: Directory?
    @State private var failed = false
    @State private var retry = 0
    private let scopes = ["Из всех чатов", "Личные", "Группы", "Избранное"]

    private struct Request: Equatable {
        let owner: String
        let query: String
        let revision: Int
        let ids: [String]
        let scope: Int
    }
    private struct Directory: Equatable {
        let owner: String
        let handle: String?
        let retry: Int
    }
    private var directory: Directory {
        Directory(owner: owner, handle: NXLocalSearch.handle(query, confirmed: confirmed == query), retry: retry)
    }
    private var request: Request {
        Request(owner: owner, query: query, revision: revision, ids: chats.map(\.id), scope: scope)
    }
    private var matched: [NXSearchChat<ChatMessage>] {
        let ids = Set(titles)
        return chats.filter { ids.contains($0.id) }
    }
    private var senderNames: [String: String] {
        var names: [String: String] = [:]
        for chat in chats {
            if let id = models[chat.id]?.peer?.id { names[id] = chat.title }
        }
        names[owner] = "Вы"
        return names
    }

    var body: some View {
        let ticket = request
        let lookup = directory
        let names = senderNames
        let matches = matched
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !matches.isEmpty {
                    section("Чаты и люди", count: matches.count, expanded: $expanded)
                    ForEach(Array(matches.prefix(expanded ? matches.count : 3)), id: \.id) { chat in
                        let model = models[chat.id]
                        Button { open(chat.id, "") } label: {
                            person(title: chat.title, handle: model?.peer?.username, url: model?.peer?.avatarURL,
                                   verified: model?.peer?.verified == true || model?.isOfficial == true,
                                   detail: chat.saved ? "Избранное" : model?.type == "group" ? "Группа" : "Чат")
                        }.buttonStyle(.plain)
                    }
                }
                directoryRows(lookup)
                messageHeader
                if completed != ticket {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 72)
                } else if hits.isEmpty {
                    Text("В сообщениях и подписях совпадений нет")
                        .font(.subheadline).foregroundStyle(secondary).padding(.vertical, 16)
                } else {
                    ForEach(Array(hits.prefix(limit))) { hit in
                        Button { open(hit.chat, hit.message) } label: {
                            row(hit, author: hit.author.flatMap { names[$0] })
                        }.buttonStyle(.plain)
                    }
                    if limit < hits.count {
                        Button("Показать ещё") { limit += 40 }
                            .foregroundStyle(accent).frame(maxWidth: .infinity, minHeight: 48)
                    }
                }
            }.padding(.horizontal, 16).padding(.bottom, 104)
        }.id(query)
        .onChange(of: query) { _, _ in
            confirmed = nil
            expanded = false
            globalExpanded = false
            scopeOpen = false
        }
        .task(id: ticket) { await searchMessages(ticket) }
        .task(id: lookup) { await searchDirectory(lookup) }
    }

    @MainActor private func searchMessages(_ ticket: Request) async {
        completed = nil
        hits = []
        limit = 40
        do { try await Task.sleep(nanoseconds: 160_000_000) } catch { return }
        guard !ticket.owner.isEmpty, !Task.isCancelled else { return }
        let snapshot = chats.filter { chat in
            switch ticket.scope {
            case 1: return !chat.saved && models[chat.id]?.type == "direct"
            case 2: return !chat.saved && models[chat.id]?.type == "group"
            case 3: return chat.saved
            default: return true
            }
        }
        let work = Task.detached(priority: .userInitiated) {
            NXLocalSearch.find(ticket.query, chats: snapshot, savedOnly: ticket.scope == 3)
        }
        let found = await withTaskCancellationHandler(operation: { await work.value },
                                                      onCancel: { work.cancel() })
        guard !Task.isCancelled, request == ticket else { return }
        hits = found
        completed = ticket
    }

    @MainActor private func searchDirectory(_ lookup: Directory) async {
        finished = nil
        failed = false
        people = []
        guard let handle = lookup.handle, !lookup.owner.isEmpty else { return }
        do {
            try await Task.sleep(nanoseconds: 300_000_000)
            try Task.checkCancellation()
            let found = try await api.searchUsers(handle)
            guard !Task.isCancelled, directory == lookup else { return }
            var seen = Set([owner, NXSystemIdentity.userID])
            people = found.filter {
                $0.official != true && $0.username.lowercased().hasPrefix(handle) && seen.insert($0.id).inserted
            }
        } catch {
            guard !Task.isCancelled, directory == lookup else { return }
            failed = true
        }
        finished = lookup
    }

    @ViewBuilder private func directoryRows(_ lookup: Directory) -> some View {
        if lookup.handle != nil {
            let peers = Set(matched.compactMap { models[$0.id]?.peer?.id })
            let users = people.filter { !peers.contains($0.id) }
            section("Глобальный поиск", count: users.count, expanded: $globalExpanded)
            if finished != lookup {
                ProgressView().frame(maxWidth: .infinity, minHeight: 48)
            } else if failed {
                Button("Повторить поиск по @username") { retry += 1 }.frame(minHeight: 44).foregroundStyle(accent)
            } else if users.isEmpty {
                Text("Других пользователей не найдено").font(.subheadline).foregroundStyle(secondary).padding(.vertical, 10)
            } else {
                ForEach(Array(users.prefix(globalExpanded ? users.count : 3))) { user in
                    Button { start(user) } label: {
                        person(title: user.displayName.isEmpty ? user.username : user.displayName,
                               handle: user.username, url: user.avatarURL, verified: user.verified == true, detail: "")
                    }.buttonStyle(.plain)
                }
            }
        } else if let handle = NXLocalSearch.handle(query, confirmed: true) {
            Button { confirmed = query } label: {
                Label("Найти @" + handle + " в Nexus", systemImage: "magnifyingglass")
                    .font(.subheadline.bold()).lineLimit(1).foregroundStyle(accent).frame(minHeight: 46)
            }.buttonStyle(.plain)
        } else if query.hasPrefix("@") {
            Text("Для глобального поиска введите от 3 символов имени пользователя.")
                .font(.footnote).foregroundStyle(secondary).padding(.vertical, 10)
        }
    }

    private func section(_ title: String, count: Int, expanded: Binding<Bool>) -> some View {
        HStack {
            Text(title.uppercased()).font(.caption.bold()).foregroundStyle(secondary)
            Spacer(minLength: 4)
            if count > 3 {
                Button(expanded.wrappedValue ? "Свернуть" : "Показать больше") {
                    expanded.wrappedValue.toggle()
                }.font(.subheadline.bold()).foregroundStyle(accent)
            }
        }.frame(minHeight: 44)
    }

    @ViewBuilder private var messageHeader: some View {
        HStack {
            Text("СООБЩЕНИЯ").font(.caption.bold()).foregroundStyle(secondary)
            Spacer(minLength: 4)
            Button { scopeOpen.toggle() } label: {
                HStack(spacing: 5) {
                    Text(scopes[scope]).font(.subheadline.bold())
                    Image(systemName: scopeOpen ? "chevron.up" : "chevron.down").font(.caption)
                }.foregroundStyle(scope == 0 ? secondary : accent).frame(minHeight: 44)
            }.buttonStyle(.plain)
        }.padding(.top, 6)
        if scopeOpen {
            VStack(spacing: 0) {
                ForEach(0..<scopes.count, id: \.self) { i in
                    Button { scope = i; scopeOpen = false } label: {
                        HStack {
                            Text(scopes[i])
                            Spacer()
                            if i == scope { Image(systemName: "checkmark").foregroundStyle(accent) }
                        }.padding(.horizontal, 14).frame(minHeight: 46)
                    }.buttonStyle(.plain)
                }
            }.foregroundStyle(ink).background(ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
        }
    }

    @ViewBuilder private func avatar(_ title: String, url: String?) -> some View {
        #if canImport(NexusCore)
        NXAvatar(name: title, size: 50, url: url)
        #else
        AvatarView(name: title, size: 50, url: url)
        #endif
    }

    private func person(title: String, handle: String?, url: String?, verified: Bool, detail: String) -> some View {
        HStack(spacing: 12) {
            avatar(title, url: url)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(title).font(.headline).lineLimit(1).foregroundStyle(ink)
                    if verified { NXVerifiedBadge(size: 16) }
                }
                Text(handle.map { "@" + $0 } ?? detail).font(.subheadline)
                    .foregroundStyle(handle == nil ? secondary : accent).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 8)
        .overlay(alignment: .bottom) {
            // A Divider inherits the enclosing HStack axis on iOS.
            Rectangle().fill(secondary.opacity(0.20)).frame(height: 0.6).padding(.leading, 62)
        }
        #if os(iOS)
        .contentShape(Rectangle())
        #endif
    }

    private func row(_ hit: NXSearchHit, author: String?) -> some View {
        HStack(spacing: 12) {
            avatar(hit.title, url: models[hit.chat]?.peer?.avatarURL)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(hit.title).font(.headline).lineLimit(1).foregroundStyle(ink)
                    Spacer(minLength: 4)
                    Text(NXDate.listStamp(hit.date)).font(.caption).foregroundStyle(secondary)
                }
                if let author, author != hit.title {
                    Text(author).font(.subheadline.bold()).lineLimit(1).foregroundStyle(ink)
                }
                #if os(Android)
                NXAndroidMessageText(text: highlighted(hit), formatted: true)
                    .foregroundStyle(secondary).font(.subheadline).lineLimit(2).multilineTextAlignment(.leading)
                #else
                (Text(hit.caption ? "Подпись · " : "").foregroundColor(accent)
                 + Text(hit.before).foregroundColor(secondary)
                 + Text(hit.match).bold().foregroundColor(ink)
                 + Text(hit.after).foregroundColor(secondary))
                    .font(.subheadline).lineLimit(2).multilineTextAlignment(.leading)
                #endif
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            // A Divider inherits the enclosing HStack axis on iOS.
            Rectangle().fill(secondary.opacity(0.20)).frame(height: 0.6).padding(.leading, 62)
        }
        #if os(iOS)
        .contentShape(Rectangle())
        #endif
    }

    #if os(Android)
    private func highlighted(_ hit: NXSearchHit) -> String {
        // Escape all Markdown punctuation, including URL delimiters. A hit is
        // a single navigation button and cannot contain interactive links.
        func plain(_ text: String) -> String {
            var out = ""
            for c in text {
                if c.isASCII && c.isPunctuation || c.isSymbol && c.isASCII { out.append("\\") }
                out.append(c.isNewline ? " " : c)
            }
            return out
        }
        return (hit.caption ? "Подпись · " : "") + plain(hit.before) + "**" + plain(hit.match) + "**" + plain(hit.after)
    }
    #endif
}
