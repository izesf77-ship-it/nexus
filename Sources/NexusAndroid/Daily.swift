import Foundation
import SwiftUI
import Observation
#if canImport(NexusCore)
import NexusCore
#endif
#if os(iOS)
import UserNotifications
#endif

struct NXFolder: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name: String
    var chats: [String]
}

struct NXEntry: Codable, Identifiable {
    enum Kind: String, Codable { case note, task, reminder, send }
    var id = UUID().uuidString.lowercased()
    let kind: Kind
    let text: String
    var chat: String?
    var reply: String?
    var date: Date?
    var tag = ""
    var done = false
    var shortDelay = false
    var claimed: Bool?
    var due: Bool { date.map { $0 <= Date() } ?? false }
}

struct NXDailyData: Codable {
    var folders: [NXFolder] = []
    var entries: [NXEntry] = []
    var delay = false
    var base:NXWorkspace?
    var revision:Int64?
}

/// Bound to the current account's existing encrypted draft store. No message
/// content, identifiers or folder names are stored in defaults or notification text.
@Observable final class NXDaily {
    static let key = "local/organizer/v1"
    private(set) var value = NXDailyData()
    private(set) var owner: String?
    var issue: String?
    var notice: NXEntry?
    @ObservationIgnored var adapter:NXSyncAdapter?
    private(set) var syncing = false
    private(set) var syncResult = ""

    @MainActor func accept(_ data:NXDailyData) { value = data }

    @MainActor func synchronize() async {
        guard !syncing, persist != nil, let adapter,adapter.owner == owner else { return }
        syncing = true
        syncResult = ""
        defer { syncing = false }
        do {
            try await adapter.sync(self)
            syncResult = "Синхронизировано. Разные версии черновиков сохранены в заметках."
        } catch {
            guard adapter.owner == owner else { return }
            switch error {
            case NXWorkspace.Failure.large: syncResult = "Слишком много данных для синхронизации."
            case NXWorkspace.Failure.conflict: syncResult = "Одновременная правка папки или заметки. Проверьте изменения на обоих устройствах."
            case NXWorkspace.Failure.invalid: syncResult = "Не удалось проверить сохранённые данные. Локальная копия не изменена."
            default: syncResult = "Синхронизация недоступна. Проверьте подключение и поддержку сервером. Повторите позже."
            }
        }
    }
    @ObservationIgnored private var persist: (@MainActor (String) -> Bool)?
    @ObservationIgnored private var dispatching = false

