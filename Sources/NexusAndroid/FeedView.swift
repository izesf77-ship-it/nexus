//
//  FeedView.swift
//  NexusAndroid
//
//  NEXUS FEED на Android: та же лента, что в ios/Nexus/Features/Feed.swift —
//  те же карточки, тот же порядок блоков, та же типографика. Отличия только
//  там, где Android не умеет то же самое тем же способом, и каждое из них
//  подписано в коде:
//
//    * нет matchedGeometryEffect — переключатель режимов не переезжает
//      капсулой, а просто перекрашивается;
//    * нет Menu — меню публикации открывается панелью снизу, как действия с
//      сообщением в ChatView: долгое нажатие на Android ведёт себя иначе, а
//      панель одинаково работает пальцем и мышью;
import Foundation
import SwiftUI
import NexusCore

struct FeedView: View {
    @AppStorage("nexus.animations") private var animations = true
    let session: Session
    let store: FeedStore

    @Environment(\.nx) var p

    @State var showComposer = false
    @State var showSearch = false
    @State var showInterests = false
    @State var showBookmarks = false
    @State var selectedPost: FeedPost?
    @State var selectedAuthor: FeedAuthor?
    @State var actionPost: FeedPost?
    @State var photo: FeedPhoto?

    var body: some View {
        // Стек нужен не ради заголовка, а ради безопасных отступов: у ленты
        // своя шапка, поэтому системная панель скрыта, но верхний отступ
        // экрана по-прежнему считается платформой.
        NavigationStack {
            ZStack {
                p.bg.ignoresSafeArea()

                VStack(spacing: 0) {
                    header
                    modeSwitch
                    if store.mode == .following { sortRow }
                    content
                }

                if let post = actionPost {
                    FeedActionPanel(
                        post: post,
                        isMine: post.author.id == store.myID,
                        onClose: { actionPost = nil },
                        onNotInterested: { Task { await store.notInterested(post) } },
                        onMute: { Task { await store.muteAuthor(post) } },
                        onReport: { Task { await store.report(post) } },
                        onPin: { Task { await store.pin(post) } },
                        onDelete: { Task { await store.delete(post) } }
                    )
                }
            }
            .fullScreenCover(item: $photo) { selection in
                NXPhotoViewer(source: .feed(selection)) { photo = nil }
            }
            .toolbar(.hidden, for: .navigationBar)
            .task {
                store.attach(session.api)
                store.myID = session.me?.id
                let first = !store.bootstrapped
                await store.bootstrap()
                if first && store.needsInterests { showInterests = true }
            }
            .onChange(of: store.needsInterests) { _, value in
                if value { showInterests = true }
            }
            .sheet(isPresented: $showComposer) {
                FeedComposer(store: store, session: session) { showComposer = false }
            }
            .sheet(isPresented: $showInterests) {
                FeedInterestsSheet(store: store) { showInterests = false }
            }
            .sheet(isPresented: $showSearch) {
                FeedSearchView(store: store, session: session) { showSearch = false }
            }
            .sheet(isPresented: $showBookmarks) {
                FeedBookmarksView(store: store, session: session) { showBookmarks = false }
            }
            .sheet(item: $selectedPost) { post in
                FeedPostDetail(store: store, session: session, post: post) { selectedPost = nil }
            }
            .sheet(item: $selectedAuthor) { author in
                FeedAuthorView(store: store, session: session, author: author) { selectedAuthor = nil }
            }
        }
    }

    // MARK: - Шапка

