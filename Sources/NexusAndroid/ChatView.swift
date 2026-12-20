//
//  ChatView.swift
//  NexusAndroid
//
//  Экран переписки. Пузыри, время, «часики» у неподтверждённого сообщения и
//  ошибка у неотправленного — всё рисуется по состоянию Session, а текст
//  приходит уже расшифрованным: MLS живёт в общем слое.
//
//  Действия с сообщением открываются тапом по пузырю: на Android нет
//  контекстного меню по долгому нажатию в том виде, к которому привыкли на
//  iOS, а панель снизу одинаково работает и мышью, и пальцем. Ответ, реакция,
//  правка и удаление уходят теми же запросами, что и на iOS: сервер видит
//  только новый MLS-конверт.
//

import Foundation
import SwiftUI
import NexusCore
import NexusCallCore

struct ChatView: View {
    @AppStorage("nexus.animations") private var animations = true
    let session: Session
    let chat: APIChat
    @Environment(\.nx) private var palette
    @State private var style = AndroidChatStyle()
    @State private var showLibrary = false
    @State private var showPeer = false
    @State private var extraReaction: ChatMessage?
    @State private var jumpID: String?
    private var p: NXPalette { palette.chatColors(style) }
    @FocusState var composerFocused: Bool

    @State var forwardMessage: ChatMessage?
    @State var showForward = false
    @State var showAttach = false
    @State var showMenu = false
    @State private var changing = false
    @State private var preferenceError: String?
    @State private var showMembers = false
    @State private var reportID = ""
    @State private var showReport = false
    @State var showBackground = false
    @State var photoTarget: NXMedia?
    @State var showPhoto = false
    @State private var review: NXAttachmentBatch?
    @State private var preparingAttachments = false
    @State var recorder = AndroidVoiceRecorder()
    @State var showStickers = false
    @State private var showEmoji = false
    @State private var searching = false
    @State private var searchText = ""
    @State private var hit = 0

    private var hits: [String] {
        let term = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard searching, !term.isEmpty else { return [] }
        return session.messages.reversed().filter {
            !$0.isDeleted && $0.text.localizedCaseInsensitiveContains(term)
        }.map { $0.id }
    }

    private var searchBar: some View {
        let count = hits.count
        return HStack(spacing: 6) {
            TextField("В загруженных сообщениях", text: $searchText)
                .textFieldStyle(.plain).autocorrectionDisabled().font(.subheadline)
                .onChange(of: searchText) { _, _ in hit = 0 }
            Text(count == 0 ? "0" : String(min(count, hit + 1)) + "/" + String(count))
                .font(.caption).foregroundStyle(p.textSecondary)
            Button { hit = (hit + 1) % max(count, 1) } label: {
                Image(systemName: "chevron.up").frame(width: 36, height: 44)
            }.disabled(count < 2).accessibilityLabel("Предыдущее совпадение")
            Button { hit = (hit + count - 1) % max(count, 1) } label: {
                Image(systemName: "chevron.down").frame(width: 36, height: 44)
            }.disabled(count < 2).accessibilityLabel("Следующее совпадение")
            Button { searching = false; searchText = ""; hit = 0 } label: {
                Image(systemName: "xmark.circle.fill").frame(width: 36, height: 44)
            }.accessibilityLabel("Закрыть поиск")
        }.padding(.horizontal, 12).background(p.card).foregroundStyle(p.text)
    }
    /// Набор стикера, по которому тапнули: открывает окно набора.
    @State var stickerPackRef: NXStickerPackRef?
    /// Набор, на который нужно сразу перейти в панели стикеров.
    @State var pendingStickerPackID: String?
    /// Ширина ленты (dp) для расчёта компактных media-баблов. Приходит из
    /// GeometryReader ленты, а не из догадки о ширине экрана.
    @State var listWidth: CGFloat = 393
    @State var backDrag: CGFloat = 0
    @Environment(\.scenePhase) var scenePhase
    @State private var presence: NXPresence?
    private var presenceID: String {
        guard scenePhase == .active, chat.type == "direct", !chat.isOfficial else { return "" }
        return chat.peer?.id ?? ""
    }

    @MainActor private func observePresence(_ id: String) async {
        presence = nil
        guard !id.isEmpty else { return }
        while !Task.isCancelled && presenceID == id {
            do {
                let info = try await session.api.userPresence(userID: id)
                guard !Task.isCancelled, presenceID == id else { return }
                let now = Date()
                let expiry = DateParsing.date(from: info.expiresAt) ?? now.addingTimeInterval(60)
                presence = NXPresence(online: info.online ?? (info.status == "online"),
                    lastSeenAt: DateParsing.date(from: info.lastSeenAt), coarse: info.coarse,
                    expiresAt: expiry, receivedAt: now)
                let seconds = min(45, max(0, expiry.timeIntervalSinceNow))
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if seconds < 45 {
                    presence = nil
                    try await Task.sleep(nanoseconds: UInt64((45 - seconds) * 1_000_000_000))
                }
            } catch {
                if Task.isCancelled { return }
                presence = nil
                try? await Task.sleep(nanoseconds: 45_000_000_000)
            }
        }
    }

    /// Набор реакций тот же, что на iOS: шесть самых употребимых эмодзи.
    /// Полный пикер здесь не нужен — он превратил бы панель в клавиатуру.
    static let reactions = ["👍", "❤️", "🔥", "😂", "😮", "🙏"]

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                NXChatWallpaper(style: style,
                    preset: NXBackgroundStore.shared.preset(for: chat.id, fallback: session.appearance.wallpaper))

                VStack(spacing: 0) {
                    if searching { searchBar }
                    messageList
                    if !isSystem {
                        Divider().overlay(p.hairline)
                        composerArea
                    }
                }