    func bind(owner: String?, raw: String, persist: (@MainActor (String) -> Bool)?) {
        #if os(Android)
        for e in value.entries where e.kind == .reminder { AndroidBridge.reminder(e.id,at:nil) }
        #elseif os(iOS)
        let old = value.entries.filter { $0.kind == .reminder }.map { $0.id }
        if !old.isEmpty {
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers:old)
            center.removeDeliveredNotifications(withIdentifiers:old)
        }
        #endif
        adapter = nil
        syncResult = ""
        self.owner = owner
        self.persist = persist
        value = NXDailyData()
        notice = nil
        issue = nil
        if !raw.isEmpty {
            guard let saved = try? JSONDecoder().decode(NXDailyData.self, from: Data(raw.utf8)) else {
                self.persist = nil
                issue = "Личные данные не открылись. Запись отключена, чтобы сохранить оригинал."
                return
            }
            value = saved
            #if os(Android)
            for e in saved.entries where e.kind == .reminder && !e.done && !e.due { AndroidBridge.reminder(e.id,at:e.date) }
            #elseif os(iOS)
            for e in saved.entries where e.kind == .reminder && !e.done && !e.due {
                scheduleLocalNotification(e, requestAccess: false)
            }
            #endif
        }
    }

    @MainActor @discardableResult
    func edit(_ change: (inout NXDailyData) -> Void) -> Bool {
        var next = value
        change(&next)
        guard owner != nil, let bytes = try? JSONEncoder().encode(next), bytes.count <= 2_000_000,
              let raw = String(data: bytes, encoding: .utf8), persist?(raw) == true else {
            issue = "Не удалось сохранить изменения. Проверьте свободное место и доступ к хранилищу."
            return false
        }
        value = next
        issue = nil
        return true
    }

    @MainActor @discardableResult
    func add(_ entry: NXEntry) -> Bool {
        if entry.text.utf8.count > 16_000 {
            issue = "Слишком длинное сообщение."
            return false
        }
        guard !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              edit({ $0.entries.insert(entry, at: 0) }) else { return false }
        #if os(Android)
        if entry.kind == .reminder { AndroidBridge.reminder(entry.id,at:entry.date) }
        #elseif os(iOS)
        scheduleLocalNotification(entry, requestAccess: true)
        #endif
        return true
    }

    #if os(iOS)
    private func scheduleLocalNotification(_ entry: NXEntry, requestAccess: Bool) {
        if entry.kind == .reminder, let date = entry.date {
            Task { @MainActor [weak self] in
                let center = UNUserNotificationCenter.current()
                if requestAccess {
                    guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
                } else {
                    let settings = await center.notificationSettings()
                    guard [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus) else { return }
                }
                guard date > Date(),
                      self?.value.entries.contains(where: { $0.id == entry.id && !$0.done }) == true else { return }
                let content = UNMutableNotificationContent()
                content.title = "Nexus"
                content.body = "У вас есть напоминание"
                content.sound = .default
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1,date.timeIntervalSinceNow), repeats:false)
                try? await center.add(UNNotificationRequest(identifier: entry.id, content: content, trigger: trigger))
                if self?.value.entries.contains(where: { $0.id == entry.id && !$0.done }) != true {
                    center.removePendingNotificationRequests(withIdentifiers: [entry.id])
                }
            }
        }
    }
    #endif

    @MainActor @discardableResult
    func remove(_ entry: NXEntry) -> Bool {
        guard value.entries.contains(where: { $0.id == entry.id }),
              edit({ $0.entries.removeAll { $0.id == entry.id } }) else { return false }
        #if os(Android)
        if entry.kind == .reminder { AndroidBridge.reminder(entry.id,at:nil) }
        #elseif os(iOS)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [entry.id])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [entry.id])
        #endif
        if notice?.id == entry.id { notice = nil }
        return true
    }

    @MainActor func complete(_ entry:NXEntry) {
        if entry.kind == .reminder {
            guard edit({ data in
                if let i = data.entries.firstIndex(where: { $0.id == entry.id }) { data.entries[i].done = true }
            }) else { return }
            if notice?.id == entry.id { notice = nil }
            #if os(Android)
            if entry.kind == .reminder { AndroidBridge.reminder(entry.id,at:nil) }
            #elseif os(iOS)
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [entry.id])
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [entry.id])
            #endif
        }
    }

    @MainActor func run(owner: String, canSend: (String) -> Bool, send: (NXEntry) async -> Void) async {
        while !Task.isCancelled && self.owner == owner {
            if notice == nil, let item = value.entries.first(where: { $0.kind == .reminder && !$0.done && $0.due }) {
                notice = item
            }
            if !dispatching, let entry = value.entries.filter({ item in
                item.kind == .send && item.claimed != true && item.due && canSend(item.chat ?? "")
            }).min(by: { ($0.date ?? .distantFuture) < ($1.date ?? .distantFuture) }) {
                // A crash between dispatch and acknowledgement must never
                // discard the only copy or cause an automatic duplicate.
                if edit({ data in
                    if let index = data.entries.firstIndex(where:{ $0.id == entry.id }) {
                        data.entries[index].claimed = true
                    }
                }) {
                    dispatching = true
                    await send(entry)
                    dispatching = false
                }
            }
            do { try await Task.sleep(nanoseconds: value.entries.contains(where:{ $0.shortDelay && $0.claimed != true }) ? 250_000_000 : 2_000_000_000) }
            catch { return }
        }
    }
}

struct NXDailyChat: Identifiable {
    let id: String
    let title: String
    var canTime = true
}

