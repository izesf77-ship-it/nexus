"""Inject offline samples only into an isolated simulator CI checkout."""
from pathlib import Path
import os,sys
assert os.environ.get("GITHUB_REF")=="refs/heads/codex/compare-screens"
def edit(path, old, new):
 p=Path(path);s=p.read_text();assert s.count(old)==1,old;p.write_text(s.replace(old,new))
sample='''
enum QAFixture {
    static let person = APIUser(id: "person", username: "alexandra", displayName: "Александра Крылова", bio: "Фотограф · Казань", avatarURL: nil, official: false, blocked: false, createdAt: nil)
    static let me = APIUser(id: "local", username: "artem", displayName: "Артём Соколов", bio: "Санкт-Петербург", avatarURL: nil, official: false, blocked: false, createdAt: nil)
    static func snippet(_ id: String) -> String {
        switch id {
        case "security": return "Новый вход в аккаунт"
        case "notes": return "Список мест для поездки"
        case "chat": return "Давай у входа в парк. Возьму фотоаппарат 📷"
        case "team": return "Маша: Обновила макеты"
        default: return "Спасибо, до встречи!"
        }
    }
    static var chats: [APIChat] {
        let data = #"[{"id":"notes","type":"direct","saved":true,"title":"Избранное","created_by":"local","last_seq":0,"unread_count":0},{"id":"chat","pinned":true,"type":"direct","last_seq":2,"unread_count":2,"peer":{"id":"person","username":"alexandra","display_name":"Александра Крылова","verified":true}},{"id":"team","pinned":true,"type":"group","title":"Команда разработки","last_seq":0,"unread_count":0,"member_count":7},{"id":"second","type":"direct","last_seq":0,"unread_count":0,"peer":{"id":"p2","username":"roman","display_name":"Роман Волков"}},{"id":"security","type":"system","title":"NEXUS","official":true,"last_seq":0,"unread_count":1}]"#
        return try! JSONDecoder().decode([APIChat].self, from: Data(data.utf8))
    }
    static var messages: [ChatMessage] {
        [ChatMessage(id:"m1",chatId:"chat",seq:1,senderId:"person",text:"Привет! Встретимся завтра в 12?",createdAt:Date(),status:.sent),
         ChatMessage(id:"m2",chatId:"chat",seq:2,senderId:"local",text:"Давай у входа в парк. Возьму фотоаппарат 📷",createdAt:Date(),status:.sent)]
    }
}
'''
edit("Sources/NexusAndroid/ChatsView.swift","Text(preview(chat))","Text(QAFixture.snippet(chat.id))")
edit('Sources/NexusAndroid/ProfileGallery.swift','let photos = try await api.profilePhotos(userID: user.id)','let photos: [String] = []')
import base64
pictures = [base64.b64encode(Path("Android/app/src/main/res/mipmap-"+scale+"/ic_launcher.png").read_bytes()).decode() for scale in ["xxxhdpi","xhdpi"]]
sample += '''
extension QAFixture {
    static let batch = NXAttachmentBatch(["PIC1", "PIC2"].map { encoded in
        let png = Data(base64Encoded:encoded)!
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try! png.write(to:file)
        return NXMediaDraft(kind:.photo, name:"NEXUS.png", mime:"image/png", localURL:file, width:192, height:192, duration:nil, waveform:nil, thumbnail:png)
    })
    static let document: NXAttachmentBatch = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let file = folder.appendingPathComponent("Маршрут встречи.txt")
        try! Data("На набережной".utf8).write(to:file)
        #if canImport(NexusCore)
        return NXAttachmentBatch([NXMediaDraft(kind:.document, name:file.lastPathComponent, mime:"text/plain", localURL:file, width:nil,height:nil,duration:nil,waveform:nil,thumbnail:nil)])
        #else
        return try! MediaImport.documents([file]).get()
        #endif
    }()
}
'''.replace("PIC1",pictures[0]).replace("PIC2",pictures[1])
if sys.argv[1]=='android':
 p=Path("Sources/NexusAndroid/AndroidCallCenter.swift")
 p.write_text(p.read_text()+"""
extension AndroidCallCenter {
    func previewAudio(_ state: NXCallPhase) {
        var call = NXCallSession(chatID:"chat",kind:.audio,peer:NXCallPeer(userID:"person",name:"Александра Крылова",username:"alexandra",verified:true),isCaller:false)
        call.ringExpiresAt = Date().addingTimeInterval(30)
        session = state == .idle ? nil : call
        elapsed = state == .active ? 92 : 0
        phase = state
    }
}
""")
 edit("Sources/NexusAndroid/AccountScreens.swift","let fresh = try await session.api.emailStatus()", 'let fresh = APIEmailStatus(email:"test@example.org",emailMasked:"t***@example.org",verified:true,verifiedAt:nil,pendingChange:nil)')
 edit("Sources/NexusAndroid/PrivacyScreens.swift","do { info = try await session.api.restrictions() }", """do { info = try JSONDecoder().decode(APIRestrictions.self, from: Data(#"{"level":"new","limits":{"messages_per_minute":30,"new_chats_per_day":15,"contacts_per_day":40,"reports_per_day":10},"appealable":false}"#.utf8)) }""")
 p=Path('Sources/NexusAndroid/RootView.swift')
 s=p.read_text().replace('import SwiftUI','import SwiftUI\nimport Foundation',1).replace('Session(baseURL: NexusConfig.apiURL)','Session(baseURL: URL(string: "https://127.0.0.1:1")!)')
 s=s[:s.index('    var body: some View')]+'''    @State private var scene = -1
    @State private var mode = "system"
    @State private var emailStatus: APIEmailStatus?
    var body: some View {
        ZStack {
            switch scene {
            case 0: NXCachedPreview(session: session, chat: QAFixture.chats[1], close: {})
            case 1: FeedComposer(store: FeedStore(), session: session, onClose: {})
            case 2: NXBackgroundPicker(session: session, chatID: "chat", fallback: session.appearance.wallpaper, style: AndroidChatStyle(outgoingHex: 0x4F46E5, incomingHex: 0xE7EDF6, outgoingHexEnd: 0x0B72CC), onClose: { _ in })
            case 3: NXPhotoViewer(source: .chat(session, QAFixture.photo), onClose: {})
            case 8: NXChatLibrary(session: session, chat: QAFixture.chats[1], close: {}, jump: { _ in })
            case 9, 10, 11, 27: tabs
            case 12, 13, 14, 28: ChatView(session: session, chat: QAFixture.chats[1]).id(scene)
            case 15: NXThemeImportView(session: session, theme: QAFixture.importedTheme, close: {})
            case 16: NXShareThemeLink(link: QAFixture.themeURL, title: QAFixture.importedTheme.name, close: {})
            case 17: ChatView(session: session, chat: QAFixture.chats[1]).id(scene)
            case 18: NXContactsScreen(session: session, onClose: {})
            case 19: NXProfileEditScreen(session: session, onClose: {})
            case 20: NewGroupView(session: session)
            case 21: NXAppearance(session: session, mode: $mode, onClose: {})
            case 22: NXOnboardingScreen(session: session, onClose: {})
            case 23, 24: NXCallScreen()
            case 25: NXEmailScreen(session: session, status: $emailStatus, onClose: {})
            case 26: NXLimitsScreen(session: session, onClose: {})
            case 4: ChatView(session: session, chat: QAFixture.chats[1])
                .onAppear { session.actionTarget = nil }
            default: Color.clear
            }
        }
        .nxThemed(theme: session.appearance.active)
        .task {
            session.me = QAFixture.me
            session.chats = QAFixture.chats
            session.messages = QAFixture.messages
            session.openChat = QAFixture.chats[1]
            session.composer = "Встреча в субботу"
            for index in [0, 1, 2, 3, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 23, 24, 25, 26, 27, 28, 22, 4] {
                session.actionTarget = nil
                session.messages = QAFixture.messages
                session.openChat = QAFixture.chats[1]
                switch index {
                case 8: session.messages = QAFixture.library
                case 9, 10, 11, 27:
                    session.openChat = nil
                    if index == 27 { await feed.bootstrap() }
                    tab = index == 27 ? 0 : index - 8
                case 12: session.actionTarget = QAFixture.messages[1]
                case 13: session.messages[1].status = .failed
                case 14: session.messages = []; session.composer = ""
                case 28: session.composer = "Завтра в двенадцать встречаемся у входа в парк. Возьму фотоаппарат и термос с чаем."
                case 17: session.composer = ""
                case 23: AndroidCallCenter.shared.previewAudio(.incoming)
                case 24: AndroidCallCenter.shared.previewAudio(.active)
                case 25: AndroidCallCenter.shared.previewAudio(.idle)
                case 22:
                    session.pendingRegistration = Session.PendingRegistration(
                        intentId: "offline", email: "test@example.org", emailMasked: "t***@example.org",
                        username: "tester", keyText: "", expiresAt: Date().addingTimeInterval(600),
                        resendAvailableAt: Date().addingTimeInterval(60))
                case 4:
                    session.pendingRegistration = nil
                    session.composer = "Встреча в субботу"
                default: break
                }
                scene = index
                logger.info("fixture.step=\\(index)")
                do { try await Task.sleep(nanoseconds: (index == 21 || index == 27) ? 27_000_000_000 : 16_000_000_000) } catch { return }
            }
        }
    }

'''+s[s.index('    var tabs: some View'):]
 p.write_text(s+sample+'''
extension QAFixture {
    static let themeURL = try! NXAndroidThemeLink.encode(NXThemeCatalog.builtIn[1])
    static let importedTheme = NXAndroidThemeLink.decode(URL(string: themeURL)!)!
    static var library: [ChatMessage] {
        let mediaTypes: [NXMediaKind] = [.photo, .photo, .photo, .video, .videoNote, .document, .audio, .voice]
        let media = batch.drafts
        return mediaTypes.enumerated().map { pair -> ChatMessage in
            var item = photo
            item.mediaId = "lib" + String(pair.offset)
            item.kind = pair.element
            item.thumbnail = media[pair.offset % 2].thumbnail
            if pair.offset > 2 { item.duration = 40 }
            if item.kind == .document { item.name = "Маршрут встречи.txt"; item.duration = nil }
            if item.kind == .audio { item.name = "Демо.mp3" }
            return ChatMessage(id:item.mediaId, chatId:"chat", seq:1, senderId:"local", text:"https://example.org", createdAt:Date(), status:.sent, media:item)
        }
    }
    static var photo: NXMedia {
        let item = batch.drafts[0]
        return NXMedia(mediaId:"sample", kind:.photo, name:item.name, mime:item.mime,
                       size:item.size, width:192, height:192, thumbnail:item.thumbnail, localPath:item.localURL.path)
    }
}
''')
 edit('Sources/NexusAndroid/LoginView.swift','private var entering = false','private var entering = true')