                if let target = session.actionTarget {
                    actionOverlay(target)
            }
        }
        .navigationTitle(chat.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        session.closeChat()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(p.accent)
                    }
                }
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 7) {
                        if chat.isSaved {
                            Image(systemName: "bookmark.fill").foregroundStyle(p.accentText)
                                .frame(width: 34, height: 34).background(p.accentSolid, in: Circle())
                        } else {
                            NXAvatar(name: chat.displayTitle, size: 34, url: chat.peer?.avatarURL)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(chat.displayTitle).lineLimit(1)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(p.text)
                            if chat.isOfficial || (chat.peer?.verified ?? false) {
                                NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                            }
                        }
                        Text(subtitle).lineLimit(1)
                            .font(.system(size: 12))
                            .foregroundStyle(p.textSecondary)
                        }
                    }.onTapGesture {
                        if chat.isSaved { showLibrary = true }
                        else if chat.type == "group" { showMembers = true }
                        else if chat.peer != nil && !chat.isOfficial { showPeer = true }
                    }
                }
                if canCall {
                    // Звонок — только через общий NXCallService: он проверяет
                    // членство/блокировки на сервере, владеет фазой и E2EE.
                    // Кнопки не активны, пока идёт другой звонок.
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            startCall(.audio)
                        } label: {
                            Image(systemName: "phone")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(p.accent)
                        }
                        .accessibilityLabel("Аудиозвонок")
                        .disabled(AndroidCallCenter.shared.canStartCalls == false)
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            startCall(.video)
                        } label: {
                            Image(systemName: "video")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(p.accent)
                        }
                        .accessibilityLabel("Видеозвонок")
                        .disabled(AndroidCallCenter.shared.canStartCalls == false)
                    }
                }
                if !isSystem {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            preferenceError = nil
                            showMenu = true
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(p.accent)
                        }
                    }
                }
            }
            .onDisappear {
                signal(nil)
                recorder.cancel()
                AndroidVoicePlayer.shared.stop()
                AndroidInlineVideo.hideAll()
            }
            .sheet(isPresented: $showForward) {
                if let message = forwardMessage {
                    ForwardPicker(session: session, message: message) {
                        showForward = false
                    }
                }
            }
            .fullScreenCover(isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } })) {
                if let batch = review {
                    NXAttachmentReview(batch: batch, recipient: chat.displayTitle,
                                       initialCaption: session.editing == nil ? session.composer : "",
                                       accent: p.accentSolid, cancel: { review = nil }) { order, caption in
                        sendReviewed(batch, order: order, caption: caption)
                    }
                }
            }
            .overlay {
                if preparingAttachments {
                    ProgressView("Подготовка вложений…").padding(20)
                        .background(p.card, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .sheet(isPresented: $showPeer) {
                if let peer = chat.peer {
                    NXChatPeer(session: session, peer: peer, status: subtitle, close: { showPeer = false },
                               library: {
                        showPeer = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showLibrary = true }
                    }, call: { kind in
                        showPeer = false
                        startCall(kind)
                    })
                }
            }
            .sheet(item: $extraReaction) { message in
                NXPanel("Другая реакция", close: { extraReaction = nil }) {
                    NXEmojiPanel(pick: { emoji in
                        extraReaction = nil
                        Task { AndroidBridge.tapFeedback(); await session.react(message, emoji: emoji) }
                    }, stickers: nil, close: { extraReaction = nil })
                }
            }
            .sheet(isPresented: $showMembers) {
                NXGroupRoster(session: session, chat: chat) { showMembers = false }
            }
            .sheet(isPresented: $showReport) {
                NXReportSheet(session: session, messageID: reportID) { showReport = false }
            }
            .sheet(isPresented: $showMenu) {
                chatMenu
            }
            .sheet(isPresented: $showBackground) {
                NXBackgroundPicker(session: session, chatID: chat.id, fallback: session.appearance.wallpaper, style: style) { next in
                    style = next
                    showBackground = false
                }
            }
            .sheet(isPresented: $showLibrary) {
                NXChatLibrary(session: session, chat: chat, close: { showLibrary = false }) { id in
                    showLibrary = false
                    searching = false
                    jumpID = id
                }
            }
            .fullScreenCover(isPresented: $showPhoto) {
                if let media = photoTarget {
                    NXPhotoViewer(source: .chat(session, media)) { showPhoto = false }
                }
            }
            .sheet(isPresented: $showStickers) {
                AndroidStickerPicker(initialPackID: pendingStickerPackID,
                                     onSync: { await session.syncStickerPacks() },
                                     onDeletePack: { pack in await session.removeStickerPack(pack) }) { data, pack in
                    showStickers = false
                    Task { await session.sendSticker(data: data, pack: pack) }
                }
            }
            .sheet(item: $stickerPackRef) { ref in
                AndroidStickerPackSheet(ref: ref, session: session) { packID in
                    pendingStickerPackID = packID
                    Task {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        showStickers = true
                    }
                }
            }
        }
        .task(id: chat.id) { style = session.style(for: chat.id) }
        .task(id: presenceID) { await observePresence(presenceID) }
        .offset(x: backDrag)
        .background(p.bg.ignoresSafeArea())
        .simultaneousGesture(backSwipeGesture)
        .onChange(of: composerFocused) { _, focused in
            if focused { showEmoji = false; showAttach = false } else if !recorder.isActive { signal(nil) }
            AndroidInlineVideo.hideAll()
        }
        .onChange(of: session.actionTarget?.id) { _, _ in AndroidInlineVideo.hideAll() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { signal(nil); session.flushDrafts() }
            guard phase != .active else { return }
            AndroidInlineVideo.hideAll()
            // Сворачивание/входящий звонок во время записи не должны
            // оставлять микрофон и MediaRecorder работать в фоне.
            if recorder.isActive { recorder.cancel() }
        }
    }

    /// Свайп от левого края: контент следует за пальцем, короткий свайп
    /// возвращается пружиной, длинный — возвращает к списку чатов. Жест
    /// одновременный, поэтому вертикальный скролл и другие жесты не ломаются.
    private var backSwipeGesture: some Gesture {
        DragGesture(minimumDistance: NXEdgeSwipeBack.minimumDistance)
            .onChanged { value in
                guard let offset = NXEdgeSwipeBack.offset(startX: value.startLocation.x,
                                                          translation: value.translation) else { return }
                backDrag = offset
                AndroidInlineVideo.hideAll()
            }
            .onEnded { value in
                guard let offset = NXEdgeSwipeBack.offset(startX: value.startLocation.x,
                                                          translation: value.translation) else {
                    withAnimation(animations ? .easeOut(duration: 0.18) : nil) { backDrag = 0 }
                    return
                }
                if NXEdgeSwipeBack.shouldDismiss(offset: offset, containerWidth: listWidth) {
                    withAnimation(animations ? .easeOut(duration: 0.18) : nil) { backDrag = max(listWidth, 320) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + (animations ? 0.18 : 0)) {
                        backDrag = 0
                        session.closeChat()
                    }
                } else {
                    withAnimation(animations ? .spring(response: 0.3, dampingFraction: 0.86) : nil) {
                        backDrag = 0
                    }
                }
            }
    }

    private func signal(_ kind: String?) {
        guard !chat.isSaved, !chat.isOfficial, !isSystem else { return }
        let target = session.canonicalChatID(for: chat.id)
        Task { @MainActor in
            session.presenceEvents.update(chat: target, kind: kind)
        }
    }

    private func pickAttachments(_ source: AndroidFilePicker.Source) {
        showAttach = false
        composerFocused = false
        AndroidInlineVideo.hideAll()
        let owner = session.me?.id
        AndroidFilePicker.pick(source, onPicked: { items in
            guard owner == session.me?.id, session.openChat?.id == chat.id,
                  review == nil, !preparingAttachments else {
                for item in items { try? FileManager.default.removeItem(at: item.url) }
                return
            }
            preparingAttachments = true
            Task { @MainActor in
                defer { preparingAttachments = false }
                let batch = await Task.detached(priority: .userInitiated) {
                    AndroidFilePicker.prepare(items)
                }.value
                guard owner == session.me?.id, session.openChat?.id == chat.id else { return }
                guard let batch else {
                    session.error = "Не удалось подготовить все вложения. Проверьте файлы и свободное место."
                    return
                }
                review = batch
            }
        }, onError: { problem in
            if session.openChat?.id == chat.id && session.me?.id == owner { session.error = problem }
        })
    }

    private func sendReviewed(_ batch: NXAttachmentBatch, order: [Int], caption: String) {
        guard review === batch, session.openChat?.id == chat.id else { return }
        let items = batch.take(order)
        guard !items.isEmpty else { return }
        review = nil
        let original = session.composer
        Task { @MainActor in
            guard session.openChat?.id == chat.id else {
                for item in items { try? FileManager.default.removeItem(at: item.localURL) }
                return
            }
            let target = session.canonicalChatID(for: chat.id)
            let photo = !chat.isSaved && !chat.isOfficial && !isSystem && items.contains { $0.kind == .photo }
            if photo { session.presenceEvents.update(chat: target, kind: "photo") }
            defer { if photo { session.presenceEvents.endPhoto(chat: target) } }
            await session.sendMedia(items, caption: caption, onQueued: {
                if session.composer == original && session.editing == nil {
                    session.updateComposer("")
                }
            })
        }
    }

    var subtitle: String {
        if chat.isSaved { return "личные заметки" }
        if isSystem { return "официальный канал" }
        if let action = session.presenceEvents.typing[session.effectiveChatID(for: chat)], action.expiresAt > Date() {
            return action.label
        }
        if chat.type != "direct", let count = chat.memberCount, count > 1 {
            return "\(count) " + RussianPlural.of(count, "участник", "участника", "участников")
        }
        let event = session.presenceEvents.peers[presenceID]
        let newest = (event?.receivedAt ?? Date.distantPast) > (presence?.receivedAt ?? Date.distantPast) ? event : presence
        if !presenceID.isEmpty, let presence = newest {
            if presence.isOnlineNow() { return "в сети" }
            if !presence.online, let label = presence.lastSeenLabel { return label }
        }
        return chat.peer.map { "@\($0.username)" } ?? "личный чат"
    }

    var isSystem: Bool { chat.type == "system" }

    /// Живая копия чата: openChat/список обновляются read/delivered
    /// подтверждениями, а `chat` — снимок на момент открытия экрана.
    var liveChat: APIChat {
        if let open = session.openChat, open.id == chat.id { return open }
        if let updated = session.chats.first(where: { $0.id == chat.id }) { return updated }
        return chat
    }

    /// Звонить можно только в личном диалоге с известным собеседником:
    /// групповые звонки и официальный канал сервер не поддерживает.
    var canCall: Bool {
        !isSystem && chat.type != "group" && chat.peer != nil
    }

    /// Исходящий звонок — единственный путь: старт через общий NXCallService,
    /// без прямой работы с Kotlin-мостом из UI.
    func startCall(_ kind: APICallKind) {
        guard canCall else { return }
        // Звонок — первое реальное действие: для черновика он сначала создаёт
        // канонический серверный чат, затем запускает обычный путь звонка.
        Task {
            guard let target = await session.canonicalChatForAction(chat) else { return }
            NXCallService.shared.startCall(chat: target, kind: kind)
        }
    }

    // MARK: - Лента

    var messageList: some View {
        let items = session.messages
        let matches = hits
        let currentID = matches.indices.contains(hit) ? matches[hit] : nil
        return GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        if session.isLoadingMessages {
                            ProgressView()
                                .tint(p.accent)
                                .padding(.top, 24)
                        }
                        if chat.isSaved && session.savedCursor != nil {
                            Button(session.loadingEarlier ? "Загрузка…" : "Показать предыдущие") {
                                Task { await session.earlierNotes(chat) }
                            }.disabled(session.loadingEarlier)
                        }
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, message in
                            messageRow(message, position: NXBubblePosition(items, index: index),
                                       highlighted: currentID == message.id)
                                .id(message.id)
                        }
                    }
                    .padding(.horizontal, NXChatBubbleLayout.listHorizontalPadding)
                    .padding(.vertical, 10)
                }
                .simultaneousGesture(TapGesture().onEnded {
                    // Тап по свободной области ленты прячет клавиатуру. Тап по
                    // самому полю ввода остаётся в composer и снова её поднимает.
                    composerFocused = false
                    showAttach = false
                    showEmoji = false
                    AndroidInlineVideo.hideAll()
                })
                .simultaneousGesture(
                    DragGesture(minimumDistance: 10)
                        .onChanged { _ in AndroidInlineVideo.hideAll() }
                )
                .onChange(of: jumpID) { _, id in
                    if let id {
                        proxy.scrollTo(id, anchor: .center)
                        jumpID = nil
                    }
                }
                .onChange(of: currentID) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
                .onChange(of: session.messages.last?.id) { _, _ in
                    if searching { return }
                    if let last = session.messages.last {
                        withAnimation(animations ? .easeOut(duration: 0.18) : nil) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
            .onAppear {
                if geo.size.width > 0 { listWidth = geo.size.width }
            }
            .onChange(of: geo.size.width) { _, value in
                if value > 0 { listWidth = value }
            }
        }
    }

    private func messageRow(_ message: ChatMessage, position: NXBubblePosition,
                            highlighted: Bool) -> some View {
        VStack(spacing: 0) {
            if position.showsDay {
                Text(NXDate.dayHeader(message.createdAt))
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(p.textSecondary)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(p.card.opacity(0.93), in: Capsule())
                    .overlay(Capsule().stroke(p.hairline, lineWidth: 1))
                    .padding(.vertical, 12)
            }
            bubble(message, position: position)
                .background(highlighted ? p.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func bubbleShape(_ position: NXBubblePosition, mine: Bool) -> UnevenRoundedRectangle {
        let radius = p.bubbleRadius
        return UnevenRoundedRectangle(topLeadingRadius: !mine && !position.first ? 6 : radius,
                                      bottomLeadingRadius: !mine && !position.last ? 6 : radius,
                                      bottomTrailingRadius: mine && !position.last ? 6 : radius,
                                      topTrailingRadius: mine && !position.first ? 6 : radius)
    }

    private var incomingAccent: Color { style.incomingHex == nil ? p.accent : p.bubbleInText.opacity(0.92) }

    func bubble(_ message: ChatMessage, position: NXBubblePosition) -> some View {
        let mine = message.senderId == session.me?.id
        let isSticker = message.media?.kind == .sticker
        let isVideoNote = message.media?.kind == .videoNote
        let mediaOnlyWidth: CGFloat? = {
            guard let media = message.media, message.text.isEmpty,
                  message.system == nil, media.kind != .sticker else { return nil }
            return NXChatBubbleLayout.mediaOnlyBubbleWidth(for: media, listWidth: listWidth)
        }()
        return HStack(alignment: .bottom, spacing: 0) {
            if mine { Spacer(minLength: NXChatBubbleLayout.oppositeSideGap) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 3) {
                if chat.type == "group", !mine, message.media?.kind != .sticker,
                   let sender = session.memberNames[message.senderId] {
                    HStack(spacing: 3) {
                        Text(sender)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(incomingAccent)
                            .lineLimit(1)
                        if session.isVerifiedSender(message.senderId) {
                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 11.5))
                        }
                    }
                }
                if let forwarded = message.forwardedFrom, !forwarded.isEmpty {
                    HStack(spacing: 3) {
                        Text("Переслано от \(forwarded)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(mine ? p.bubbleOutText.opacity(0.75) : p.bubbleInText.opacity(0.72))
                            .lineLimit(1)
                        if message.forwardedVerified == true {
                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 11),
                                            onAccent: mine)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    if let quoted = quotedMessage(for: message) {
                        quoteBlock(quoted, mine: mine)
                    } else if message.replyTo != nil {
                        Text("Ответ на сообщение")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(mine ? p.bubbleOutText.opacity(0.76) : p.bubbleInText.opacity(0.76))
                    }
                    if let media = message.media {
                        mediaBody(media, mine: mine,
                                  availableWidth: NXChatBubbleLayout.mediaAvailableWidth(listWidth: listWidth))
                        if let progress = message.uploadProgress, progress < 1 {
                            ProgressView(value: progress)
                                .tint(mine ? p.bubbleOutText : incomingAccent)
                                .frame(width: 140)
                        }
                    }
                    if !message.text.isEmpty {
                        NXAndroidMessageText(text: message.text, formatted: message.system == nil)
                            .tint(mine ? p.bubbleOutText : incomingAccent)
                            .font(message.system == nil ? p.messageFont : .system(size: 15, weight: .semibold))
                            .foregroundStyle(mine ? p.bubbleOutText : p.bubbleInText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let body = message.system?.body, !body.isEmpty {
                        Text(body)
                            .font(.system(size: 13.5))
                            .foregroundStyle(p.textSecondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 4) {
                    if message.editedAt != nil {
                        Text("изм.")
                            .font(.system(size: 10))
                            .foregroundStyle(mine ? p.bubbleOutText.opacity(0.76) : p.bubbleInText.opacity(0.76))
                    }
                    Text(NXDate.timeString(message.createdAt))
                        .font(.system(size: 10))
                        .foregroundStyle(mine ? p.bubbleOutText.opacity(0.76) : p.bubbleInText.opacity(0.76))
                    if message.status == .sending {
                        Image(systemName: "clock")
                            .font(.system(size: 9))
                            .foregroundStyle(p.bubbleOutText.opacity(0.7))
                    }
                    if message.status == .failed {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(p.danger)
                    }
                    if mine, message.status == .sent, message.seq > 0, message.seq != Int64.max {
                        // Три различимых состояния: отправлено (одна галочка),
                        // доставлено на устройство (двойная) и прочитано
                        // собеседником (двойная акцентом). Вторая галочка — только
                        // по подтверждению сервера/устройства.
                        switch NXReceiptPolicy.tick(seq: message.seq,
                                                    status: message.status,
                                                    peerDeliveredSeq: liveChat.peerDeliveredSeq,
                                                    peerReadSeq: liveChat.peerReadSeq) {
                        case .read:
                            doubleCheck(color: p.bubbleOutText)
                        case .delivered:
                            doubleCheck(color: p.bubbleOutText.opacity(0.7))
                        case .sent, .none:
                            Image(systemName: "checkmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(p.bubbleOutText.opacity(0.7))
                        }
                    }
                }
                if !message.chips.isEmpty {
                    chips(message, mine: mine)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, isSticker ? 2 : NXChatBubbleLayout.bubbleHorizontalPadding)
            .padding(.vertical, isSticker ? 2 : 6)
            .frame(width: mediaOnlyWidth, alignment: .leading)
            .background {
                if !isSticker && !isVideoNote {
                    p.bubbleFill(mine: mine).opacity(p.bubbleOpacity)
                }
            }
            .clipShape(bubbleShape(position, mine: mine))
            .onTapGesture {
                guard !isSystem else { return }
                // A failed upload is retried from the bubble; a pending one
                // must not try to open its still-missing file.
                if message.status == .failed, message.media != nil {
                    Task { await session.retryMediaMessage(message) }
                    return
                }
                if message.status == .sending, message.media != nil { return }
                // Видеокружок проигрывается inline: тап по нему обрабатывает
                // сам плеер, а не меню действий с сообщением.
                if isVideoNote { return }
                composerFocused = false
                // Фото открывается на весь экран: это первое, чего ждёт
                // человек от снимка. Действия с сообщением остаются на
                // долгом нажатии, чтобы не потерять ответ и пересылку.
                if let media = message.media, media.kind == .photo {
                    photoTarget = media
                    showPhoto = true
                    return
                }
                // Стикер из набора: тап открывает окно набора (название,
                // автор, состав, «Добавить набор»). Действия с сообщением
                // по-прежнему доступны долгим нажатием.
                if isSticker, let ref = message.stickerPack {
                    stickerPackRef = ref
                    return
                }
                session.actionTarget = message
            }
            .onLongPressGesture(minimumDuration: 0.45) {
                guard !isSystem else { return }
                composerFocused = false
                session.actionTarget = message
            }
            .frame(maxWidth: min(NXChatBubbleLayout.maxWidth,
                                 max(1, listWidth - 2 * NXChatBubbleLayout.listHorizontalPadding
                                     - NXChatBubbleLayout.oppositeSideGap)),
                   alignment: mine ? .trailing : .leading)
            if !mine { Spacer(minLength: NXChatBubbleLayout.oppositeSideGap) }
        }
    }

    /// Две галочки рисуются вручную: в SF Symbols нет отдельного глифа, а
    /// кружок вместо привычной пары менял бы язык статусов.
    func doubleCheck(color: Color) -> some View {
        ZStack {
            Image(systemName: "checkmark")
                .offset(x: -2.1)
            Image(systemName: "checkmark")
                .offset(x: 2.1)
        }
        .font(.system(size: 9, weight: .bold))
        .foregroundStyle(color)
    }

    @ViewBuilder
    func mediaBody(_ media: NXMedia, mine: Bool, availableWidth: CGFloat) -> some View {
        switch media.kind {
        case .photo:
            NXMediaThumbView(session: session, media: media, mine: mine,
                             availableWidth: availableWidth)
        case .sticker:
            NXMediaThumbView(session: session, media: media, mine: mine, availableWidth: availableWidth)
        case .voice:
            NXVoiceBubbleView(session: session, media: media, mine: mine,
                              availableWidth: availableWidth)
        case .video:
            NXVideoThumbView(session: session, media: media, mine: mine,
                             availableWidth: availableWidth)
        case .videoNote:
            NXInlineVideoNoteView(session: session, media: media, mine: mine,
                                  availableWidth: availableWidth)
        case .document, .audio:
            NXDocumentBubbleView(session: session, media: media, mine: mine, availableWidth: availableWidth)
        default:
            HStack(spacing: 8) {
                Image(systemName: media.kind.symbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(mine ? p.bubbleOutText : incomingAccent)
                Text(media.name)
                    .font(.system(size: 13))
                    .foregroundStyle(mine ? p.bubbleOutText : p.text)
                    .lineLimit(1)
            }
        }
    }

    /// Цитата внутри пузыря. Имя автора берётся из состояния, а не из текста
    /// сообщения: сервер его не знает, а группа — знает.
    func quoteBlock(_ quoted: ChatMessage, mine: Bool) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(mine ? p.bubbleOutText.opacity(0.55) : p.accent)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 3) {
                    Text(session.senderName(for: quoted))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(mine ? p.bubbleOutText.opacity(0.9) : p.accent)
                        .lineLimit(1)
                    if session.isVerifiedSender(quoted.senderId) {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 11),
                                        onAccent: mine)
                    }
                }
                Text(quoted.previewText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(mine ? p.bubbleOutText.opacity(0.75) : p.bubbleInText.opacity(0.72))
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .padding(.trailing, 4)
    }

    func chips(_ message: ChatMessage, mine: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(message.chips, id: \.emoji) { chip in
                Button {
                    Task { AndroidBridge.tapFeedback(); await session.react(message, emoji: chip.emoji) }
                } label: {
                    HStack(spacing: 3) {
                        Text(chip.emoji)
                            .font(.system(size: 12))
                        Text("\(chip.count)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(p.text)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(chip.me ? p.accentSoft : p.field)
                    .overlay(alignment: .center) {
                        Capsule().stroke(chip.me ? p.accent.opacity(0.5) : p.hairline, lineWidth: 1)
                    }
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    func quotedMessage(for message: ChatMessage) -> ChatMessage? {
        guard let id = message.replyTo else { return nil }
        return session.messages.first { $0.id == id }
    }

    // MARK: - Ввод

    var composerArea: some View {
        VStack(spacing: 0) {
            if let target = session.replyTarget {
                contextBar(icon: "chevron.left",
                           title: "Ответ · \(session.senderName(for: target))",
                           text: target.previewText) {
                    session.cancelReply()
                }
            }
            if let editing = session.editing {
                contextBar(icon: "square.and.pencil", title: "Правка", text: editing.text) {
                    session.cancelEdit()
                }
            }
            if showEmoji && !recorder.isActive {
                NXEmojiPanel(pick: { emoji in session.updateComposer(session.composer + emoji) },
                             stickers: { showEmoji = false; showStickers = true },
                             close: { showEmoji = false; composerFocused = true })
            }
            if showAttach && !recorder.isActive {
                NXAttachmentPanel(p: p, pick: pickAttachments, stickers: {
                    showAttach = false
                    showStickers = true
                })
            }
            composerBar
        }
        .background(p.card)
    }

    func contextBar(icon: String, title: String, text: String,
                    onClose: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(p.accent)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(p.accent)
                    .lineLimit(1)
                Text(text.isEmpty ? "Вложение" : text)
                    .font(.system(size: 12))
                    .foregroundStyle(p.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(p.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(p.field, in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .overlay(alignment: .top) {
            Rectangle().fill(p.hairline).frame(height: 1)
        }
    }

    var composerBar: some View {
        HStack(alignment: .bottom, spacing: 2) {
            if recorder.isActive {
                AndroidVoiceRecordingBar(recorder: recorder,
                                         onTake: { take in sendVoiceTake(take) },
                                         showsSend: false)
            } else {
                Button {
                    composerFocused = false
                    showEmoji = false
                    showAttach.toggle()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(p.accent)
                        .frame(width: 44, height: 46)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Прикрепить")

                Button {
                    composerFocused = false
                    showAttach = false
                    showEmoji.toggle()
                } label: {
                    Image(systemName: showEmoji ? "keyboard" : "face.smiling")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(p.accent)
                        .frame(width: 44, height: 46)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Эмодзи и стикеры")

                if session.composer.isEmpty && session.editing == nil {
                    Button {
                        composerFocused = false
                        AndroidInlineVideo.hideAll()
                        AndroidVideoNotes.record(onFinish: { url, duration in
                            Task { await session.sendVideoNote(file: url, duration: duration) }
                        }, onError: { message in
                            session.error = message
                        })
                    } label: {
                        Image(systemName: "video")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(p.accent)
                            .frame(width: 44, height: 46)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Видеосообщение")
                }

                TextField("Сообщение", text: Binding(
                    get: { session.composer },
                    set: { value in
                        session.updateComposer(value)
                        if !recorder.isActive { signal(value.isEmpty ? nil : "text") }
                    }
                ), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(p.messageFont)
                    .foregroundStyle(p.text)
                    .padding(.horizontal, 2)
                    .background(p.field)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    // SkipUI принимает только целое число строк.
                    .lineLimit(5)
                    .focused($composerFocused)
            }

            // Кнопка микрофона/отправки записи остаётся смонтированной и во
            // время записи: иначе смена composer-ветки отменит жест удержания.
            if session.isSending && !recorder.isActive {
                ProgressView().tint(p.accent).frame(width: 46, height: 46)
            } else if recorder.isActive || !canSend {
                AndroidVoiceMicButton(recorder: recorder,
                                      onTake: { take in sendVoiceTake(take) })
            } else {
                Button {
                    Task { await session.send() }
                } label: {
                    Image(systemName: session.editing == nil ? "arrow.up" : "checkmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(p.accentText)
                        .frame(width: 38, height: 38)
                        .background(p.accentSolid)
                        .clipShape(Circle())
                        .frame(width: 48, height: 48)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(session.editing == nil ? "Отправить" : "Сохранить правку"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .animation(animations ? .easeOut(duration: 0.16) : nil, value: recorder.isActive)
        .onChange(of: session.isSending) { _, sending in
            if sending { signal(nil) }
        }
        .onChange(of: recorder.isActive) { _, active in
            signal(active ? "voice" : nil)
            if active {
                showAttach = false
                showEmoji = false
                composerFocused = false
                AndroidInlineVideo.hideAll()
            }
        }
        .onChange(of: recorder.error) { _, message in
            if let message { session.error = message }
        }
    }

    private func sendVoiceTake(_ take: AndroidVoiceTake) {
        Task {
            await session.sendVoice(file: take.url,
                                    duration: take.duration,
                                    waveform: take.waveform)
        }
    }

    @MainActor private func togglePreference(pin: Bool) async {
        guard !changing else { return }
        changing = true
        preferenceError = nil
        defer { changing = false }
        do {
            try await session.updatePreference(liveChat, pin: pin)
            showMenu = false
        } catch { preferenceError = "Не удалось изменить настройку. Попробуйте ещё раз." }
    }

    var chatMenu: some View {
        VStack(spacing: 12) {
            Text("Чат")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(p.text)
                .padding(.bottom, 4)

            attachRow(title: "Найти сообщение", icon: "magnifyingglass") {
                showMenu = false
                showEmoji = false
                searching = true
            }
            if let preferenceError { Text(preferenceError).foregroundStyle(p.danger) }
            if changing { ProgressView() }
            if !session.isDraftChat(chat.id) {
                attachRow(title: liveChat.pinned == true ? "Открепить чат" : "Закрепить чат", icon: "pin") {
                    Task { await togglePreference(pin: true) }
                }.disabled(changing)
                attachRow(title: liveChat.isMuted ? "Включить уведомления" : "Без звука на 8 часов",
                          icon: liveChat.isMuted ? "bell" : "bell.slash") {
                    Task { await togglePreference(pin: false) }
                }.disabled(changing)
            }
            if chat.type == "group" && !chat.isSaved {
                attachRow(title: "Участники", icon: "person.2") {
                    showMenu = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showMembers = true }
                }
            }

            attachRow(title: "Медиа и файлы", icon: "folder") {
                showMenu = false
                AndroidInlineVideo.hideAll()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showLibrary = true }
            }
            attachRow(title: "Фон чата", icon: "photo.on.rectangle") {
                showMenu = false
                // Два шита подряд SkipUI не показывает: второй ставим
                // следующим кадром, когда первый уже закрылся.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    showBackground = true
                }
            }

            Button("Закрыть") { showMenu = false }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(p.textSecondary)
                .buttonStyle(.plain)
                .padding(.top, 6)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(p.bg)
    }

    func attachRow(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(p.accent)
                    .frame(width: 34, height: 34)
                    .background(p.accentSoft, in: Circle())
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(p.text)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(p.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    var canSend: Bool {
        !session.isSending
            && !session.composer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Панель действий

    func actionOverlay(_ message: ChatMessage) -> some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.42)
                .ignoresSafeArea()
                .onTapGesture { session.actionTarget = nil }

            actionPanel(message)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func actionPanel(_ message: ChatMessage) -> some View {
        let mine = message.senderId == session.me?.id
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(Self.reactions, id: \.self) { emoji in
                    Button {
                        Task { AndroidBridge.tapFeedback(); await session.react(message, emoji: emoji) }
                    } label: {
                        Text(emoji)
                            .font(.system(size: 21))
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(isMine(message, emoji) ? p.accentSoft : p.field)
                            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider().overlay(p.hairline)

            if message.status == .sending, message.media != nil {
                actionRow("Отменить загрузку", true) {
                    session.actionTarget = nil
                    Task { await session.cancelMediaMessage(message) }
                }
            }
            if message.status == .failed, message.media != nil {
                actionRow("Повторить отправку", false) {
                    session.actionTarget = nil
                    Task { await session.retryMediaMessage(message) }
                }
            }
            actionRow("Другая реакция", false) {
                session.actionTarget = nil
                extraReaction = message
            }
            actionRow("Ответить", false) {
                session.beginReply(message)
                composerFocused = true
            }
            if !message.text.isEmpty {
                actionRow("Копировать", false) {
                    UIPasteboard.general.string = message.text
                    session.actionTarget = nil
                }
            }
            if (!message.text.isEmpty || message.media != nil) && !message.isDeleted &&
                !message.isPending && message.status != .failed {
                actionRow("Переслать", false) {
                    session.actionTarget = nil
                    forwardMessage = message
                    showForward = true
                }
            }
            if !mine && !message.isDeleted && !isSystem {
                actionRow("Пожаловаться", true) {
                    session.actionTarget = nil
                    reportID = message.id
                    showReport = true
                }
            }
            if mine, message.media == nil, !message.isDeleted {
                actionRow("Изменить", false) {
                    session.beginEdit(message)
                    composerFocused = true
                }
            }
            if mine {
                actionRow("Удалить", true) {
                    Task { await session.delete(message) }
                }
            }

            Divider().overlay(p.hairline)

            Button {
                session.actionTarget = nil
            } label: {
                Text("Отмена")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(p.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
            }
            .buttonStyle(.plain)
        }
        .background(p.card)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    func isMine(_ message: ChatMessage, _ emoji: String) -> Bool {
        message.chips.contains { $0.me && $0.emoji == emoji }
    }

    /// Строки панели без иконок: набор SF Symbols на Android отображается
    /// неполно, а пустая колонка слева выглядит как сломанная вёрстка.
    func actionRow(_ title: String, _ destructive: Bool,
                   _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(destructive ? p.danger : p.text)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(p.card)
        }
        .buttonStyle(.plain)
    }

}

/// Выбор чата для пересылки. Показываем только то, что уже есть в списке:
/// пересылка в новый чат — это два действия подряд, и делать их одним экраном
/// значит гадать, какой из них человек не подтвердил.
struct ForwardPicker: View {
    let session: Session
    let message: ChatMessage
    let onClose: () -> Void
    @Environment(\.nx) var p
    @State var busy = false
    @State private var problem: String?
    @State private var query = ""

    var body: some View {
        NavigationStack {
            ZStack {
                p.bg.ignoresSafeArea()
                List {
                    TextField("Имя или @username", text: $query).autocorrectionDisabled()
                        .textInputAutocapitalization(.never).disabled(busy)
                    if let problem { Text(problem).foregroundStyle(p.danger) }
                    if busy { ProgressView().tint(p.accent) }
                    if query.isEmpty && !session.chats.contains(where: { $0.isSaved }) {
                        Button {
                            busy = true
                            Task {
                                defer { busy = false }
                                do {
                                    let target = try await session.api.savedMessages()
                                    guard target.isSaved, target.createdBy == session.me?.id else {
                                        problem = "Не удалось открыть Избранное"
                                        return
                                    }
                                    try await session.forward(message, to: target)
                                    await session.reloadChats()
                                    onClose()
                                } catch { problem = "Не удалось переслать в Избранное." }
                            }
                        } label: { Label("Избранное", systemImage: "bookmark.fill") }.disabled(busy)
                    }
                    ForEach(targets) { chat in
                        Button {
                            guard !busy else { return }
                            busy = true
                            Task {
                                problem = nil
                                defer { busy = false }
                                do {
                                    try await session.forward(message, to: chat)
                                    onClose()
                                } catch {
                                    problem = "Не удалось подтвердить пересылку. Проверьте чат перед повтором."
                                }
                            }
                        } label: {
                            HStack(spacing: 12) {
                                if chat.isSaved {
                                    Image(systemName: "bookmark.fill").foregroundStyle(p.accentText)
                                        .frame(width: 44, height: 44).background(p.accentSolid, in: Circle())
                                } else {
                                    NXAvatar(name: chat.displayTitle, size: 44, url: chat.peer?.avatarURL)
                                }
                                HStack(spacing: 4) {
                                    Text(chat.displayTitle)
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(p.text)
                                        .lineLimit(1)
                                    if chat.isOfficial || (chat.peer?.verified ?? false) {
                                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 15))
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(p.bg)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Кому переслать")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button("Отмена", action: onClose).disabled(busy)
                        .foregroundStyle(p.accent)
                }
            }
        }
    }

    /// Текущий чат исключён: пересылка в него самого — это копия, а не пересылка.
    var targets: [APIChat] {
        let filter = NXChatFilter(query, unreadOnly: false)
        let matches = session.chats.filter {
            $0.id != message.chatId && !$0.isOfficial && $0.type != "system" &&
            filter.matches(title: $0.displayTitle, username: $0.peer?.username, unread: $0.unreadCount)
        }
        return matches.filter { $0.isSaved } + matches.filter { !$0.isSaved }
    }

}

struct NXEmojiPanel: View {
    let pick: (String) -> Void
    let stickers: (() -> Void)?
    let close: () -> Void
    @Environment(\.nx) private var p
    @State private var category = 0
    private let groups: [(String, [String])] = [
        ("Часто используемые", ["😀","😂","🥰","😍","🤩","😎","😘","😜","🤔","🙃","😴","🥳","😭","😡","🤯","🥺","👍","👎","❤️","🔥","🎉","💯","🙏","👏"]),
        ("Смайлы", ["😊","😇","🙂","😉","😌","😔","😢","😤","😱","🤗","🤭","🤫","😬","😮","😲","😳","🥹","😅","😆","😁","😃","😄","😋","😛"]),
        ("Жесты и люди", ["🤝","✌️","🤞","🤟","🤘","👌","🫶","💪","🙌","👋","🫡","🤙","👀","🧠","🫀","👶","🧑‍💻","🕺","💃","🚶"]),
        ("Символы", ["✅","❌","⚠️","⭐️","🌟","✨","💬","📌","📎","🔒","🔑","⚡️","💡","🎵","☕️","🍕","⚽️","🚀","🌍","🌙"]),
    ]

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text("Эмодзи").font(.headline).foregroundStyle(p.text)
                Spacer()
                if let stickers {
                    Button("Стикеры", action: stickers).foregroundStyle(p.accent).frame(height: 44)
                    Button("Клавиатура", action: close).foregroundStyle(p.accent).frame(height: 44)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(0..<groups.count, id: \.self) { i in
                        Button { category = i } label: {
                            Text(groups[i].0).font(.caption).foregroundStyle(i == category ? p.accent : p.textSecondary)
                                .padding(.horizontal, 10).frame(height: 36)
                                .background(i == category ? p.accentSoft : p.field, in: Capsule())
                        }
                    }
                }
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(0..<4, id: \.self) { row in
                        HStack(spacing: 0) {
                            ForEach(0..<6, id: \.self) { column in
                                let index = row * 6 + column
                                if index < groups[category].1.count {
                                    let emoji = groups[category].1[index]
                                    Button { pick(emoji) } label: {
                                        Text(emoji).font(.system(size: 26)).frame(maxWidth: .infinity, minHeight: 44)
                                    }
                                } else {
                                    Color.clear.frame(maxWidth: .infinity, minHeight: 44)
                                }
                            }
                        }
                    }
                }
            }.frame(maxHeight: 176)
        }.padding(.horizontal, 12).buttonStyle(.plain)
    }
}

struct NXChatLibrary: View {
    let session: Session
    let chat: APIChat
    let close: () -> Void
    let jump: (String) -> Void
    @Environment(\.nx) private var p
    @State private var category = 0
    @State private var query = ""
    private let names = ["Фото", "Видео", "Видеосообщения", "Файлы", "Голосовые", "Аудио", "Ссылки"]

    private var entries: [ChatMessage] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return session.messages.reversed().filter { message in
            guard message.chatId == chat.id, !message.isDeleted else { return false }
            let searchable = message.text + " " + (message.media?.name ?? "")
            guard term.isEmpty || searchable.localizedCaseInsensitiveContains(term) else { return false }
            if category == 6 {
                return message.text.localizedCaseInsensitiveContains("https://") || message.text.localizedCaseInsensitiveContains("http://")
            }
            guard let media = message.media else { return false }
            switch category {
            case 0: return media.kind == .photo
            case 1: return media.kind == .video
            case 2: return media.kind == .videoNote
            case 3: return media.kind == .document
            case 4: return media.kind == .voice
            default: return media.kind == .audio
            }
        }
    }

    var body: some View {
        let results = entries
        return NXPanel("Медиа и файлы", close: close) {
            TextField("Поиск по тексту и имени файла", text: $query)
                .textFieldStyle(.roundedBorder).autocorrectionDisabled()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(0..<names.count, id: \.self) { i in
                        Button { category = i } label: {
                            Text(names[i]).font(.system(size: 14, weight: .medium))
                                .padding(.horizontal, 14).frame(height: 44)
                                .foregroundStyle(category == i ? p.accentText : p.text)
                                .background(category == i ? p.accentSolid : p.field, in: Capsule())
                        }.buttonStyle(.plain)
                    }
                }
            }
            if results.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.title2)
                    Text("В загруженной истории ничего не найдено").font(.subheadline)
                        .multilineTextAlignment(.center)
                }.foregroundStyle(p.textSecondary).frame(maxWidth: .infinity).padding(.vertical, 28)
            } else {
                Text(names[category] + " · " + String(results.count)).font(.caption).foregroundStyle(p.textSecondary)
                LazyVStack(spacing: 8) {
                    ForEach(results) { message in
                        Button { jump(message.id) } label: {
                            NXLibraryRow(message: message, link: category == 6)
                        }.buttonStyle(.plain)
                    }
                }
            }
            if chat.isSaved && session.savedCursor != nil {
                Button(session.loadingEarlier ? "Загрузка…" : "Загрузить более раннее") {
                    Task { await session.earlierNotes(chat) }
                }.disabled(session.loadingEarlier).foregroundStyle(p.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
    }
}

struct NXLibraryRow: View {
    let message: ChatMessage
    let link: Bool
    @Environment(\.nx) private var p
    @State private var thumbnail: Image?

    var body: some View {
        HStack(spacing: 12) {
            if let thumbnail, !link {
                thumbnail.resizable().scaledToFill().frame(width: 50, height: 50)
                    .clipShape(RoundedRectangle(cornerRadius: message.media?.kind == .videoNote ? 25 : 10))
            } else {
                Image(systemName: link ? "link" : (message.media?.kind.symbol ?? "doc"))
                    .foregroundStyle(p.accent).frame(width: 50, height: 50).background(p.accentSoft, in: Circle())
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(link ? message.text : (message.media?.name ?? message.previewText))
                    .lineLimit(2).foregroundStyle(p.text)
                HStack(spacing: 6) {
                    if !link, let seconds = message.media?.duration, seconds.isFinite, seconds > 0 {
                        Text(NXVoiceBubbleView.duration(seconds))
                    }
                    Text(message.createdAt.formatted()).lineLimit(1)
                }.font(.caption).foregroundStyle(p.textSecondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(p.textTertiary)
        }.accountCard(p)
        .task(id: message.media?.mediaId) {
            thumbnail = message.media?.thumbnail.flatMap(NXImageTools.image)
        }
    }
}

struct NXChatPeer: View {
    let session: Session
    let peer: APIUser
    let status: String
    let close: () -> Void
    let library: () -> Void
    let call: (APICallKind) -> Void
    @Environment(\.nx) private var p
    @State private var latest: APIUser?
    @State private var busy = false
    @State private var blocked = false
    @State private var confirmBlock = false
    @State private var reporting = false
    @State private var reported = false
    @State private var reason = ""
    @State private var notice: String?
    @State private var copied = false
    @State private var verification = false
    private var user: APIUser { latest ?? peer }
    private var name: String { user.displayName.isEmpty ? user.username : user.displayName }

    var body: some View {
        NXPanel("Профиль", close: close) {
            VStack(spacing: 8) {
                ProfileGallery(api: session.api, user: user, accent: p.accent, size: 86).id(user.id)
                HStack(spacing: 5) {
                    Text(name).font(.title2.bold())
                    if user.verified == true {
                        Button { verification.toggle() } label: {
                            NXVerifiedBadge(size: 19).frame(width: 44, height: 44)
                        }.buttonStyle(.plain).accessibilityLabel("Что значит галочка")
                    }
                }
                if verification && user.verified == true {
                    Text("NEXUS подтвердил, что за аккаунтом стоит реальный человек или организация.")
                        .font(.caption).multilineTextAlignment(.center).foregroundStyle(p.textSecondary)
                }
                Button {
                    UIPasteboard.general.string = "@" + user.username
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                } label: {
                    HStack(spacing: 6) {
                        Text(copied ? "Скопировано" : "@" + user.username).lineLimit(1)
                        Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.caption)
                    }.foregroundStyle(p.accent).frame(minHeight: 44)
                }.buttonStyle(.plain)
                Text(blocked ? "Заблокирован" : status).font(.caption).foregroundStyle(p.textSecondary)
                if let bio = user.bio, !bio.isEmpty { Text(bio).multilineTextAlignment(.center) }
            }.frame(maxWidth: .infinity).accountCard(p)
            HStack(spacing: 8) {
                peerAction("Написать", "message", close)
                peerAction("Звонок", "phone") { call(.audio) }.disabled(!AndroidCallCenter.shared.canStartCalls)
                peerAction("Видео", "video") { call(.video) }.disabled(!AndroidCallCenter.shared.canStartCalls)
            }.disabled(blocked || busy || peer.blocked == true && latest == nil)
            Button(action: library) {
                HStack {
                    Label("Медиа и файлы", systemImage: "photo")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }.foregroundStyle(p.accent).accountCard(p)
            }.buttonStyle(.plain)
            if let raw = user.createdAt, let date = DateParsing.date(from: raw) {
                HStack {
                    Text("С нами с").foregroundStyle(p.textSecondary)
                    Spacer()
                    Text(date.formatted(date: .long, time: .omitted)).foregroundStyle(p.text)
                }.font(.subheadline).accountCard(p)
            }
            if let notice { Text(notice).font(.subheadline) }
            if busy { ProgressView() }
            if latest == nil && !busy {
                Button("Обновить профиль") { Task { await load() } }
            }
            if latest != nil {
                if confirmBlock {
                    Text(blocked ? "Снова разрешить сообщения?" : "Пользователь не сможет отправлять вам сообщения.")
                    HStack {
                        Button("Отмена") { confirmBlock = false }
                        Spacer()
                        Button(blocked ? "Разблокировать" : "Заблокировать") { Task { await toggleBlock() } }
                            .foregroundStyle(p.danger)
                    }.disabled(busy)
                } else {
                    Button(blocked ? "Разблокировать…" : "Заблокировать…") { confirmBlock = true }
                        .foregroundStyle(p.danger).frame(minHeight: 44)
                }
            }
            if !reported {
                Button(reporting ? "Отменить жалобу" : "Пожаловаться") { reporting.toggle() }
                    .foregroundStyle(p.danger).disabled(busy)
                if reporting {
                    option("Спам", "spam")
                    option("Оскорбления", "abuse")
                    option("Выдаёт себя за другого", "impersonation")
                    option("Мошенничество", "scam")
                    option("Другое", "other")
                    Button("Отправить жалобу") { Task { await report() } }
                        .disabled(busy || reason.isEmpty).foregroundStyle(p.danger)
                }
            } else {
                Text("Жалоба отправлена").foregroundStyle(p.accent)
            }
        }.task { await load() }
    }

    private func peerAction(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 18, weight: .medium))
                Text(title).font(.caption).lineLimit(1).minimumScaleFactor(0.8)
            }.foregroundStyle(p.accent).frame(maxWidth: .infinity, minHeight: 64)
                .background(p.card, in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
    }

    private func option(_ title: String, _ id: String) -> some View {
        NXChoice(title: title, selected: reason == id) { reason = id }.disabled(busy)
    }

    @MainActor private func load() async {
        guard !busy else { return }
        busy = true; notice = nil
        defer { busy = false }
        do {
            latest = try await session.api.user(id: peer.id)
            blocked = latest?.blocked == true
        } catch { notice = "Не удалось обновить профиль." }
    }

    @MainActor private func toggleBlock() async {
        guard !busy else { return }
        busy = true; notice = nil
        defer { busy = false }
        do {
            if blocked { try await session.api.unblock(userID: peer.id) }
            else { try await session.api.block(userID: peer.id) }
            blocked.toggle()
            confirmBlock = false
            await session.reloadChats()
        } catch { notice = "Не удалось изменить блокировку." }
    }

    @MainActor private func report() async {
        guard !busy, !reported, !reason.isEmpty else { return }
        busy = true; notice = nil
        defer { busy = false }
        do {
            try await session.api.reportUser(userID: peer.id, category: reason, note: nil)
            reported = true
        } catch { notice = "Не удалось отправить жалобу." }
    }
}


struct NXAndroidMessageText: View {
    let text: String
    let formatted: Bool

    var body: some View {
        if formatted, let parsed = try? AttributedString(markdown: NXMessageMarkdown.linkify(text),
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            Text(parsed)
        } else {
            Text(verbatim: text)
        }
    }
}

private enum NXMessageMarkdown {
    /// Markdown понимает `<https://…>` как autolink, но не голый URL.
    /// Оборачиваем только те ссылки, которые ещё не стоят в разметке.
    static func linkify(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?<![<\(\[])(https?://[^\s<>]+)"#,
            options: []) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(
            in: text, options: [], range: range, withTemplate: "<$1>")
    }
}

/// Same placement, order, dimensions and colors as iOS AttachmentPanel.
struct NXAttachmentPanel: View {
    let p: NXPalette
    let pick: (AndroidFilePicker.Source) -> Void
    let stickers: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            item("Фото", "photo.on.rectangle", 0x3E9BFF) { pick(.gallery) }
            item("Камера", "camera", 0x34C759) { pick(.camera) }
            item("Файл", "doc", 0xFF9F0A) { pick(.documents) }
            item("Стикеры", "face.smiling", 0xAF52DE, stickers)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(p.card)
        .overlay(alignment: .top) {
            Rectangle().fill(p.hairline).frame(height: 0.6)
        }
    }

    private func item(_ title: String, _ icon: String, _ color: UInt32,
                      _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 21, weight: .semibold)).foregroundStyle(Color.white)
                    .frame(width: 52, height: 52).background(Color(hex: color), in: Circle())
                Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(p.text).lineLimit(1)
            }.frame(maxWidth: .infinity)
        }.buttonStyle(.plain)
    }
}
