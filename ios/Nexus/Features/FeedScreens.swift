//
//  FeedScreens.swift
//  NEXUS
//
//  Detail, author, search and saved posts. These screens are pushed on top of
//  the feed and never replace it: closing one returns to the same scroll
//  position because the tab itself is not rebuilt.
//

import SwiftUI

// MARK: - Post detail

struct FeedPostDetail: View {
    @ObservedObject var store: FeedStore
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    @State private var post: FeedPost
    @State private var comments: [FeedPost] = []
    @State private var reply = ""
    @State private var loading = true
    @State private var sending = false
    @State private var photoViewer: PhotoViewerSource?

    init(store: FeedStore, post: FeedPost) {
        self.store = store
        _post = State(initialValue: post)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    FeedPostCard(
                        post: post,
                        isMine: post.author.id == store.myID,
                        onOpen: {},
                        onAuthor: {},
                        onLike: { like() },
                        onBookmark: { bookmark() },
                        onRepost: { repost() },
                        onMute: {},
                        onNotInterested: {},
                        onReport: {},
                        onDelete: {},
                        onPin: {},
                        onOpenMedia: { index in
                            photoViewer = PhotoViewerSource.photos(from: post.media, start: index)
                        }
                    )

                    HStack {
                        Text("Обсуждение")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(NXColor.text)
                        Spacer()
                        Text("\(post.replyCount)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(NXColor.textTertiary)
                    }
                    .padding(.top, 4)

                    if loading {
                        ProgressView().tint(NXColor.accent).frame(maxWidth: .infinity).padding(.top, 20)
                    } else if comments.isEmpty {
                        Text("Пока никто не ответил. Будьте первым.")
                            .font(.system(size: 13))
                            .foregroundStyle(NXColor.textTertiary)
                            .padding(.vertical, 16)
                    } else {
                        ForEach(comments) { comment in
                            FeedCommentRow(comment: comment)
                        }
                    }
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            .scrollIndicators(.hidden)
            .background(NXColor.bg)
            .safeAreaInset(edge: .bottom) { replyBar }
            .navigationTitle("Публикация")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
            .task { await load() }
            .fullScreenCover(item: $photoViewer) { source in
                PhotoViewer(source: source)
            }
        }
    }

    private var replyBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            AvatarView(name: session.myName, size: 30, url: session.me?.avatarURL)
            TextField("Ответить…", text: $reply, axis: .vertical)
                .font(.system(size: 14))
                .lineLimit(1...4)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(NXColor.field, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            Button {
                send()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(NXColor.accentText)
                    .frame(width: 34, height: 34)
                    .background(
                        reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? AnyShapeStyle(NXColor.textTertiary.opacity(0.35))
                        : AnyShapeStyle(NXColor.accentSolid),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .disabled(sending || reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, NXMetric.screenPadding)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private func load() async {
        loading = true
        if let fresh = await store.loadPost(id: post.id) { post = fresh }
        if let page = await store.loadComments(id: post.id, before: nil) {
            comments = page.comments
        }
        loading = false
    }

    private func like() {
        post.liked.toggle()
        post.likeCount += post.liked ? 1 : -1
        Task {
            if let result = try? await session.api.feedLike(id: post.id, add: post.liked) {
                if let value = result.liked { post.liked = value }
                if let count = result.likeCount { post.likeCount = count }
            }
        }
    }

    private func bookmark() {
        post.bookmarked.toggle()
        post.bookmarkCount += post.bookmarked ? 1 : -1
        Task {
            if let result = try? await session.api.feedBookmark(id: post.id, add: post.bookmarked) {
                if let value = result.bookmarked { post.bookmarked = value }
                if let count = result.bookmarkCount { post.bookmarkCount = count }
            }
        }
    }

    private func repost() {
        post.reposted.toggle()
        post.repostCount += post.reposted ? 1 : -1
        Task {
            if let result = try? await session.api.feedRepost(id: post.id, add: post.reposted) {
                if let value = result.reposted { post.reposted = value }
                if let count = result.repostCount { post.repostCount = count }
            }
        }
    }

    private func send() {
        let text = reply
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        sending = true
        Task {
            if let comment = await store.reply(to: post, text: text) {
                comments.append(comment)
                post.replyCount += 1
                reply = ""
                Haptics.success()
            }
            sending = false
        }
    }
}

struct FeedCommentRow: View {
    let comment: FeedPost

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            AvatarView(name: comment.author.displayName, size: 28, url: comment.author.avatarURL)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(comment.author.displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)
                    if comment.author.verified {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 12.5))
                    }
                    Text(comment.author.handle)
                        .font(.system(size: 11))
                        .foregroundStyle(NXColor.textSecondary)
                    Text(FeedTime.short(comment.createdAt))
                        .font(.system(size: 10.5))
                        .foregroundStyle(NXColor.textTertiary)
                }
                Text(comment.body)
                    .font(.system(size: 13.5))
                    .foregroundStyle(NXColor.text)
                    .lineSpacing(1.6)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Label("\(comment.likeCount)", systemImage: "heart")
                    Label("\(comment.replyCount)", systemImage: "bubble.left")
                }
                .font(.system(size: 10.5))
                .foregroundStyle(NXColor.textTertiary)
            }
        }
        .padding(.leading, CGFloat(min(comment.depth, 3)) * 14)
        .padding(.vertical, 4)
    }
}

