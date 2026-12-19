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
    static var chats: [APIChat] {
        let data = #"[{"id":"notes","type":"direct","saved":true,"title":"Избранное","created_by":"local","last_seq":0,"unread_count":0},{"id":"chat","type":"direct","last_seq":2,"unread_count":2,"peer":{"id":"person","username":"alexandra","display_name":"Александра Крылова","verified":true}},{"id":"team","type":"group","title":"Команда разработки","last_seq":0,"unread_count":0,"member_count":7},{"id":"second","type":"direct","last_seq":0,"unread_count":0,"peer":{"id":"p2","username":"roman","display_name":"Роман Волков"}}]"#
        return try! JSONDecoder().decode([APIChat].self, from: Data(data.utf8))
    }
    static var messages: [ChatMessage] {
        [ChatMessage(id:"m1",chatId:"chat",seq:1,senderId:"person",text:"Привет! Встретимся завтра в 12?",createdAt:Date(),status:.sent),
         ChatMessage(id:"m2",chatId:"chat",seq:2,senderId:"local",text:"Давай у входа в парк. Возьму фотоаппарат 📷",createdAt:Date(),status:.sent)]
    }
}
'''
edit('Sources/NexusAndroid/ProfileGallery.swift','let photos = try await api.profilePhotos(userID: user.id)','let photos: [String] = []')
if sys.argv[1]=='android':
 p=Path('Sources/NexusAndroid/RootView.swift')
 s=p.read_text().replace('import SwiftUI','import SwiftUI\nimport Foundation',1).replace('Session(baseURL: NexusConfig.apiURL)','Session(baseURL: URL(string: "https://127.0.0.1:1")!)')
 s=s[:s.index('    var body: some View')]+'''    @State private var scene = -1
    @State private var mode = "system"
    var body: some View {
        ZStack {
            switch scene {
            case 0,1,2: tabs
            case 3: ChatView(session: session, chat: QAFixture.chats[1])
            case 4: NXAppearance(session: session, mode: $mode) {}
            case 5: NXProfileEditScreen(session: session) {}
            case 6: NXContactsScreen(session: session) {}
            case 7: NXWelcomeScreen(register: {}, login: {})
            case 8: LoginView(session: session)
            case 10: NewGroupView(session: session)
            case 9,11: NXOnboardingScreen(session: session) {}
            default: Color.clear
            }
        }
        .nxThemed(theme: session.appearance.active)
        .task {
            session.me = QAFixture.me
            session.chats = QAFixture.chats
            session.messages = QAFixture.messages
            for index in 0...11 {
                if index == 11 {
                    session.pendingRegistration = Session.PendingRegistration(intentId: "offline", email:"test@example.org", emailMasked:"t***@example.org", username:"tester", keyText:"", expiresAt: Date().addingTimeInterval(600), resendAvailableAt:Date().addingTimeInterval(60))
                }
                if index < 3 { tab = index + 1 }
                scene = index
                logger.info("fixture.step=\\(index)")
                do { try await Task.sleep(nanoseconds: 13_000_000_000) } catch { return }
            }
        }
    }

'''+s[s.index('    var tabs: some View'):]
 p.write_text(s+sample)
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
            chats.append(ChatItem(id:model.id,title:model.displayTitle,preview:"Нет сообщений",date:nil,unread:model.unreadCount,peerId:model.peer?.id,peerUsername:model.peer?.username,peerAvatar:nil,verified:model.peer?.verified == true))
        }
        messages["chat"] = QAFixture.messages
    }''',1)
 s=s.replace('            RootView()\n','''            QAPlatformRoot()
''',1)
 s=s[:s.index('                .onChange(of: scenePhase)')]+'\n        }\n    }\n\n'+s[s.index('    private var preferredScheme:'):]
 p.write_text(s+sample+'''
struct QAPlatformRoot: View {
    var body: some View {
        switch ProcessInfo.processInfo.environment["QA_PAGE"] {
        case "dialog": NavigationStack { ChatView(chat: QAFixture.chats[1]) }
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
 edit('ios/Nexus/Features/Shell.swift','@State private var tab: NXTab = .news','@State private var tab: NXTab = ProcessInfo.processInfo.environment["QA_PAGE"] == "profile" ? .profile : (ProcessInfo.processInfo.environment["QA_PAGE"] == "settings" ? .settings : .chats)')
 edit('ios/Nexus/Features/Onboarding.swift','@State private var step: Step = .welcome','@State private var step: Step = ProcessInfo.processInfo.environment["QA_PAGE"] == "registration" ? .register : (ProcessInfo.processInfo.environment["QA_PAGE"] == "login" ? .login : .welcome)')
 edit('ios/Nexus/Features/Chat.swift','await session.loadMessages(for: chat)','// Local sample messages are already in memory.')