else:
 p=Path('ios/Nexus/App/NexusApp.swift')
 s=p.read_text().replace('self.api = APIClient(baseURL: config.baseURL)','self.api = APIClient(baseURL: URL(string: "https://127.0.0.1:1")!)')
 s=s.replace('        MediaStore.shared.attach(self.api)\n    }','''        MediaStore.shared.attach(self.api)
        me = QAFixture.me
        if ProcessInfo.processInfo.environment["QA_PAGE"] == "otp" {
            pendingRegistration = PendingRegistration(intentId: "offline", email:"test@example.org", emailMasked:"t***@example.org", username:"tester", recoveryKey:"", expiresAt:Date().addingTimeInterval(600), resendAvailableAt:Date().addingTimeInterval(60))
        }
        for model in QAFixture.chats {
            chatModels[model.id] = model
            chats.append(ChatItem(id:model.id,title:model.displayTitle,preview:QAFixture.snippet(model.id),date:nil,unread:model.unreadCount,peerId:model.peer?.id,peerUsername:model.peer?.username,peerAvatar:nil,pinned:model.pinned == true,official:model.isOfficial,verified:model.peer?.verified == true))
        }
        messages["chat"] = QAFixture.messages
    }''',1)
 s=s.replace('            RootView()\n','''            QAPlatformRoot()
''',1)
 s=s[:s.index('                .onChange(of: scenePhase)')]+'\n        }\n    }\n\n'+s[s.index('    private var preferredScheme:'):]
 p.write_text(s+sample+'''
struct QAPlatformRoot: View {
    @EnvironmentObject private var session: AppSession
    var body: some View {
        switch ProcessInfo.processInfo.environment["QA_PAGE"] {
        case "media": NXAttachmentReview(batch: QAFixture.batch, recipient: "Избранное", initialCaption: "Наш новый значок", accent: Color.blue, cancel: {}, send: { _,_ in })
        case "feed", "clip": FeedComposer(store: FeedStore())
        case "file": NXAttachmentReview(batch: QAFixture.document, recipient: "Избранное", initialCaption: "", accent: Color.blue, cancel: {}, send: { _,_ in })
        case "fileflow": NavigationStack { ChatView(chat: QAFixture.chats[0]) }
        case "preview": ChatPreviewSheet(item: session.chats[1], onOpen: {})
        case "panel", "dialog": NavigationStack { ChatView(chat: QAFixture.chats[1]) }
        case "group": NewGroupView { _ in }
        case "otp": OnboardingView()
        case "themes": NavigationStack { ThemesView() }
        case "edit": EditProfileView()
        case "contacts": ContactsTab()
        case "welcome", "login", "registration": OnboardingView()
        default: MainShell()
        }
    }
}
''')
 edit('ios/Nexus/Features/Shell.swift','@State private var tab: NXTab = .news','@State private var tab: NXTab = ProcessInfo.processInfo.environment["QA_PAGE"] == "profile" ? .profile : (ProcessInfo.processInfo.environment["QA_PAGE"] == "settings" ? .settings : (ProcessInfo.processInfo.environment["QA_PAGE"] == "news" ? .news : .chats))')
 edit('ios/Nexus/Features/Onboarding.swift','@State private var step: Step = .welcome','@State private var step: Step = ProcessInfo.processInfo.environment["QA_PAGE"] == "registration" ? .register : (ProcessInfo.processInfo.environment["QA_PAGE"] == "login" ? .login : .welcome)')
 edit('ios/Nexus/Features/Chat.swift','await session.loadMessages(for: chat)','// Local sample messages are already in memory.')
 edit('ios/Nexus/Features/Chat.swift','// Local sample messages are already in memory.', '''if ProcessInfo.processInfo.environment["QA_PAGE"] == "fileflow", isLoading {
                isLoading = false
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                showFiles = true
            }''')
 edit('ios/Nexus/Features/MediaPickers.swift','picker.allowsMultipleSelection = true','''picker.allowsMultipleSelection = true
        if ProcessInfo.processInfo.environment["QA_PAGE"] == "fileflow" {
            let handler = context.coordinator
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                guard picker.viewIfLoaded?.window != nil else { return }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent("Встреча в субботу.txt")
                try! Data("На набережной".utf8).write(to: file)
                handler.documentPicker(picker, didPickDocumentsAt: [file])
            }
        }''')
 edit('ios/Nexus/App/NexusApp.swift','messages["chat"] = QAFixture.messages','''messages["chat"] = QAFixture.messages
        if ProcessInfo.processInfo.environment["QA_PAGE"] == "dialogPhoto" {
            let item = QAFixture.batch.drafts[0]
            let photo = NXMedia(mediaId:"photo", kind:.photo, name:item.name, mime:item.mime,
                                size:item.size, width:192, height:192, thumbnail:item.thumbnail, localPath:item.localURL.path)
            messages["chat", default: []].append(ChatMessage(id:"m3", chatId:"chat", seq:3, senderId:"local", text:"Наш новый значок", createdAt:Date(), status:.sent, media:photo))
        }''')
 edit('ios/Nexus/Features/Feed.swift','@State private var video: FeedVideoDraft?', '''@State private var video: FeedVideoDraft? = {
        guard ProcessInfo.processInfo.environment["QA_PAGE"] == "clip" else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("qa.mp4")
        try! Data(base64Encoded: "AAAAHGZ0eXBpc29tAAACAGlzb21pc28ybXA0MQAAAAhmcmVlAAAAxW1kYXQAAAGzABAHAAABthMCjBUNsDwC2Ntv422/jbb+Ntv422/jbb+Ntv422/jbb+Ntv422/QAAmCRgqG2B4BbG238bbfxtt/G238bbfgAApCRgqG2B4BbG238bbfxtt/G238bbfxtt/G238bbfxtt/G238bbfvAAC8JGCobYHgFsbbfxtt/G238bbfxtt+AAABtleBH/9/AACYJ+8AAKQn/78AALwn7wAAAbZbAR//fwAAmCfvAACkJ/+/AAC8J+8AAANgbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+gAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAot0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAGAAAABgAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAAAAABAAAAAAIDbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAwAAAAMABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABrm1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAW5zdGJsAAAA6nN0c2QAAAAAAAAAAQAAANptcDR2AAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAGAAYABIAAAASAAAAAAAAAABE0xhdmM2MS4xOS4xMDEgbXBlZzQAAAAAAAAAAAAAAAAAGP//AAAAYGVzZHMAAAAAA4CAgE8AAQAEgICAQSARAAAAAAMNQAAABegFgICALwAAAbABAAABtYkTAAABAAAAASAAxI2IAB0DBAwUQwAAAbJMYXZjNjEuMTkuMTAxBoCAgAECAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAADDUAAAAXoAAAAGHN0dHMAAAAAAAAAAQAAAAMAABAAAAAAFHN0c3MAAAAAAAAAAQAAAAEAAAAcc3RzYwAAAAAAAAABAAAAAQAAAAMAAAABAAAAIHN0c3oAAAAAAAAAAAAAAAMAAACLAAAAGQAAABkAAAAUc3RjbwAAAAAAAAABAAAALAAAAGF1ZHRhAAAAWW1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAG1kaXJhcHBsAAAAAAAAAAAAAAAALGlsc3QAAAAkqXRvbwAAABxkYXRhAAAAAQAAAABMYXZmNjEuNy4xMDM=")!.write(to: url)
        return try! FeedVideoDraft(temporaryFile: url)
    }()''')

