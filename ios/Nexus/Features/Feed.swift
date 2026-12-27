//
//  Feed.swift
//  NEXUS
//
//  NEXUS FEED: the public surface. Cards are deliberately quiet — one accent,
//  one type scale, no gradients behind text — so a screenshot of the feed
//  looks like the rest of the app rather than a different product.
//

import AVKit
import PhotosUI
import SwiftUI
import UIKit

// MARK: - Root

struct FeedTab: View {
    @EnvironmentObject private var session: AppSession
    @StateObject private var store = FeedStore()

    @State private var showComposer = false
    @State private var showSearch = false
    @State private var showInterests = false
    @State private var showBookmarks = false
    @State private var selectedPost: FeedPost?
    @State private var selectedAuthor: FeedAuthor?
    @State private var photoViewer: PhotoViewerSource?
    @Namespace private var modeNS

    var body: some View {
        ZStack {
            NXColor.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                modeSwitch
                if store.mode == .following { sortRow }
                content
            }
        }
        .task {
            store.attach(session.api)
            store.myID = session.me?.id
            await store.bootstrap()
            if store.needsInterests { showInterests = true }
        }
        .onChange(of: store.needsInterests) { _, value in
            if value { showInterests = true }
        }
        .sheet(isPresented: $showComposer) {
            FeedComposer(store: store)
        }
        .sheet(isPresented: $showInterests) {
            FeedInterestsSheet(store: store)
        }
        .sheet(isPresented: $showSearch) {
            FeedSearchView(store: store)
        }
        .sheet(isPresented: $showBookmarks) {
            FeedBookmarksView(store: store)
        }
        .sheet(item: $selectedPost) { post in
            FeedPostDetail(store: store, post: post)
        }
        .sheet(item: $selectedAuthor) { author in
            FeedAuthorView(store: store, author: author)
        }
        .fullScreenCover(item: $photoViewer) { source in
            PhotoViewer(source: source)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            Text("Новости")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(NXColor.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer()
            iconButton("magnifyingglass") { showSearch = true }
            iconButton("bookmark") { showBookmarks = true }
            Button {
                Haptics.tap()
                showComposer = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(NXColor.accentText)
                    .frame(width: 38, height: 38)
                    .background(NXColor.accentSolid, in: Circle())
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Новая публикация")
        }
        .padding(.horizontal, NXMetric.screenPadding)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func iconButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            Image(systemName: name)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(NXColor.accent)
                .frame(width: 38, height: 38)
                .background(NXColor.card, in: Circle())
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(name == "bookmark" ? "Закладки" : "Поиск"))
    }

    // MARK: Mode