// MARK: - Author

struct FeedAuthorView: View {
    @ObservedObject var store: FeedStore
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    let author: FeedAuthor

    @State private var profile: FeedProfile?
    @State private var posts: [FeedPost] = []
    @State private var loading = true
    @State private var working = false
    @State private var selectedPost: FeedPost?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    banner
                    VStack(spacing: 10) {
                        AvatarView(name: profile?.displayName ?? author.displayName, size: 82,
                                   url: profile?.avatarURL ?? author.avatarURL)
                            .overlay(Circle().stroke(NXColor.bg, lineWidth: 4))
                            .offset(y: -38)
                            .padding(.bottom, -38)

                        HStack(spacing: 5) {
                            Text(profile?.displayName ?? author.displayName)
                                .font(.system(size: 21, weight: .bold))
                                .foregroundStyle(NXColor.text)
                            if profile?.verified ?? author.verified {
                                NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 21))
                            }
                        }
                        Text(author.handle)
                            .font(.system(size: 13))
                            .foregroundStyle(NXColor.textSecondary)

                        if let bio = profile?.bio, !bio.isEmpty {
                            Text(bio)
                                .font(.system(size: 13.5))
                                .foregroundStyle(NXColor.textSecondary)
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
                                    .foregroundStyle(profile?.isFollowing == true ? NXColor.text : NXColor.accentText)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(
                                        profile?.isFollowing == true
                                        ? AnyShapeStyle(NXColor.field)
                                        : AnyShapeStyle(NXColor.accentSolid),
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
                                    .foregroundStyle(NXColor.text)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(NXColor.field, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, NXMetric.screenPadding)
                        .padding(.top, 4)

                        Divider()
                            .overlay(NXColor.separator)
                            .padding(.top, 8)
                    }
                    .padding(.top, 0)

                    if loading {
                        ProgressView().tint(NXColor.accent).padding(.top, 24)
                    } else if posts.isEmpty {
                        Text("Публикаций пока нет")
                            .font(.system(size: 13))
                            .foregroundStyle(NXColor.textTertiary)
                            .padding(.top, 24)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(posts) { post in
                                FeedCompactPostRow(post: post) {
                                    selectedPost = post
                                }
                            }
                        }
                        .padding(.horizontal, NXMetric.screenPadding)
                        .padding(.top, 12)
                    }
                }
                .padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
            .background(NXColor.bg)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
            .task { await load() }
            .sheet(item: $selectedPost) { post in
                FeedPostDetail(store: store, post: post)
            }
        }
    }

    private var banner: some View {
        ZStack {
            if let path = profile?.bannerURL, let url = FeedMediaURL.url(path) {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    fallbackBanner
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
        LinearGradient(colors: [NXColor.accent.opacity(0.30), NXColor.accent.opacity(0.06)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private func stat(_ value: Int, _ title: String) -> some View {
        VStack(spacing: 1) {
            Text(FeedCount.short(value))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(NXColor.text)
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(NXColor.textTertiary)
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
            dismiss()
        }
    }
}

// MARK: - Compact row

struct FeedCompactPostRow: View {
    let post: FeedPost
    var onTap: () -> Void

    private var verified: Bool { post.channel?.verified ?? post.author.verified }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Text(post.channel?.title ?? post.author.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                    .lineLimit(1)
                if verified {
                    NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 13))
                }
                Text(post.channel.map { "@" + $0.handle } ?? post.author.handle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(NXColor.textSecondary)
                Spacer()
                Text(FeedTime.short(post.createdAt))
                    .font(.system(size: 10.5))
                    .foregroundStyle(NXColor.textTertiary)
            }
            if !post.body.isEmpty {
                Text(post.body)
                    .font(.system(size: 14))
                    .foregroundStyle(NXColor.text)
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
                Label("\(post.likeCount)", systemImage: "heart")
                Label("\(post.replyCount)", systemImage: "bubble.left")
                Label("\(post.repostCount)", systemImage: "arrow.2.squarepath")
            }
            .font(.system(size: 10.5))
            .foregroundStyle(NXColor.textTertiary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(NXColor.card))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(NXColor.hairline, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}

// MARK: - Search

struct FeedSearchView: View {
    @ObservedObject var store: FeedStore
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var result: FeedSearchResult?
    @State private var loading = false
    @State private var selectedPost: FeedPost?
    @State private var selectedAuthor: FeedAuthor?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    searchField
                    if loading {
                        ProgressView().tint(NXColor.accent).padding(.top, 30).frame(maxWidth: .infinity)
                    } else if let result {
                        results(result)
                    } else {
                        Text("Ищите публикации, людей, каналы и хештеги.")
                            .font(.system(size: 13))
                            .foregroundStyle(NXColor.textTertiary)
                            .padding(.top, 20)
                    }
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.top, 8)
                .padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
            .background(NXColor.bg)
            .navigationTitle("Поиск")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
            .sheet(item: $selectedPost) { post in
                FeedPostDetail(store: store, post: post)
            }
            .sheet(item: $selectedAuthor) { author in
                FeedAuthorView(store: store, author: author)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(NXColor.textTertiary)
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
                        .foregroundStyle(NXColor.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(NXColor.field, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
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
                        selectedAuthor = user
                    } label: {
                        HStack(spacing: 10) {
                            AvatarView(name: user.displayName, size: 36, url: user.avatarURL)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    Text(user.displayName)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(NXColor.text)
                                        .lineLimit(1)
                                    if user.verified {
                                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 14))
                                    }
                                }
                                Text(user.handle)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(NXColor.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(NXColor.textTertiary)
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        if let channels = result.channels, !channels.isEmpty {
            section("Каналы") {
                ForEach(channels) { channel in
                    HStack(spacing: 10) {
                        AvatarView(name: channel.title, size: 36, url: channel.avatarURL)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(channel.title)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(NXColor.text)
                                    .lineLimit(1)
                                if channel.verified {
                                    NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 14))
                                }
                            }
                            Text("@" + channel.handle)
                                .font(.system(size: 11.5))
                                .foregroundStyle(NXColor.textSecondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        if let posts = result.posts, !posts.isEmpty {
            section("Публикации") {
                ForEach(posts) { post in
                    FeedCompactPostRow(post: post) { selectedPost = post }
                }
            }
        }
        if (result.posts?.isEmpty ?? true) && (result.users?.isEmpty ?? true)
            && (result.channels?.isEmpty ?? true) && (result.hashtags?.isEmpty ?? true) {
            Text("Ничего не нашлось")
                .font(.system(size: 13))
                .foregroundStyle(NXColor.textTertiary)
                .padding(.top, 20)
        }
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(1.2)
                .foregroundStyle(NXColor.textTertiary)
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

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(tags) { tag in
                    Button {
                        onTap(tag.tag)
                    } label: {
                        Text("#" + tag.tag)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(NXColor.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(NXColor.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Bookmarks

struct FeedBookmarksView: View {
    @ObservedObject var store: FeedStore
    @Environment(\.dismiss) private var dismiss

    @State private var posts: [FeedPost] = []
    @State private var loading = true
    @State private var selectedPost: FeedPost?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 10) {
                    if loading {
                        ProgressView().tint(NXColor.accent).padding(.top, 30)
                    } else if posts.isEmpty {
                        Text("Вы пока ничего не сохранили.")
                            .font(.system(size: 13))
                            .foregroundStyle(NXColor.textTertiary)
                            .padding(.top, 30)
                    } else {
                        ForEach(posts) { post in
                            FeedCompactPostRow(post: post) { selectedPost = post }
                        }
                    }
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.top, 8)
                .padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
            .background(NXColor.bg)
            .navigationTitle("Закладки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
            .task {
                posts = await store.bookmarks()
                loading = false
            }
            .sheet(item: $selectedPost) { post in
                FeedPostDetail(store: store, post: post)
            }
        }
    }
}
