import Foundation
import SwiftUI
import NexusCore

struct NXLibraryLink: Identifiable {
    let url: URL
    let messageID: String
    let date: Date
    var id: String { url.absoluteString }

    static func extract(_ messages: [ChatMessage]) -> [NXLibraryLink] {
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>"']+"#, options: [.caseInsensitive]) else { return [] }
        var seen = Set<String>()
        var result: [NXLibraryLink] = []
        for message in messages.reversed() where !message.isDeleted {
            let text = message.text
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let range = Range(match.range, in: text),
                      let url = URL(string: String(text[range])),
                      let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                      let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
                      seen.insert(url.absoluteString).inserted else { continue }
                result.append(NXLibraryLink(url: url, messageID: message.id, date: message.createdAt))
            }
        }
        return result
    }
}

struct NXChatLibrary: View {
    let session: Session
    let chat: APIChat
    let close: () -> Void
    let jump: (String) -> Void
    @Environment(\.nx) private var p
    @State private var query = ""
    @State private var photo: NXMedia?
    @State private var loadingID: String?
    @State private var failure: String?

    var body: some View {
        GeometryReader { geo in
            panel(width: max(0, geo.size.width - 36))
        }
    }

    private func panel(width: CGFloat) -> some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let messages = session.messages.filter { message in
            guard message.chatId == chat.id, !message.isDeleted else { return false }
            let searchable = message.text + " " + (message.media?.name ?? "")
            return term.isEmpty || searchable.localizedCaseInsensitiveContains(term)
        }
        let links = NXLibraryLink.extract(messages)
        let groups = Dictionary(grouping: messages.filter { $0.media != nil }, by: { $0.media?.kind })
        return NXPanel("Медиа и файлы", close: close) {
            TextField("Поиск по тексту и имени файла", text: $query)
                .textFieldStyle(.roundedBorder).autocorrectionDisabled()
            // Skip disables the enclosing ScrollView when it finds a lazy
            // column. A single column must own all sections and the footer.
            LazyVStack(alignment: .leading, spacing: 8) {
                if let failure { Text(failure).font(.caption).foregroundStyle(p.danger) }
                if links.isEmpty && !groups.keys.contains(where: { $0 != .sticker }) {
                    Text(term.isEmpty ? "Пока нет вложений в загруженной истории" : "Ничего не найдено")
                        .foregroundStyle(p.textSecondary).frame(maxWidth: .infinity).padding(.vertical, 28)
                } else {
                    Text("Вложения из этой переписки").font(.caption).foregroundStyle(p.textTertiary)
                    section("Фото", groups[.photo], gridWidth: width)
                    section("Видео", groups[.video], gridWidth: width)
                    section("Видеосообщения", groups[.videoNote], gridWidth: width)
                    section("Файлы", groups[.document])
                    section("Аудио", groups[.audio])
                    section("Голосовые", groups[.voice])
                    if !links.isEmpty {
                        header("Ссылки", links.count)
                        ForEach(links) { link in
                            HStack(spacing: 4) {
                                Link(destination: link.url) {
                                    row("link", link.url.absoluteString, NXDate.listStamp(link.date))
                                }
                                jumpButton(link.messageID)
                            }.accountCard(p)
                        }
                    }
                }
                if let detail = session.earlierFailure {
                    Text(detail).font(.caption).foregroundStyle(p.danger)
                }
                if session.earlierCursor != nil {
                    Button(session.loadingEarlier ? "Загрузка…" : "Загрузить более раннее") {
                        Task { await session.loadEarlier(chat, maxPages: 8) }
                    }.disabled(session.loadingEarlier).foregroundStyle(p.accent)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
        }
        .task(id: session.isLoadingMessages) {
            if !session.isLoadingMessages { await session.loadEarlier(chat, maxPages: 8) }
        }
        .onDisappear { loadingID = nil }
        .fullScreenCover(item: $photo) { media in
            NXPhotoViewer(source: .chat(session, media)) { photo = nil }
        }
    }

    private func header(_ title: String, _ count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(String(count)).font(.caption).foregroundStyle(p.textTertiary)
                .padding(.horizontal, 6).padding(.vertical, 2).background(p.field, in: Capsule())
        }
    }

    @ViewBuilder private func section(_ title: String, _ items: [ChatMessage]?, gridWidth: CGFloat? = nil) -> some View {
        if let items, !items.isEmpty {
            header(title, items.count)
            if let gridWidth {
                let spacing: CGFloat = items.first?.media?.kind == .videoNote ? 8 : 3
                let side = max(1, ((gridWidth - 2 * spacing) / 3).rounded(.down))
                let rows = stride(from: 0, to: items.count, by: 3).map {
                    NXLibraryGridRow(id: items[$0].id, start: $0)
                }
                ForEach(rows) { row in
                    HStack(spacing: spacing) {
                        ForEach(0..<3, id: \.self) { column in
                            let index = row.start + column
                            if index < items.count, let media = items[index].media {
                                tile(items[index].id, media, side: side)
                            } else {
                                Color.clear.frame(width: side, height: side)
                            }
                        }
                    }
                }
            } else {
                ForEach(items) { message in
                    if let media = message.media {
                        HStack(spacing: 4) {
                            Button { open(message.id, media) } label: {
                                row(icon(media), media.kind == .voice ? "Голосовое сообщение" : media.name,
                                    detail(media) + " · " + NXDate.listStamp(message.createdAt))
                            }.buttonStyle(.plain)
                            if loadingID == message.id { ProgressView() }
                            jumpButton(message.id)
                        }.accountCard(p)
                    }
                }
            }
        }
    }