    private var modeSwitch: some View {
        HStack(spacing: 3) {
            ForEach(FeedMode.allCases) { item in
                Button {
                    guard store.mode != item else { return }
                    Haptics.tap()
                    withAnimation(NXMotion.enabled(.spring(response: 0.28, dampingFraction: 0.86))) {
                        store.mode = item
                    }
                    Task { await store.reload() }
                } label: {
                    Text(item.title)
                        .font(.system(size: 14, weight: store.mode == item ? .semibold : .medium))
                        .foregroundStyle(store.mode == item ? NXColor.accent : NXColor.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .overlay(alignment: .bottom) {
                            Capsule()
                                .fill(NXColor.accent)
                                .frame(width: 42, height: 3)
                                .opacity(store.mode == item ? 1 : 0)
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, NXMetric.screenPadding)
        .padding(.bottom, 8)
    }

    private var sortRow: some View {
        HStack {
            Menu {
                ForEach(FeedSort.allCases) { item in
                    Button {
                        store.sort = item
                        Task { await store.reload() }
                    } label: {
                        if store.sort == item {
                            Label(item.title, systemImage: "checkmark")
                        } else {
                            Text(item.title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                    Text(store.sort.title)
                        .font(.system(size: 12.5, weight: .medium))
                }
                .foregroundStyle(NXColor.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(NXColor.field, in: Capsule())
            }
            Spacer()
        }
        .padding(.horizontal, NXMetric.screenPadding)
        .padding(.bottom, 6)
    }

    // MARK: Content

    private var content: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                if store.newPosts > 0 {
                    Button {
                        Haptics.tap()
                        Task { await store.showNewPosts() }
                    } label: {
                        Label("Показать \(store.newPosts) новых", systemImage: "arrow.up")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(NXColor.accentText)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(NXColor.accentSolid, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 2)
                }

                if store.loading && store.posts.isEmpty {
                    ForEach(0..<3, id: \.self) { _ in FeedSkeleton() }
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
                            onMute: { Task { await store.muteAuthor(post) } },
                            onNotInterested: { Task { await store.notInterested(post) } },
                            onReport: { Task { await store.report(post) } },
                            onDelete: { Task { await store.delete(post) } },
                            onPin: { Task { await store.pin(post) } },
                            onOpenMedia: { index in
                                photoViewer = PhotoViewerSource.photos(from: post.media, start: index)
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
                        .tint(NXColor.accent)
                        .padding(.vertical, 14)
                }
            }
            .padding(.horizontal, NXMetric.screenPadding)
            .padding(.top, 4)
            .padding(.bottom, 110)
        }
        .scrollIndicators(.hidden)
        .refreshable { await store.reload() }
        .task {
            // A quiet poll, not a slot machine: it only lights a pill.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                await store.checkForNew()
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: store.mode == .forYou ? "sparkles" : "person.2")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(NXColor.accent)
                .frame(width: 88, height: 88)
                .background(NXColor.accentSoft, in: Circle())
            Text(store.mode == .forYou ? "Соберите свою ленту" : "Вы ни на кого не подписаны")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(NXColor.text)
            Text(store.mode == .forYou
                 ? "Выберите интересы — и здесь появятся публикации по вашим темам."
                 : "Подпишитесь на авторов, чтобы видеть их публикации здесь.")
                .font(.system(size: 13.5))
                .foregroundStyle(NXColor.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 30)
            Button {
                if store.mode == .forYou { showInterests = true } else { showSearch = true }
            } label: {
                Text(store.mode == .forYou ? "Выбрать интересы" : "Найти авторов")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(NXColor.accentText)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(NXColor.accentSolid, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 70)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Card

struct FeedPostCard: View {
    let post: FeedPost
    var isMine: Bool = false
    let onOpen: () -> Void
    let onAuthor: () -> Void
    let onLike: () -> Void
    let onBookmark: () -> Void
    let onRepost: () -> Void
    let onMute: () -> Void
    let onNotInterested: () -> Void
    let onReport: () -> Void
    let onDelete: () -> Void
    let onPin: () -> Void
    /// Открыть фото по индексу. nil — тап по медиа открывает сам пост.
    var onOpenMedia: ((Int) -> Void)? = nil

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
                    AvatarView(name: displayName, size: 46, url: post.author.avatarURL)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(displayName)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(NXColor.text)
                            .lineLimit(1)
                        if verified {
                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                        }
                        Spacer(minLength: 4)
                        Text(FeedTime.short(post.createdAt))
                            .font(.system(size: 11.5))
                            .foregroundStyle(NXColor.textTertiary)
                        menu
                    }
                    Text(handle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(NXColor.textSecondary)
                        .lineLimit(1)
                }
            }

            if let reason = post.reason, !reason.isEmpty {
                Label(reason, systemImage: "sparkles")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(NXColor.accent)
            }

            if !post.body.isEmpty {
                Text(post.body)
                    .font(.system(size: 16))
                    .foregroundStyle(NXColor.text)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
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
                    .foregroundStyle(NXColor.textTertiary)
            }

            Rectangle().fill(NXColor.hairline).frame(height: 0.6)
            actionRow.padding(.top, -8)
        }
        .padding(.horizontal, 15)
        .padding(.top, 15)
        .padding(.bottom, 6)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(NXColor.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(NXColor.hairline, lineWidth: 1)
        )
    }

    private var actionRow: some View {
        HStack(spacing: 0) {
            action("bubble.left", count: post.replyCount, active: false, tint: NXColor.textSecondary, action: onOpen)
            action("arrow.2.squarepath", count: post.repostCount, active: post.reposted,
                   tint: post.reposted ? NXColor.online : NXColor.textSecondary, action: onRepost)
            action(post.liked ? "heart.fill" : "heart", count: post.likeCount, active: post.liked,
                   tint: post.liked ? NXColor.danger : NXColor.textSecondary, action: onLike)
            action(post.bookmarked ? "bookmark.fill" : "bookmark", count: post.bookmarkCount,
                   active: post.bookmarked, tint: post.bookmarked ? NXColor.accent : NXColor.textSecondary,
                   action: onBookmark)
            Spacer(minLength: 0)
            ShareLink(item: shareText) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(NXColor.textSecondary)
                    .frame(width: 36, height: 44)
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 2)
    }

    private func action(_ icon: String, count: Int, active: Bool, tint: Color,
                        action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                if count > 0 {
                    Text(FeedCount.short(count))
                        .font(.system(size: 12, weight: .medium))
                        .contentTransition(.numericText())
                }
            }
            .foregroundStyle(tint)
            .frame(height: 44)
            .padding(.trailing, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var menu: some View {
        Menu {
            Button {
                UIPasteboard.general.string = "nexus://post/\(post.id)"
                Haptics.success()
            } label: {
                Label("Скопировать ссылку", systemImage: "link")
            }
            Button(action: onNotInterested) {
                Label("Не интересно", systemImage: "eye.slash")
            }
            Button(action: onMute) {
                Label("Скрыть автора", systemImage: "person.slash")
            }
            Button(action: onReport) {
                Label("Пожаловаться", systemImage: "exclamationmark.bubble")
            }
            if isMine {
                Divider()
                Button(action: onPin) {
                    Label(post.pinned ? "Открепить" : "Закрепить в профиле", systemImage: "pin")
                }
                Button(role: .destructive, action: onDelete) {
                    Label("Удалить", systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NXColor.textTertiary)
                .frame(width: 28, height: 24)
                .contentShape(Rectangle())
        }
    }

    private var shareText: String {
        let author = post.channel?.title ?? post.author.displayName
        return "\(author) в NEXUS FEED:\n\(post.body)"
    }
}

// MARK: - Quote

struct FeedQuoteCard: View {
    let quoted: FeedQuoted
    var onTap: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(quoted.channel?.title ?? quoted.author.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                if quoted.author.verified || (quoted.channel?.verified ?? false) {
                    NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 12.5))
                }
                Text(quoted.author.handle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(NXColor.textSecondary)
            }
            Text(quoted.body)
                .font(.system(size: 13.5))
                .foregroundStyle(NXColor.textSecondary)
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
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(NXColor.field.opacity(0.7)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(NXColor.hairline, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}

// MARK: - Media

enum FeedMediaURL {
    static func url(_ path: String) -> URL? {
        guard let base = URL(string: BuildStamp.apiURL) else { return nil }
        return URL(string: path, relativeTo: base)?.absoluteURL
    }
}

struct FeedMediaImage: View {
    let media: FeedMedia

    @State private var playing = false

    var body: some View {
        Group {
            if media.isVideo {
                FeedVideoPoster(media: media)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        Haptics.tap()
                        playing = true
                    }
                    .fullScreenCover(isPresented: $playing) {
                        FeedVideoSheet(media: media)
                    }
            } else {
                AsyncImage(url: FeedMediaURL.url(media.url),
                           transaction: Transaction(animation: .easeInOut(duration: 0.18))) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    case .failure:
                        Rectangle()
                            .fill(NXColor.field)
                            .overlay(Image(systemName: "photo").foregroundStyle(NXColor.textTertiary))
                    default:
                        Rectangle()
                            .fill(NXColor.field)
                            .overlay(ProgressView().tint(NXColor.textTertiary))
                    }
                }
                .clipped()
            }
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
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.5), in: Capsule())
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
            guard let base = URL(string: BuildStamp.apiURL),
                  let url = FeedClipCache.source(media.url, base: base) else { ready = true; return }
            let data = await FeedClipCache.shared.frame(url) { file in
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 960, height: 960)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
                guard let (cg, _) = try? await generator.image(at: .zero) else { return nil }
                return UIImage(cgImage: cg).jpegData(compressionQuality: 0.84)
            }
            guard !Task.isCancelled else { return }
            frameData = data
            ready = true
        }
    }
}

struct FeedVideoSheet: View {
    let media: FeedMedia

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var local: FeedClipFile?
    @State private var activatedAudio = false
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            if let player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
            } else if failed {
                Button("Не удалось открыть видео. Повторить") { retry += 1 }.tint(.white)
            } else {
                ProgressView().tint(.white)
            }

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.45), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(16)
            .accessibilityLabel("Закрыть")
        }
        .task(id: retry) {
            failed = false
            guard let base = URL(string: BuildStamp.apiURL),
                  let url = FeedClipCache.source(media.url, base: base) else { failed = true; return }
            do {
                let clip = try await FeedClipCache.shared.file(url)
                try Task.checkCancellation()
                local = clip
                let created = AVPlayer(url: clip.url)
                // Never reconfigure the route owned by an ongoing call.
                if !NXCallAudioSession.shared.isMediaAudioReady {
                    let audio = AVAudioSession.sharedInstance()
                    try audio.setCategory(.playback, mode: .moviePlayback)
                    try audio.setActive(true)
                    activatedAudio = true
                }
                created.isMuted = false
                created.volume = 1
                player = created
                created.play()
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            local = nil
            let audio = AVAudioSession.sharedInstance()
            if activatedAudio && !NXCallAudioSession.shared.isMediaAudioReady &&
                audio.category == .playback && audio.mode == .moviePlayback {
                try? audio.setActive(false, options: .notifyOthersOnDeactivation)
            }
            activatedAudio = false
        }
    }
}

struct FeedMediaGrid: View {
    let media: [FeedMedia]
    var onOpenMedia: ((Int) -> Void)? = nil

