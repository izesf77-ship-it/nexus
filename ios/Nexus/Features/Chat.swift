//
//  Chat.swift
//  NEXUS
//
//  Диалог: собственная тема, аккуратные пузырьки, стеклянный композер и
//  меню с реальными действиями. Шифрование остаётся на месте: экран только
//  показывает то, что уже расшифровано на устройстве.
//

import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

/// Точка входа для любого чата из списка. Официальный канал обслуживает
/// SystemChatView: у него нет композера, нет MLS и другая шапка. Развилка
/// стоит здесь, а не в списке, чтобы старый маршрут, ссылка из уведомления
/// или будущий вызов не открыли канал с полем ввода, которое сервер всё
/// равно отвергнет кодом system_chat_readonly.
struct ChatView: View {
    let chat: APIChat
    var focusID: String? = nil

    var body: some View {
        if chat.isOfficial {
            SystemChatView(chat: chat)
        } else {
            DialogueView(chat: chat, focusID: focusID)
        }
    }
}

struct DialogueView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var backgrounds = ChatBackgroundStore.shared

    let chat: APIChat
    var focusID: String? = nil

    @State private var reader = NXReader()
    @State private var scrollHost = NXTranscriptScrollHost()
    @State private var entryRequest: NXEntry?
    private func planMessage() {
        entryRequest = NXEntry(kind:.send,text:draft,chat:chatKey,reply:replyTarget?.id)
    }

    private func delayed() -> Bool {
        guard session.daily.value.delay, editingMessage == nil, !session.isDraftChat(chatKey) else { return false }
        let entry = NXEntry(kind:.send,text:draft,chat:chatKey,reply:replyTarget?.id,
                            date:Date().addingTimeInterval(5),shortDelay:true)
        if session.daily.add(entry) { draft = ""; session.drafts.clear(chat.id); replyTarget = nil }
        else { session.error = session.daily.issue }
        return true
    }
    @State private var draft = ""
    @State private var isLoading = true
    @State private var focusHandled = false
    @State private var highlight: String?
    @State private var showBackgrounds = false
    @State private var showProfile = false
    @State private var showGallery = false
    @State private var showAttachments = false
    @State private var showPhotoPicker = false
    @State private var showCamera = false
    @State private var showFiles = false
    @State private var preparingAttachments = false
    @State private var review: NXAttachmentBatch?
    @State private var stagedCamera: NXAttachmentBatch?
    @State private var showVideoNote = false
    @State private var photoItems: [PhotosPickerItem] = []
    @StateObject private var voice = VoiceRecorder()
    @State private var voiceLocked = false
    @State private var voiceCancelArmed = false
    @State private var voiceStarting = false
    @State private var voiceReleasePending = false
    @State private var replyTarget: ChatMessage?
    @State private var editingMessage: ChatMessage?
    @State private var forwardTarget: ChatMessage?
    @State private var deleteTarget: ChatMessage?
    @State private var showStickers = false
    /// Набор стикера, по которому тапнули в ленте: открывает окно набора.
    @State private var stickerPackRef: NXStickerPackRef?
    /// Набор, на который нужно сразу перейти в панели стикеров.
    @State private var pendingStickerPackID: String?
    @State private var dock = 0
    @State private var showGroupInfo = false
    @State private var members: [String: APIChatMember] = [:]
    @FocusState private var inputFocused: Bool
    /// Ключ чата в состоянии сессии. До первого реального действия это
    /// локальный id черновика, после — id канонического серверного чата.
    private var chatKey: String { session.effectiveChatID(for: chat) }
    private var items: [ChatMessage] { session.messages[chatKey] ?? [] }
    /// Живая копия чата из сессии: подтверждения приходят событиями и
    /// обновляют её, пока экран открыт. `chat` — снимок на момент перехода.
    private var liveChat: APIChat { session.chatModels[chatKey] ?? session.chatModels[chat.id] ?? chat }
    private var canSend: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var background: NXChatBackgroundConfig { backgrounds.config(for: chatKey) }
    /// Цвета пузырей этого чата. Пока человек не выбрал свои в оформлении,
    /// это ровно цвета темы — прежнее поведение.
    private var bubbleStyle: NXBubbleStyle { background.bubbleStyle }

    /// «Печатает…» для открытого диалога. Событие эфемерное, поэтому запись
    /// проверяется по сроку ещё и здесь: задача в сессии может не успеть
    /// погасить её, пока приложение было в фоне.
    private var activeTyping: NXTyping? {
        guard chat.type != "group" else { return nil }
        guard let typing = session.typing[chatKey], typing.expiresAt > Date() else {
            return nil
        }
        return typing
    }

    private var peerPresence: NXPresence? {
        guard chat.type != "group", let peer = chat.peer else { return nil }
        return session.presence[peer.id]
    }

    /// Строка под именем собеседника: «печатает…», «в сети» или «был(а) …».
    /// nil — сервер ничего не подтвердил, и тогда остаётся строка про
    /// шифрование: рисовать «в сети» из отсутствия данных нельзя.
    private var presenceLine: (text: String, color: Color, dot: Bool)? {
        if let typing = activeTyping {
            return (typing.label, NXColor.accent, false)
        }
        guard let presence = peerPresence else { return nil }
        if presence.isOnlineNow() {
            return ("в сети", NXColor.online, true)
        }
        if let label = presence.lastSeenLabel {
            return (label, NXColor.textSecondary, false)
        }
        return nil
    }

    private func stickerCatalog(_ library:NXPublicLibrary,initial:String?) -> some View {
        NXPublicStickerPanel(library:library,initial:initial,accent:NXColor.accent,ink:NXColor.text,muted:NXColor.textSecondary,
            background:NXColor.bg,field:NXColor.field,personal:{
                if initial != nil {
                    stickerPackRef=nil
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.35) {
                        showStickers=true
                    }
                } else { dock=0;showStickers=true }
            },emoji:{ icon in draft += icon },send:{ bytes,ref in
                Task { @MainActor in
                    guard session.stickerLibrary?.owner==library.owner, let file=NXStickerRaster.draft(bytes,mime:"image/png") else { return }
                    await session.sendMedia([file],caption:"",to:chat,stickerPack:ref)
                }
            }, inline:initial == nil, resize:{ level in dock = level < 0 ? max(0,dock-1) : level })
    }

    private func toggleStickers() {
        if dock != 0 {
            dock=0
            inputFocused=true
        } else {
            inputFocused=false
            showAttachments=false
            if session.stickerLibrary == nil { showStickers=true }
            else { dock=1 }
        }
    }

    private var dockChevron: some View {
        Button { dock = dock==2 ? 1 : 2 } label: {
            Image(systemName:dock==2 ? "chevron.down" : "chevron.up")
                .font(.system(size:17,weight:.medium)).foregroundStyle(NXColor.text)
                .frame(width:44,height:44).background(NXColor.card.opacity(0.94),in:Circle())
                .overlay { Circle().stroke(NXColor.hairline,lineWidth:1) }
        }.buttonStyle(.plain)
        .accessibilityLabel(Text(dock==2 ? "Свернуть стикеры" : "Развернуть стикеры"))
    }

    @ViewBuilder private func stickerKeyboard(_ height: CGFloat) -> some View {
        if dock != 0, let library=session.stickerLibrary {
            stickerCatalog(library,initial:nil)
                .frame(height:dock==2 ? nil : min(360,max(242,height*0.39),height*0.68))
                .frame(maxWidth:.infinity)
                .layoutPriority(1)
                .transition(.move(edge:.bottom).combined(with:.opacity))
        }
    }

    var body: some View {
        ZStack {
            NXChatBackdrop(config: background, photo: backgrounds.image(for: background))

            GeometryReader { area in
            VStack(spacing: 0) {
                if dock != 2 { header }
                transcript
                    .frame(height:dock==2 ? 0 : nil).clipped()
                    .accessibilityHidden(dock==2)
                if showAttachments {
                    AttachmentPanel(
            onPhotos: { showAttachments = false; showPhotoPicker = true },
            onCamera: { showAttachments = false; showCamera = true },
            onFile: { inputFocused = false; showAttachments = false; showFiles = true },
            onStickers: toggleStickers
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                composer.layoutPriority(2)
                stickerKeyboard(area.size.height)
            }
            .animation(NXMotion.enabled(NXMotion.smooth),value:dock)
            .onChange(of:inputFocused) { _, focused in
                if focused { dock=0;showAttachments=false }
            }
            }
        }
        .background(NXChatPopBridge().allowsHitTesting(false))
        .toolbar(.hidden, for: .navigationBar)
            .sheet(item:$entryRequest) { request in
                NXEntryEditor(store:session.daily,initialText:request.text,chat:request.chat,
                              reply:request.reply,kind:request.kind) {
                    if request.kind == .send && draft == request.text && editingMessage == nil {
                        draft = ""; session.drafts.clear(chat.id); replyTarget = nil
                    }
                    entryRequest = nil
                }
            }
        .preference(key: NXChatOpenKey.self, value: true)
        .sheet(isPresented: $showBackgrounds) {
            ChatBackgroundSheet(chatID: chatKey)
        }
        .sheet(isPresented: $showProfile) {
            UserProfileView(userID: chat.peer?.id,
                            fallbackName: chat.displayTitle,
                            fallbackUsername: chat.peer?.username ?? "",
                            official: false,
                            fallbackVerified: chat.peer?.verified ?? false,
                            mediaChat: liveChat)
        }
        .sheet(isPresented: $showGallery) {
            MediaGalleryView(chat: liveChat)
        }
        .sheet(isPresented: $showGroupInfo) {
            GroupInfoView(chat: liveChat, members: $members)
        }
        .sheet(item: $forwardTarget) { message in
            let source = forwardSource(for: message)
            ForwardPicker(message: message,
                          sourceTitle: source.title,
                          sourceVerified: source.verified)
        }
        .sheet(isPresented: $showStickers, onDismiss: {
                pendingStickerPackID=nil
            }) {
            StickerPicker(initialPackID: pendingStickerPackID,
                          onSync: { await session.syncStickerPacks() },
                          onDeletePack: { pack in await session.removeStickerPack(pack) }) { sticker in
                // Набор передаётся вместе со стикером: получатель увидит
                // название/автора и сможет сохранить набор целиком.
                let pack = StickerStore.shared.pack(containing: sticker)
                let url = StickerStore.shared.url(for: sticker)
                Task { await session.sendSticker(url, to: chat, pack: pack) }
            }
            }
        .sheet(item: $stickerPackRef) { ref in
                if ref.builtIn,ref.id.hasPrefix("builtin-public-"),let library=session.stickerLibrary {
                    stickerCatalog(library,initial:ref.id)
                } else {
            StickerPackSheet(ref: ref,
                             api: session.api,
                             accountSeed: DeviceIdentity.storedAccountKey()?.rawRepresentation,
                             userID: session.userId ?? "",
                             crypto: CryptoKitPrimitives(),
                             onOpenCollection: { packID in
                                 pendingStickerPackID = packID
                                 // Окно набора уже закрывается; панель
                                 // стикеров открываем после анимации, иначе
                                 // две презентации столкнутся.
                                 DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                     showStickers = true
                                 }
                             })
                }
        }
        .confirmationDialog("Удалить сообщение?",
                            isPresented: Binding(get: { deleteTarget != nil },
                                                 set: { if !$0 { deleteTarget = nil } }),
                            titleVisibility: .visible) {
            Button("Удалить у всех", role: .destructive) {
                if let message = deleteTarget {
                    Task { await session.delete(message, in: chat) }
                }
                deleteTarget = nil
            }
            Button("Отмена", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("Сообщение исчезнет у вас и у собеседника.")
        }
        .sheet(isPresented: $showCamera, onDismiss: {
            if let batch = stagedCamera { stagedCamera = nil; review = batch }
        }) {
            CameraPicker { image, url in
                if let image, let draft = MediaImport.image(image) {
                    stagedCamera = NXAttachmentBatch([draft])
                } else if let url {
                    Task {
                        if let draft = await MediaImport.video(
                            from: url, name: "Видео \(MediaImport.stamp()).mov") {
                            let batch = NXAttachmentBatch([draft])
                            if showCamera { stagedCamera = batch } else { review = batch }
                        }
                    }
                }
            }
            .ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showVideoNote) {
            VideoNoteRecorderView { draft in
                sendDrafts([draft])
            }
        }
        .photosPicker(isPresented: $showPhotoPicker,
                      selection: $photoItems,
                      maxSelectionCount: 10, selectionBehavior: .ordered,
                      matching: .any(of: [.images, .videos]))
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            preparingAttachments = true
            Task { await importPhotos(items) }
        }
        .sheet(isPresented: $showFiles) {
            NXDocumentPicker { urls in
                showFiles = false
                guard !urls.isEmpty else { return }
                preparingAttachments = true
                Task { await importDocuments(urls) }
            }
        }
        .overlay {
            if preparingAttachments {
                ZStack {
                    Color.black.opacity(0.18).ignoresSafeArea()
                    ProgressView("Подготовка вложений…").padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                }
            }
        }
        .fullScreenCover(isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } })) {
            if let batch = review {
                NXAttachmentReview(batch: batch, recipient: chat.displayTitle,
                                   initialCaption: editingMessage == nil ? draft : "",
                                   accent: NXColor.accentSolid, cancel: { review = nil }) { order, caption in
                    guard review === batch else { return }
                    let items = batch.take(order)
                    guard !items.isEmpty else { return }
                    review = nil
                    let original = draft
                    Task {
                        await session.sendMedia(items, caption: caption, to: chat, onQueued: {
                            if editingMessage == nil && draft == original {
                                draft = ""
                                session.drafts.clear(chat.id)
                            }
                        })
                    }
                }
            }
        }
        .task {
            if editingMessage == nil { draft = session.drafts.text(for: chat.id) }
            await session.loadMessages(for: chat)
            guard !Task.isCancelled else { return }
            isLoading = false
            // Присутствие — только для диалога: в группе под именем стоит
            // число участников, а не статус одного человека.
            if chat.type != "group", let peer = chat.peer {
                await session.loadPresence(for: peer.id)
            }
            if chat.type == "group" && !chat.isSaved {
                await session.prepareGroup(chat)
                await reloadMembers()
            }
        }
        .onChange(of: draft) { _, value in
            if editingMessage == nil { session.drafts.save(value, for: chat.id) }
            // Исходящее «печатает…»: кадры троттлятся в сессии, а после
            // четырёх секунд тишины приходит явная остановка. Восстановленный
            // черновик без фокуса — не набор текста, поэтому старт только по
            // реальному вводу.
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                // Отправили сообщение или стёрли черновик — набор кончился,
                // собеседник должен увидеть это сразу, а не через срок TTL.
                session.endOutgoingTyping(chatID: chat.id)
            } else if inputFocused {
                session.noteTyping(chatID: chat.id)
            }
        }
        .onChange(of: voice.isRecording) { _, recording in
            // Начало/остановка записи голосового: серверу уходит «voice», а
            // остановка — явным кадром kind: "none". Решение принимает сессия.
            if recording {
                inputFocused = false
                session.beginRecording(chatID: chat.id)
            } else {
                session.endOutgoingTyping(chatID: chat.id)
            }
        }
        .onChange(of: voice.error) { _, message in
            if let message { session.error = message }
        }
        .onDisappear {
            reader.cancelJump()
            reader.save(session.readingMemory, chat: chatKey)
            session.drafts.flush()
            guard review == nil, !showCamera, !showFiles, !showPhotoPicker else { return }
            if voice.isActive { voice.cancel() }
            // Эфемерное состояние диалога не должно пережить сам экран:
            // исходящий набор гасим, входящий индикатор убираем сразу, а не
            // ждём expires_at.
            session.typingScreenClosed(chatID: chat.id)
            // Черновик существует только на этом экране: закрытие удаляет
            // локальное состояние без серверных мутаций (материализованный
            // чат остаётся настоящим чатом в списке).
            session.closeDraft(chatID: chat.id)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { inputFocused = false }
        }
    }

    // MARK: Шапка

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay { Circle().stroke(NXColor.hairline, lineWidth: 1) }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Назад")

            if chat.type == "group" && !chat.isSaved {
                Button {
                    showGroupInfo = true
                } label: {
                    headerIdentity
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Участники \(chat.displayTitle)")
            } else if chat.peer != nil {
                Button {
                    showProfile = true
                } label: {
                    headerIdentity
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Профиль \(chat.displayTitle)")
            } else {
                headerIdentity
            }

            Spacer(minLength: 4)

            // Звонки — только в личном диалоге с человеком. Групповых звонков
            // в этой итерации нет, у официального канала нет собеседника,
            // поэтому кнопки не показываются, а не «тихо не работают».
            if chat.type != "group", !chat.isOfficial, chat.peer != nil {
                headerCallButton(icon: "phone.fill",
                                 label: "Аудиозвонок",
                                 kind: .audio)
                headerCallButton(icon: "video.fill",
                                 label: "Видеозвонок",
                                 kind: .video)
            }

            Menu {
                Button {
                    showGallery = true
                } label: {
                    Label("Медиа и файлы", systemImage: "photo.on.rectangle.angled")
                }

                Button {
                    showBackgrounds = true
                } label: {
                    Label("Оформление", systemImage: "paintbrush.pointed")
                }

                Button {
                    Task { await session.togglePin(liveChat) }
                } label: {
                    Label(liveChat.pinned == true ? "Открепить" : "Закрепить",
                          systemImage: liveChat.pinned == true ? "pin.slash" : "pin")
                }

                Button {
                    Task { await session.toggleMute(liveChat) }
                } label: {
                    Label(liveChat.isMuted ? "Включить звук" : "Без звука на 8 часов",
                          systemImage: liveChat.isMuted ? "bell" : "bell.slash")
                }

                if let username = chat.peer?.username, !username.isEmpty {
                    Button {
                        UIPasteboard.general.string = "@" + username
                        Haptics.tap()
                    } label: {
                        Label("Скопировать @\(username)", systemImage: "at")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay { Circle().stroke(NXColor.hairline, lineWidth: 1) }
            }
            .accessibilityLabel("Действия")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle().fill(NXColor.hairline).frame(height: 0.6)
        }
    }

    /// Кнопка звонка в шапке. Сервис сам решает, готов ли он (сессия, нет
    /// другого активного звонка) и показывает честную ошибку, если нет.
    private func headerCallButton(icon: String, label: String, kind: APICallKind) -> some View {
        Button { startCall(kind) } label: {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(NXColor.text)
                .frame(width: 36, height: 36)
                .background(.ultraThinMaterial, in: Circle())
                .overlay { Circle().stroke(NXColor.hairline, lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var headerIdentity: some View {
        HStack(spacing: 10) {
            if chat.isSaved {
                Image(systemName: "bookmark.fill").foregroundStyle(.white)
                    .frame(width: 36, height: 36).background(Color.indigo.gradient, in: Circle())
            } else {
                AvatarView(name: chat.displayTitle, size: 36, url: chat.peer?.avatarURL)
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(chat.displayTitle)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)
                    if chat.isOfficial || (chat.peer?.verified ?? false) {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 15.5))
                    }
                }
                HStack(spacing: 4) {
                    if let live = presenceLine {
                        if live.dot {
                            Circle()
                                .fill(live.color)
                                .frame(width: 6, height: 6)
                        }
                        Text(live.text)
                            .font(.system(size: 10.5))
                            .foregroundStyle(live.color)
                            .lineLimit(1)
                    } else {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8, weight: .bold))
                        Text(chat.isSaved ? "личные заметки" : chat.type == "group"
                             ? "\(chat.memberCount ?? 1) участников"
                             : "сквозное шифрование")
                            .font(.system(size: 10.5))
                    }
                }
                .foregroundStyle(NXColor.textSecondary)
            }
        }
    }

    // MARK: Лента

    @ObservedObject private var callService = NXCallService.shared
    private var callActive: Bool { callService.phase.isLive }
    @State private var callHistory = NXChatCallHistory()
    @State private var historyRequest: UUID?
    private var callScope: String { (session.userId ?? "") + "/" + chatKey }
    private var callRefreshKey: String {
        callScope + (scenePhase == .active && !callActive ? "/ready" : "/paused")
    }

    @MainActor private func refreshCalls(older: Bool = false) async {
        let id = chatKey
        guard scenePhase == .active, !callActive, let owner = session.userId,
              !chat.isSaved, !chat.isOfficial, chat.type == "direct", !session.isDraftChat(id) else { return }
        let request = UUID()
        historyRequest = request
        defer { if historyRequest == request { historyRequest = nil } }
        if let page = try? await callHistory.loading(api: session.api, chatID: id, owner: owner, older: older),
           !Task.isCancelled, historyRequest == request, page.scope == callScope {
            callHistory = page
        }
    }

    private func startCall(_ kind: APICallKind) {
        Haptics.tap()
        NXInlineVideoNoteController.pauseActive()
        // Звонок — первое реальное действие: для черновика он создаёт
        // канонический чат, а затем запускает обычный путь звонка.
        Task {
            guard let target = await session.canonicalChatForAction(liveChat) else { return }
            await session.prepareCallGroup(for: target)
            NXCallService.shared.startCall(chat: target, kind: kind)
        }
    }

    private var transcript: some View {
        let lines = NXChatLine.merge(items, calls: callHistory.scope == callScope ? callHistory.entries : [])
        return GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if isLoading && lines.isEmpty {
                            skeleton
                        } else if lines.isEmpty && !isLoading {
                            emptyChat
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
                                    fill: call.outgoing ? NXColor.bubbleOut : NXColor.bubbleIn,
                                    ink: call.outgoing ? NXColor.bubbleOutText : NXColor.text) {
                                        startCall(call.kind)
                                    }
                                    .padding(.horizontal, 12)
                                    .id(call.id)
                            case .message(let message):
                                messageRow(message, before: previous, after: next, proxy: proxy)
                                    .onAppear { reader.entered(message) }
                                    .onDisappear { reader.left(message.id) }
                            }
                        }

                        Color.clear.frame(height: 1).id("bottom")
                            .onAppear { if #unavailable(iOS 18.0) { reader.tail(true) } }
                            .onDisappear { if #unavailable(iOS 18.0) { reader.tail(false) } }
                    }
                    .padding(.vertical, 12)
                    .background(NXTranscriptScrollProbe(host: scrollHost, reader: reader))
                }
                .modifier(NXTranscriptPosition(reader: reader))
                .scrollDismissesKeyboard(.interactively)
                .scrollIndicators(.hidden)
                // Тап по свободной области ленты убирает клавиатуру, но не
                // мешает кнопкам, вложениям и контекстному меню: жест идёт
                // одновременно с ними. Тап по полю ввода снова фокусирует
                // TextField штатным образом.
                .simultaneousGesture(TapGesture().onEnded {
                    if inputFocused { inputFocused = false }; dock=0
                })
                .task(id: isLoading) {
                    guard !isLoading, !reader.started else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    let target = reader.start(items, owner: session.me?.id, unread: chat.unreadCount,
                                              anchor: session.readingMemory[chatKey], focused: focusID != nil)
                    if !(focusID != nil) {
                        if let target { proxy.scrollTo(target, anchor: .top) }
                        else { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                }
                .onChange(of: lines.last?.id) { _, _ in
                    guard reader.appended(items, owner: session.me?.id), highlight == nil && (focusID == nil || focusHandled) else { return }
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                .task(id: reader.started && !reader.away && !isLoading && scenePhase == .active ? (items.last?.id ?? "empty") : nil) {
                    do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
                    guard reader.started, !reader.away, !isLoading, scenePhase == .active else { return }
                    await session.markRead(chat)
                }
                .overlay(alignment: .bottomTrailing) {
                    if reader.away {
                        NXJumpButton(count: reader.count, tint: NXColor.accent, surface: NXColor.card) {
                            focusHandled = true
                            highlight = nil
                            reader.requestBottom()
                            scrollHost.stopMomentum()
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    }
                }
                .task(id: reader.jumpTicket) {
                    await reader.settleBottom(reader.jumpTicket) {
                        scrollHost.stopMomentum()
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                .task(id: isLoading ? items.contains { $0.id == focusID } : nil) {
                    guard let focusID, !focusHandled else { return }
                    let exists = items.contains { $0.id == focusID && !$0.isDeleted }
                    if !exists {
                        if !isLoading {
                            focusHandled = true
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                        return
                    }
                    do { try await Task.sleep(nanoseconds: 80_000_000) } catch { return }
                    guard !focusHandled else { return }
                    reader.cancelJump()
                    proxy.scrollTo(focusID, anchor: .center)
                    highlight = focusID
                    do { try await Task.sleep(nanoseconds: 1_800_000_000) } catch { return }
                    highlight = nil
                    focusHandled = true
                }
            }
            // Ширина ленты реальна (split view, поворот, маленький экран):
            // вложения считают лимиты от неё, а не от константы.
            .environment(\.nxChatWidth, geo.size.width)
        }
        // Пузыри, текст, цитаты и реакции читают цвета отсюда: один источник
        // для всего содержимого ленты, без протаскивания конфига в каждый View.
        .task(id: callRefreshKey) { await refreshCalls() }
        .environment(\.nxBubbleStyle, bubbleStyle)
    }

    private func messageRow(_ message: ChatMessage, before: NXChatLine?, after: NXChatLine?, proxy: ScrollViewProxy) -> some View {
        let previous = before?.messageValue
        let next = after?.messageValue

        let showsDay = before.map { !Calendar.current.isDate($0.date, inSameDayAs: message.createdAt) } ?? true
        let sameSenderBefore = previous.map { $0.senderId == message.senderId } ?? false
        let closeBefore = previous.map { message.createdAt.timeIntervalSince($0.createdAt) < 300 } ?? false
        let sameSenderAfter = next.map { $0.senderId == message.senderId } ?? false
        let closeAfter = next.map { $0.createdAt.timeIntervalSince(message.createdAt) < 300 } ?? false
        let first = showsDay || !sameSenderBefore || !closeBefore
        let last = !sameSenderAfter || !closeAfter

        return VStack(spacing: 0) {
            if showsDay {
                Text(NXDate.dayHeader(message.createdAt))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(NXColor.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay { Capsule().stroke(NXColor.hairline, lineWidth: 1) }
                    .padding(.vertical, 12)
            }

            MessageRow(
                message: message,
                quoted: message.replyTo.flatMap { id in items.first(where: { $0.id == id }) },
                peerName: chat.displayTitle,
                senderName: chat.type == "group" ? members[message.senderId]?.title : nil,
                verifiedSenderIds: verifiedSenderIds,
                isOutgoing: message.senderId == session.userId,
                isFirst: first,
                isLast: last,
                peerReadSeq: liveChat.peerReadSeq ?? 0,
                peerDeliveredSeq: liveChat.peerDeliveredSeq ?? 0,
                onRetry: { Task { await session.retry(message, in: chat) } },
                onCancelUpload: { Task { await session.cancel(message, in: chat) } },
                onReply: { beginReply(message) },
                onOrganizer: { kind in
                    entryRequest = NXEntry(kind:kind,text:message.previewText,chat:chatKey)
                },
                onEdit: { beginEdit(message) },
                onDelete: { deleteTarget = message },
                onReact: { emoji in
                    Task { await session.react(message, emoji: emoji, in: chat) }
                },
                onForward: { forwardTarget = message },
                onJumpTo: { id in
                    withAnimation(NXMotion.smooth) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                },
                onStickerPack: { ref in stickerPackRef = ref }
            )
            .background(highlight == message.id ? NXColor.accent.opacity(0.18) : Color.clear)
            .id(message.id)
            .padding(.top, first ? 7 : 2)
            .onAppear {
                if items.first?.id == message.id {
                    Task { await session.loadOlder(for: chat) }
                }
            }
        }
    }

    private var skeleton: some View {
        VStack(spacing: 10) {
            ForEach(0..<6, id: \.self) { index in
                HStack {
                    if index % 2 == 0 { Spacer() }
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(NXColor.card.opacity(0.7))
                        .frame(width: index % 3 == 0 ? 220 : 160, height: 40)
                    if index % 2 != 0 { Spacer() }
                }
                .padding(.horizontal, 12)
            }
        }
        .padding(.top, 20)
        .redacted(reason: .placeholder)
    }

    private var emptyChat: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle().fill(NXColor.accentSoft).frame(width: 78, height: 78)
                Image(systemName: "lock.shield")
                    .font(.system(size: 27, weight: .light))
                    .foregroundStyle(NXColor.accent)
            }
            Text("Начните разговор")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(NXColor.text)
            Text("Сообщения шифруются на устройстве. Сервер сохраняет только шифротекст.")
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
                .lineSpacing(2)
        }
        .padding(.top, 70)
        .padding(.bottom, 20)
    }

    private func reloadMembers() async {
        let list = await session.chatMembers(chat)
        var map: [String: APIChatMember] = [:]
        for member in list { map[member.userId] = member }
        members = map
    }

    /// Кто из участников подтверждён. Набор, а не словарь: в пузыре нужен
    /// только ответ «есть ли галочка», а имя приходит отдельным полем.
    /// Собеседник один на один в ростер не попадает, поэтому его добавляем
    /// руками — иначе в цитате своего же диалога галочка бы пропадала.
    /// Откуда сообщение уходит в другой чат: имя и галочка источника.
    /// В группе источник — автор, в диалоге — собеседник; свои сообщения
    /// подписываются «Вы» и галочки не получают.
    private func forwardSource(for message: ChatMessage) -> (title: String, verified: Bool) {
        if message.senderId == session.userId { return ("Вы", false) }
        if chat.type == "group", let member = members[message.senderId] {
            return (member.title, member.isVerified)
        }
        return (chat.displayTitle, chat.peer?.verified ?? false)
    }

    private var verifiedSenderIds: Set<String> {
        var ids = Set(members.filter { $0.value.isVerified }.map(\.key))
        if let peer = liveChat.peer, peer.verified ?? false { ids.insert(peer.id) }
        return ids
    }

    // MARK: Композер

    private var composer: some View {
        VStack(spacing: 0) {
            if editingMessage == nil {
                NXDelayBar(store:session.daily,chat:chatKey) { restored in
                    draft = draft.isEmpty ? restored : restored + "\n" + draft
                }
            }
            if let editingMessage {
                contextBar(icon: "pencil",
                           title: "Редактирование",
                           text: editingMessage.text) {
                    self.editingMessage = nil
                    draft = session.drafts.text(for: chat.id)
                }
            } else if let replyTarget {
                contextBar(icon: "arrowshape.turn.up.left",
                           title: replyAuthor(replyTarget),
                           text: replyTarget.previewText) {
                    self.replyTarget = nil
                }
            }

            // Верхняя панель записи показывается поверх обычного composer,
            // а не заменяет его веткой if/else: кнопка микрофона остаётся
            // смонтированной, поэтому удержание, свайп и lock не теряют жест
            // в момент появления записи. Визуально input заменён баром.
            ZStack(alignment: .bottom) {
                normalComposer
                    .opacity(voice.isRecording ? 0 : 1)
                if voice.isRecording {
                    VoiceRecordingBar(recorder: voice,
                                      locked: voiceLocked,
                                      cancelArmed: voiceCancelArmed,
                                      onCancel: cancelVoice,
                                      onSend: sendVoice)
                        .background(NXColor.bg)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(NXMotion.enabled(NXMotion.smooth), value: voice.isRecording)
        }
    }

    private func contextBar(icon: String, title: String, text: String,
                            onClose: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NXColor.accent)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                    .lineLimit(1)
                Text(text.isEmpty ? "Вложение" : text)
                    .font(.system(size: 12))
                    .foregroundStyle(NXColor.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(NXColor.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(NXColor.field, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Отменить")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(NXColor.hairline).frame(height: 0.6)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func replyAuthor(_ message: ChatMessage) -> String {
        message.senderId == session.userId ? "Вы" : chat.displayTitle
    }

    private var normalComposer: some View {
        HStack(alignment: .bottom, spacing: 7) {
            HStack(spacing: 0) {
                Button {
                    inputFocused = false
                    withAnimation(NXMotion.enabled(NXMotion.quick)) {
                        dock = 0
                        showAttachments.toggle()
                    }
                } label: {
                    Image(systemName: dock==0 ? "plus" : "paperclip")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(NXColor.accent)
                        .frame(width: 36, height: 36)
                        .rotationEffect(.degrees(showAttachments ? 45 : 0))
                }
                .buttonStyle(.plain)
                .padding(4)
                .contentShape(Rectangle())
                .accessibilityLabel("Прикрепить")

                if dock==0 && draft.isEmpty && editingMessage == nil {
                    Button {
                        inputFocused = false
                        withAnimation(NXMotion.enabled(NXMotion.quick)) {
                            dock = 0
                            showAttachments = false
                            showStickers = false
                        }
                        NXInlineVideoNoteController.pauseActive()
                        showVideoNote = true
                    } label: {
                        Image(systemName: "video")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(NXColor.accent)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Видеосообщение")
                }
            }
            .background(NXColor.card.opacity(0.94), in: Capsule())
            .overlay { Capsule().stroke(NXColor.hairline, lineWidth: 1) }

            HStack(alignment: .bottom, spacing: 1) {
                TextField("Сообщение", text: $draft, axis: .vertical)
                    .font(NXFont.message)
                    .lineLimit(1...5)
                    .focused($inputFocused)
                    .padding(.leading, 12)
                    .padding(.vertical, 9)

                Button(action:toggleStickers) {
                    Image(systemName:dock != 0 ? "keyboard" : "face.smiling")
                        .font(.system(size:20,weight:.medium))
                        .foregroundStyle(dock != 0 ? NXColor.accent : NXColor.textSecondary)
                        .frame(width:40,height:44)
                }.buttonStyle(.plain).accessibilityLabel(Text(dock != 0 ? "Клавиатура" : "Стикеры"))

                if canSend {
                    if editingMessage == nil && !session.isDraftChat(chatKey) {
                        Button(action: planMessage) { Image(systemName:"clock").frame(width:34,height:44) }
                            .accessibilityLabel("Отправить позже")
                    }
                    Button(action: send) {
                        Image(systemName: editingMessage == nil ? "arrow.up" : "checkmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(NXColor.accentText)
                            .frame(width: 34, height: 34)
                            .background { Circle().fill(NXColor.accentSolid) }
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .transition(.scale.combined(with: .opacity))
                    .accessibilityLabel(editingMessage == nil ? "Отправить" : "Сохранить правку")
                } else if dock==0 {
                    micButton
                }
            }
            .background(NXColor.card.opacity(0.94), in: RoundedRectangle(cornerRadius: 21, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 21, style: .continuous)
                    .stroke(NXColor.hairline, lineWidth: 1)
            }
            .animation(NXMotion.enabled(NXMotion.quick), value: canSend)
            if dock != 0 { dockChevron }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(NXColor.hairline).frame(height: 0.6)
        }
    }

    private var micButton: some View {
        Image(systemName: "mic.fill")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(NXColor.text)
            .frame(width: 34, height: 34)
            .contentShape(Circle())
            .padding(.trailing, 4)
            .padding(.bottom, 4)
            .onLongPressGesture(minimumDuration: 0.12, maximumDistance: .infinity, pressing: { pressing in
                if pressing {
                    beginVoice()
                } else {
                    finishVoiceGesture()
                }
            }, perform: {})
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if value.translation.height < -52 { voiceLocked = true }
                        voiceCancelArmed = value.translation.width < -90
                    }
            )
            .accessibilityLabel("Голосовое сообщение")
            .accessibilityHint("Удерживайте для записи, вверх — зафиксировать, влево — отмена")
    }

    private func beginVoice() {
        guard !voice.isRecording, !voiceStarting else { return }
        NXInlineVideoNoteController.pauseActive()
        voiceStarting = true
        voiceReleasePending = false
        voiceLocked = false
        voiceCancelArmed = false
        Task {
            let started = await voice.start()
            voiceStarting = false
            if !started {
                voiceLocked = false
                voiceCancelArmed = false
                voiceReleasePending = false
                return
            }
            if voiceReleasePending {
                voiceReleasePending = false
                if voiceCancelArmed {
                    cancelVoice()
                } else if !voiceLocked, voice.elapsed >= 0.5 {
                    sendVoice()
                }
                // A short press becomes hands-free recording: the bar stays
                // with a send button instead of failing with "too short".
            }
        }
    }

    private func finishVoiceGesture() {
        guard voice.isRecording else { return }
        if voiceStarting {
            voiceReleasePending = true
            return
        }
        if voiceCancelArmed {
            cancelVoice()
        } else if !voiceLocked {
            if voice.elapsed >= 0.5 {
                sendVoice()
            }
            // Otherwise keep recording hands-free.
        }
    }

    private func cancelVoice() {
        voice.cancel()
        voiceLocked = false
        voiceCancelArmed = false
        voiceReleasePending = false
    }

    private func sendVoice() {
        guard let draft = voice.stop() else {
            voiceLocked = false
            voiceCancelArmed = false
            return
        }
        voiceLocked = false
        voiceCancelArmed = false
        sendDrafts([draft])
    }

    private func sendDrafts(_ drafts: [NXMediaDraft]) {
        guard !drafts.isEmpty else { return }
        let caption = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        session.drafts.clear(chat.id)
        Task { await session.sendMedia(drafts, caption: caption, to: chat) }
    }

    private func importDocuments(_ urls: [URL]) async {
        defer { preparingAttachments = false }
        let result = await Task.detached(priority: .userInitiated) {
            MediaImport.documents(urls)
        }.value
        switch result {
        case .success(let batch): review = batch
        case .failure(let problem): session.error = problem.localizedDescription
        }
    }

    private func importPhotos(_ items: [PhotosPickerItem]) async {
        defer { preparingAttachments = false; photoItems = [] }
        var drafts: [NXMediaDraft] = []
        for (index, item) in items.enumerated() {
            if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                if let movie = try? await item.loadTransferable(type: PickedMovie.self),
                   let draft = await MediaImport.video(from: movie.url,
                                                       name: movie.url.lastPathComponent,
                                                       copy: false) {
                    drafts.append(draft)
                }
            } else if let data = try? await item.loadTransferable(type: Data.self) {
                let name = "Фото \(MediaImport.stamp()) \(index + 1).jpg"
                if let item = await Task.detached(priority: .userInitiated, operation: {
                    MediaImport.image(from: data, name: name)
                }).value { drafts.append(item) }
            }
        }
        let batch = NXAttachmentBatch(drafts)
        guard drafts.count == items.count else {
            session.error = "Не удалось открыть все вложения. Проверьте доступ к выбранным фото или видео."
            return
        }
        review = batch
    }

    private func send() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        if let editingMessage {
            self.editingMessage = nil
            draft = session.drafts.text(for: chat.id)
            Task { _ = await session.edit(editingMessage, text: text, in: chat) }
            return
        }

        if delayed() { return }
        let reply = replyTarget?.id
        replyTarget = nil
        draft = ""
        session.drafts.clear(chat.id)
        Task { await session.send(text, to: chat, replyTo: reply) }
    }

    private func beginEdit(_ message: ChatMessage) {
        guard message.media == nil, message.status == .sent else { return }
        editingMessage = message
        replyTarget = nil
        draft = message.text
        inputFocused = true
    }

    private func beginReply(_ message: ChatMessage) {
        if editingMessage != nil { draft = session.drafts.text(for: chat.id) }
        editingMessage = nil
        replyTarget = message
        inputFocused = true
    }
}

struct MessageRow: View {
    @State private var translating = false
    @State private var transcribing = false
    @EnvironmentObject private var session: AppSession
    /// Цвета пузырей чата; по умолчанию — цвета темы.
    @Environment(\.nxBubbleStyle) private var bubbleStyle
    @Environment(\.nxChatWidth) private var chatWidth

    let message: ChatMessage
    /// Сообщение, на которое это отвечает. nil — цель не загружена или ответа нет.
    let quoted: ChatMessage?
    /// Имя собеседника в этом чате: по нему подписывается цитата.
    let peerName: String
    /// Автор входящего сообщения в группе. nil — диалог один на один.
    var senderName: String? = nil
    /// Подтверждённые сервером авторы. Пусто — ни у кого в чате нет галочки.
    var verifiedSenderIds: Set<String> = []
    let isOutgoing: Bool
    let isFirst: Bool
    let isLast: Bool
    /// Наибольший chat_seq, который собеседник (в группе — все участники)
    /// действительно прочитал / получил. 0 — подтверждения не было.
    let peerReadSeq: Int64
    let peerDeliveredSeq: Int64
    let onRetry: () -> Void
    let onCancelUpload: () -> Void
    let onReply: () -> Void
    let onOrganizer: (NXEntry.Kind) -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onReact: (String) -> Void
    let onForward: () -> Void
    let onJumpTo: (String) -> Void
    /// Тап по стикеру с метаданными набора открывает окно набора. nil —
    /// сообщение без метаданных (старое), тап ничего не делает.
    var onStickerPack: ((NXStickerPackRef) -> Void)? = nil

    @State private var showReportDialog = false
    @State private var outcome: ReportOutcome?
    @State private var viewer: MediaViewerItem?
    /// Для сообщения только с вложением ширина пузыря фиксируется по
    /// содержимому. Иначе `Spacer` в строке меты (и цитата) растягивают
    /// VStack до 320 pt: фото стоит слева, а справа остаётся пустое поле.
    private var mediaOnlyBubbleWidth: CGFloat? {
        guard let media = message.media,
              message.text.isEmpty,
              message.system == nil,
              !message.isSticker else { return nil }
        return NXChatBubbleLayout.mediaOnlyBubbleWidth(for: media, transcriptWidth: chatWidth)
    }

    private enum ReportOutcome: Identifiable {
        case sent
        case failed(String)

        var id: String {
            switch self {
            case .sent: return "sent"
            case .failed: return "failed"
            }
        }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            if isOutgoing { Spacer(minLength: 52) }

            VStack(alignment: .leading, spacing: 4) {
                if let senderName, !isOutgoing, !message.isSticker {
                    HStack(spacing: 3) {
                        Text(senderName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(NXColor.accent)
                            .lineLimit(1)
                        if verifiedSenderIds.contains(message.senderId) {
                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 11.5))
                        }
                    }
                }

                if let from = message.forwardedFrom, !from.isEmpty {
                    HStack(spacing: 3) {
                        Label("Переслано · \(from)", systemImage: "arrowshape.turn.up.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isOutgoing ? bubbleStyle.outgoingMeta
                                                        : bubbleStyle.incomingAccent)
                            .lineLimit(1)
                        if message.forwardedVerified == true {
                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 10.5),
                                            onAccent: isOutgoing)
                        }
                    }
                }

                if message.replyTo != nil {
                    quotedView
                }

                if let media = message.media {
                    MediaContent(message: message,
                                 media: media,
                                 isOutgoing: isOutgoing,
                                 onOpen: { viewer = $0 },
                                 onCancelUpload: onCancelUpload)
                        .overlay(alignment: .bottomTrailing) {
                            // У стикера нет строки с временем под картинкой:
                            // она висит в углу полупрозрачной плашкой.
                            if message.isSticker {
                                HStack(spacing: 3) {
                                    Text(NXDate.timeString(message.createdAt))
                                    if isOutgoing { statusIcon }
                                }
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(.black.opacity(0.35), in: Capsule())
                                .padding(6)
                            }
                        }
                        // Тап по стикеру из набора открывает окно набора;
                        // для стикеров без метаданных и остальных вложений
                        // модификатор не добавляет никаких жестов.
                        .nxStickerPackTap(message.isSticker ? message.stickerPack : nil) { ref in
                            onStickerPack?(ref)
                        }
                }

                if !message.text.isEmpty {
                    HStack(alignment: .bottom, spacing: 7) {
                        NXMessageText(text: message.text, isOutgoing: isOutgoing)

                        meta
                    }
                } else if message.media != nil && !message.isSticker {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        meta
                    }
                }

                if !message.chips.isEmpty {
                    reactionRow
                }

                if message.status == .failed {
                    Button(action: onRetry) {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.clockwise")
                            Text("Повторить")
                        }
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(NXColor.danger)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 1)
                }
            }
            .padding(message.isSticker
                     ? EdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 2)
                     : EdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10))
            .frame(width: mediaOnlyBubbleWidth, alignment: .leading)
            .background {
                // Стикер — не сообщение в рамке: пузырь вокруг него превращает
                // картинку в фото с подписью.
                if !message.isSticker && message.media?.kind != .videoNote {
                    BubbleBackground(isOutgoing: isOutgoing,
                                     isFirstInGroup: isFirst,
                                     isLastInGroup: isLast,
                                     outgoingHex: bubbleStyle.outgoingHex,
                                     incomingHex: bubbleStyle.incomingHex,
                                     outgoingHexEnd: bubbleStyle.outgoingHexEnd)
                }
            }
            // maxWidth задаётся ПОСЛЕ фона: иначе frame растягивал прозрачную
            // область до 320 pt и фон красил её целиком — короткое «F»
            // превращалось в пузырь на пол-экрана.
            .frame(maxWidth: NXMetric.bubbleMaxWidth,
                   alignment: isOutgoing ? .trailing : .leading)
            .contextMenu {
                Button {
                    onReact("❤️")
                    Haptics.tap()
                } label: {
                    Label("❤️ Нравится", systemImage: "heart")
                }

                Menu {
                    ForEach(["👍", "😂", "🔥", "😮", "😢", "👏", "🙏", "💯"], id: \.self) { emoji in
                        Button(emoji) { onReact(emoji) }
                    }
                } label: {
                    Label("Другая реакция", systemImage: "face.smiling")
                }

                if #available(iOS 18.0, *), !message.text.isEmpty, !message.isDeleted {
                    Button { translating = true } label: { Label("Перевести",systemImage:"globe") }
                }
                if let media = message.media, media.kind == .voice || media.kind == .videoNote {
                    Button { transcribing = true } label: { Label("Расшифровать",systemImage:"waveform") }
                }
                Button { onOrganizer(.reminder) } label: { Label("Напомнить",systemImage:"bell") }
                Button { onOrganizer(.note) } label: { Label("В заметки",systemImage:"bookmark") }
                Divider()

                Button {
                    onReply()
                } label: {
                    Label("Ответить", systemImage: "arrowshape.turn.up.left")
                }

                if !message.text.isEmpty {
                    Button {
                        UIPasteboard.general.string = message.text
                        Haptics.tap()
                    } label: {
                        Label("Копировать", systemImage: "doc.on.doc")
                    }
                }

                if isOutgoing, message.status == .sent, message.media == nil {
                    Button {
                        onEdit()
                    } label: {
                        Label("Изменить", systemImage: "pencil")
                    }
                }

                Button {
                    onForward()
                } label: {
                    Label("Переслать", systemImage: "arrowshape.turn.up.right")
                }

                if message.status == .sending, message.media != nil {
                    Button(role: .destructive) {
                        onCancelUpload()
                    } label: {
                        Label("Отменить загрузку", systemImage: "xmark.circle")
                    }
                }
                if message.status == .failed {
                    Button {
                        onRetry()
                    } label: {
                        Label("Отправить ещё раз", systemImage: "arrow.clockwise")
                    }
                }
                if isOutgoing, message.status != .sending {
                    Button(role: .destructive) {
                        onDelete()
                    } label: {
                        Label("Удалить", systemImage: "trash")
                    }
                }
                if !isOutgoing, message.seq > 0 {
                    Button(role: .destructive) {
                        showReportDialog = true
                    } label: {
                        Label("Пожаловаться", systemImage: "exclamationmark.bubble")
                    }
                }
            }

            if !isOutgoing { Spacer(minLength: 52) }
        }
        .padding(.horizontal, 10)
        .sheet(isPresented:$translating) {
            if #available(iOS 18.0, *) { NXLocalTranslation(source:message.text) }
        }
        .sheet(isPresented:$transcribing) {
            if let media = message.media { NXTranscript(media:media) }
        }
        .confirmationDialog("Пожаловаться на сообщение",
                            isPresented: $showReportDialog,
                            titleVisibility: .visible) {
            Button("Спам") { report("spam") }
            Button("Оскорбления") { report("abuse") }
            Button("Выдаёт себя за другого") { report("impersonation") }
            Button("Мошенничество") { report("scam") }
            Button("Другое") { report("other") }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Модератор увидит автора и время. Текст сообщения сервер прочитать не может.")
        }
        .alert(item: $outcome) { outcome in
            switch outcome {
            case .sent:
                return Alert(title: Text("Жалоба отправлена"),
                             message: Text("Мы посмотрим на этот аккаунт. Повторно жаловаться на то же сообщение не нужно."),
                             dismissButton: .default(Text("Хорошо")))
            case .failed(let reason):
                return Alert(title: Text("Не удалось отправить"),
                             message: Text(reason),
                             dismissButton: .default(Text("Закрыть")))
            }
        }
        .fullScreenCover(item: $viewer) { item in
            MediaViewer(item: item)
        }
    }

    // MARK: Цитата и реакции

    private var quotedAuthor: String {
        guard let quoted else { return "Сообщение" }
        return quoted.senderId == session.userId ? "Вы" : peerName
    }

    /// У «Вы» галочки нет даже в подтверждённом аккаунте: это подпись
    /// отправителя, а не витрина профиля.
    private var quotedAuthorVerified: Bool {
        guard let quoted, quoted.senderId != session.userId else { return false }
        return verifiedSenderIds.contains(quoted.senderId)
    }

    private var quotedText: String {
        guard let quoted else { return "Недоступно" }
        return quoted.isDeleted ? "Удалено" : quoted.previewText
    }

    private var quotedView: some View {
        Button {
            if let id = message.replyTo { onJumpTo(id) }
        } label: {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isOutgoing ? bubbleStyle.outgoingMeta : bubbleStyle.incomingAccent)
                    .frame(width: 2.5)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 3) {
                        Text(quotedAuthor)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isOutgoing ? bubbleStyle.outgoingMeta
                                                        : bubbleStyle.incomingAccent)
                            .lineLimit(1)
                        if quotedAuthorVerified {
                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 10.5),
                                            onAccent: isOutgoing)
                        }
                    }
                    Text(quotedText)
                        .font(.system(size: 11))
                        .foregroundStyle(isOutgoing ? bubbleStyle.outgoingMeta
                                                    : bubbleStyle.incomingMeta)
                        .lineLimit(2)
                }

                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(
                quotedBackground,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    /// Подложка цитаты: на своём цвете пузыря она выводится из читаемого
    /// текста, а не из светлой темы — иначе пропала бы на тёмной заливке.
    private var quotedBackground: Color {
        if isOutgoing {
            return Color.white.opacity(0.10)
        }
        guard bubbleStyle.incomingHex != nil else { return NXColor.field.opacity(0.8) }
        return bubbleStyle.incomingText.opacity(0.08)
    }

    private var reactionRow: some View {
        HStack(spacing: 4) {
            ForEach(message.chips, id: \.emoji) { chip in
                Button {
                    onReact(chip.emoji)
                    Haptics.tap()
                } label: {
                    HStack(spacing: 3) {
                        Text(chip.emoji)
                            .font(.system(size: 12))
                        if chip.count > 1 {
                            Text("\(chip.count)")
                                .font(.system(size: 9.5, weight: .bold))
                                .monospacedDigit()
                        }
                    }
                    .foregroundStyle(reactionForeground(chip))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(reactionBackground(chip), in: Capsule())
                    .overlay {
                        Capsule().stroke(reactionBorder(chip), lineWidth: 1)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 1)
    }

    /// Реакции живут внутри пузыря, поэтому при своём цвете они выводятся из
    /// цвета его текста. На цветах темы выглядят ровно как раньше.
    private func reactionForeground(_ chip: APIReaction) -> Color {
        guard bubbleStyle.hasOverrides else {
            return chip.me ? NXColor.accent : NXColor.textSecondary
        }
        if isOutgoing {
            return chip.me ? bubbleStyle.outgoingText : bubbleStyle.outgoingMeta
        }
        return chip.me ? bubbleStyle.incomingAccent : bubbleStyle.incomingMeta
    }

    private func reactionBackground(_ chip: APIReaction) -> Color {
        guard bubbleStyle.hasOverrides else {
            return chip.me ? NXColor.accentSoft : NXColor.field
        }
        let base = isOutgoing ? bubbleStyle.outgoingText : bubbleStyle.incomingText
        return base.opacity(chip.me ? 0.16 : 0.09)
    }

    private func reactionBorder(_ chip: APIReaction) -> Color {
        guard bubbleStyle.hasOverrides else {
            return chip.me ? NXColor.accent.opacity(0.35) : NXColor.hairline
        }
        return reactionForeground(chip).opacity(0.35)
    }

    private var meta: some View {
        HStack(spacing: 3) {
            if message.editedAt != nil {
                Text("изменено")
                    .font(.system(size: 9.5))
                    .italic()
            }
            Text(NXDate.timeString(message.createdAt))
            statusIcon
        }
        .font(.system(size: 10.5, weight: .regular))
        .foregroundStyle(isOutgoing ? bubbleStyle.outgoingMeta : bubbleStyle.incomingTertiary)
        .padding(.bottom, 1)
    }

    /// Сервер сам определяет автора и чат по message_id, поэтому клиенту
    /// достаточно идентификатора: подставить чужое сообщение нельзя.
    private func report(_ category: String) {
        Task {
            if await session.report(messageId: message.id, category: category) {
                outcome = .sent
            } else {
                outcome = .failed(session.error ?? "Попробуйте позже")
            }
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        if isOutgoing {
            switch message.status {
            case .sending:
                Image(systemName: "clock")
                    .font(.system(size: 9, weight: .semibold))
            case .sent:
                switch NXReceiptPolicy.tick(seq: message.seq,
                                            status: message.status,
                                            peerDeliveredSeq: peerDeliveredSeq,
                                            peerReadSeq: peerReadSeq) {
                case .read:
                    // Цвет «прочитано» при своём цвете пузыря берётся из
                    // читаемого текста, а не из акцента темы.
                    doubleCheck(color: bubbleStyle.outgoingStatus)
                case .delivered:
                    doubleCheck(color: bubbleStyle.outgoingMeta)
                case .sent, .none:
                    // Одна галочка: сервер принял. Вторая появится только по
                    // подтверждению устройства собеседника.
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                }
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 10, weight: .bold))
            }
        }
    }

    /// Две галочки рисуются вручную: в SF Symbols нет отдельного глифа, а
    /// подменять его кружком значит менять привычный язык мессенджера.
    private func doubleCheck(color: Color) -> some View {
        ZStack {
            Image(systemName: "checkmark")
                .offset(x: -2.1)
            Image(systemName: "checkmark")
                .offset(x: 2.1)
        }
        .font(.system(size: 9, weight: .bold))
        .foregroundStyle(color)
    }
}

// MARK: - Оформление переписки

struct ChatBackgroundSheet: View {
    let chatID: String

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = ChatBackgroundStore.shared

    @State private var config = NXChatBackgroundConfig.default
    @State private var photoItem: PhotosPickerItem?
    @State private var loaded = false
    @State private var isSaving = false
    @State private var library: [String] = []

    private var photo: UIImage? { store.image(for: config) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    NXChatBackgroundPreview(config: config, photo: photo, height: 180)

                    VStack(alignment: .leading, spacing: 10) {
                        NXSectionHeader(title: "Фоны")

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 10)], spacing: 10) {
                            ForEach(NXChatBackgroundPreset.all) { preset in
                                presetTile(preset)
                            }
                        }
                    }

                    if !library.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            NXSectionHeader(title: "Мои фоны")

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 10) {
                                    ForEach(library, id: \.self) { name in
                                        libraryTile(name)
                                    }
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        NXSectionHeader(title: "Своя фотография")

                        PhotosPicker(selection: $photoItem, matching: .images) {
                            HStack(spacing: 9) {
                                Image(systemName: "photo.on.rectangle.angled")
                                Text(config.usesPhoto ? "Заменить фото" : "Выбрать из Photos")
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(NXColor.textTertiary)
                            }
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(NXColor.text)
                            .padding(14)
                            .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(NXColor.separator, lineWidth: 1)
                            }
                        }
                        .buttonStyle(.plain)

                        if config.usesPhoto {
                            slider(title: "Масштаб", value: $config.scale, range: 1...2.2)
                            slider(title: "Затемнение", value: $config.dim, range: 0...0.65)

                            Button {
                                if let file = config.customFile { store.deletePhoto(named: file) }
                                config.customFile = nil
                                config.scale = 1
                                config.dim = 0
                                config.offsetX = 0
                                config.offsetY = 0
                            } label: {
                                Text("Убрать фотографию")
                                    .font(NXFont.caption)
                                    .foregroundStyle(NXColor.danger)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        NXSectionHeader(title: "Цвета сообщений")

                        Text("Только для этого чата. Предпросмотр выше обновляется сразу, а сохраняется всё по кнопке «Применить». Пока цвет не выбран, пузыри окрашены темой.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(NXColor.textTertiary)
                            .lineSpacing(2)

                        bubbleColorRow(title: "Исходящие",
                                       incoming: false,
                                       selection: $config.outgoingHex,
                                       presets: NXBubbleColors.outgoing)

                        if config.outgoingHex != nil {
                            outgoingGradientRow
                            contrastNote(config.bubbleStyle.outgoingContrast)
                        }

                        bubbleColorRow(title: "Входящие",
                                       incoming: true,
                                       selection: $config.incomingHex,
                                       presets: NXBubbleColors.incoming)

                        if config.incomingHex != nil {
                            contrastNote(config.bubbleStyle.incomingContrast)
                        }

                        if config.hasBubbleOverrides {
                            Button {
                                config.outgoingHex = nil
                                config.outgoingHexEnd = nil
                                config.incomingHex = nil
                                Haptics.tap()
                            } label: {
                                Label("Вернуть цвета темы", systemImage: "arrow.counterclockwise")
                                    .font(NXFont.caption)
                                    .foregroundStyle(NXColor.accent)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Text("Фотография и цвета остаются на этом устройстве и не отправляются собеседнику.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(NXColor.textTertiary)
                        .lineSpacing(2)
                }
                .padding(NXMetric.screenPadding)
                .padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
            .background(NXColor.bg.ignoresSafeArea())
            .navigationTitle("Оформление")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Применить") {
                        store.set(config, for: chatID)
                        Haptics.success()
                        dismiss()
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                }
            }
            .onAppear {
                guard !loaded else { return }
                config = store.config(for: chatID)
                library = store.listPhotos()
                loaded = true
            }
            .onChange(of: store.revision) { _, _ in
                library = store.listPhotos()
            }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task { await loadPhoto(item) }
            }
        }
    }

    private func libraryTile(_ name: String) -> some View {
        let selected = config.customFile == name
        return ZStack(alignment: .topTrailing) {
            Button {
                config.customFile = name
                config.scale = 1
                config.dim = 0.15
                Haptics.tap()
            } label: {
                Group {
                    if let image = store.image(named: name) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        NXColor.field
                    }
                }
                .frame(width: 92, height: 62)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(selected ? NXColor.accent : NXColor.separator,
                                lineWidth: selected ? 2 : 1)
                }
            }
            .buttonStyle(.plain)

            Button {
                store.deletePhoto(named: name)
                if config.customFile == name {
                    config.customFile = nil
                }
                Haptics.tap()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(.black.opacity(0.55), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(5)
            .accessibilityLabel("Удалить фон")
        }
    }

    private func presetTile(_ preset: NXChatBackgroundPreset) -> some View {
        let selected = config.presetID == preset.id && !config.usesPhoto
        return Button {
            config.presetID = preset.id
            config.customFile = nil
            Haptics.tap()
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    LinearGradient(colors: preset.light.map { Color(hex: $0) },
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    NXPatternView(pattern: preset.pattern,
                                  tint: Color(hex: 0x4F46E5).opacity(0.16),
                                  size: CGSize(width: 92, height: 92))
                }
                .frame(height: 62)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(selected ? NXColor.accent : NXColor.separator,
                                lineWidth: selected ? 2 : 1)
                }

                Text(preset.title)
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? NXColor.accent : NXColor.textSecondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func slider(title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
                Spacer()
                Text(String(format: "%.0f%%", (value.wrappedValue - range.lowerBound) /
                            (range.upperBound - range.lowerBound) * 100))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(NXColor.textTertiary)
            }
            Slider(value: value, in: range)
                .tint(NXColor.accent)
        }
    }

    // MARK: - Цвета пузырей

    private var outgoingGradientEnabled: Binding<Bool> {
        Binding(
            get: { config.outgoingHexEnd != nil },
            set: { enabled in
                if enabled {
                    let base = config.outgoingHex ?? NXBubbleColors.outgoing[0].hex
                    // Второй цвет не должен совпасть с первым: иначе
                    // переключатель «градиент» ничего бы не менял.
                    config.outgoingHexEnd = NXColorMath.mix(base, 0xFFFFFF, 0.4)
                } else {
                    config.outgoingHexEnd = nil
                }
                Haptics.tap()
            }
        )
    }

    /// Произвольный цвет из системного ColorPicker. Значение хранится как
    /// UInt32: по нему считается контраст текста, а не угадывается на глаз.
    private func colorBinding(_ selection: Binding<UInt32?>,
                              fallback: UInt32) -> Binding<Color> {
        Binding(
            get: { Color(hex: selection.wrappedValue ?? fallback) },
            set: { value in
                guard let hex = value.nxHex else { return }
                selection.wrappedValue = hex
            }
        )
    }

    private var outgoingGradientRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: outgoingGradientEnabled) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Градиент исходящих")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(NXColor.text)
                    Text("Переход выбранного цвета во второй")
                        .font(.system(size: 11))
                        .foregroundStyle(NXColor.textTertiary)
                }
            }
            .tint(NXColor.accent)
            .padding(.horizontal, 12)
            .frame(height: 54)
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(NXColor.separator, lineWidth: 1)
            }

            if let end = config.outgoingHexEnd {
                HStack(spacing: 10) {
                    LinearGradient(colors: [Color(hex: config.outgoingHex ?? end),
                                            Color(hex: end)],
                                   startPoint: .leading,
                                   endPoint: .trailing)
                        .frame(width: 54, height: 26)
                        .clipShape(Capsule())
                        .overlay { Capsule().stroke(NXColor.separator, lineWidth: 1) }

                    Text("Второй цвет")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(NXColor.textSecondary)

                    Spacer(minLength: 8)

                    ColorPicker("",
                                selection: colorBinding(
                                    Binding(get: { config.outgoingHexEnd },
                                            set: { config.outgoingHexEnd = $0 }),
                                    fallback: end),
                                supportsOpacity: false)
                        .labelsHidden()
                        .accessibilityLabel("Второй цвет градиента исходящих")
                }
                .padding(.horizontal, 12)
                .frame(height: 48)
                .background(NXColor.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(NXColor.separator, lineWidth: 1)
                }
            }
        }
    }

    /// Честная подпись о контрасте: текст в пузыре не «придумывается», а
    /// выбирается по этой цифре. 4.5:1 — порог WCAG AA для обычного текста.
    @ViewBuilder
    private func contrastNote(_ ratio: Double?) -> some View {
        if let ratio {
            let enough = ratio >= 4.5
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: enough ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.system(size: 12, weight: .semibold))
                Text(enough
                     ? String(format: "Контраст текста %.1f:1 — читается на выбранном цвете", ratio)
                     : String(format: "Контраст текста %.1f:1 ниже нормы 4.5:1 — выберите цвет светлее или темнее", ratio))
                    .font(.system(size: 11))
                    .lineSpacing(1.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(enough ? NXColor.textTertiary : NXColor.warning)
            .padding(.horizontal, 4)
        }
    }

    private func bubbleColorRow(title: String,
                                incoming: Bool,
                                selection: Binding<UInt32?>,
                                presets: [NXBubbleColorPreset]) -> some View {
        let customized = selection.wrappedValue != nil
        let gradient = !incoming && config.bubbleStyle.hasOutgoingGradient

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(NXFont.captionMedium)
                    .foregroundStyle(NXColor.textSecondary)
                Spacer()
                Text(customized ? (gradient ? "Свой градиент" : "Свой цвет") : "Тема")
                    .font(.system(size: 10.5))
                    .foregroundStyle(customized ? NXColor.accent : NXColor.textTertiary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    colorSwatch(title: "Тема",
                                hex: nil,
                                incoming: incoming,
                                selected: selection.wrappedValue == nil) {
                        selection.wrappedValue = nil
                        if !incoming { config.outgoingHexEnd = nil }
                        Haptics.tap()
                    }
                    ForEach(presets) { preset in
                        colorSwatch(title: preset.title,
                                    hex: preset.hex,
                                    incoming: incoming,
                                    selected: selection.wrappedValue == preset.hex) {
                            selection.wrappedValue = preset.hex
                            Haptics.tap()
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            // Любой цвет, а не только пресеты. Это тот же системный
            // ColorPicker, что и в конструкторе темы.
            HStack(spacing: 10) {
                ColorPicker(selection: colorBinding(selection,
                                                   fallback: incoming
                                                   ? NXBubbleColors.incoming[0].hex
                                                   : NXBubbleColors.outgoing[0].hex),
                            supportsOpacity: false) {
                    Text("Свой цвет")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(NXColor.textSecondary)
                }
                .accessibilityLabel("\(title): произвольный цвет")

                Spacer(minLength: 8)

                if customized {
                    Button {
                        selection.wrappedValue = nil
                        if !incoming { config.outgoingHexEnd = nil }
                        Haptics.tap()
                    } label: {
                        Text("Сбросить")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(NXColor.accent)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(title): вернуть цвет темы")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 46)
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(NXColor.separator, lineWidth: 1)
            }
        }
    }

    private func colorSwatch(title: String,
                             hex: UInt32?,
                             incoming: Bool,
                             selected: Bool,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(swatchFill(hex: hex, incoming: incoming))
                        .frame(width: 46, height: 46)
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(selected ? NXColor.accent : NXColor.separator,
                                lineWidth: selected ? 2.5 : 1)
                        .frame(width: 46, height: 46)
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(swatchCheckColor(hex: hex))
                    }
                }
                Text(title)
                    .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? NXColor.accent : NXColor.textSecondary)
                    .lineLimit(1)
                    .frame(maxWidth: 56)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(incoming ? "Входящие" : "Исходящие"): \(title)")
    }

    private func swatchFill(hex: UInt32?, incoming: Bool) -> AnyShapeStyle {
        if let hex { return AnyShapeStyle(Color(hex: hex)) }
        // «Тема» показывает ровно ту заливку, которая получится в пузырях.
        let themed = NXBubbleStyle.theme
        return incoming ? themed.incomingFill : themed.outgoingFill
    }

    private func swatchCheckColor(hex: UInt32?) -> Color {
        // Галочка на выбранном цвете читается по той же математике, что и
        // текст в пузыре; на «Теме» — вторичный цвет темы.
        guard let hex else { return NXColor.textSecondary }
        return Color(hex: NXColorMath.readableTextStrict(on: hex))
    }

    @MainActor
    private func loadPhoto(_ item: PhotosPickerItem) async {
        isSaving = true
        defer { isSaving = false }
        guard let data = try? await item.loadTransferable(type: Data.self),
              let name = store.savePhoto(data) else {
            return
        }
        config.customFile = name
        config.scale = 1
        config.dim = 0.15
    }
}