if sys.argv[1] == "ios":
 edit("ios/Nexus/Features/Chat.swift", "@State private var showAttachments = false", '@State private var showAttachments = ProcessInfo.processInfo.environment["QA_PAGE"] == "panel"')
else:
 edit("Sources/NexusAndroid/Session.swift",'private var decodedHistory: [String: [ChatMessage]] = [:]','private var decodedHistory: [String: [ChatMessage]] = ["chat": QAFixture.messages]')
 edit("Sources/NexusAndroid/ChatView.swift",'.task(id: presenceID) { await observePresence(presenceID) }','.onAppear { showAttach = session.actionTarget == nil && session.messages.last?.status == .sent }')
 # Supply app-owned files at the result boundary. The release app never includes this test data.
 p=Path('Android/app/src/main/kotlin/DocumentPickActivity.kt')
 t=p.read_text()
 a=t.index('        try {')
 b=t.index('    private fun copySelection',a)
 t=t[:a]+'''        val gallery = intent.getStringExtra("source") == "gallery"
        val folder = File(cacheDir, "qa").apply { mkdirs() }
        val picks = if (gallery) {
            val photo = File(folder, "Nexus.png").apply { writeBytes(android.util.Base64.decode("QA_IMAGE",0)) }
            val clip = File(folder, "Встреча.mp4").apply { writeBytes(android.util.Base64.decode("QA_CLIP",0)) }
            listOf(Uri.fromFile(photo), Uri.fromFile(clip))
        } else {
            val note = File(folder, "Маршрут встречи.txt").apply { writeText("Привет") }
            val map = File(folder, "Карта.txt").apply { writeText("В парке") }
            listOf(Uri.fromFile(note), Uri.fromFile(map))
        }
        copySelection(picks, gallery)
    }

'''+t[b:]
 t=t.replace('.ifBlank { "Файл" }','.ifBlank { uri.lastPathSegment ?: "Файл" }')
 p.write_text(t.replace("QA_CLIP",Path("scripts/qa-movie.txt").read_text().strip()).replace("QA_IMAGE",pictures[-1]))