struct NXDailyBar: View {
    let store: NXDaily
    let chats: [NXDailyChat]
    let accent: Color
    @Binding var selected: String?
    @State private var show = false
    var body: some View {
        ScrollView(.horizontal,showsIndicators:false) {
            HStack(spacing:8) {
                Button { show = true } label: {
                    HStack(spacing:6) {
                        Image(systemName:"folder")
                        Text(store.value.folders.isEmpty ? "Папки и заметки" : "Папки")
                        if store.value.entries.contains(where: { !$0.done && $0.kind == .reminder }) {
                            Image(systemName:"bell")
                        }
                    }.padding(.horizontal,12).frame(height:34).background(accent.opacity(0.10),in:Capsule())
                }
                if !store.value.folders.isEmpty {
                    pill("Все",nil)
                    ForEach(store.value.folders) { item in pill(item.name,item.id) }
                }
            }.font(.system(size:14,weight:.semibold)).foregroundStyle(accent)
             .buttonStyle(.plain).padding(.horizontal,16).padding(.vertical,5)
        }.fixedSize(horizontal:false,vertical:true)
        .sheet(isPresented:$show) {
            NXDaybook(store:store,chats:chats,accent:accent) {
                if !store.value.folders.contains(where: { $0.id == selected }) { selected = nil }
                show = false
            }
        }
    }
    private func pill(_ text:String,_ id:String?) -> some View {
        Button { selected = id } label: {
            Text(text).lineLimit(1).padding(.horizontal,15).frame(height:34)
                .foregroundStyle(selected == id ? Color.white : accent)
                .background(selected == id ? accent : accent.opacity(0.09),in:Capsule())
        }
    }
}