    var body: some View {
        Group {
            if let first = media.first, media.count == 1 {
                ZStack {
                    FeedMediaImage(media: first)
                        .aspectRatio(first.aspectRatio, contentMode: .fit)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture {
                    if !first.isVideo { onOpenMedia?(0) }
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
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if !pair.element.isVideo { onOpenMedia?(pair.offset) }
                        }
                    }
                }
            }
        }
    }

}

// MARK: - Time and counts

enum FeedTime {
    static func short(_ raw: String) -> String {
        // Go отдаёт RFC3339Nano, поэтому парсер общий с сообщениями:
        // ISO8601DateFormatter по умолчанию на шести знаках дроби сдаётся,
        // и подпись молча осталась бы пустой.
        guard let date = DateParsing.date(from: raw) else { return "" }
        let seconds = max(0, Date().timeIntervalSince(date))
        if seconds < 60 { return "сейчас" }
        if seconds < 3600 { return "\(Int(seconds / 60))м" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))ч" }
        if seconds < 604_800 { return "\(Int(seconds / 86_400))д" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM"
        return formatter.string(from: date)
    }
}

enum FeedCount {
    static func short(_ value: Int) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fK", Double(value) / 1_000) }
        return "\(value)"
    }
}

// MARK: - Skeleton

struct FeedSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle().fill(NXColor.field).frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 5) {
                    Capsule().fill(NXColor.field).frame(width: 120, height: 10)
                    Capsule().fill(NXColor.field).frame(width: 80, height: 8)
                }
            }
            Capsule().fill(NXColor.field).frame(height: 10)
            Capsule().fill(NXColor.field).frame(width: 220, height: 10)
        }
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(NXColor.card))
        .redacted(reason: .placeholder)
    }
}