if sys.argv[1] == "android":
 edit("Sources/NexusAndroid/RootView.swift", "            session.me = QAFixture.me", '''            let version = AndroidBridge.appVersion()
            logger.info("fixture.bridge=\\(version)")
            session.me = QAFixture.me''')
 edit("Sources/NexusAndroid/RootView.swift", "        .nxThemed(theme: session.appearance.active)\n        .task {",'''        .nxThemed(theme: session.appearance.active)
        .onChange(of: session.error) { _, problem in
            if let problem { logger.info("fixture.error=\\(problem)") }
        }
        .task {''')
 edit("Sources/NexusAndroid/AndroidBridge.swift", "        let started: Bool? = try? media.pickAttachments(request, source)", '''        let started: Bool?
        do { started = try media.pickAttachments(request, source) }
        catch { logger.info("fixture.pick=\\(String(describing: error))"); return false }''')
 edit("Sources/NexusAndroid/AndroidBridge.swift", "        let result: String? = try? media.exportPhoto(path, save)", '''        let result: String?
        do { result = try media.exportPhoto(path, save) }
        catch { logger.info("fixture.save=\\(String(describing: error))"); return "failed" }''')

# Offline posts in the simulator checkout only.
import json
posts = []
for number,(name,handle,message) in enumerate([
 ("Александра Крылова","alexandra","В субботу идём на фотопрогулку по набережной. Собираемся в 11 у входа в парк. Кто с нами? 📷"),
 ("Роман Волков","roman","Нашёл тихое кафе с винилом и окнами во двор. Вечером там играют джаз."),
 ("Лиза Соколова","liza","Выбираю следующий маршрут. Какое место в городе вы бы показали гостям?")]):
 posts.append(dict(id=str(number),kind="post",body=message,author=dict(id=str(number),username=handle,display_name=name,verified=number==0),media=[],created_at="2026-12-20T12:15:00Z",like_count=48+number,reply_count=6,repost_count=3,bookmark_count=9,liked=number==0,bookmarked=number==1,reposted=False,pinned=False,depth=0))