struct NXDaybook: View {
    let store: NXDaily
    let chats: [NXDailyChat]
    let accent: Color
    let close: () -> Void
    @State private var page = 0
    @State private var folder: NXFolder?
    @State private var writing = false
    @State private var timers = false
    @State private var filter = ""
    private let pages = ["Папки","Заметки","Позже"]
    var body: some View {
        VStack(spacing:12) {
            HStack {
                Text("Мои дела").font(.title2.bold())
                Spacer()
                Button("Готово",action:close).foregroundStyle(accent)
            }
            HStack(spacing:4) {
                ForEach(0..<3,id: \.self) { i in
                    Button { page = i } label: {
                        Text(pages[i]).font(.system(size:14,weight:.semibold))
                            .frame(maxWidth:.infinity,minHeight:36)
                            .foregroundStyle(page == i ? Color.white : accent)
                            .background(page == i ? accent : Color.clear,in:Capsule())
                    }.buttonStyle(.plain)
                }
            }.padding(4).background(accent.opacity(0.09),in:Capsule())
            if let error = store.issue { Text(error).font(.caption).foregroundStyle(Color.red) }
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    if page == 0 {
                        Button { folder = NXFolder(name:"",chats:[]) } label: { Label("Создать папку",systemImage:"plus") }
                        ForEach(store.value.folders) { item in
                            Button { folder = item } label: {
                                HStack {
                                    Image(systemName:"folder").foregroundStyle(accent)
                                    Text(item.name).lineLimit(1)
                                    Spacer()
                                    Text(String(item.chats.filter { id in chats.contains { $0.id == id } }.count)).foregroundStyle(.secondary)
                                }.padding(14).background(accent.opacity(0.07),in:RoundedRectangle(cornerRadius:16))
                            }.buttonStyle(.plain)
                        }
                        Text("Соберите рабочие чаты, близких или друзей в отдельные списки. Один чат может входить в несколько папок.").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        if page == 1 {
                            TextField("Поиск по тексту и меткам",text:$filter).textFieldStyle(.roundedBorder)
                            Button { writing = true } label: { Label("Новая заметка",systemImage:"plus") }
                        } else {
                            Button { timers = true } label: { Label("Автоудаление моих сообщений",systemImage:"clock") }
                            Divider()
                            Toggle("5 секунд на отмену отправки",isOn:Binding(get:{store.value.delay},set:{ flag in store.edit { $0.delay = flag } }))
                            Text("Для текста в существующих чатах. Отложенные сообщения отправляются, когда Nexus открыт на этом устройстве. Для планирования нажмите на часы рядом с кнопкой отправки.").font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(entries) { entry in row(entry) }
                        if entries.isEmpty { Text("Здесь пока пусто").foregroundStyle(.secondary) }
                    }
                    Divider()
                    Button { Task { await store.synchronize() } } label: {
                        Label(store.syncing ? "Синхронизация…" : "Синхронизировать",systemImage:"arrow.clockwise")
                    }.disabled(store.syncing)
                    Text("Обмен папками, заметками, задачами и черновиками чатов между устройствами в зашифрованном виде. Нажмите на каждом устройстве. Напоминания и очередь отправки остаются здесь.").font(.caption).foregroundStyle(.secondary)
                    if !store.syncResult.isEmpty { Text(store.syncResult).font(.footnote) }
                }.frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,10)
            }
        }.padding(18).tint(accent)
        .sheet(item:$folder) { value in
            NXFolderEditor(initial:value,store:store,chats:chats,accent:accent) { folder = nil }
        }
        .sheet(isPresented:$timers) {
            if let adapter = store.adapter {
                NXTimers(api:adapter.api,chats:chats.filter { $0.canTime && NXWorkspace.allowed($0.id) },accent:accent)
            }
        }
        .sheet(isPresented:$writing) {
            NXEntryEditor(store:store,initialText:"",chat:nil,reply:nil,kind:.note) { writing = false }
        }
    }
    private var entries: [NXEntry] {
        let list = store.value.entries.filter { item in
            let personal = item.kind == .task || item.kind == .note
            if page == 2 { return !personal }
            return personal && (filter.isEmpty || (item.text + " " + item.tag).lowercased().contains(filter.lowercased()))
        }
        if page == 1 { return list }
        return list.sorted { ($0.date ?? .distantFuture) < ($1.date ?? .distantFuture) }
    }
    private func row(_ entry:NXEntry) -> some View {
        HStack(alignment:.top,spacing:12) {
            if entry.kind == .task || entry.kind == .reminder {
                Button {
                    if entry.kind == .reminder && !entry.done { store.complete(entry); return }
                    store.edit { value in
                        if let index = value.entries.firstIndex(where:{ $0.id == entry.id }) { value.entries[index].done.toggle() }
                    }
                } label: { Image(systemName:entry.done ? "checkmark.circle.fill" : "circle").font(.title2) }
                .accessibilityLabel(Text(entry.done ? "Вернуть" : "Выполнено"))
            }
            VStack(alignment:.leading,spacing:6) {
                if let when = entry.date {
                    Text((entry.kind == .send ? "Отправка" : "Напоминание") + " · " + NXLocalDate.label(when))
                        .font(.caption).foregroundStyle(accent)
                }
                if let id = entry.chat, let title = chats.first(where:{$0.id == id})?.title {
                    Text(title).font(.caption.bold())
                }
                Text(entry.text).opacity(entry.done ? 0.6 : 1)
                if entry.claimed == true {
                    Text("Проверьте отправку в чате. Автоповтор отключён.").font(.caption).foregroundStyle(Color.orange)
                }
                if !entry.tag.isEmpty {
                    Text("#" + entry.tag).font(.caption.bold())
                        .foregroundStyle([Color.blue,Color.purple,Color.orange,Color.green][entry.tag.utf8.reduce(0) { ($0 + Int($1)) % 4 }])
                }
            }
            Spacer()
            Button { store.remove(entry) } label: { Image(systemName:"trash").foregroundStyle(.secondary).padding(6) }
                .accessibilityLabel(Text(entry.kind == .send ? "Отменить отправку" : "Удалить"))
        }.padding(14).background(accent.opacity(0.07),in:RoundedRectangle(cornerRadius:16))
    }
}
enum NXLocalDate {
    static func label(_ date:Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier:"ru_RU")
        f.dateFormat = "d MMM, HH:mm"
        return f.string(from: date)
    }
}