// MARK: - Composer

struct FeedComposer: View {
    @ObservedObject var store: FeedStore
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: AppSession

    @State private var text = ""
    @State private var draftOwner: String?
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var images: [Data] = []
    @State private var video: FeedVideoDraft?
    @State private var movieItem: PhotosPickerItem?
    @State private var picking = false
    @State private var posting = false
    @State private var error: String?

    private let limit = 4000

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 9) {
                    AvatarView(name: session.myName, size: 36, url: session.me?.avatarURL)
                    Text("Новая публикация")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(NXColor.text)
                    Spacer()
                }

                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Что происходит?")
                            .font(.system(size: 17))
                            .foregroundStyle(NXColor.textTertiary)
                            .padding(.top, 8)
                            .padding(.leading, 4)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $text)
                        .font(.system(size: 17))
                        .scrollContentBackground(.hidden)
                        .disabled(posting)
                        .frame(minHeight: 170)
                        .onChange(of: text) { _, value in
                            if value.count > limit { text = String(value.prefix(limit)) }
                            if draftOwner == session.userId { session.drafts.save(text, for: Drafts.post) }
                        }
                }

                if let clip = video {
                    HStack(spacing: 12) {
                        Image(systemName: "video").foregroundStyle(NXColor.accent)
                        Text("Видео · " + String(max(1, (clip.bytes + 1048575) / 1048576)) + " МБ")
                            .font(.subheadline)
                        Spacer()
                        Button { video = nil; error = nil } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }.accessibilityLabel("Убрать видео")
                    }.padding(.horizontal, 12)
                        .background(NXColor.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
                }
                if picking { ProgressView().tint(NXColor.accent) }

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
                                        images.remove(at: index)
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
                    PhotosPicker(selection: $pickerItems, maxSelectionCount: 4, matching: .images) {
                        Label("Фото", systemImage: "photo")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(NXColor.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(NXColor.accentSoft, in: Capsule())
                    }
                    .disabled(picking || posting || video != nil)
                    .onChange(of: pickerItems) { _, items in
                        guard !items.isEmpty else { return }
                        picking = true
                        Task { await load(items) }
                    }
                    PhotosPicker(selection: $movieItem, matching: .videos) {
                        Label("Видео", systemImage: "video")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(NXColor.accent)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(NXColor.accentSoft, in: Capsule())
                    }
                    .disabled(picking || posting || !images.isEmpty)
                    .onChange(of: movieItem) { _, item in
                        guard let item else { return }
                        picking = true
                        error = nil
                        Task {
                            defer { picking = false; movieItem = nil }
                            do {
                                guard let picked = try await item.loadTransferable(type: PickedMovie.self)
                                else { throw FeedVideoDraft.Issue.unreadable }
                                video = try FeedVideoDraft(temporaryFile: picked.url)
                            } catch { self.error = error.localizedDescription }
                        }
                    }

                    Spacer()

                    Text("\(text.count)/\(limit)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(text.count > limit - 100 ? NXColor.danger : NXColor.textTertiary)
                }

                if let error {
                    Text(error)
                        .font(.system(size: 12.5))
                        .foregroundStyle(NXColor.danger)
                }

                Spacer(minLength: 0)
            }
            .disabled(posting)
            .padding(.horizontal, NXMetric.screenPadding)
            .padding(.top, 8)
            .background(NXColor.bg)
            .navigationTitle("Публикация")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await publish() }
                    } label: {
                        if posting {
                            ProgressView().tint(NXColor.accent)
                        } else {
                            Text("Опубликовать").fontWeight(.semibold)
                        }
                    }
                    .disabled(posting || picking || (text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && images.isEmpty && video == nil))
                }
            }
        }
        .onAppear {
            draftOwner = session.userId
            text = session.drafts.text(for: Drafts.post)
        }
        .onDisappear { _ = session.drafts.flush() }
    }

    private func load(_ items: [PhotosPickerItem]) async {
        defer { picking = false; pickerItems = [] }
        error = nil
        var result: [Data] = []
        for item in items.prefix(4) {
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data),
                  let jpeg = image.jpegData(compressionQuality: 0.82) else { continue }
            result.append(jpeg)
        }
        guard result.count == items.count else {
            error = "Не удалось открыть все фотографии. Попробуйте выбрать их снова."
            return
        }
        images = result
    }

    private func publish() async {
        guard !posting, !picking else { return }
        posting = true
        error = nil
        let ok = await store.create(text: text, images: images, video: video)
        posting = false
        if ok {
            guard draftOwner == session.userId else { return }
            session.drafts.clear(Drafts.post)
            text = ""
            video = nil
            images = []
            pickerItems = []
            Haptics.success()
            dismiss()
        } else {
            error = store.error ?? "Не удалось опубликовать"
            Haptics.error()
        }
    }
}

