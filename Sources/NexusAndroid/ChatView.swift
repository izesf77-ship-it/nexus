//
//  ChatView.swift
//  NexusAndroid
//
//  Экран переписки. Пузыри, время, «часики» у неподтверждённого сообщения и
//  ошибка у неотправленного — всё рисуется по состоянию Session, а текст
//  приходит уже расшифрованным: MLS живёт в общем слое.
//
//  Меню сообщения открывается долгим нажатием, как на iOS.

import Foundation
import SwiftUI
import NexusCore
import NexusCallCore

/// Only the visible conversation owns Android Back. A disappearing old view
/// must not detach the handler of the newly opened conversation.
@MainActor enum NXChatBack {
    static var owner: UUID?
    static var action: (() -> Void)?

    static func bind(_ token: UUID, handler: @escaping () -> Void) {
        owner = token
        action = handler
        AndroidBridge.chatBackEnabled(true)
    }

    static func unbind(_ token: UUID) {
        guard token == owner else { return }
        action = nil
        owner = nil
        AndroidBridge.chatBackEnabled(false)
    }
}

// Keep the editor and its action on the same Compose state update. Only this
// subtree observes keystrokes, not the timeline or wallpaper.
struct NXComposerInput<Content: View>: View {
    let session: Session
    let content: (Binding<String>, Bool) -> Content
    @State private var value = ""
    @State private var owner = UUID()

    var body: some View {
        content($value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .onAppear {
                let binding = $value
                session.composerOwner = owner
                session.composerChanged = { text in
                    if binding.wrappedValue != text { binding.wrappedValue = text }
                }
                value = session.composer
            }
            .onDisappear {
                if session.composerOwner == owner {
                    session.composerOwner = nil
                    session.composerChanged = nil
                }
            }
    }
}

struct ChatView: View {
    @Binding var pushMessage: String?
    @State private var pushHighlight: String?
    @AppStorage("nexus.animations") private var animations = true
    let session: Session
    let chat: APIChat
    @State private var reader = NXReader()
    @State private var transcribing: ChatMessage?
    @State private var translating: ChatMessage?
    @State private var entryRequest: NXEntry?
    private func planMessage() {
        entryRequest = NXEntry(kind:.send,text:session.composer,chat:chat.id,reply:session.replyTarget?.id)
    }

    private func delayed() -> Bool {
        guard session.daily.value.delay, session.editing == nil, !session.isDraftChat(chat.id) else { return false }
        let entry = NXEntry(kind:.send,text:session.composer,chat:chat.id,reply:session.replyTarget?.id,
                            date:Date().addingTimeInterval(5),shortDelay:true)
        if session.daily.add(entry) { session.updateComposer(""); session.flushDrafts(); session.cancelReply() }
        else { session.error = session.daily.issue }
        return true
    }
    @Environment(\.nx) private var palette
    @State private var style = AndroidChatStyle()
    private enum HeaderPanel { case menu, peer, members, library, wallpaper }
    @State private var headerPanel: HeaderPanel?
    @State private var extraReaction: ChatMessage?
    @State private var jumpID: String?
    private var p: NXPalette { palette.chatColors(style) }
    @FocusState var composerFocused: Bool

    @State var forwardMessage: ChatMessage?
    @State var showForward = false
    @State var showAttach = false
    @State private var changing = false
    @State private var preferenceError: String?
    @State private var deleteTarget: ChatMessage?
    @State private var reportID = ""
    @State private var showReport = false
    @State var photoTarget: NXMedia?
    @State var showPhoto = false
    @State private var review: NXAttachmentBatch?
    @State private var preparingAttachments = false
    @State var recorder = AndroidVoiceRecorder()
    @State var showStickers = false
    @State private var dock = 0
    @State private var videoTouch = false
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
                .nxCompactInput()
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
    @State private var backToken = UUID()
    @State private var leaving = false
    @State private var pendingSheet: Task<Void, Never>?

    // Skip needs time to dismiss the old sheet. Don't open its successor over
    // another account, another conversation or a newly selected menu.
    private func afterDismissal(_ present: @escaping @MainActor () -> Void) {
        pendingSheet?.cancel()
        let token = backToken
        let scope = callScope
        pendingSheet = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            guard NXChatBack.owner == token, scope == callScope,
                  session.openChat?.id == chatKey, !leaving, !callActive,
                  headerPanel == nil, !showStickers, !showAttach, dock==0,
                  !showPhoto, !showForward, session.actionTarget == nil else { return }
            pendingSheet = nil
            present()
        }
    }


    private func systemBack() {
        guard session.openChat?.id == chatKey, !leaving, !callActive else { return }
        if headerPanel != nil { headerPanel = nil }
        else if session.actionTarget != nil { session.actionTarget = nil }
        else if showAttach { showAttach = false }
        else if dock != 0 { dock -= 1 }
        else if searching { searching = false; searchText = ""; hit = 0 }
        else if recorder.isActive { recorder.cancel() }
        else if session.editing != nil { session.cancelEdit() }
        else if session.replyTarget != nil { session.cancelReply() }
        else { session.closeChat() }
    }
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