for path in ['Sources/NexusAndroid/FeedModel.swift','ios/Nexus/Core/FeedStore.swift']:
 edit(path,'func bootstrap() async {','func bootstrap() async {\n        posts = try! JSONDecoder().decode([FeedPost].self, from: Data(#"'+json.dumps(posts,ensure_ascii=False)+'"#.utf8))\n    }\n\n    private func unusedNetworkBootstrap() async {')

# Bundle a short H.264 + AAC test card in the isolated QA checkout only.
import base64
clip = dict(id="qa-clip", kind="video", url="/v1/feed/media/qa-clip",width=640,height=360,duration_ms=12000)
posts[0]["body"]="Проверка видео со звуком"
posts[0]["media"]=[clip]
for path in ['Sources/NexusAndroid/FeedModel.swift','ios/Nexus/Core/FeedStore.swift']:
 p=Path(path)
 s=p.read_text()
 start=s.index('posts = try! JSONDecoder().decode([FeedPost].self, from: Data(#"')+len('posts = try! JSONDecoder().decode([FeedPost].self, from: Data(#"')
 p.write_text(s[:start]+json.dumps(posts,ensure_ascii=False)+s[s.index('"#.utf8))',start):])
edit('Sources/NexusAndroid/FeedClipCache.swift','        var request = URLRequest(url: url)','''        if url.lastPathComponent == "qa-clip" {
            let video = FileManager.default.temporaryDirectory.appendingPathComponent("nx-feed-qa.mp4")
            try Data(base64Encoded: "'''+base64.b64encode(Path("scripts/preview-audio.mp4").read_bytes()).decode()+'''")!.write(to: video)
            return FeedClipFile(video)
        }
        var request = URLRequest(url: url)''')
