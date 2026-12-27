//
//  FeedScreens.swift
//  NexusAndroid
//
//  Публикация, автор, поиск, закладки и интересы. Экраны открываются поверх
//  ленты и не заменяют её: закрытый экран возвращает туда же, где человек
//  остановился.
//
//  Одно отличие от iOS сделано намеренно: там автор и поиск открывают
//  публикацию вторым листом поверх первого, а здесь публикация показывается
//  внутри того же листа, с кнопкой «Назад». Два диалога друг на друге на
//  Android ведут себя по-разному в зависимости от прошивки, и системная
//  кнопка «назад» закрывает не тот, который видит человек.
//

import SwiftUI
import NexusCore

// MARK: - Публикация

struct FeedPostDetail: View {
    let store: FeedStore
    let session: Session
    let post: FeedPost
    var onClose: () -> Void

    var body: some View {
        NavigationStack {
            FeedPostDetailContent(store: store, session: session, post: post,
                                  closeTitle: "Закрыть", onClose: onClose)
        }
    }
}

struct FeedPostDetailContent: View {
    let store: FeedStore
    let session: Session
    var closeTitle: String = "Закрыть"
    var onClose: () -> Void

    @Environment(\.nx) var p

    @State var current: FeedPost
    @State var comments: [FeedPost] = []
    @State var reply = ""
    @State var loading = true
    @State var sending = false
    @State var photo: FeedPhoto?

    init(store: FeedStore, session: Session, post: FeedPost,
         closeTitle: String = "Закрыть", onClose: @escaping () -> Void) {
        self.store = store
        self.session = session
        self.closeTitle = closeTitle
        self.onClose = onClose
        _current = State(initialValue: post)
    }

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    FeedPostCard(
                        post: current,
                        isMine: current.author.id == store.myID,
                        onOpen: {},
                        onAuthor: {},
                        onLike: { like() },
                        onBookmark: { bookmark() },
                        onRepost: { repost() },
                        onOpenMedia: { index in
                            guard index < current.media.count else { return }
                            photo = FeedPhoto(media: current.media, selected: index)
                        }
                    )

                    HStack {
                        Text("Обсуждение")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(p.text)
                        Spacer()
                        Text("\(current.replyCount)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(p.textTertiary)
                    }
                    .padding(.top, 4)

                    if loading {
                        ProgressView().tint(p.accent).padding(.top, 20)
                    } else if comments.isEmpty {
                        Text("Пока никто не ответил. Будьте первым.")
                            .font(.system(size: 13))
                            .foregroundStyle(p.textTertiary)
                            .padding(.vertical, 16)
                    } else {
                        ForEach(comments) { comment in
                            FeedCommentRow(comment: comment)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            .scrollIndicators(.hidden)
        }
        .fullScreenCover(item: $photo) { selection in
            NXPhotoViewer(source: .feed(selection)) { photo = nil }
        }
        .safeAreaInset(edge: .bottom) { replyBar }
        .navigationTitle("Публикация")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(closeTitle) { onClose() }
                    .foregroundStyle(p.textSecondary)
            }
        }
        .task { await load() }
    }

    private var replyBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            NXAvatar(name: session.me?.displayName ?? "Вы", size: 30, url: session.me?.avatarURL)

            TextField("Ответить…", text: $reply, axis: .vertical)
                .font(.system(size: 14))
                .lineLimit(4)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(p.field, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            Button {
                send()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(p.accentText)
                    .frame(width: 34, height: 34)
                    .background(
                        reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? p.textTertiary.opacity(0.35)
                        : p.accentSolid,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .disabled(sending || reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(p.card)
    }

    private func load() async {
        loading = true
        if let fresh = await store.loadPost(id: current.id) { current = fresh }
        if let page = await store.loadComments(id: current.id, before: nil) {
            comments = page.comments
        }
        loading = false
    }

    private func like() {
        current.liked.toggle()
        current.likeCount += current.liked ? 1 : -1
        Task {
            if let result = try? await session.api.feedLike(id: current.id, add: current.liked) {
                if let value = result.liked { current.liked = value }
                if let count = result.likeCount { current.likeCount = count }
            }
        }
    }

    private func bookmark() {
        current.bookmarked.toggle()
        current.bookmarkCount += current.bookmarked ? 1 : -1
        Task {
            if let result = try? await session.api.feedBookmark(id: current.id, add: current.bookmarked) {
                if let value = result.bookmarked { current.bookmarked = value }
                if let count = result.bookmarkCount { current.bookmarkCount = count }
            }
        }
    }

    private func repost() {
        current.reposted.toggle()
        current.repostCount += current.reposted ? 1 : -1
        Task {
            if let result = try? await session.api.feedRepost(id: current.id, add: current.reposted) {
                if let value = result.reposted { current.reposted = value }
                if let count = result.repostCount { current.repostCount = count }
            }
        }
    }

    private func send() {
        let text = reply
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        sending = true
        Task {
            if let comment = await store.reply(to: current, text: text) {
                comments.append(comment)
                current.replyCount += 1
                reply = ""
            }
            sending = false
        }
    }
}

struct FeedCommentRow: View {
    let comment: FeedPost

    @Environment(\.nx) var p

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            NXAvatar(name: comment.author.displayName, size: 28, url: comment.author.avatarURL)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(comment.author.displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(p.text)
                        .lineLimit(1)
                    if comment.author.verified {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 12.5))
                    }
                    Text(comment.author.handle)
                        .font(.system(size: 11))
                        .foregroundStyle(p.textSecondary)
                    Text(FeedTime.short(comment.createdAt))
                        .font(.system(size: 10.5))
                        .foregroundStyle(p.textTertiary)
                }
                Text(comment.body)
                    .font(.system(size: 13.5))
                    .foregroundStyle(p.text)
                    .lineSpacing(1.6)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    counter("heart", comment.likeCount)
                    counter("bubble.left", comment.replyCount)
                }
            }
        }
        .padding(.leading, CGFloat(min(comment.depth, 3)) * 14)
        .padding(.vertical, 4)
    }

    private func counter(_ icon: String, _ value: Int) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10.5))
            Text("\(value)")
                .font(.system(size: 10.5))
        }
        .foregroundStyle(p.textTertiary)
    }
}