    private func stickerCatalog(_ library:NXPublicLibrary,initial:String?) -> some View {
        NXPublicStickerPanel(library:library,initial:initial,accent:p.accent,ink:p.text,muted:p.textSecondary,
            background:p.bg,field:p.field,personal:{
                if initial != nil {
                    stickerPackRef=nil
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.35) {
                        showStickers=true
                    }
                } else { dock=0;showStickers=true }
            },emoji:{ icon in session.updateComposer(session.composer + icon) },send:{ bytes,ref in
                Task { @MainActor in
                    guard session.stickerLibrary?.owner==library.owner, session.openChat?.id==chat.id,let file=NXMediaDrafts.publicSticker(bytes) else { return }
                    await session.sendMedia([file],stickerPack:ref)
                }
            }, inline:initial == nil, resize:{ level in dock = level < 0 ? max(0,dock-1) : level })
    }

    private func toggleStickers() {
        if dock != 0 {
            dock=0
            composerFocused=true
        } else {
            composerFocused=false
            showAttach=false
            if session.stickerLibrary == nil { showStickers=true }
            else { dock=1 }
        }
    }

    private var dockChevron: some View {
        Button { dock = dock==2 ? 1 : 2 } label: {
            Image(systemName:dock==2 ? "chevron.down" : "chevron.up")
                .font(.system(size:17,weight:.medium)).foregroundStyle(p.text)
                .frame(width:44,height:44).background(p.card.opacity(0.94),in:Circle())
                .overlay { Circle().stroke(p.hairline,lineWidth:1) }
        }.buttonStyle(.plain)
        .accessibilityLabel(Text(dock==2 ? "Свернуть стикеры" : "Развернуть стикеры"))
    }

    @ViewBuilder private func stickerKeyboard(_ height: CGFloat) -> some View {
        if dock != 0, let library=session.stickerLibrary {
            stickerCatalog(library,initial:nil)
                .frame(height:dock==2 ? nil : min(360,max(242,height*0.39),height*0.68))
                .frame(maxWidth:.infinity)
                .transition(.move(edge:.bottom).combined(with:.opacity))
        }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                NXChatWallpaper(style: style,
                    preset: NXBackgroundStore.shared.preset(for: chat.id, fallback: session.appearance.wallpaper))

                GeometryReader { area in
                VStack(spacing: 0) {
                    if dock != 2 {
                        chatHeader
                        if searching { searchBar }
                    }
                    messageList.frame(height:dock==2 ? 0 : nil).clipped()
                        .accessibilityHidden(dock==2)
                    if !isSystem {
                        Divider().overlay(p.hairline)
                        composerArea
                        stickerKeyboard(area.size.height)
                    }
                }
                .animation(animations ? .easeOut(duration:0.22) : nil,value:dock)
                }

                if let target = session.actionTarget {
                    actionOverlay(target)
            }
        }
            .background(p.chatChrome.ignoresSafeArea(edges: .top))
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item:$transcribing) { message in
                if let media = message.media {
                    AndroidTranscriptSheet(session: session, media: media, messageID: message.id)
                }
            }
            .sheet(item:$translating) { message in
                if #available(iOS 18.0, *) { NXLocalTranslation(source:message.text) }
            }
            .sheet(item:$entryRequest) { request in
                NXEntryEditor(store:session.daily,initialText:request.text,chat:request.chat,
                              reply:request.reply,kind:request.kind) {
                    if request.kind == .send && session.composer == request.text && session.editing == nil {
                        session.updateComposer(""); session.flushDrafts(); session.cancelReply()
                    }
                    entryRequest = nil
                }
            }
            .onAppear {
                NXChatBack.bind(backToken) { systemBack() }
            }
            .onDisappear {
                reader.cancelJump()
                reader.save(session.readingMemory, chat: chat.id)
                pendingSheet?.cancel()
                pendingSheet = nil
                NXChatBack.unbind(backToken)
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
            .sheet(isPresented: Binding(get: { headerPanel != nil }, set: {
                if !$0 { headerPanel = nil }
            })) { headerContent }
            .sheet(item: $extraReaction) { message in
                NXPanel("Другая реакция", close: { extraReaction = nil }) {
                    NXEmojiPanel(pick: { emoji in
                        extraReaction = nil
                        Task { AndroidBridge.tapFeedback(); await session.react(message, emoji: emoji) }
                    }, stickers: nil, close: { extraReaction = nil })
                }
            }
            .sheet(isPresented: $showReport) {
                NXReportSheet(session: session, messageID: reportID) { showReport = false }
            }
            .confirmationDialog("Удалить сообщение?", isPresented: Binding(
                get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
                titleVisibility: .visible) {
                Button(deleteTarget?.status == .failed ? "Удалить с устройства" : "Удалить у всех", role: .destructive) {
                    if let target = deleteTarget { Task { await session.delete(target) } }
                    deleteTarget = nil
                }
                Button("Отмена", role: .cancel) { deleteTarget = nil }
            } message: {
                Text(deleteTarget?.status == .failed ? "Будет удалена локальная копия сообщения." :
                        "Сообщение исчезнет у вас и у собеседника.")
            }
            .fullScreenCover(isPresented: $showPhoto) {
                if let media = photoTarget {
                    NXPhotoViewer(source: .chat(session, media)) { showPhoto = false }
                }
            }
            .onChange(of:showStickers) { _, shown in
                if !shown { pendingStickerPackID=nil }
            }
            .sheet(isPresented: $showStickers) {
                AndroidStickerPicker(session: session, initialPackID: pendingStickerPackID,
                                     onSync: { await session.syncStickerPacks() },
                                     onDeletePack: { pack in await session.removeStickerPack(pack) }) { data, pack in
                    showStickers = false
                    Task { await session.sendSticker(data: data, pack: pack) }
                }
            }
            .sheet(item: $stickerPackRef) { ref in
                if ref.builtIn,ref.id.hasPrefix("builtin-public-"),let library=session.stickerLibrary {
                    stickerCatalog(library,initial:ref.id)
                } else {
                AndroidStickerPackSheet(ref: ref, session: session) { packID in
                    pendingStickerPackID = packID
                    afterDismissal { showStickers = true }
                }
                }
            }
        }
        .task(id: chat.id) { style = session.style(for: chat.id) }
        .task(id: callRefreshKey) { await refreshCalls() }
        .task(id: presenceID) { await observePresence(presenceID) }
        .offset(x: backDrag)
        .background(p.bg.ignoresSafeArea())
        .simultaneousGesture(backSwipeGesture)
        .onChange(of: composerFocused) { _, focused in
            if focused { dock = 0; showAttach = false } else if !recorder.isActive { signal(nil) }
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
                guard !leaving else { return }
                if backDrag == 0 { AndroidInlineVideo.hideAll() }
                backDrag = offset
            }
            .onEnded { value in
                guard let offset = NXEdgeSwipeBack.offset(startX: value.startLocation.x,
                                                          translation: value.translation) else {
                    withAnimation(animations ? .easeOut(duration: 0.18) : nil) { backDrag = 0 }
                    return
                }
                guard !leaving else { return }
                if NXEdgeSwipeBack.shouldDismiss(offset: offset, containerWidth: listWidth) {
                    leaving = true
                    let token = backToken
                    let destination = chatKey
                    withAnimation(animations ? .easeOut(duration: 0.18) : nil) { backDrag = max(listWidth, 320) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + (animations ? 0.18 : 0)) {
                        guard NXChatBack.owner == token, session.openChat?.id == destination else {
                            leaving = false
                            backDrag = 0
                            return
                        }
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
        if isSystem { return "уведомления безопасности" }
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
        return chat.type == "direct" ? "сквозное шифрование" : "группа"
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
        !chat.isOfficial && !chat.isSaved && chat.type == "direct" && chat.peer != nil
    }

    private func prepareHeaderAction() {
        pendingSheet?.cancel()
        pendingSheet = nil
        composerFocused = false
        showAttach = false
        dock = 0
    }

    private var chatHeader: some View {
        HStack(spacing: 2) {
            NXCircleAction(symbol: "nx.back", label: "Назад") { session.closeChat() }
            Button {
                prepareHeaderAction()
                if chat.isSaved { headerPanel = .library }
                else if chat.type == "group" { headerPanel = .members }
                else if chat.peer != nil && !chat.isOfficial { headerPanel = .peer }
            } label: {
                HStack(spacing: 10) {
                    if chat.isSaved {
                        Image(systemName: "bookmark.fill").foregroundStyle(p.accentText)
                            .frame(width: 36, height: 36).background(p.accentSolid, in: Circle())
                    } else if isSystem {
                        NXBrandMark(size: 36)
                    } else {
                        NXAvatar(name: chat.displayTitle, size: 36, url: chat.peer?.avatarURL)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        // Compose measures children from left to right. Reserve the badge
                        // before ellipsizing the title, even at large system font sizes.
                        let verified = chat.isOfficial || chat.peer?.verified == true
                        let badge = NXVerifiedBadge.size(forText: 15.5)
                        Text(chat.displayTitle)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(p.text)
                            .lineLimit(1).truncationMode(.tail)
                            .padding(.trailing, verified ? badge + 4 : 0)
                            .overlay(alignment: .trailing) {
                                if verified { NXVerifiedBadge(size: badge) }
                            }
                        let status = subtitle
                        let encrypted = chat.isSaved || (chat.type == "direct" && status == "сквозное шифрование")
                        HStack(spacing: 4) {
                            if encrypted {
                                Image(systemName: "nx.lock").font(.system(size: 8, weight: .bold))
                            } else if status == "в сети" {
                                Circle().fill(p.online).frame(width: 6, height: 6)
                            }
                            // Keep the full security label available to TalkBack on compact screens.
                            Text(encrypted && !chat.isSaved && listWidth < 390 ? "E2EE" : status)
                                .lineLimit(1).truncationMode(.tail)
                                .font(.system(size: 10.5))
                                .accessibilityLabel(Text(status))
                        }
                        .foregroundStyle(status == "в сети" ? p.online : p.textSecondary)
                    }
                }
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain).frame(maxWidth: .infinity, alignment: .leading)
            .disabled(!chat.isSaved && chat.type != "group" && (chat.isOfficial || chat.peer == nil))
            if canCall {
                NXCircleAction(symbol: "nx.call", label: "Аудиозвонок") { startCall(.audio) }
                    .disabled(!AndroidCallCenter.shared.canStartCalls)
                NXCircleAction(symbol: "nx.camera.video", label: "Видеозвонок") { startCall(.video) }
                    .disabled(!AndroidCallCenter.shared.canStartCalls)
            }
            if !isSystem {
                NXCircleAction(symbol: "ellipsis", label: "Действия с чатом") {
                    prepareHeaderAction()
                    preferenceError = nil
                    headerPanel = .menu
                }
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(p.chatChrome.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) { Rectangle().fill(p.hairline).frame(height: 0.6) }
    }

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

    private var emptyChat: some View {
        VStack(spacing: 12) {
            Image(systemName: isSystem ? "bell" : "lock").font(.system(size: 27, weight: .light))
                .foregroundStyle(p.accent).frame(width: 78, height: 78)
                .background(p.accentSoft, in: Circle())
            Text(isSystem ? "Пока нет уведомлений" : "Начните разговор").font(.system(size: 18, weight: .semibold)).foregroundStyle(p.text)
            Text(isSystem ? "Здесь появятся сообщения о новых входах и изменениях безопасности." : "Сообщения шифруются на устройстве. Сервер сохраняет только шифротекст.")
                .font(.caption).foregroundStyle(p.textSecondary)
                .multilineTextAlignment(.center).frame(maxWidth: 280).lineSpacing(2)
        }.frame(maxWidth: .infinity).padding(.top, 70).padding(.bottom, 20)
    }

    private var callActive: Bool { AndroidCallCenter.shared.isPresenting }
    private var chatKey: String { session.effectiveChatID(for: chat) }
    @State private var callHistory = NXChatCallHistory()
    @State private var historyRequest: UUID?
    private var callScope: String { (session.me?.id ?? "") + "/" + chatKey }
    private var callRefreshKey: String {
        callScope + (scenePhase == .active && !callActive ? "/ready" : "/paused")
    }

    @MainActor private func refreshCalls(older: Bool = false) async {
        let id = chatKey
        guard scenePhase == .active, !callActive, let owner = session.me?.id,
              !chat.isSaved, !chat.isOfficial, chat.type == "direct", !session.isDraftChat(id) else { return }
        let request = UUID()
        historyRequest = request
        defer { if historyRequest == request { historyRequest = nil } }
        if let page = try? await callHistory.loading(api: session.api, chatID: id, owner: owner, older: older),
           !Task.isCancelled, historyRequest == request, page.scope == callScope {
            callHistory = page
        }
    }

    var messageList: some View {
        let items = session.messages
        let lines = NXChatLine.merge(items, calls: callHistory.scope == callScope ? callHistory.entries : [])
        let matches = hits
        let currentID = matches.indices.contains(hit) ? matches[hit] : nil
        return GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if session.isLoadingMessages {
                            ProgressView()
                                .tint(p.accent)
                                .padding(.top, 24)
                        }
                        if session.historyFailed {
                            VStack(spacing: 10) {
                                Text("Не удалось загрузить историю").foregroundStyle(p.textSecondary)
                                Button("Повторить") {
                                    Task { await session.loadMessages(for: chat) }
                                }.foregroundStyle(p.accent)
                            }.padding(.vertical, 16)
                        } else if lines.isEmpty && !session.isLoadingMessages {
                            emptyChat
                        }
                        if let detail = session.earlierFailure {
                            Text(detail).font(.caption).foregroundStyle(p.danger)
                        }
                        if session.earlierCursor != nil {
                            Button(session.loadingEarlier ? "Загрузка…" : "Показать предыдущие") {
                                Task { await session.loadEarlier(chat) }
                            }.disabled(session.loadingEarlier)
                        }
                        if callHistory.cursor != nil && callHistory.scope == callScope {
                            Button("Показать предыдущие звонки") {
                                Task { await refreshCalls(older: true) }
                            }
                            .disabled(historyRequest != nil)
                        }
                        ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                            let previous = index > 0 ? lines[index - 1] : nil
                            let next = index + 1 < lines.count ? lines[index + 1] : nil
                            switch line {
                            case .call(let call):
                                NXChatCallCard(call: call, previous: previous?.date,
                                    fill: call.outgoing ? p.bubbleOut : p.bubbleIn,
                                    ink: call.outgoing ? p.bubbleOutText : p.bubbleInText) {
                                        startCall(call.kind)
                                    }
                                    .id(call.id)
                            case .message(let message):
                                messageRow(message, position: NXBubblePosition(current: message,
                                    previous: previous?.messageValue, next: next?.messageValue,
                                    previousDate: previous?.date), highlighted: currentID == message.id || pushHighlight == message.id)
                                    .id(message.id)
                                    .onAppear { reader.entered(message) }
                                    .onDisappear { reader.left(message.id) }
                            }
                        }
                        Color.clear.frame(height: 1).id("bottom")
                            .onAppear { reader.tail(true) }
                            .onDisappear { reader.tail(false) }
                    }
                    .padding(.horizontal, NXChatBubbleLayout.listHorizontalPadding)
                    .padding(.vertical, 10)
                }
                .simultaneousGesture(TapGesture().onEnded {
                    // Тап по свободной области ленты прячет клавиатуру. Тап по
                    // самому полю ввода остаётся в composer и снова её поднимает.
                    composerFocused = false
                    showAttach = false
                    dock = 0
                    AndroidInlineVideo.hideAll()
                })
                .simultaneousGesture(
                    DragGesture(minimumDistance: 10)
                        .onChanged { _ in reader.cancelJump(); AndroidInlineVideo.hideAll() }
                )
                .task(id: pushMessage) {
                    guard let id = pushMessage, items.contains(where: { $0.id == id }) else { return }
                    // Wait for the newly loaded LazyVStack rows to be laid out.
                    do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                    guard session.openChat?.id == chat.id, pushMessage == id else { return }
                    reader.cancelJump()
                    proxy.scrollTo(id, anchor: .center)
                    pushHighlight = id
                    pushMessage = nil
                }
                .task(id: pushHighlight) {
                    guard pushHighlight != nil else { return }
                    do { try await Task.sleep(nanoseconds: 1_800_000_000) } catch { return }
                    pushHighlight = nil
                }
                .onChange(of: jumpID) { _, id in
                    if let id {
                        reader.cancelJump()
                        proxy.scrollTo(id, anchor: .center)
                        jumpID = nil
                    }
                }
                .onChange(of: currentID) { _, id in
                    if let id { reader.cancelJump(); proxy.scrollTo(id, anchor: .center) }
                }
                .task(id: session.isLoadingMessages) {
                    guard !session.isLoadingMessages, !reader.started else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    let target = reader.start(items, owner: session.me?.id, unread: chat.unreadCount,
                                              anchor: session.readingMemory[chat.id], focused: pushMessage != nil || pushHighlight != nil)
                    if !(pushMessage != nil || pushHighlight != nil) {
                        if let target { proxy.scrollTo(target, anchor: .top) }
                        else { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                }
                .onChange(of: lines.last?.id) { _, _ in
                    let follow = reader.appended(items, owner: session.me?.id)
                    guard !searching, pushMessage == nil, pushHighlight == nil else { return }
                    let outgoing = items.last.map { $0.senderId == session.me?.id && $0.status == .sending } ?? false
                    guard follow || outgoing else { return }
                    reader.requestBottom()
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                .onChange(of: geo.size.height) { before, after in
                    // IME, sticker dock and multiline edits resize the viewport.
                    // Follow the tail only when the user was already there.
                    guard before > 0, after > 0, reader.started, !reader.away,
                          !searching, pushMessage == nil, pushHighlight == nil else { return }
                    reader.requestBottom()
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                .task(id: reader.jumpTicket) {
                    await reader.settleBottom(reader.jumpTicket) {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                .task(id: reader.started && !reader.away && !session.isLoadingMessages && scenePhase == .active ? ((items.last?.id ?? "empty") + "/" + String(session.readRevision)) : nil) {
                    do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
                    guard reader.started, !reader.away, !session.isLoadingMessages, scenePhase == .active else { return }
                    await session.markOpenChatRead(chat.id)
                }
                .overlay(alignment: .bottomTrailing) {
                    if reader.away {
                        NXJumpButton(count: reader.count, tint: p.accent, surface: p.card) {
                            pushMessage = nil
                            pushHighlight = nil
                            reader.requestBottom()
                            proxy.scrollTo("bottom", anchor: .bottom)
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
                    .padding(.vertical, 8)
            }
            bubble(message, position: position)
                .background(highlighted ? p.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 16))
                .padding(.bottom, position.last ? 6 : 2)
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
                        mediaBody(media, stickerRef: message.stickerPack, mine: mine,
                                  availableWidth: NXChatBubbleLayout.mediaAvailableWidth(listWidth: listWidth))
                            .overlay(alignment: .bottomTrailing) {
                                if isSticker && message.text.isEmpty {
                                    messageMeta(message, mine: mine, overlay: true)
                                        .padding(.horizontal, 5).padding(.vertical, 2)
                                        .background(Color.black.opacity(0.35), in: Capsule())
                                        .padding(6).allowsHitTesting(false)
                                }
                            }
                        if let progress = message.uploadProgress, progress < 1 {
                            ProgressView(value: progress)
                                .tint(mine ? p.bubbleOutText : incomingAccent)
                                .frame(width: 140)
                        }
                    }
                    if !message.text.isEmpty {
                        HStack(alignment: .bottom, spacing: 7) {
                            NXAndroidMessageText(text: message.text, formatted: message.system == nil)
                                .tint(mine ? p.bubbleOutText : incomingAccent)
                                .font(message.system == nil ? p.messageFont : .system(size: 15, weight: .semibold))
                                .foregroundStyle(mine ? p.bubbleOutText : p.bubbleInText)
                                .fixedSize(horizontal: false, vertical: true)
                            messageMeta(message, mine: mine)
                        }
                    }
                    if let body = message.system?.body, !body.isEmpty {
                        Text(body)
                            .font(.system(size: 13.5))
                            .foregroundStyle(p.textSecondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if message.text.isEmpty && !isSticker {
                    messageMeta(message, mine: mine)
                }
                if message.status == .failed && mine {
                    Button { Task { await session.retryMessage(message) } } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.clockwise")
                            Text("Повторить")
                        }.font(.system(size: 11, weight: .medium)).foregroundStyle(p.danger)
                            .padding(.vertical, 4)
                    }.buttonStyle(.plain)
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
                if message.status == .failed, mine {
                    Task { await session.retryMessage(message) }
                    return
                }
                if message.status == .sending || message.isDeleted { return }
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
                // Text actions are on long press. A short tap dismisses the keyboard.
            }
            .onLongPressGesture(minimumDuration: 0.45) {
                guard !isSystem && !message.isDeleted else { return }
                AndroidBridge.tapFeedback()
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
    private func messageMeta(_ message: ChatMessage, mine: Bool, overlay: Bool = false) -> some View {
        let color = overlay ? Color.white : (mine ? p.bubbleOutText : p.bubbleInText).opacity(0.68)
        return HStack(spacing: 3) {
            if message.editedAt != nil {
                Text("изменено")
                    .font(.system(size: 10.5))
                    .foregroundStyle(color)
            }
            Text(NXDate.timeString(message.createdAt))
                .font(.system(size: 10.5))
                .foregroundStyle(color)
            if message.status == .sending {
                Image(systemName: "clock")
                    .font(.system(size: 9))
                    .foregroundStyle(color)
            }
            if message.status == .failed {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 10.5))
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
                    doubleCheck(color: overlay ? Color.white : p.bubbleOutText)
                case .delivered:
                    doubleCheck(color: color)
                case .sent, .none:
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(color)
                }
            }
        }
        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
        .padding(.bottom, 1)
    }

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
    func mediaBody(_ media: NXMedia, stickerRef: NXStickerPackRef?, mine: Bool, availableWidth: CGFloat) -> some View {
        switch media.kind {
        case .photo:
            NXMediaThumbView(session: session, media: media, mine: mine,
                             availableWidth: availableWidth)
        case .sticker:
            NXMediaThumbView(session: session, media: media, mine: mine, availableWidth: availableWidth, stickerRef: stickerRef)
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
            if session.editing == nil {
                NXDelayBar(store:session.daily,chat:chat.id) { restored in
                    session.updateComposer(session.composer.isEmpty ? restored : restored + "\n" + session.composer)
                }
            }
            if let target = session.replyTarget {
                contextBar(icon: "arrowshape.turn.up.left",
                           title: "Ответ · \(session.senderName(for: target))",
                           text: target.previewText) {
                    session.cancelReply()
                }
            }
            if let editing = session.editing {
                contextBar(icon: "square.and.pencil", title: "Редактирование", text: editing.text) {
                    session.cancelEdit()
                }
            }
            if showAttach && !recorder.isActive {
                NXAttachmentPanel(p: p, pick: pickAttachments, stickers: {
                    toggleStickers()
                })
            }
            NXComposerInput(session: session) { input, hasText in composerBar(input, hasText: hasText) }
        }
        .background(p.bg.opacity(0.88))
        .overlay(alignment: .top) { Rectangle().fill(p.hairline).frame(height: 0.6) }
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

    private var attachmentButton: some View {
        // Skip treats a stack with a shape overlay as a flexible row. Constrain
        // the complete control, including its border, rather than only the icon.
        Button {
            composerFocused = false
            dock = 0
            showAttach.toggle()
        } label: {
            Image(systemName: "nx.plus").font(.system(size: 19, weight: .medium))
                .foregroundStyle(p.accent).frame(width: 44, height: 44)
                .rotationEffect(.degrees(showAttach ? 45 : 0))
        }
        .buttonStyle(.plain)
        .background(p.card.opacity(0.94), in: Circle())
        .overlay { Circle().stroke(p.hairline, lineWidth: 1) }
        .frame(width: 44, height: 44)
        .accessibilityLabel("Прикрепить")
    }

    private func openRoundVideo() {
        composerFocused = false
        showAttach = false
        AndroidInlineVideo.hideAll()
        AndroidVideoNotes.record(onFinish: { url, duration in
            Task { await session.sendVideoNote(file: url, duration: duration) }
        }, onError: { message in session.error = message })
    }

    private var videoHoldButton: some View {
        Image(systemName: "nx.video").font(.system(size: 17, weight: .medium))
            .foregroundStyle(p.accent).frame(width: 44, height: 44)
            .background(Color.clear)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !videoTouch {
                        videoTouch = true
                        openRoundVideo()
                    }
                }
                .onEnded { _ in videoTouch = false })
            .accessibilityLabel("Видеосообщение")
            .onDisappear { videoTouch = false }
    }

    private func composerField(_ input: Binding<String>) -> some View {
        TextField("Сообщение", text: Binding(
            get: { input.wrappedValue },
            set: { value in
                input.wrappedValue = value
                session.updateComposer(value)
                if !recorder.isActive { signal(value.isEmpty ? nil : "text") }
            }
        ), axis: .vertical)
            .textFieldStyle(.plain).font(p.messageFont).foregroundStyle(p.text)
            .lineLimit(5).focused($composerFocused)
            #if os(Android)
            .textFieldContentPadding(top: 10, leading: 12, bottom: 10, trailing: 4)
            #endif
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }

    // Keep the mic at a stable position in the view tree throughout the drag.
    private func composerCapsule(_ input: Binding<String>, hasText: Bool) -> some View {
        HStack(alignment: .bottom, spacing: 1) {
            if recorder.isActive {
                AndroidVoiceRecordingBar(recorder: recorder, onTake: { take in sendVoiceTake(take) },
                                         showsSend: false)
            } else {
                composerField(input)
                Button(action:toggleStickers) {
                    Image(systemName:dock != 0 ? "keyboard" : "nx.smile")
                        .font(.system(size:20,weight:.medium))
                        .foregroundStyle(dock != 0 ? p.accent : p.textSecondary)
                        .frame(width:40,height:44)
                }.buttonStyle(.plain).frame(width:40,height:44).accessibilityLabel(Text(dock != 0 ? "Клавиатура" : "Стикеры"))
            }
            if session.isSending && !recorder.isActive {
                ProgressView().tint(p.accent).frame(width: 44, height: 44)
            } else if dock != 0 && !hasText {
                EmptyView()
            } else if recorder.isActive || !hasText {
                if !recorder.isActive && session.editing == nil { videoHoldButton }
                AndroidVoiceMicButton(recorder: recorder,
                                      onTake: { take in sendVoiceTake(take) })
            } else {
                if session.editing == nil && !session.isDraftChat(chat.id) {
                    Button(action: planMessage) {
                        Image(systemName:"clock").foregroundStyle(p.accent).frame(width:34,height:44)
                    }.buttonStyle(.plain).frame(width:34,height:44).accessibilityLabel(Text("Отправить позже"))
                }
                Button {
                    if !delayed() { Task { await session.send() } }
                } label: {
                    Image(systemName: session.editing == nil ? "arrow.up" : "checkmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(p.accentText)
                        .frame(width: 34, height: 34)
                        .background(p.accentSolid)
                        .clipShape(Circle())
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .frame(width: 44, height: 44)
                .accessibilityLabel(Text(session.editing == nil ? "Отправить" : "Сохранить правку"))
            }
        }
        .frame(maxWidth: .infinity)
        .background(p.card.opacity(0.94), in: RoundedRectangle(cornerRadius: 21))
        .overlay { RoundedRectangle(cornerRadius: 21).stroke(p.hairline, lineWidth: 1) }
    }

    private func composerBar(_ input: Binding<String>, hasText: Bool) -> some View {
        HStack(alignment: .bottom, spacing: 7) {
            if !recorder.isActive { attachmentButton }
            composerCapsule(input, hasText: hasText)
            if dock != 0 && !hasText { dockChevron.frame(width: 44, height: 44) }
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
                dock = 0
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
            if headerPanel == .menu { headerPanel = nil }
        } catch { preferenceError = "Не удалось изменить настройку. Попробуйте ещё раз." }
    }

    // Keep one native sheet on screen. Android Back always dismisses the
    // current destination, including while changing from menu to library.
    @ViewBuilder private var headerContent: some View {
        switch headerPanel {
        case .menu:
            ScrollView { chatMenu }.background(p.bg)
        case .peer:
            if let peer = chat.peer {
                NXChatPeer(session: session, peer: peer, status: subtitle,
                           close: { headerPanel = nil },
                           library: { headerPanel = .library },
                           call: { kind in headerPanel = nil; startCall(kind) })
            }
        case .members:
            NXGroupRoster(session: session, chat: chat) { headerPanel = nil }
        case .library:
            NXChatLibrary(session: session, chat: chat, close: { headerPanel = nil }) { id in
                headerPanel = nil
                searching = false
                jumpID = id
            }
        case .wallpaper:
            NXBackgroundPicker(session: session, chatID: chat.id, fallback: session.appearance.wallpaper, style: style) { next in
                style = next
                headerPanel = nil
            }
        case nil:
            EmptyView()
        }
    }

    var chatMenu: some View {
        VStack(spacing: 12) {
            Text("Чат")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(p.text)
                .padding(.bottom, 4)

            attachRow(title: "Найти сообщение", icon: "magnifyingglass") {
                headerPanel = nil
                dock = 0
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
                    headerPanel = .members
                }
            }

            attachRow(title: "Медиа и файлы", icon: "folder") {
                AndroidInlineVideo.hideAll()
                headerPanel = .library
            }
            attachRow(title: "Фон чата", icon: "photo.on.rectangle") {
                headerPanel = .wallpaper
            }

            if !chat.isSaved, !chat.isOfficial, let username = liveChat.peer?.username, !username.isEmpty {
                attachRow(title: "Скопировать @" + username, icon: "doc.on.doc") {
                    UIPasteboard.general.string = "@" + username
                    AndroidBridge.tapFeedback()
                    headerPanel = nil
                }
            }

            Button("Закрыть") { headerPanel = nil }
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
                    .lineLimit(1).truncationMode(.tail)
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

    // MARK: - Панель действий

    func actionOverlay(_ message: ChatMessage) -> some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.42)
                .ignoresSafeArea()
                .onTapGesture { session.actionTarget = nil }

            if message.status == .sent {
                ScrollView { actionPanel(message) }
                    .frame(height: min(460, actionHeight(message)))
            } else {
                actionPanel(message)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func canTranscribe(_ message: ChatMessage) -> Bool {
        guard message.status == .sent, !message.isDeleted, let media = message.media else { return false }
        return media.kind == .voice || media.kind == .videoNote
    }

    private func actionHeight(_ message: ChatMessage) -> CGFloat {
        var count = 5 // extra reaction, reply, forward, reminder, note
        if canTranscribe(message) { count += 1 }
        if !message.text.isEmpty { count += 2 }
        if message.senderId == session.me?.id {
            count += message.media == nil ? 2 : 1
        } else { count += 1 }
        return CGFloat(126 + 46 * count)
    }

    func actionPanel(_ message: ChatMessage) -> some View {
        let mine = message.senderId == session.me?.id
        return VStack(spacing: 0) {
            if message.status == .sent {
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
            }
            if message.status == .sending, message.media != nil {
                actionRow("Отменить загрузку", true) {
                    session.actionTarget = nil
                    Task { await session.cancelMediaMessage(message) }
                }
            }
            if message.status == .failed, mine {
                actionRow("Отправить ещё раз", false) {
                    session.actionTarget = nil
                    Task { await session.retryMessage(message) }
                }
            }
            if message.status == .sent {
                actionRow("Другая реакция", false) {
                    session.actionTarget = nil
                    extraReaction = message
                }
                if !message.text.isEmpty && !message.isDeleted {
                    actionRow("Перевести",false) {
                        session.actionTarget = nil
                        translating = message
                    }
                }
                if canTranscribe(message) {
                    actionRow("Расшифровать", false) {
                        session.actionTarget = nil
                        transcribing = message
                    }
                }
                actionRow("Напомнить", false) {
                    session.actionTarget = nil
                    entryRequest = NXEntry(kind:.reminder,text:message.previewText,chat:chat.id)
                }
                actionRow("В заметки", false) {
                    session.actionTarget = nil
                    entryRequest = NXEntry(kind:.note,text:message.previewText,chat:chat.id)
                }
                actionRow("Ответить", false) {
                    session.beginReply(message)
                    composerFocused = true
                }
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
            if !mine && !message.isDeleted && !isSystem && message.seq > 0 {
                actionRow("Пожаловаться", true) {
                    session.actionTarget = nil
                    reportID = message.id
                    showReport = true
                }
            }
            if mine, message.status == .sent, message.media == nil, !message.isDeleted {
                actionRow("Изменить", false) {
                    session.beginEdit(message)
                    composerFocused = true
                }
            }
            if NXMessageActions.canDelete(message, chatID: chat.id, owner: session.me?.id) {
                actionRow("Удалить", true) {
                    session.actionTarget = nil
                    deleteTarget = message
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

    private func actionSymbol(_ title: String) -> String {
        switch title {
        case "Расшифровать": return "mic.fill"
        case "Напомнить": return "bell"
        case "В заметки": return "bookmark"
        case "Ответить": return "arrowshape.turn.up.left"
        case "Копировать": return "doc.on.doc"
        case "Изменить": return "pencil"
        case "Переслать": return "arrowshape.turn.up.right"
        case "Пожаловаться": return "exclamationmark.circle"
        case "Удалить": return "trash"
        case "Отменить загрузку": return "xmark.circle.fill"
        case "Отправить ещё раз": return "arrow.clockwise"
        default: return "face.smiling"
        }
    }

    func actionRow(_ title: String, _ destructive: Bool,
                   _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(destructive ? p.danger : p.text)
                Spacer(minLength: 0)
                Image(systemName: actionSymbol(title)).font(.system(size: 16))
                    .foregroundStyle(destructive ? p.danger : p.text)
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

struct NXChatPeer: View {
    let session: Session
    let peer: APIUser
    let status: String
    let close: () -> Void
    let library: (() -> Void)?
    let call: (APICallKind) -> Void
    var message: (() -> Void)? = nil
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
                ProfileGallery(api: session.api, user: user, accent: p.accent, size: 96).id(user.id)
                HStack(spacing: 5) {
                    Text(name).font(.system(size: 25, weight: .bold)).lineLimit(1)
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
                if blocked || !status.isEmpty { Text(blocked ? "Заблокирован" : status).font(.caption).foregroundStyle(p.textSecondary) }
                if let bio = user.bio, !bio.isEmpty { Text(bio).multilineTextAlignment(.center) }
            }.frame(maxWidth: .infinity)
            Button(action: message ?? close) {
                Label("Написать сообщение", systemImage: "bubble.left.and.bubble.right")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(p.accentText)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 14))
            }.buttonStyle(.plain).disabled(blocked || busy || (peer.blocked == true && latest == nil))
            if let library {
                Button(action: library) {
                    Label("Медиа и файлы", systemImage: "photo.on.rectangle.angled")
                        .font(.system(size: 14.5, weight: .semibold)).foregroundStyle(p.accent)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 14))
                }.buttonStyle(.plain)
            }
            HStack(spacing: 10) {
                peerAction("Аудиозвонок", "phone") { call(.audio) }
                peerAction("Видеозвонок", "video") { call(.video) }
            }.disabled(!AndroidCallCenter.shared.canStartCalls || blocked || busy || (peer.blocked == true && latest == nil))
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
