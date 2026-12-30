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
    @Environment(\.nxTools) private var p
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
                    }.padding(.horizontal,12).frame(minHeight:36).background(accent.opacity(0.10),in:Capsule()).frame(minHeight:44)
                }
                if !store.value.folders.isEmpty {
                    pill("Все",nil)
                    ForEach(store.value.folders) { item in pill(item.name,item.id) }
                }
            }.font(.system(size:14,weight:.semibold)).foregroundStyle(p.text)
             .buttonStyle(.plain).padding(.horizontal,16).padding(.vertical,2)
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
            Text(text).lineLimit(1).padding(.horizontal,15).frame(minHeight:36)
                .foregroundStyle(selected == id ? p.accentText : p.text)
                .background(selected == id ? p.accentSolid : accent.opacity(0.09),in:Capsule()).frame(minHeight:44)
        }
    }
}

struct NXDaybook: View {
    let store: NXDaily
    let chats: [NXDailyChat]
    let accent: Color
    let close: () -> Void
    @State var page = 0
    @State private var folder: NXFolder?
    @State private var writing = false
    @State private var timers = false
    @State private var filter = ""
    private let pages = ["Папки","Заметки","Позже"]
    @Environment(\.nxTools) private var p
    @State private var removing: NXEntry?
    @State private var confirmRemoval = false
    @State private var showSync = false