// MARK: - Автор

struct FeedAuthorView: View {
    let store: FeedStore
    let session: Session
    let author: FeedAuthor
    var onClose: () -> Void

    var body: some View {
        NavigationStack {
            FeedAuthorContent(store: store, session: session, author: author, onClose: onClose)
        }
    }
}

struct FeedAuthorContent: View {
    let store: FeedStore
    let session: Session
    let author: FeedAuthor
    var onClose: () -> Void

    @Environment(\.nx) var p

    @State var profile: FeedProfile?
    @State var posts: [FeedPost] = []
    @State var loading = true
    @State var working = false
    @State var openPost: FeedPost?

    var body: some View {
        if let openPost {
            FeedPostDetailContent(store: store, session: session, post: openPost,
                                  closeTitle: "Назад", onClose: { self.openPost = nil })
        } else {
            profileScreen
        }
    }

    private var profileScreen: some View {
        ZStack {
            p.bg.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 0) {
                    banner

                    VStack(spacing: 10) {
                        NXAvatar(name: profile?.displayName ?? author.displayName, size: 82,
                                 url: profile?.avatarURL ?? author.avatarURL)
                            .overlay(Circle().stroke(p.bg, lineWidth: 4))
                            .offset(y: -38)
                            .padding(.bottom, -38)

                        HStack(spacing: 5) {
                            Text(profile?.displayName ?? author.displayName)
                                .font(.system(size: 21, weight: .bold))
                                .foregroundStyle(p.text)
                            if profile?.verified ?? author.verified {
                                NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 21))
                            }
                        }

                        Text(author.handle)
                            .font(.system(size: 13))
                            .foregroundStyle(p.textSecondary)

                        if let bio = profile?.bio, !bio.isEmpty {
                            Text(bio)
                                .font(.system(size: 13.5))
                                .foregroundStyle(p.textSecondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        }

                        HStack(spacing: 22) {
                            stat(profile?.posts ?? 0, "публикаций")
                            stat(profile?.followers ?? 0, "подписчиков")
                            stat(profile?.following ?? 0, "подписок")
                        }
                        .padding(.top, 2)

                        HStack(spacing: 8) {
                            Button {
                                toggleFollow()
                            } label: {
                                Text(profile?.isFollowing == true ? "Вы подписаны" : "Подписаться")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(profile?.isFollowing == true ? p.text : p.accentText)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(
                                        profile?.isFollowing == true
                                        ? p.field
                                        : p.accentSolid,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(working || profile?.isMe == true)

                            Button {
                                message()
                            } label: {
                                Text("Написать")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(p.text)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(p.field, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 18)
                        .padding(.top, 4)

                        Rectangle()
                            .fill(p.separator)
                            .frame(height: 1)
                            .padding(.top, 8)
                    }

                    if loading {
                        ProgressView().tint(p.accent).padding(.top, 24)
                    } else if posts.isEmpty {
                        Text("Публикаций пока нет")
                            .font(.system(size: 13))
                            .foregroundStyle(p.textTertiary)
                            .padding(.top, 24)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(posts) { post in
                                FeedCompactPostRow(post: post) {
                                    openPost = post
                                }
                            }
                        }
                        .padding(.horizontal, 18)
                        .padding(.top, 12)
                    }
                }
                .padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Закрыть") { onClose() }
                    .foregroundStyle(p.textSecondary)
            }
        }
        .task { await load() }
    }

