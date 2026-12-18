import Foundation
import SwiftUI
#if canImport(NexusCore)
import NexusCore
#endif

/// Also compiled by the iOS app via XcodeGen.
struct PersonalShortcuts: View {
    let api: APIClient
    let saved: APIChat?
    let accent: Color
    let open: (APIChat) -> Void
    @State private var channels = false
    @State private var working = false
    @State private var failed = false

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 10) {
                if saved == nil {
                    Button {
                        working = true
                        failed = false
                        Task { @MainActor in
                            defer { working = false }
                            do {
                                let chat = try await api.savedMessages()
                                if chat.isSaved { open(chat) } else { failed = true }
                            } catch { failed = true }
                        }
                    } label: {
                        chip(working ? "Открываем…" : "Избранное", "bookmark.fill")
                    }.disabled(working)
                }
                Button { channels = true } label: { chip("Мои каналы", "megaphone.fill") }
            }
            if failed { Text("Не удалось открыть Избранное. Попробуйте ещё раз.").font(.caption).foregroundStyle(.secondary) }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .sheet(isPresented: $channels) {
            ChannelHub(api: api, accent: accent) { channels = false }
        }
    }

    private func chip(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
            Text(title).lineLimit(1).minimumScaleFactor(0.8)
        }
        .font(.system(size: 14, weight: .semibold)).foregroundStyle(accent)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(accent.opacity(0.11), in: Capsule())
    }
}

struct ChannelHub: View {
    let api: APIClient
    let accent: Color
    let close: () -> Void
    @State private var items: [FeedChannel] = []
    @State private var selected: FeedChannel?
    @State private var posts: [FeedPost] = []
    @State private var cursor: String?
    @State private var creating = false
    @State private var busy = false
    @State private var failure: String?
    @State private var title = ""
    @State private var handle = ""
    @State private var about = ""
    @State private var restricted = false
    @State private var draft = ""
    @State private var clientID = UUID().uuidString
    @State private var loaded = false
    @State private var query = ""
    @State private var results: [FeedChannel]?
    @State private var profile: FeedChannelProfile?
    @State private var following = false
    @State private var followers = 0

    @State private var enteredCode = ""
    @State private var invitation = ""
    @State private var discussion: String?
    @State private var replies: [FeedPost] = []
    @State private var moreReplies: String?
    @State private var comment = ""
    @State private var commentID = UUID().uuidString