struct NXFolderEditor: View {
    let initial: NXFolder
    let store: NXDaily
    let chats: [NXDailyChat]
    let accent: Color
    let close: () -> Void
    @State private var draft = NXFolder(name:"",chats:[])
    @State private var initialized = false
    private var name: String { draft.name.trimmingCharacters(in:.whitespacesAndNewlines) }
    var body: some View {
        VStack(spacing:16) {
            HStack {
                Button("Отмена",action:close)
                Spacer()
                Button("Сохранить") {
                    draft.name = name
                    if store.edit({ data in
                        data.folders.removeAll { $0.id == draft.id }
                        data.folders.append(draft)
                    }) { close() }
                }.disabled(name.isEmpty || name.count > 30 || draft.chats.isEmpty || store.value.folders.contains { $0.id != draft.id && $0.name.lowercased() == name.lowercased() })
            }
            TextField("Название папки",text:$draft.name).textFieldStyle(.roundedBorder)
            Text("Выберите чаты").font(.headline)
            ScrollView {
                VStack(spacing:4) {
                    ForEach(chats) { chat in
                        Button {
                            if draft.chats.contains(chat.id) { draft.chats.removeAll { $0 == chat.id } }
                            else { draft.chats.append(chat.id) }
                        } label: {
                            HStack {
                                Image(systemName:draft.chats.contains(chat.id) ? "checkmark.circle.fill" : "circle").foregroundStyle(accent)
                                Text(chat.title).lineLimit(1)
                                Spacer()
                            }.padding(14).background(accent.opacity(0.06),in:RoundedRectangle(cornerRadius:14))
                        }.buttonStyle(.plain)
                    }
                }
            }
            if store.value.folders.contains(where:{ $0.id == initial.id }) {
                Button("Удалить папку, оставить чаты",role:.destructive) {
                    if store.edit({ $0.folders.removeAll { $0.id == initial.id } }) { close() }
                }
            }
            if let error = store.issue { Text(error).font(.footnote).foregroundStyle(Color.red) }
        }.padding(20).onAppear { if !initialized { draft = initial; initialized = true } }
    }
}

struct NXEntryEditor: View {
    let store: NXDaily
    let initialText: String
    let chat: String?
    let reply: String?
    let kind: NXEntry.Kind
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var when = Date().addingTimeInterval(3600)
    @State private var text = ""
    @State private var tag = ""
    @State private var taskItem = false
    @State private var initialized = false
    private var heading: String {
        if kind == .send { return "Отправить позже" }
        return kind == .reminder ? "Напомнить" : "Моя заметка"
    }
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                HStack {
                    Text(heading).font(.title2.bold())
                    Spacer()
                    Button("Отмена") { dismiss() }
                }
                TextField("Текст",text:$text,axis:.vertical).lineLimit(7).textFieldStyle(.roundedBorder)
                if kind == .note {
                    Toggle("Задача с галочкой",isOn:$taskItem)
                    TextField("Метка, например «Работа»",text:$tag).textFieldStyle(.roundedBorder)
                } else {
                    DatePicker("Когда",selection:$when,displayedComponents:[.date,.hourAndMinute])
                    HStack {
                        Button("Через час") { when = Date().addingTimeInterval(3600) }
                        Spacer()
                        Button("Завтра в 9:00") {
                            let day = Calendar.current.date(byAdding:.day,value:1,to:Date()) ?? Date()
                            when = Calendar.current.date(bySettingHour:9,minute:0,second:0,of:day) ?? day
                        }
                    }
                    Text(kind == .send ? "Для отправки откройте Nexus на этом устройстве. Если приложение закрыто, сообщение дождётся запуска." : "Напоминание появится в Nexus. Системное уведомление может прийти позже из-за настроек устройства.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let error = store.issue { Text(error).font(.caption).foregroundStyle(Color.red) }
                Button {
                    let clean = text.trimmingCharacters(in:.whitespacesAndNewlines)
                    if kind != .note && when <= Date() { return }
                    let entry = NXEntry(kind:taskItem ? .task : kind,text:clean,chat:chat,reply:reply,date:kind == .note ? nil : when,tag:String(tag.prefix(32)))
                    if store.add(entry) { saved() }
                } label: {
                    Text(kind == .send ? "Запланировать" : "Сохранить").font(.headline).frame(maxWidth:.infinity,minHeight:44)
                }.buttonStyle(.borderedProminent)
                .disabled(text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || (kind != .note && when <= Date()))
            }.padding(20)
        }.onAppear {
            guard !initialized else { return }
            text = initialText
            initialized = true
        }
    }
}

struct NXDelayBar: View {
    let store: NXDaily
    let chat: String
    let restore: (String) -> Void
    var body: some View {
        if let item = store.value.entries.first(where: { $0.kind == .send && $0.chat == chat && $0.shortDelay && $0.claimed != true }) {
            HStack {
                Image(systemName:"clock")
                Text(item.text).font(.subheadline).lineLimit(1)
                Spacer()
                Button("Отменить") {
                    if store.remove(item) { restore(item.text) }
                }.font(.subheadline.bold())
            }.padding(12)
        }
    }
}