    private var banner: some View {
        ZStack {
            if let path = profile?.bannerURL, let url = FeedMediaURL.url(path) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        fallbackBanner
                    }
                }
            } else {
                fallbackBanner
            }
        }
        .frame(height: 108)
        .frame(maxWidth: .infinity)
        .clipped()
    }

    private var fallbackBanner: some View {
        LinearGradient(colors: [p.accent.opacity(0.30), p.accent.opacity(0.06)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private func stat(_ value: Int, _ title: String) -> some View {
        VStack(spacing: 1) {
            Text(FeedCount.short(value))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(p.text)
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(p.textTertiary)
        }
    }

    private func load() async {
        loading = true
        if let fresh = try? await session.api.feedProfile(userID: author.id) {
            profile = fresh
        }
        if let page = try? await session.api.feedUserPosts(userID: author.id, tab: "posts", before: nil) {
            posts = page.posts
        }
        loading = false
    }

    private func toggleFollow() {
        working = true
        Task {
            let add = !(profile?.isFollowing ?? false)
            _ = await store.follow(userID: author.id, add: add)
            await load()
            working = false
        }
    }

    private func message() {
        let user = APIUser(id: author.id,
                           username: author.username ?? "",
                           displayName: author.displayName,
                           bio: nil, avatarURL: author.avatarURL,
                           official: nil, blocked: nil, createdAt: nil)
        Task {
            _ = await session.startChat(with: user)
            onClose()
        }
    }
}

// MARK: - Компактная строка

struct FeedCompactPostRow: View {
    let post: FeedPost
    var onTap: () -> Void

    @Environment(\.nx) var p

    private var verified: Bool { post.channel?.verified ?? post.author.verified }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Text(post.channel?.title ?? post.author.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.text)
                    .lineLimit(1)
                if verified {
                    NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 13))
                }
                Text(post.channel.map { "@" + $0.handle } ?? post.author.handle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textSecondary)
                Spacer()
                Text(FeedTime.short(post.createdAt))
                    .font(.system(size: 10.5))
                    .foregroundStyle(p.textTertiary)
            }

            if !post.body.isEmpty {
                Text(post.body)
                    .font(.system(size: 14))
                    .foregroundStyle(p.text)
                    .lineSpacing(2)
                    .lineLimit(5)
            }

            if let first = post.media.first {
                FeedMediaImage(media: first)
                    .aspectRatio(first.aspectRatio, contentMode: .fit)
                    .frame(maxHeight: 170)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            HStack(spacing: 14) {
                counter("heart", post.likeCount)
                counter("bubble.left", post.replyCount)
                counter("arrow.2.squarepath", post.repostCount)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(p.card))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(p.hairline, lineWidth: 1))
        .onTapGesture(perform: onTap)
    }

    private func counter(_ icon: String, _ value: Int) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10.5))
            Text("\(value)")
                .font(.system(size: 10.5))
        }
        .foregroundStyle(p.textTertiary)
    }
}

// MARK: - Поиск

struct FeedSearchView: View {
    let store: FeedStore
    let session: Session
    var onClose: () -> Void

    @Environment(\.nx) var p

    @State var query = ""
    @State var result: FeedSearchResult?
    @State var loading = false
    @State var openPost: FeedPost?
    @State var openAuthor: FeedAuthor?