    private func icon(_ media: NXMedia) -> String {
        if media.kind == .document { return NXDocumentFormat.icon(for: media) }
        return AndroidVoicePlayer.shared.isPlaying(media.mediaId) ? "pause.fill" : "play.fill"
    }

    private func detail(_ media: NXMedia) -> String {
        if let seconds = media.duration, seconds.isFinite, seconds > 0 {
            return NXVoiceBubbleView.duration(seconds)
        }
        return NXDocumentFormat.bytes(media.size)
    }

    private func row(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(p.accent)
                .frame(width: 44, height: 44).background(p.accentSoft, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).lineLimit(2).foregroundStyle(p.text)
                Text(detail).font(.caption).foregroundStyle(p.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }.background(Color.clear)
    }

    private func jumpButton(_ id: String) -> some View {
        Button { loadingID = nil; jump(id) } label: {
            Image(systemName: "arrow.up").font(.caption).rotationEffect(.degrees(45)).foregroundStyle(p.accent)
                .frame(width: 44, height: 44).background(Color.clear)
        }.buttonStyle(.plain).accessibilityLabel("К сообщению")
    }

    private func tile(_ id: String, _ media: NXMedia, side: CGFloat) -> some View {
        ZStack(alignment: .topTrailing) {
            Button { open(id, media) } label: {
                NXLibraryThumbnail(media: media, loading: loadingID == id, side: side)
            }.buttonStyle(.plain).accessibilityLabel(Text(media.kind.title))
            Button { loadingID = nil; jump(id) } label: {
                Image(systemName: "arrow.up").font(.caption).rotationEffect(.degrees(45)).foregroundStyle(.white)
                    .frame(width: 24, height: 24).background(Color.black.opacity(0.45), in: Circle())
                    .frame(width: 40, height: 40).background(Color.clear)
            }.buttonStyle(.plain).accessibilityLabel("К сообщению")
        }
    }

    private func open(_ id: String, _ media: NXMedia) {
        guard loadingID != id else { return }
        failure = nil
        loadingID = nil
        if media.kind == .photo { photo = media; return }
        let player = AndroidVoicePlayer.shared
        let sound = media.kind == .voice || media.kind == .audio
        if sound && player.playingId == media.mediaId {
            if !player.togglePause() { failure = "Не удалось воспроизвести запись" }
            return
        }
        let request = sound ? player.beginRequest() : nil
        loadingID = id
        Task { @MainActor in
            let url = try? await session.mediaFile(for: media)
            guard loadingID == id, session.openChat?.id == chat.id else { return }
            defer { if loadingID == id { loadingID = nil } }
            guard let url else { failure = "Не удалось загрузить файл"; return }
            if let request {
                guard player.isCurrent(request) else { return }
                AndroidInlineVideo.hideAll()
                if !player.play(media: media, url: url, request: request) { failure = "Не удалось воспроизвести запись" }
            } else if media.kind == .video || media.kind == .videoNote {
                player.stop()
                AndroidInlineVideo.hideAll()
                AndroidVideoPlayer.open(url: url, round: media.kind == .videoNote)
            } else if await !AndroidBridge.openFile(url.path, mime: media.mime, name: media.name) {
                failure = "Не удалось открыть файл"
            }
        }
    }
}

struct NXLibraryGridRow: Identifiable {
    let id: String
    let start: Int
}

struct NXLibraryThumbnail: View {
    let media: NXMedia
    let loading: Bool
    let side: CGFloat
    @Environment(\.nx) private var p
    @State private var thumbnail: Image?

    var body: some View {
        p.field.frame(width: side, height: side)
            .overlay {
                GeometryReader { geo in
                    ZStack {
                        if let thumbnail {
                            thumbnail.resizable().scaledToFill().frame(width: geo.size.width, height: geo.size.height)
                        } else {
                            Image(systemName: media.kind.symbol).foregroundStyle(p.textSecondary)
                        }
                        if loading {
                            ProgressView().tint(p.accent)
                        } else if media.kind != .photo {
                            Image(systemName: "play.fill").font(.caption).foregroundStyle(.white)
                                .frame(width: 30, height: 30).background(Color.black.opacity(0.42), in: Circle())
                        }
                    }.frame(width: geo.size.width, height: geo.size.height)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if media.kind == .video, let duration = media.duration, duration.isFinite, duration > 0 {
                    Text(NXVoiceBubbleView.duration(duration)).font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.black.opacity(0.46), in: Capsule()).padding(5)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: media.kind == .videoNote ? side / 2 : 6))
            .task(id: media.mediaId) { thumbnail = media.thumbnail.flatMap(NXImageTools.image) }
    }
}