// MARK: - Interests

struct FeedInterest: Identifiable {
    let id: String
    let title: String
    let icon: String
}

struct FeedInterestsSheet: View {
    @ObservedObject var store: FeedStore
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []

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
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Выберите темы, которые вам интересны")
                        .font(.system(size: 14))
                        .foregroundStyle(NXColor.textSecondary)
                        .padding(.horizontal, NXMetric.screenPadding)

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                        ForEach(items) { item in
                            Button {
                                Haptics.tap()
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
                                .foregroundStyle(selected.contains(item.id) ? NXColor.accentText : NXColor.text)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 11)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(selected.contains(item.id) ? NXColor.accentSolid : NXColor.card)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(selected.contains(item.id) ? Color.clear : NXColor.hairline, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, NXMetric.screenPadding)

                    Text("Это не окончательный профиль: темы можно изменить в настройках ленты.")
                        .font(.system(size: 12))
                        .foregroundStyle(NXColor.textTertiary)
                        .padding(.horizontal, NXMetric.screenPadding)
                }
                .padding(.top, 8)
                .padding(.bottom, 30)
            }
            .background(NXColor.bg)
            .navigationTitle("Ваши интересы")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Пропустить") {
                        Task {
                            await store.saveInterests([])
                            dismiss()
                        }
                    }
                    .foregroundStyle(NXColor.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        Task {
                            await store.saveInterests(Array(selected))
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .onAppear {
            selected = Set(store.preferences?.interests ?? [])
        }
    }
}