    var body: some View {
        NavigationStack {
            if let post = openPost {
                FeedPostDetailContent(store: store, session: session, post: post,
                                      closeTitle: "Назад", onClose: { openPost = nil })
            } else if let author = openAuthor {
                FeedAuthorContent(store: store, session: session, author: author,
                                  onClose: { openAuthor = nil })
            } else {
                searchScreen
            }
        }
    }

    private var searchScreen: some View {
        ZStack {
            p.bg.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    searchField

                    if loading {
                        ProgressView().tint(p.accent).padding(.top, 30)
                    } else if let result {
                        results(result)
                    } else {
                        Text("Ищите публикации, людей и хештеги.")
                            .font(.system(size: 13))
                            .foregroundStyle(p.textTertiary)
                            .padding(.top, 20)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Поиск")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Закрыть") { onClose() }
                    .foregroundStyle(p.textSecondary)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(p.textTertiary)
            TextField("Публикации, люди, #темы", text: $query)
                .font(.system(size: 15))
                .submitLabel(.search)
                .onSubmit { Task { await search() } }
            if !query.isEmpty {
                Button {
                    query = ""
                    result = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(p.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(p.field, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private func results(_ result: FeedSearchResult) -> some View {
        if let tags = result.hashtags, !tags.isEmpty {
            section("Темы") {
                FlowChips(tags: tags) { tag in
                    query = "#" + tag
                    Task { await search() }
                }
            }
        }

        if let users = result.users, !users.isEmpty {
            section("Люди") {
                ForEach(users) { user in
                    Button {
                        openAuthor = user
                    } label: {
                        HStack(spacing: 10) {
                            NXAvatar(name: user.displayName, size: 36, url: user.avatarURL)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    Text(user.displayName)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(p.text)
                                        .lineLimit(1)
                                    if user.verified {
                                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 14))
                                    }
                                }
                                Text(user.handle)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(p.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(p.textTertiary)
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        let visiblePosts = (result.posts ?? []).filter { $0.channel == nil }
        if !visiblePosts.isEmpty {
            section("Публикации") {
                ForEach(visiblePosts) { post in
                    FeedCompactPostRow(post: post) { openPost = post }
                }
            }
        }

        if visiblePosts.isEmpty && (result.users?.isEmpty ?? true)
            && (result.hashtags?.isEmpty ?? true) {
            Text("Ничего не нашлось")
                .font(.system(size: 13))
                .foregroundStyle(p.textTertiary)
                .padding(.top, 20)
        }
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(1.2)
                .foregroundStyle(p.textTertiary)
            content()
        }
    }

    private func search() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return }
        loading = true
        result = try? await session.api.feedSearch(query: trimmed)
        loading = false
    }
}

struct FlowChips: View {
    let tags: [FeedHashtag]
    var onTap: (String) -> Void

    @Environment(\.nx) var p

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(tags) { tag in
                    Button {
                        onTap(tag.tag)
                    } label: {
                        Text("#" + tag.tag)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(p.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(p.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Закладки

struct FeedBookmarksView: View {
    let store: FeedStore
    let session: Session
    var onClose: () -> Void

    @Environment(\.nx) var p

    @State var posts: [FeedPost] = []
    @State var loading = true
    @State var openPost: FeedPost?

    var body: some View {
        NavigationStack {
            if let post = openPost {
                FeedPostDetailContent(store: store, session: session, post: post,
                                      closeTitle: "Назад", onClose: { openPost = nil })
            } else {
                bookmarksScreen
            }
        }
    }

    private var bookmarksScreen: some View {
        ZStack {
            p.bg.ignoresSafeArea()

            ScrollView {
                LazyVStack(spacing: 10) {
                    if loading {
                        ProgressView().tint(p.accent).padding(.top, 30)
                    } else if posts.isEmpty {
                        Text("Вы пока ничего не сохранили.")
                            .font(.system(size: 13))
                            .foregroundStyle(p.textTertiary)
                            .padding(.top, 30)
                    } else {
                        ForEach(posts) { post in
                            FeedCompactPostRow(post: post) { openPost = post }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Закладки")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Закрыть") { onClose() }
                    .foregroundStyle(p.textSecondary)
            }
        }
        .task {
            posts = (await store.bookmarks()).filter { $0.channel == nil }
            loading = false
        }
    }
}

// MARK: - Интересы

struct FeedInterest: Identifiable {
    let id: String
    let title: String
    let icon: String
}

struct FeedInterestsSheet: View {
    let store: FeedStore
    var onClose: () -> Void

    @Environment(\.nx) var p

    @State var selected: Set<String> = []

    private let items: [FeedInterest] = [
        FeedInterest(id: "ai", title: "AI и технологии", icon: "cpu"),
        FeedInterest(id: "code", title: "Программирование", icon: "chevron.left.forwardslash.chevron.right"),
        FeedInterest(id: "business", title: "Бизнес", icon: "briefcase"),
        FeedInterest(id: "crypto", title: "Криптовалюты", icon: "bitcoinsign.circle"),
        FeedInterest(id: "science", title: "Наука", icon: "atom"),
        FeedInterest(id: "space", title: "Космос", icon: "moon.stars"),
        FeedInterest(id: "games", title: "Игры", icon: "gamecontroller"),
        FeedInterest(id: "sport", title: "Спорт", icon: "figure.run"),
        FeedInterest(id: "health", title: "Здоровье", icon: "heart.text.square"),
        FeedInterest(id: "psychology", title: "Психология", icon: "brain"),
        FeedInterest(id: "auto", title: "Автомобили", icon: "car"),
        FeedInterest(id: "cinema", title: "Кино", icon: "film"),
        FeedInterest(id: "music", title: "Музыка", icon: "music.note"),
        FeedInterest(id: "education", title: "Образование", icon: "graduationcap"),
        FeedInterest(id: "politics", title: "Политика", icon: "building.columns"),
        FeedInterest(id: "world", title: "Мировые новости", icon: "globe"),
        FeedInterest(id: "design", title: "Дизайн", icon: "paintpalette"),
        FeedInterest(id: "travel", title: "Путешествия", icon: "airplane"),
        FeedInterest(id: "culture", title: "Культура", icon: "theatermasks")
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                p.bg.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Выберите темы, которые вам интересны")
                            .font(.system(size: 14))
                            .foregroundStyle(p.textSecondary)
                            .padding(.horizontal, 18)

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                            ForEach(items) { item in
                                Button {
                                    if selected.contains(item.id) {
                                        selected.remove(item.id)
                                    } else {
                                        selected.insert(item.id)
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: item.icon)
                                            .font(.system(size: 13, weight: .medium))
                                            .frame(width: 20)
                                        Text(item.title)
                                            .font(.system(size: 13, weight: .medium))
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                        if selected.contains(item.id) {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 10, weight: .bold))
                                        }
                                    }
                                    .foregroundStyle(selected.contains(item.id) ? p.accentText : p.text)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 11)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(selected.contains(item.id) ? p.accentSolid : p.card)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .stroke(selected.contains(item.id) ? Color.clear : p.hairline, lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 18)

                        Text("Это не окончательный профиль: темы можно изменить в настройках ленты.")
                            .font(.system(size: 12))
                            .foregroundStyle(p.textTertiary)
                            .padding(.horizontal, 18)
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 30)
                }
                .scrollIndicators(.hidden)
            }
            .navigationTitle("Ваши интересы")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Пропустить") {
                        Task {
                            await store.saveInterests([])
                            onClose()
                        }
                    }
                    .foregroundStyle(p.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        Task {
                            await store.saveInterests(Array(selected))
                            onClose()
                        }
                    }
                }
            }
        }
        .onAppear {
            selected = Set(store.preferences?.interests ?? [])
        }
    }
}

// MARK: - Композер

struct FeedComposer: View {
    let store: FeedStore
    let session: Session
    var onClose: () -> Void

    @Environment(\.nx) var p

    @State var text = ""
    @State private var draftOwner: String?
    @Environment(\.scenePhase) private var composePhase
    @State private var images: [Data] = []
    @State private var video: FeedVideoDraft?
    @State private var picking = false
    @State var posting = false
    @State var error: String?

    private let limit = 4000

    var body: some View {
        NavigationStack {
            ZStack {
                p.bg.ignoresSafeArea()

                VStack(alignment: .leading, spacing: 12) {
                    composeBar
                    HStack(spacing: 9) {
                        NXAvatar(name: session.me?.displayName ?? "Вы", size: 36, url: session.me?.avatarURL)
                        Text("Новая публикация")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(p.text)
                        Spacer()
                    }

                    ZStack(alignment: .topLeading) {
                        if text.isEmpty {
                            Text("Что происходит?")
                                .font(.system(size: 17))
                                .foregroundStyle(p.textTertiary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                        }
                        TextEditor(text: $text)
                            .font(.system(size: 17))
                            .disabled(posting)
                            .frame(minHeight: 170)
                            .onChange(of: text) { _, value in
                                if value.count > limit { text = String(value.prefix(limit)) }
                                session.updatePostDraft(text, owner: draftOwner)
                            }
                    }

                if let clip = video {
                    HStack(spacing: 12) {
                        Image(systemName: "video").foregroundStyle(p.accent)
                        Text("Видео · " + String(max(1, (clip.bytes + 1048575) / 1048576)) + " МБ")
                            .font(.subheadline)
                        Spacer()
                        Button { video = nil; error = nil } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }.accessibilityLabel("Убрать видео")
                    }.padding(.horizontal, 12)
                        .background(p.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
                }
                if picking { ProgressView().tint(p.accent) }

                if !images.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(images.indices, id: \.self) { index in
                                let data = images[index]
                                ZStack(alignment: .topTrailing) {
                                    if let image = UIImage(data: data) {
                                        Image(uiImage: image)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 92, height: 92)
                                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    }
                                    Button {
                                        if images.indices.contains(index) { images.remove(at: index) }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(5)
                                            .background(.black.opacity(0.55), in: Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .offset(x: 5, y: -5)
                                }
                            }
                        }
                        .padding(.top, 4)
                    }
                }

                HStack(spacing: 12) {
                    Button {
                        picking = true
                        error = nil
                        AndroidPhotoPicker.pickFeedImages { photos, failure in
                            picking = false
                            error = failure
                            if !photos.isEmpty { images = photos }
                        }
                    } label: {
                        Label("Фото", systemImage: "photo")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(p.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(p.accentSoft, in: Capsule())
                    }
                    .disabled(picking || posting || video != nil)
                    Button {
                        picking = true
                        error = nil
                        AndroidPhotoPicker.pickFeedVideo { clip, problem in
                            picking = false
                            error = problem
                            if let clip { video = clip }
                        }
                    } label: {
                        Label("Видео", systemImage: "video")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(p.accent)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(p.accentSoft, in: Capsule())
                    }
                    .disabled(picking || posting || !images.isEmpty)
                        Spacer()
                        Text("\(text.count)/\(limit)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(text.count > limit - 100 ? p.danger : p.textTertiary)
                    }

                    if let error {
                        Text(error)
                            .font(.system(size: 12.5))
                            .foregroundStyle(p.danger)
                    }

                    Spacer(minLength: 0)
                }
                .disabled(posting)
                .padding(.horizontal, 18)
                .padding(.top, 8)
            }
            .toolbar(.hidden, for: .navigationBar)
        }
        .onAppear {
            draftOwner = session.me?.id
            text = session.postDraft()
        }
        .onChange(of: composePhase) { _, phase in
            if phase != .active { session.flushDrafts() }
        }
        .onDisappear { session.flushDrafts() }
    }

    private var composeBar: some View {
        let disabled = posting || picking || (video == nil && images.isEmpty &&
                                             text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        return HStack(spacing: 8) {
            Button(action: onClose) { NXToolbarLabel(title: "Отмена") }.disabled(posting)
            Text("Публикация").font(.system(size: 16, weight: .semibold)).foregroundStyle(p.text)
                .lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: .infinity)
            Button { Task { await publish() } } label: {
                if posting { ProgressView().tint(p.accent) }
                else { NXToolbarLabel(title: "Опубликовать").opacity(disabled ? 0.52 : 1) }
            }.disabled(disabled)
        }.buttonStyle(.plain)
    }

    private func publish() async {
        guard !posting, !picking else { return }
        posting = true
        error = nil
        let ok = await store.create(text: text, images: images, video: video)
        posting = false
        if ok {
            guard draftOwner == session.me?.id else { return }
            session.updatePostDraft("", owner: draftOwner)
            video = nil
            images = []
            text = ""
            onClose()
        } else {
            error = store.error ?? "Не удалось опубликовать"
        }
    }
}