    private var header: some View {
        HStack(spacing: 6) {
            Text("Новости")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(p.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer()

            iconButton("magnifyingglass") { showSearch = true }
            iconButton("bookmark") { showBookmarks = true }

            Button {
                showComposer = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(p.accentText)
                    .frame(width: 38, height: 38)
                    .background(p.accentSolid, in: Circle())
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Новая публикация")
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func iconButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(p.accent)
                .frame(width: 38, height: 38)
                .background(p.card, in: Circle())
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(name == "bookmark" ? "Закладки" : "Поиск"))
    }

    // MARK: - Режим

    private var modeSwitch: some View {
        HStack(spacing: 3) {
            ForEach(FeedMode.allCases) { item in
                Button {
                    guard store.mode != item else { return }
                    AndroidBridge.tapFeedback()
                    withAnimation(animations ? .easeOut(duration: 0.18) : nil) {
                        store.mode = item
                    }
                    Task { await store.reload() }
                } label: {
                    Text(item.title)
                        .font(.system(size: 14, weight: store.mode == item ? .semibold : .medium))
                        .foregroundStyle(store.mode == item ? p.accent : p.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .overlay(alignment: .bottom) {
                            Capsule()
                                .fill(p.accent)
                                .frame(width: 42, height: 3)
                                .opacity(store.mode == item ? 1 : 0)
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .background(p.card, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
    }

    /// На iOS сортировка спрятана в Menu. Здесь оба варианта видны сразу:
    /// так сортировку можно переключить одним касанием, а не двумя.
    private var sortRow: some View {
        HStack(spacing: 6) {
            ForEach(FeedSort.allCases) { item in
                Button {
                    guard store.sort != item else { return }
                    store.sort = item
                    Task { await store.reload() }
                } label: {
                    HStack(spacing: 5) {
                        if store.sort == item {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                        }
                        Text(item.title)
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(store.sort == item ? p.accentText : p.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(store.sort == item ? p.accentSolid : p.field, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 6)
    }

    // MARK: - Содержимое

    private var content: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                if store.newPosts > 0 {
                    Button {
                        Task { await store.showNewPosts() }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 11, weight: .bold))
                            Text("Показать \(store.newPosts) новых")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundStyle(p.accentText)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(p.accentSolid, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 2)
                }

                if store.loading && store.posts.isEmpty {
                    ForEach(0..<3, id: \.self) { _ in
                        FeedSkeleton()
                    }
                } else if store.posts.isEmpty {
                    emptyState
                } else {
                    ForEach(store.posts) { post in
                        FeedPostCard(
                            post: post,
                            isMine: post.author.id == store.myID,
                            onOpen: { selectedPost = post },
                            onAuthor: { selectedAuthor = post.author },
                            onLike: { Task { await store.toggleLike(post) } },
                            onBookmark: { Task { await store.toggleBookmark(post) } },
                            onRepost: { Task { await store.toggleRepost(post) } },
                            onMenu: { actionPost = post },
                            onOpenMedia: { index in
                                guard index < post.media.count else { return }
                                photo = FeedPhoto(media: post.media, selected: index)
                            }
                        )
                        .onAppear {
                            if post.id == store.posts.last?.id {
                                Task { await store.loadMore() }
                            }
                        }
                    }
                }

                if store.loadingMore {
                    ProgressView()
                        .tint(p.accent)
                        .padding(.vertical, 14)
                }
                // Skip maps LazyVStack to a scrolling LazyColumn. An outer
                // bottom inset clips the whole feed instead of its last row.
                Color.clear.frame(height: 100).accessibilityHidden(true)
            }
            .padding(.horizontal, 18)
            .padding(.top, 4)
        }
        .scrollIndicators(.hidden)
        .refreshable { await store.reload() }
        .task {
            // Тихий опрос, а не игровой автомат: он только зажигает пилюлю.
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 60_000_000_000) }
                catch { return }
                guard !Task.isCancelled else { return }
                await store.checkForNew()
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: store.mode == .forYou ? "sparkles" : "person.2")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(p.accent)
                .frame(width: 88, height: 88)
                .background(p.accentSoft, in: Circle())
            Text(store.mode == .forYou ? "Соберите свою ленту" : "Вы ни на кого не подписаны")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(p.text)
            Text(store.mode == .forYou
                 ? "Выберите интересы — и здесь появятся публикации по вашим темам."
                : "Подпишитесь на авторов, чтобы видеть их публикации здесь.")
                .font(.system(size: 13.5))
                .foregroundStyle(p.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 30)
            Button {
                if store.mode == .forYou { showInterests = true } else { showSearch = true }
            } label: {
                Text(store.mode == .forYou ? "Выбрать интересы" : "Найти авторов")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(p.accentText)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(p.accentSolid, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 70)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Карточка

struct FeedPostCard: View {
    let post: FeedPost
    var isMine: Bool = false
    let onOpen: () -> Void
    let onAuthor: () -> Void
    let onLike: () -> Void
    let onBookmark: () -> Void
    let onRepost: () -> Void
    /// nil — карточка без меню: в экране публикации меню нечего открывать,
    /// а кнопка, которая молчит, хуже её отсутствия.
    var onMenu: (() -> Void)? = nil
    /// Открыть фото по индексу. nil — тап по медиа открывает сам пост.
    var onOpenMedia: ((Int) -> Void)? = nil

    @Environment(\.nx) var p

    private var displayName: String { post.channel?.title ?? post.author.displayName }
    private var handle: String {
        if let channel = post.channel { return "@" + channel.handle }
        return post.author.handle
    }
    private var verified: Bool { post.channel?.verified ?? post.author.verified }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Button(action: onAuthor) {
                    NXAvatar(name: displayName, size: 46, url: post.author.avatarURL)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(displayName)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(p.text)
                            .lineLimit(1)
                        if verified {
                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                        }
                        Spacer(minLength: 4)
                        Text(FeedTime.short(post.createdAt))
                            .font(.system(size: 11.5))
                            .foregroundStyle(p.textTertiary)
                        menuButton
                    }
                    Text(handle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(p.textSecondary)
                        .lineLimit(1)
                }
            }

            if let reason = post.reason, !reason.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5))
                    Text(reason)
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(p.accent)
            }

            if !post.body.isEmpty {
                Text(post.body)
                    .font(.system(size: 16))
                    .foregroundStyle(p.text)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .onTapGesture(perform: onOpen)
            }

            if let quoted = post.repostOf {
                FeedQuoteCard(quoted: quoted, onTap: onOpen)
            }

            if !post.media.isEmpty {
                FeedMediaGrid(media: post.media,
                              onOpenMedia: onOpenMedia ?? { _ in onOpen() })
            }

            if post.editedAt != nil {
                Text("изменено")
                    .font(.system(size: 10.5))
                    .foregroundStyle(p.textTertiary)
            }

            Rectangle().fill(p.hairline).frame(height: 0.6)
            actionRow.padding(.top, -8)
        }
        .padding(.horizontal, 15)
        .padding(.top, 15)
        .padding(.bottom, 6)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(p.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(p.hairline, lineWidth: 1)
        )
    }

    private var actionRow: some View {
        HStack(spacing: 0) {
            action("bubble.left", count: post.replyCount, tint: p.textSecondary, action: onOpen)
            action("arrow.2.squarepath", count: post.repostCount,
                   tint: post.reposted ? p.online : p.textSecondary, action: onRepost)
            action(post.liked ? "heart.fill" : "heart", count: post.likeCount,
                   tint: post.liked ? p.danger : p.textSecondary, action: onLike)
            action(post.bookmarked ? "bookmark.fill" : "bookmark", count: post.bookmarkCount,
                   tint: post.bookmarked ? p.accent : p.textSecondary, action: onBookmark)
            Spacer(minLength: 0)
            Button {
                AndroidBridge.shareFeedText("\(displayName) в NEXUS FEED:\n\(post.body)")
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(p.textSecondary)
                    .frame(width: 36, height: 44)
            }.buttonStyle(.plain)
        }
        .padding(.top, 2)
    }

    private func action(_ icon: String, count: Int, tint: Color,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                if count > 0 {
                    Text(FeedCount.short(count))
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .foregroundStyle(tint)
            .frame(height: 44)
            .padding(.trailing, 10)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var menuButton: some View {
        if let onMenu {
            Button(action: onMenu) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(p.textTertiary)
                    .frame(width: 28, height: 24)
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - Цитата

struct FeedQuoteCard: View {
    let quoted: FeedQuoted
    var onTap: () -> Void

    @Environment(\.nx) var p

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(quoted.channel?.title ?? quoted.author.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(p.text)
                if quoted.author.verified || (quoted.channel?.verified ?? false) {
                    NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 12.5))
                }
                Text(quoted.author.handle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textSecondary)
            }
            Text(quoted.body)
                .font(.system(size: 13.5))
                .foregroundStyle(p.textSecondary)
                .lineLimit(4)
            if let first = quoted.media.first {
                FeedMediaImage(media: first)
                    .aspectRatio(first.aspectRatio, contentMode: .fit)
                    .frame(maxHeight: 150)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(p.field.opacity(0.7)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(p.hairline, lineWidth: 1))
        .onTapGesture(perform: onTap)
    }
}

// MARK: - Медиа

struct FeedPhoto: Identifiable {
    let id: String
    let urls: [URL]
    let start: Int

    init?(media: [FeedMedia], selected: Int) {
        let base = NexusConfig.apiURL
        var valid: [URL] = []
        var position: Int?
        for (i, item) in media.enumerated() {
            guard !item.isVideo, let url = FeedMediaURL.url(item.url),
                  url.scheme?.lowercased() == "https", url.host?.lowercased() == base.host?.lowercased(),
                  url.port == base.port, url.user == nil, url.password == nil else { continue }
            if i == selected { position = valid.count }
            valid.append(url)
        }
        guard let position else { return nil }
        start = position
        id = media[selected].id
        urls = valid
    }
}

struct FeedMediaImage: View {
    let media: FeedMedia

    @Environment(\.nx) var p

    var body: some View {
        if media.isVideo {
            FeedVideoPoster(media: media)
        } else {
            AsyncImage(url: FeedMediaURL.url(media.url)) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    Rectangle()
                        .fill(p.field)
                        .overlay {
                            Image(systemName: "photo")
                                .font(.system(size: 18))
                                .foregroundStyle(p.textTertiary)
                        }
                }
            }
            .clipped()
        }
    }
}

struct FeedVideoPoster: View {
    let media: FeedMedia
    @State private var frameData: Data?
    @State private var ready = false

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x232B3D), Color(hex: 0x0E1421)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if let frameData, let still = UIImage(data: frameData) {
                GeometryReader { proxy in
                    Image(uiImage: still).resizable().scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                }
            }
            if ready {
                Image(systemName: "play.fill")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 50, height: 50)
                    .background(Color.black.opacity(0.48), in: Circle())
            } else {
                ProgressView().tint(Color.white)
            }
            if let duration = media.durationLabel {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(duration)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.5), in: Capsule())
                            .padding(8)
                    }
                }
            }
        }
        .clipped()
        .accessibilityLabel("Воспроизвести видео")
        .task(id: media.url) {
            frameData = nil
            ready = false
            guard let url = FeedClipCache.source(media.url, base: NexusConfig.apiURL) else { ready = true; return }
            let data = await FeedClipCache.shared.frame(url) { file in
                await Task.detached(priority: .utility) { () -> Data? in
                    let thumbnail = file.deletingLastPathComponent()
                        .appendingPathComponent(UUID().uuidString + ".jpg")
                    defer { try? FileManager.default.removeItem(at: thumbnail) }
                    guard AndroidBridge.videoThumbnail(file.path, thumbnail.path, maxDimension: 960, square: false)
                    else { return nil }
                    return try? Data(contentsOf: thumbnail)
                }.value
            }
            guard !Task.isCancelled else { return }
            frameData = data
            ready = true
        }
    }
}