    var body: some View {
        VStack(spacing: 12) {
            NXToolHeader(title: "Мои дела", close: close)
            NXToolTabs(titles: pages, selected: page) { page = $0 }
            if let error = store.issue { Text(error).font(.footnote).foregroundStyle(Color.red) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if page == 0 { folders }
                    else { journal }
                    if page != 2 && store.adapter != nil { syncControls }
                }.padding(.vertical, 4)
            }.id(page)
        }.padding(16).background(p.bg).tint(accent)
        .alert(removing?.kind == .send ? "Убрать из очереди?" : "Удалить запись?", isPresented: $confirmRemoval) {
            Button("Удалить", role: .destructive) {
                if let removing { store.remove(removing) }
                removing = nil
            }
            Button("Отмена", role: .cancel) { removing = nil }
        } message: {
            Text(removing?.kind == .send ? "Это не отменит уже начатую отправку." : "Восстановить запись не получится.")
        }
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
    @ViewBuilder private var folders: some View {
        let availableIDs = Set(chats.map { $0.id })
        NXToolAction(title: "Создать папку", icon: "plus", primary: true) {
            folder = NXFolder(name: "", chats: [])
        }
        if store.value.folders.isEmpty {
            NXToolEmpty(icon: "folder", title: "Чаты по папкам", hint: "Разделите работу и личные беседы. Один чат может входить в несколько папок.")
        } else {
            ForEach(store.value.folders) { item in
                Button { folder = item } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "folder").foregroundStyle(p.accentText)
                            .frame(width: 34, height: 34).background(p.accentSolid, in: RoundedRectangle(cornerRadius: 10))
                        Text(item.name).font(.body).foregroundStyle(p.text).lineLimit(2)
                        Spacer(minLength: 0)
                        Text(String(item.chats.filter { availableIDs.contains($0) }.count)).font(.subheadline)
                        Image(systemName: "chevron.right").font(.footnote.bold())
                    }.foregroundStyle(p.toolSecondary).padding(12).background(p.card, in: RoundedRectangle(cornerRadius: 16))
                }.buttonStyle(.plain)
            }
        }
    }



    @ViewBuilder private var journal: some View {
        if page == 1 {
            NXToolSearch(hint: "Текст или метка", query: $filter)
            NXToolAction(title: "Новая заметка", icon: "plus", primary: true) { writing = true }
        } else {
            VStack(spacing: 0) {
                Toggle("5 секунд на отмену", isOn: Binding(get: { store.value.delay }, set: { flag in
                    store.edit { $0.delay = flag }
                })).frame(minHeight: 52)
                if store.adapter != nil {
                    Divider()
                    Button { timers = true } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "clock")
                            Text("Автоудаление")
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(p.toolSecondary)
                        }.frame(minHeight: 52)
                    }.buttonStyle(.plain)
                }
            }.foregroundStyle(p.text).padding(.horizontal, 14).padding(.vertical, 4)
                .background(p.card, in: RoundedRectangle(cornerRadius: 18))
            NXToolHint(icon: "clock", text: "Отмена доступна для обычного текста в существующих чатах. Для отложенной отправки откройте Nexus на этом устройстве.")
        }
        let visible = entries
        if visible.isEmpty {
            if page == 2 {
                NXToolEmpty(icon: "bell", title: "Планов пока нет", hint: "Нажмите на часы в чате для отправки позже или удерживайте сообщение и выберите «Напомнить».")
            } else if !filter.isEmpty {
                NXToolEmpty(icon: "magnifyingglass", title: "Ничего не найдено", hint: "Попробуйте другое слово или метку.")
            } else {
                NXToolEmpty(icon: "pencil", title: "Заметки и задачи", hint: "Запишите идею или удерживайте сообщение в чате и выберите «В заметки».")
            }
        } else {
            ForEach(visible) { entry in row(entry) }
        }
    }

    private var syncControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Button { showSync.toggle() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                    Text("Синхронизация").font(.subheadline.bold())
                    Spacer()
                    Image(systemName: showSync ? "chevron.up" : "chevron.down")
                }.frame(minHeight: 44).foregroundStyle(p.toolSecondary)
            }.buttonStyle(.plain)
            if showSync {
                Text("Папки, заметки, задачи и черновики передаются в зашифрованном виде. Запустите обмен на каждом устройстве. Очередь и напоминания остаются здесь.")
                    .font(.footnote).foregroundStyle(p.toolSecondary)
                NXToolAction(title: store.syncing ? "Синхронизация…" : "Синхронизировать", icon: "arrow.clockwise") {
                    Task { await store.synchronize() }
                }.disabled(store.syncing)
                if !store.syncResult.isEmpty { Text(store.syncResult).font(.footnote).foregroundStyle(p.text) }
            }
        }.padding(.top, 8)
    }

    private var entries: [NXEntry] {
        let list = store.value.entries.filter { item in
            let personal = item.kind == .task || item.kind == .note
            if page == 2 { return !personal }
            return personal && (filter.isEmpty || (item.text + " #" + item.tag).lowercased().contains(filter.lowercased()))
        }
        if page == 1 { return list }
        return list.sorted { ($0.date ?? .distantFuture) < ($1.date ?? .distantFuture) }
    }
    private func row(_ entry:NXEntry) -> some View {
        HStack(alignment:.top,spacing:4) {
            if entry.kind == .task || entry.kind == .reminder {
                Button {
                    if entry.kind == .reminder && !entry.done { store.complete(entry); return }
                    store.edit { value in
                        if let index = value.entries.firstIndex(where:{ $0.id == entry.id }) { value.entries[index].done.toggle() }
                    }
                } label: { Image(systemName:entry.done ? "checkmark.circle.fill" : "circle").font(.title2).frame(width:44,height:44) }.buttonStyle(.plain)
                .accessibilityLabel(Text(entry.done ? "Вернуть" : "Выполнено"))
            }
            VStack(alignment:.leading,spacing:6) {
                if let when = entry.date {
                    Text((entry.kind == .send ? "Отправка" : "Напоминание") + " · " + NXLocalDate.label(when))
                        .font(.caption.bold()).foregroundStyle(p.toolSecondary)
                }
                if let id = entry.chat, let title = chats.first(where:{$0.id == id})?.title {
                    Text(title).font(.caption.bold())
                }
                Text(entry.text).foregroundStyle(entry.done ? p.toolSecondary : p.text)
                if entry.claimed == true {
                    Label("Проверьте отправку в чате. Автоповтор отключён.", systemImage: "exclamationmark.circle").font(.caption.bold()).foregroundStyle(p.text)
                }
                if !entry.tag.isEmpty {
                    Text("#" + entry.tag).font(.caption.bold())
                        .padding(.horizontal,9).padding(.vertical,5).foregroundStyle(p.text).background(accent.opacity(0.12),in:Capsule())
                }
            }.frame(maxWidth:.infinity, alignment:.leading).padding(.vertical,12)
            Button { removing = entry; confirmRemoval = true } label: {
                Image(systemName:"trash").foregroundStyle(p.toolSecondary).frame(width:44,height:44)
            }.buttonStyle(.plain).accessibilityLabel(Text(entry.kind == .send ? "Убрать из очереди" : "Удалить"))
        }.padding(.leading,entry.kind == .task || entry.kind == .reminder ? 2 : 14)
         .padding(.trailing,2).padding(.vertical,4).foregroundStyle(p.text).background(p.card,in:RoundedRectangle(cornerRadius:16))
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
    @Environment(\.nxTools) private var p
    @State private var search = ""
    @State private var confirm = false
    private var duplicate: Bool {
        store.value.folders.contains { $0.id != draft.id && $0.name.lowercased() == name.lowercased() }
    }
    private var existing: Bool { store.value.folders.contains { $0.id == initial.id } }

    var body: some View {
        VStack(spacing: 12) {
            NXToolHeader(title: existing ? "Папка" : "Новая папка", action: "Отмена", close: close)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    TextField("Название папки", text: $draft.name).textFieldStyle(.plain).padding(14)
                        .background(p.card, in: RoundedRectangle(cornerRadius: 16))
                    if name.count > 30 || duplicate {
                        Text(duplicate ? "Папка уже существует" : "До 30 символов").font(.footnote).foregroundStyle(Color.red)
                    }
                    Text("Выбрано чатов · " + String(draft.chats.count)).font(.subheadline.bold()).padding(.top, 6)
                    if chats.count > 6 { NXToolSearch(hint: "Найти чат", query: $search) }
                    let visible = chats.filter { search.isEmpty || $0.title.lowercased().contains(search.lowercased()) }
                    if visible.isEmpty {
                        Text(chats.isEmpty ? "Сначала начните переписку" : "Чаты не найдены").foregroundStyle(p.toolSecondary)
                    }
                    ForEach(visible) { chat in
                        Button {
                            if draft.chats.contains(chat.id) { draft.chats.removeAll { $0 == chat.id } }
                            else { draft.chats.append(chat.id) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: draft.chats.contains(chat.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3).foregroundStyle(draft.chats.contains(chat.id) ? accent : p.toolSecondary)
                                Text(chat.title).lineLimit(2)
                                Spacer(minLength: 0)
                            }.padding(.horizontal, 14).frame(minHeight: 52).background(p.card, in: RoundedRectangle(cornerRadius: 16))
                        }.buttonStyle(.plain)
                    }
                    if existing {
                        Button { confirm = true } label: {
                            Label("Удалить папку", systemImage: "trash").frame(maxWidth: .infinity, minHeight: 48)
                                .foregroundStyle(Color.red)
                        }.buttonStyle(.plain)
                    }
                }
            }
            if let error = store.issue { Text(error).font(.footnote).foregroundStyle(Color.red) }
            NXToolAction(title: "Сохранить", icon: "checkmark", primary: true) {
                draft.name = name
                if store.edit({ data in
                    if let i = data.folders.firstIndex(where: { $0.id == draft.id }) { data.folders[i] = draft }
                    else { data.folders.append(draft) }
                }) { close() }
            }.disabled(name.isEmpty || name.count > 30 || draft.chats.isEmpty || duplicate)
        }.foregroundStyle(p.text).padding(16).background(p.bg).tint(accent)
        .onAppear { if !initialized { draft = initial; initialized = true } }
        .alert("Удалить папку?", isPresented: $confirm) {
            Button("Удалить", role: .destructive) {
                if store.edit({ $0.folders.removeAll { $0.id == initial.id } }) { close() }
            }
            Button("Отмена", role: .cancel) {}
        } message: { Text("Все чаты сохранятся.") }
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
    private var cleanTag: String {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var heading: String {
        if kind == .send { return "Отправить позже" }
        return kind == .reminder ? "Напомнить" : (taskItem ? "Новая задача" : "Новая заметка")
    }
    @Environment(\.nxTools) private var p
    @State private var stale = false

    var body: some View {
        VStack(spacing: 12) {
            NXToolHeader(title: heading, action: "Отмена") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if kind == .note {
                        NXToolTabs(titles: ["Заметка", "Задача"], selected: taskItem ? 1 : 0) { taskItem = $0 == 1 }
                    }
                    TextField(kind == .send ? "Сообщение" : "Введите текст", text: $text, axis: .vertical)
                        .lineLimit(7).textFieldStyle(.plain).padding(14)
                        .frame(maxWidth: .infinity, minHeight: kind == .note ? 100 : 76, alignment: .topLeading)
                        .background(p.card, in: RoundedRectangle(cornerRadius: 18))
                    if kind == .note {
                        HStack(spacing: 10) {
                            Text("#").foregroundStyle(p.toolSecondary)
                            TextField("Метка", text: $tag).textFieldStyle(.plain)
                        }.padding(14).background(p.card, in: RoundedRectangle(cornerRadius: 16))
                        if cleanTag.count > 32 { Text("Метка до 32 символов").font(.footnote).foregroundStyle(Color.red) }
                    } else { schedule }
                    if let error = store.issue { Text(error).font(.footnote).foregroundStyle(Color.red) }
                }.padding(.vertical, 4)
            }
            if stale { Text("Выберите время в будущем").font(.footnote).foregroundStyle(Color.red) }
            NXToolAction(title: kind == .send ? "Запланировать" : "Сохранить",
                         icon: kind == .send ? "clock" : "checkmark", primary: true) {
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if kind != .note && when <= Date() { stale = true; return }
                let entry = NXEntry(kind: taskItem ? .task : kind, text: clean, chat: chat, reply: reply,
                                    date: kind == .note ? nil : when, tag: cleanTag)
                if store.add(entry) { saved() }
            }.disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || cleanTag.count > 32 || stale)
        }.padding(16).foregroundStyle(p.text).background(p.bg).tint(p.accent)
        .onChange(of: when) { _, value in stale = value <= Date() }
        .onAppear {
            guard !initialized else { return }
            text = initialText
            initialized = true
        }
    }

    private var schedule: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 6) {
                DatePicker("Дата", selection: $when, displayedComponents: [.date]).frame(minHeight: 46)
                Divider()
                DatePicker("Время", selection: $when, displayedComponents: [.hourAndMinute]).frame(minHeight: 46)
            }.padding(12).background(p.card, in: RoundedRectangle(cornerRadius: 18))
            HStack(spacing: 8) {
                shortcut("Через час") { when = Date().addingTimeInterval(3600) }
                shortcut("Завтра в 9:00") {
                    let day = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
                    when = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
                }
            }
            NXToolHint(icon: kind == .send ? "clock" : "bell",
                       text: kind == .send ? "Для отправки откройте Nexus на этом устройстве." : "Напомним в Nexus. Уведомление может прийти позже.")
        }
    }

    private func shortcut(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.subheadline.bold()).multilineTextAlignment(.center)
                .padding(.horizontal, 4).frame(maxWidth: .infinity, minHeight: 46)
                .background(p.accent.opacity(0.11), in: Capsule())
        }.buttonStyle(.plain)
    }
}