/// Let UIKit drive both the outgoing chat and the underlying list in a single
/// interactive pop. A hidden navigation bar normally disables its edge recognizer.
struct NXChatPopBridge: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.restore()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        private weak var edge: UIGestureRecognizer?
        private weak var priorDelegate: UIGestureRecognizerDelegate?
        private weak var owner: UIViewController?
        private var previouslyEnabled = false

        override func loadView() {
            view = UIView(frame: .zero)
            view.isUserInteractionEnabled = false
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let nav = navigationController, nav.viewControllers.count > 1,
                  let top = nav.topViewController,
                  let gesture = nav.interactivePopGestureRecognizer,
                  gesture.delegate !== self else { return }
            // Ignore controllers hosted in sheets or an inactive destination.
            var ancestor = parent
            while let node = ancestor, node !== top { ancestor = node.parent }
            guard ancestor === top else { return }
            owner = top
            edge = gesture
            priorDelegate = gesture.delegate
            previouslyEnabled = gesture.isEnabled
            gesture.delegate = self
            gesture.isEnabled = true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let nav = navigationController, let owner else { return false }
            return gestureRecognizer === edge && nav.viewControllers.count > 1
                && nav.topViewController === owner && nav.transitionCoordinator == nil
                && nav.presentedViewController == nil
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            restore()
        }

        func restore() {
            guard let gesture = edge, gesture.delegate === self else { return }
            gesture.delegate = priorDelegate
            gesture.isEnabled = previouslyEnabled
            edge = nil
            owner = nil
        }
    }
}