struct NXDailyNotice: View {
    let store: NXDaily
    var body: some View {
        VStack {
            if let item = store.notice {
                HStack(spacing:12) {
                    Image(systemName:"bell")
                    Text(item.text).lineLimit(3).font(.subheadline)
                    Spacer()
                    Button("Готово") {
                        store.complete(item)
                    }
                }.padding().background(Color.gray.opacity(0.18),in:RoundedRectangle(cornerRadius:18)).background(.background,in:RoundedRectangle(cornerRadius:18)).padding(12)
            }
            Spacer()
        }
    }
}

struct NXTimers: View {
    private struct Policy: Codable { let days: Int }
    let api: APIClient
    let chats:[NXDailyChat]
    let accent:Color
    @Environment(\.dismiss) private var dismiss
    @State private var target:NXDailyChat?
    @State private var current:Int?
    @State private var proposed:Int?
    @State private var failed = false
    @State private var saving = false
    @State private var search = ""
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Text("Автоудаление").font(.title2.bold())
                Spacer()
                Button("Готово") { dismiss() }.disabled(saving)
            }
            Text("Только для ваших новых сообщений. По истечении срока Nexus удалит их из чата у всех. Уже сохранённые копии останутся у получателей.")
                .font(.footnote).foregroundStyle(.secondary)
            if let chat = target {
                Button {
                    target = nil; current = nil; proposed = nil; failed = false
                } label: { Label(chat.title,systemImage:"chevron.left") }.disabled(saving)
                if let days = current {
                    ForEach([0,1,7,30],id: \.self) { n in
                        Button { proposed = n } label: {
                            HStack {
                                Text(label(n))
                                Spacer()
                                Image(systemName:(proposed ?? days) == n ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(accent)
                            }.padding(14).background(accent.opacity(0.08),in:RoundedRectangle(cornerRadius:16))
                        }.buttonStyle(.plain).disabled(saving)
                    }
                    Text("Изменение срока не отменяет уже назначенное удаление.").font(.footnote).foregroundStyle(.secondary)
                    if let n = proposed, n != days {
                        Button {
                            saving = true
                            Task { await update(chat,days:n) }
                        } label: {
                            Text(saving ? "Сохраняем…" : "Применить").frame(maxWidth:.infinity,minHeight:36)
                        }.buttonStyle(.borderedProminent).disabled(saving)
                    }
                } else if !failed { ProgressView() }
                if failed {
                    Text("Не удалось проверить таймер на сервере.").foregroundStyle(Color.red)
                    Button("Обновить") { Task { await update(chat,days:nil) } }
                }
                Spacer()
            } else {
                TextField("Найти чат",text:$search).textFieldStyle(.roundedBorder)
                ScrollView {
                    VStack(spacing:6) {
                        ForEach(chats.filter { search.isEmpty || $0.title.lowercased().contains(search.lowercased()) }) { chat in
                            Button { target = chat } label: {
                                HStack {
                                    Text(chat.title).lineLimit(1)
                                    Spacer()
                                    Image(systemName:"chevron.right").foregroundStyle(accent)
                                }.padding(14).background(accent.opacity(0.06),in:RoundedRectangle(cornerRadius:16))
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        }.padding(20).tint(accent).task(id:target?.id) {
            if let chat = target { await update(chat,days:nil) }
        }
    }

    private func label(_ n:Int) -> String {
        switch n { case 1:return "Через сутки";case 7:return "Через неделю";case 30:return "Через 30 дней";default:return "Выключено" }
    }
    @MainActor private func update(_ chat:NXDailyChat,days:Int?) async {
        failed = false
        defer { saving = false }
        do {
            let path = "/v1/chats/" + chat.id + "/outgoing-timer"
            let response:Policy = try await api.request(days == nil ? "GET" : "PUT",path,body:days.map { Policy(days:$0) })
            guard !Task.isCancelled, target?.id == chat.id else { return }
            guard [0,1,7,30].contains(response.days),days == nil || days == response.days else { failed = true;return }
            current = response.days
            proposed = nil
        } catch { if target?.id == chat.id && !Task.isCancelled { failed = true } }
    }
}