if sys.argv[1]=='ios':
 edit('ios/Nexus/Features/Feed.swift','            frameData = data','''            frameData = data
            if data != nil { try? Data("ready".utf8).write(to: FileManager.default.temporaryDirectory.appendingPathComponent("poster.txt")) }''')
 edit('ios/Nexus/Features/Feed.swift','                created.play()','''                created.play()
                let tracks = try await AVURLAsset(url: clip.url).loadTracks(withMediaType: .audio)
                let audio = AVAudioSession.sharedInstance()
                let qa = FileManager.default.temporaryDirectory
                for _ in 0..<45 {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    let now = created.currentTime().seconds
                    let enabled = created.currentItem?.tracks.contains { $0.assetTrack?.mediaType == .audio && $0.isEnabled } == true
                    let state = "t=\\(now) muted=\\(created.isMuted) vol=\\(created.volume) tracks=\\(tracks.count) enabled=\\(enabled) category=\\(audio.category.rawValue) mode=\\(audio.mode.rawValue)"
                    try Data(state.utf8).write(to: qa.appendingPathComponent("audio-state.txt"))
                    if now > 0 && !created.isMuted && created.volume > 0 && !tracks.isEmpty && enabled && audio.category == .playback && audio.mode == .moviePlayback {
                        try Data("playing".utf8).write(to: qa.appendingPathComponent("audio.txt"))
                        break
                    }
                }''')
 edit('ios/Nexus/App/NexusApp.swift','        case "media": NXAttachmentReview','        case "movie": FeedVideoSheet(media: try! JSONDecoder().decode(FeedMedia.self, from: Data(#"'+json.dumps(clip)+'"#.utf8)))\n        case "media": NXAttachmentReview')