struct NXDelayBar: View {
    let store: NXDaily
    let chat: String
    let restore: (String) -> Void
    @Environment(\.nxTools) private var p
    var body: some View {
        if let item = store.value.entries.first(where: { $0.kind == .send && $0.chat == chat && $0.shortDelay && $0.claimed != true }) {
            HStack {
                Image(systemName:"clock")
                Text(item.text).font(.subheadline).lineLimit(1).frame(maxWidth:.infinity,alignment:.leading)
                Button("Отменить") {
                    if store.remove(item) { restore(item.text) }
                }.font(.subheadline.bold()).frame(minHeight:44)
            }.foregroundStyle(p.text).padding(.horizontal,14).background(p.card,in:RoundedRectangle(cornerRadius:16)).padding(.horizontal,12)
        }
    }
}

struct NXDailyNotice: View {
    @Environment(\.nxTools) private var p
    let store: NXDaily
    var body: some View {
        VStack {
            if let item = store.notice {
                HStack(spacing:12) {
                    Image(systemName:"bell")
                    Text(item.text).lineLimit(3).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Готово") {
                        store.complete(item)
                    }.font(.subheadline.bold()).frame(minHeight: 44)
                }.padding(14).foregroundStyle(p.text).background(p.card,in:RoundedRectangle(cornerRadius:18)).shadow(color:Color.black.opacity(0.14),radius:8,y:3).padding(12)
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
    @Environment(\.nxTools) private var p
    var body: some View {
        VStack(spacing: 12) {
            NXToolHeader(title: "Автоудаление") { dismiss() }.disabled(saving)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    NXToolHint(icon: "clock", text: "Только ваши новые сообщения будут удалены из чата у всех. Уже сохранённые копии останутся у получателей.")
                    if let chat = target { policy(chat) }
                    else {
                        NXToolSearch(hint: "Найти чат", query: $search)
                        let results = chats.filter { search.isEmpty || $0.title.lowercased().contains(search.lowercased()) }
                        if results.isEmpty {
                            NXToolEmpty(icon: "magnifyingglass", title: "Чаты не найдены", hint: search.isEmpty ? "Для настройки нужен обычный чат." : "Попробуйте другое название.")
                        }
                        ForEach(results) { chat in
                            Button { target = chat } label: {
                                HStack {
                                    Text(chat.title).lineLimit(2)
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(p.toolSecondary)
                                }.padding(.horizontal, 14).frame(minHeight: 52).background(p.card, in: RoundedRectangle(cornerRadius: 16))
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }.id(target?.id)
        }.foregroundStyle(p.text).padding(16).background(p.bg).tint(accent).task(id: target?.id) {
            if let chat = target { await update(chat, days: nil) }
        }
    }

    @ViewBuilder private func policy(_ chat: NXDailyChat) -> some View {
        Button {
            target = nil; current = nil; proposed = nil; failed = false
        } label: {
            Label(chat.title, systemImage: "chevron.left").font(.headline).lineLimit(2).frame(minHeight: 44)
        }.buttonStyle(.plain).disabled(saving)
        if let days = current {
            ForEach([0,1,7,30], id: \.self) { n in
                Button { proposed = n } label: {
                    HStack {
                        Text(label(n))
                        Spacer()
                        Image(systemName: (proposed ?? days) == n ? "checkmark.circle.fill" : "circle")
                            .font(.title3).foregroundStyle((proposed ?? days) == n ? accent : p.toolSecondary)
                    }.padding(.horizontal, 14).frame(minHeight: 52).background(p.card, in: RoundedRectangle(cornerRadius: 16))
                }.buttonStyle(.plain).disabled(saving)
            }
            Text("Новый срок не отменит уже назначенное удаление.").font(.footnote).foregroundStyle(p.toolSecondary)
            if let n = proposed, n != days {
                NXToolAction(title: saving ? "Сохраняем…" : "Применить", icon: "checkmark", primary: true) {
                    saving = true
                    Task { await update(chat, days: n) }
                }.disabled(saving)
            }
        } else if !failed { ProgressView() }
        if failed {
            NXToolHint(icon: "exclamationmark.circle", text: "Не удалось проверить таймер. Проверьте подключение и поддержку функции на сервере.")
            NXToolAction(title: "Повторить", icon: "arrow.clockwise") {
                Task { await update(chat, days: nil) }
            }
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