// Resolve only the ancestor hosting this transcript. Avoid taking over
// SwiftUI's delegate and never retain the scroll view across navigation.
@MainActor private final class NXTranscriptScrollHost {
    weak var scroll: UIScrollView?
    func stopMomentum() {
        guard let scroll, !scroll.isTracking else { return }
        scroll.setContentOffset(scroll.contentOffset, animated: false)
    }
}

private struct NXTranscriptScrollProbe: UIViewRepresentable {
    let host: NXTranscriptScrollHost
    let reader: NXReader

    final class Anchor: UIView {
        weak var host: NXTranscriptScrollHost?
        weak var reader: NXReader?
        private weak var observed: UIScrollView?

        // Observe UIKit's existing pan. A second SwiftUI DragGesture across
        // the transcript can take the screen-edge swipe from the navigation stack.
        @objc private func didPan(_ pan: UIPanGestureRecognizer) {
            guard pan.state == .began else { return }
            reader?.cancelJump()
        }

        func detach() {
            guard let observed else { return }
            observed.panGestureRecognizer.removeTarget(self, action: #selector(didPan(_:)))
            if host?.scroll === observed { host?.scroll = nil }
            self.observed = nil
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard window != nil else { return }
            var parent = superview
            while let view = parent {
                if let scroll = view as? UIScrollView {
                    observed = scroll
                    host?.scroll = scroll
                    scroll.panGestureRecognizer.addTarget(self, action: #selector(didPan(_:)))
                    break
                }
                parent = view.superview
            }
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.host = host
        view.reader = reader
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: Anchor, context: Context) {
        uiView.host = host
        uiView.reader = reader
    }

    static func dismantleUIView(_ uiView: Anchor, coordinator: ()) {
        uiView.detach()
    }
}

private struct NXTranscriptPosition: ViewModifier {
    let reader: NXReader
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: Bool.self) { g in
                g.contentSize.height + g.contentInsets.bottom - g.contentOffset.y - g.containerSize.height <= 16
            } action: { _, near in reader.tail(near) }
        } else {
            content
        }
    }
}