    private var term: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "@"))
    }

    private var name: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var slug: String { handle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                if selected != nil || creating {
                    Button("Назад") {
                        resetDiscussion()
                        invitation = ""
                        selected = nil
                        profile = nil
                        creating = false
                        draft = ""
                        posts = []
                        cursor = nil
                        failure = nil
                    }.disabled(busy)
                }
                Text(selected?.title ?? (creating ? "Новый канал" : "Мои каналы"))
                    .font(.headline).lineLimit(1)
                Spacer()
                Button("Закрыть", action: close).disabled(busy)
            }.frame(minHeight: 44)
            if busy { ProgressView() }
            if let failure { Text(failure).font(.footnote).foregroundStyle(.red) }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if creating { form }
                    else if let selected { timeline(selected) }
                    else { directory }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(18).tint(accent)
        .task { if !loaded { await reload() } }
    }

    private var directory: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { failure = nil; creating = true } label: {
                Label("Создать канал", systemImage: "plus.circle.fill").font(.headline)
            }.disabled(busy)
            HStack {
                TextField("Название или @адрес", text: $query).textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled().onChange(of: query) { _, _ in results = nil }
                Button("Найти") { Task { await search() } }.disabled(busy || !(2...64).contains(term.count))
            }
            HStack {
                TextField("Код приглашения", text: $enteredCode)
                    .autocorrectionDisabled().textFieldStyle(.roundedBorder)
                Button("Вступить") { Task { await join() } }
                    .disabled(busy || enteredCode.trimmingCharacters(in: .whitespacesAndNewlines).count != 32)
            }
            if let results {
                Button("Мои каналы и подписки") { query = ""; self.results = nil }
                if results.isEmpty { Text("Каналы не найдены").foregroundStyle(.secondary) }
            } else if loaded && items.isEmpty {
                Text("Здесь появятся ваши каналы, даже без публикаций.").foregroundStyle(.secondary)
            }
            ForEach(results ?? items) { item in
                Button {
                    profile = nil
                    resetDiscussion()
                    selected = item
                    clientID = UUID().uuidString
                    Task { await load(item) }
                } label: {
                    HStack {
                        Image(systemName: item.isPrivate ? "lock.fill" : "megaphone.fill")
                            .frame(width: 44, height: 44).background(accent.opacity(0.12), in: Circle())
                        VStack(alignment: .leading) {
                            Text(item.title).font(.headline).foregroundStyle(.primary)
                            Text("@" + item.handle).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                    }
                }.disabled(busy)
            }
            Button("Обновить") { Task { await reload() } }.disabled(busy)
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            TextField("Название", text: $title)
            TextField("Адрес без @", text: $handle).autocorrectionDisabled()
            Text("От 3 до 32 символов, латиница, цифры и _").font(.caption).foregroundStyle(.secondary)
            TextField("Описание", text: $about)
            Toggle("Приватный канал", isOn: $restricted)
            Text("Публикации канала хранятся на сервере без сквозного шифрования.").font(.footnote)
            Button("Создать канал") { Task { await create() } }
                .disabled(!(1...64).contains(name.count) || slug.range(of: "^[a-z0-9_]{3,32}$", options: .regularExpression) == nil)
        }.textFieldStyle(.roundedBorder).disabled(busy)
    }

    private func timeline(_ channel: FeedChannel) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("@" + channel.handle + (channel.isPrivate ? " · Приватный" : " · Публичный")).foregroundStyle(.secondary)
            if let about = channel.description, !about.isEmpty { Text(about) }
            if let profile {
                HStack {
                    Text("Подписчики · " + String(followers)).font(.footnote)
                    Spacer()
                    if !profile.isOwner && !profile.isAdmin && (!channel.isPrivate || following) {
                        Button(following ? "Отписаться" : "Подписаться") { Task { await toggle(channel) } }
                    }
                }
            }
            if profile?.isOwner == true && channel.isPrivate {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Одноразовый код на 24 часа. Новый код отменяет предыдущий.").font(.caption)
                    if !invitation.isEmpty {
                        TextField("Код", text: .constant(invitation)).textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Button("Новый код") { Task { await invite(channel, revoke: false) } }
                        Spacer()
                        Button("Отозвать код") { Task { await invite(channel, revoke: true) } }
                    }
                }.padding(12).background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
            }
            if profile?.isAdmin == true || profile?.isOwner == true {
                TextField("Новая публикация", text: $draft).textFieldStyle(.roundedBorder)
                .onChange(of: draft) { _, _ in clientID = UUID().uuidString }
            HStack {
                Button("Опубликовать") { Task { await publish(channel) } }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            Button("Обновить") { Task { await load(channel) } }
            if posts.isEmpty && !busy && failure == nil { Text("Пока нет публикаций").foregroundStyle(.secondary) }
            ForEach(posts) { post in
                Divider()
                if let date = DateParsing.date(from: post.createdAt) {
                    Text(date.formatted()).font(.caption).foregroundStyle(.secondary)
                }
                Text(post.body)
                actions(post, channel)
                if !post.media.isEmpty { Text("Вложений · " + String(post.media.count)).font(.caption) }
            }
            if let cursor, !cursor.isEmpty {
                Button("Показать ещё") { Task { await load(channel, before: cursor) } }
            }
        }.disabled(busy)
    }

    private func actions(_ post: FeedPost, _ channel: FeedChannel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Button { Task { await react(post, bookmark: false) } } label: {
                    Label(String(post.likeCount), systemImage: post.liked ? "heart.fill" : "heart")
                }
                if !channel.isPrivate {
                    Button { Task { await comments(post, before: nil) } } label: {
                        Label(String(post.replyCount), systemImage: "bubble.left")
                    }
                }
                Spacer()
                Button(post.bookmarked ? "Убрать из закладок" : "В закладки") {
                    Task { await react(post, bookmark: true) }
                }
            }.font(.subheadline).frame(minHeight: 44)
            if discussion == post.id && !channel.isPrivate {
                ForEach(replies) { reply in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(reply.author.displayName).font(.caption).foregroundStyle(accent)
                        Text(reply.body)
                    }
                }
                if let moreReplies {
                    Button("Ещё комментарии") { Task { await comments(post, before: moreReplies) } }
                }
                HStack {
                    TextField("Комментарий", text: $comment).textFieldStyle(.roundedBorder)
                        .onChange(of: comment) { _, _ in commentID = UUID().uuidString }
                    Button("Отправить") { Task { await sendComment(post) } }
                        .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Button("Свернуть обсуждение") { resetDiscussion() }.font(.caption)
            }
        }
    }

    private func resetDiscussion() {
        discussion = nil
        comment = ""
        replies = []
        moreReplies = nil
        commentID = UUID().uuidString
    }

    @MainActor private func react(_ post: FeedPost, bookmark: Bool) async {
        guard !busy, let index = posts.firstIndex(where: { $0.id == post.id }) else { return }
        busy = true; failure = nil
        defer { busy = false }
        do {
            if bookmark {
                let result = try await api.feedBookmark(id: post.id, add: !post.bookmarked)
                posts[index].bookmarked = result.bookmarked ?? !post.bookmarked
            } else {
                let result = try await api.feedLike(id: post.id, add: !post.liked)
                posts[index].liked = result.liked ?? !post.liked
                posts[index].likeCount = result.likeCount ?? post.likeCount
            }
        } catch { failure = "Не удалось обновить реакцию." }
    }

    @MainActor private func comments(_ post: FeedPost, before: String?) async {
        guard !busy else { return }
        if discussion == post.id && before == nil { resetDiscussion(); return }
        busy = true; failure = nil
        defer { busy = false }
        do {
            let page = try await api.feedComments(id: post.id, before: before)
            if before == nil { resetDiscussion() }
            discussion = post.id
            for reply in page.comments where !replies.contains(where: { $0.id == reply.id }) {
                replies.append(reply)
            }
            moreReplies = page.nextBefore
        } catch { failure = "Не удалось загрузить обсуждение." }
    }

    @MainActor private func sendComment(_ post: FeedPost) async {
        guard !busy, discussion == post.id else { return }
        busy = true; failure = nil
        defer { busy = false }
        do {
            let reply = try await api.feedCreateComment(postID: post.id, text: comment, clientID: commentID)
            if !replies.contains(where: { $0.id == reply.id }) {
                replies.insert(reply, at: 0)
                if let index = posts.firstIndex(where: { $0.id == post.id }) { posts[index].replyCount += 1 }
            }
            comment = ""
            commentID = UUID().uuidString
        } catch { failure = "Комментарий не отправлен. Попробуйте ещё раз." }
    }

    @MainActor private func invite(_ channel: FeedChannel, revoke: Bool) async {
        guard !busy else { return }
        busy = true; failure = nil
        defer { busy = false }
        do {
            if revoke {
                try await api.revokeChannelInvite(id: channel.id)
                invitation = ""
            } else {
                invitation = try await api.createChannelInvite(id: channel.id)
            }
        } catch { failure = "Не удалось изменить приглашение." }
    }

    @MainActor private func join() async {
        guard !busy else { return }
        busy = true; failure = nil
        defer { busy = false }
        do {
            let code = enteredCode.trimmingCharacters(in: .whitespacesAndNewlines)
            let info = try await api.joinChannel(code: code)
            let channel = FeedChannel(id: info.id, handle: info.handle, title: info.title,
                                      description: info.description, avatarURL: nil,
                                      verified: info.verified, isPrivate: info.isPrivate)
            items.removeAll { $0.id == channel.id }
            items.insert(channel, at: 0)
            results = nil
            query = ""
            enteredCode = ""
            selected = channel
            profile = info
            followers = info.followers
            following = info.isFollowing
            busy = false
            await load(channel)
        } catch { failure = "Вступить не удалось. Проверьте код и список подписок." }
    }

    @MainActor private func search() async {
        guard !busy else { return }
        let request = term
        busy = true; failure = nil
        defer { busy = false }
        do {
            let found = try await api.findChannels(request)
            if term == request { results = found }
        } catch { failure = "Не удалось выполнить поиск." }
    }

    @MainActor private func toggle(_ channel: FeedChannel) async {
        guard !busy else { return }
        busy = true; failure = nil
        defer { busy = false }
        do {
            let result = try await api.followChannel(id: channel.id, add: !following)
            following = result.following
            followers = result.followers
            items.removeAll { $0.id == channel.id }
            if following { items.insert(channel, at: 0) }
            else if channel.isPrivate { posts = []; cursor = nil; selected = nil; results = nil; profile = nil }
        } catch { failure = "Не удалось изменить подписку." }
    }

    @MainActor private func reload() async {
        guard !busy else { return }
        busy = true; failure = nil
        defer { busy = false }
        do { items = try await api.myChannels(); loaded = true }
        catch { failure = "Не удалось загрузить список каналов." }
    }

    @MainActor private func create() async {
        guard !busy else { return }
        busy = true; failure = nil
        defer { busy = false }
        do {
            let profile = try await api.feedCreateChannel(handle: slug, title: name, description: about, isPrivate: restricted)
            let channel = FeedChannel(id: profile.id, handle: profile.handle, title: profile.title,
                                      description: profile.description, avatarURL: nil,
                                      verified: profile.verified, isPrivate: profile.isPrivate)
            items.removeAll { $0.id == channel.id }
            items.insert(channel, at: 0)
            self.profile = profile
            following = profile.isFollowing
            followers = profile.followers
            results = nil
            query = ""
            selected = channel
            creating = false; title = ""; handle = ""; about = ""; restricted = false
            clientID = UUID().uuidString
        } catch { failure = error.localizedDescription }
    }

    @MainActor private func load(_ channel: FeedChannel, before: String? = nil) async {
        guard !busy, channel.id == selected?.id else { return }
        busy = true; failure = nil
        defer { busy = false }
        do {
            if before == nil {
                let info = try await api.feedChannel(idOrHandle: channel.id)
                profile = info
                following = info.isFollowing
                followers = info.followers
            }
            let page = try await api.feedChannelPosts(id: channel.id, before: before)
            if before == nil { posts = [] }
            for post in page.posts where !posts.contains(where: { $0.id == post.id }) { posts.append(post) }
            cursor = page.nextBefore
        } catch { failure = "Не удалось загрузить публикации." }
    }

    @MainActor private func publish(_ channel: FeedChannel) async {
        guard !busy else { return }
        busy = true; failure = nil
        defer { busy = false }
        do {
            let post = try await api.feedCreatePost(text: draft, mediaIDs: [], replyTo: nil, quoteOf: nil,
                                                   channelID: channel.id, topics: [], clientID: clientID)
            posts.removeAll { $0.id == post.id }
            posts.insert(post, at: 0)
            draft = ""
        } catch { failure = error.localizedDescription }
    }
}