struct FeedMediaGrid: View {
    let media: [FeedMedia]
    var onOpenMedia: ((Int) -> Void)? = nil

    var body: some View {
        if let first = media.first, media.count == 1 {
            ZStack {
                FeedMediaImage(media: first)
                    .aspectRatio(first.aspectRatio, contentMode: .fit)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .onTapGesture {
                open(first, index: 0)
            }
        } else {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 3),
                                GridItem(.flexible(), spacing: 3)], spacing: 3) {
                ForEach(Array(media.prefix(4).enumerated()), id: \.element.id) { pair in
                    ZStack {
                        FeedMediaImage(media: pair.element)
                            .aspectRatio(1, contentMode: .fill)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .onTapGesture {
                        open(pair.element, index: pair.offset)
                    }
                }
            }
        }
    }

    private func open(_ item: FeedMedia, index: Int) {
        guard item.isVideo else { onOpenMedia?(index); return }
        guard let url = FeedClipCache.source(item.url, base: NexusConfig.apiURL) else { return }
        Task { @MainActor in
            let local = await FeedClipCache.shared.cached(url)
            AndroidBridge.openVideoPlayer(local?.url.path ?? url.absoluteString, round: false)
        }
    }

}

// MARK: - Скелетон

struct FeedSkeleton: View {
    @Environment(\.nx) var p

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle().fill(p.field).frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 5) {
                    Capsule().fill(p.field).frame(width: 120, height: 10)
                    Capsule().fill(p.field).frame(width: 80, height: 8)
                }
            }
            Capsule().fill(p.field).frame(height: 10)
            Capsule().fill(p.field).frame(width: 220, height: 10)
        }
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(p.card))
    }
}