edit('Sources/NexusAndroid/ChatCalls.swift','        let page = try await api.callHistory(before: before, limit: 100)', '''        let page = try JSONDecoder().decode(APICallHistoryPage.self, from: Data(#"{"calls":[{"call_id":"qa1","chat_id":"chat","initiator_id":"local","kind":"audio","status":"ended","started_at":"2026-12-20T09:10:00Z","answered_at":"2026-12-20T09:10:04Z","ended_at":"2026-12-20T09:10:40Z"},{"call_id":"qa2","chat_id":"chat","initiator_id":"person","kind":"video","status":"missed","started_at":"2026-12-20T09:00:00Z","ended_at":"2026-12-20T09:00:30Z"}],"has_more":false}"#.utf8))''')
edit('Sources/NexusAndroid/ChatView.swift','guard scenePhase == .active, !callActive','guard !session.messages.isEmpty, scenePhase == .active, !callActive')

# Exercise actual tab buttons, list taps, Session.open/closeChat and the normal
# signed-in destination hierarchy. Only identity and network data are fixtures.
if sys.argv[1] == "android":
 import subprocess
 p=Path('Sources/NexusAndroid/RootView.swift')
 original=subprocess.check_output(['git','show','HEAD:'+str(p)],text=True)
 s=p.read_text()
 root=original[original.index('    var body: some View'):original.index('        .task(id: scenePhase')]
 s=s[:s.index('    @State private var scene')]+root+'''        .task {
            guard displayedPhase == .launching else { return }
            bindChatRoute()
            session.me = QAFixture.me
            session.chats = QAFixture.chats
            displayedPhase = .signedIn
        }
    }

'''+original[original.index('    private func bindChatRoute()'):original.index('    var tabs: some View')]+s[s.index('    var tabs: some View'):]
 p.write_text(s)
 edit("Sources/NexusAndroid/ChatView.swift",'.onAppear { showAttach = session.actionTarget == nil && session.messages.last?.status == .sent }','.task(id: presenceID) { await observePresence(presenceID) }')

 edit("Sources/NexusAndroid/ChatsView.swift","    private func openRow(_ chat: APIChat) {",'    private func openRow(_ chat: APIChat) {\n        logger.info("fixture.openRow")')
 edit("Sources/NexusAndroid/RootView.swift","session.chatChanged = { value in route.wrappedValue = value }",'session.chatChanged = { value in logger.info("fixture.route"); route.wrappedValue = value }')
