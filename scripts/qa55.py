"""Inject offline samples only into an isolated simulator CI checkout."""
from pathlib import Path
import os,sys
assert os.environ.get("GITHUB_REF")=="refs/heads/codex/qa-mobile55"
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
p=Path("Sources/NexusAndroid/Session.swift")
s=p.read_text().replace('private var decodedHistory: [String: [ChatMessage]] = [:]','private var decodedHistory: [String: [ChatMessage]] = ["chat": QAFixture.messages]')
p.write_text(s+sample+'''
extension Session {
    func fixture() {
        me = QAFixture.me
        chats = QAFixture.chats
        setPhase(.signedIn)
    }
}
''')
p=Path("Sources/NexusAndroid/RootView.swift")
s=p.read_text().replace('Session(baseURL: NexusConfig.apiURL)','Session(baseURL: URL(string: "https://127.0.0.1:1")!)')
s=s.replace('await current.start()', 'current.fixture()')
s=s.replace('await session.maintainPush()', 'return')
p.write_text(s)
edit('Android/app/src/main/kotlin/Main.kt','        AppDelegate.shared.onLaunch()', '''        AppDelegate.shared.onLaunch()
        val manager = getSystemService(android.app.NotificationManager::class.java)
        manager.createNotificationChannel(android.app.NotificationChannel("nexus_activity", "QA", android.app.NotificationManager.IMPORTANCE_HIGH))
        NexusPush.setRegistered(this, true)
        if (savedInstanceState == null && intent.action?.startsWith("nexus.push.") != true) {
            NexusPush.notify(this, mapOf("kind" to "message", "chat_id" to "chat", "message_id" to "m1"))
            NexusPush.notify(this, mapOf("kind" to "missed_call", "chat_id" to "team"))
        }''')