// MARK: - Панель действий

/// Пункты меню карточки из iOS Feed.swift.
struct FeedActionPanel: View {
    let post: FeedPost
    let isMine: Bool
    var onClose: () -> Void
    var onNotInterested: () -> Void
    var onMute: () -> Void
    var onReport: () -> Void
    var onPin: () -> Void
    var onDelete: () -> Void

    @Environment(\.nx) var p

    var body: some View {
        ZStack(alignment: .bottom) {
            p.text.opacity(0.22)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            VStack(spacing: 0) {
                row("link", "Скопировать ссылку", tint: p.text) {
                    AndroidBridge.tapFeedback()
                    UIPasteboard.general.string = "nexus://post/\(post.id)"
                    onClose()
                }
                divider
                row("eye.slash", "Не интересно", tint: p.text) {
                    onClose()
                    onNotInterested()
                }
                divider
                row("person.slash", "Скрыть автора", tint: p.text) {
                    onClose()
                    onMute()
                }
                divider
                row("exclamationmark.bubble", "Пожаловаться", tint: p.text) {
                    onClose()
                    onReport()
                }
                if isMine {
                    divider
                    row("pin", post.pinned ? "Открепить" : "Закрепить в профиле", tint: p.text) {
                        onClose()
                        onPin()
                    }
                    divider
                    row("trash", "Удалить", tint: p.danger) {
                        onClose()
                        onDelete()
                    }
                }
            }
            .background(p.card)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(p.hairline)
            .frame(height: 1)
            .padding(.leading, 46)
    }

    private func row(_ icon: String, _ title: String, tint: Color,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 15))
                Spacer()
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 14)
            .padding(.vertical, 15)
        }
        .buttonStyle(.plain)
    }
}
