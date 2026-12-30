import Foundation
import SwiftUI
#if canImport(NexusCore)
import NexusCore
#endif

struct NXDownload: Sendable {
    let path: URL
    let chat: String
    let category: String

    static func category(_ media:NXMedia) -> String {
        switch media.kind {
        case .voice: return "Голосовые"
        case .videoNote: return "Кружки"
        case .photo: return "Фото"
        case .audio: return "Аудио"
        case .video: return "Видео"
        case .sticker: return "Стикеры"
        case .document: return "Документы"
        }
    }

    struct Stats: Sendable {
        var total:Int64 = 0
        var byChat:[String:Int64] = [:]
        var byKind:[String:Int64] = [:]
        var failed = false
    }

    // Only pass URLs produced by the media cache, never an attachment's
    // display name, localPath or a path read from a notification.
    static func scan(_ files:[NXDownload], purge:Bool = false, before:Date? = nil,
                     chat:String? = nil, kind:String? = nil) -> Stats {
        var stats = Stats()
        var seen = Set<URL>()
        for file in files {
            if Task.isCancelled { break }
            let url = file.path
            guard url.isFileURL, seen.insert(url).inserted,
                  let attrs = try? FileManager.default.attributesOfItem(atPath:url.path),
                  attrs[.type] as? FileAttributeType == .typeRegular else { continue }
            let old = before.map { cutoff in (attrs[.modificationDate] as? Date ?? .distantFuture) < cutoff } ?? true
            if purge && old && (chat == nil || file.chat == chat) && (kind == nil || file.category == kind) {
                do { try FileManager.default.removeItem(at:url); continue }
                catch { stats.failed = true }
            }
            let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            stats.total += bytes
            stats.byChat[file.chat,default:0] += bytes
            stats.byKind[file.category,default:0] += bytes
        }
        return stats
    }

    static func days(_ owner:String) -> Int {
        let n = UserDefaults.standard.integer(forKey:"media-retention-days."+owner)
        return [7,30,90].contains(n) ? n : 0
    }

    @MainActor static func maintain(owner:String, files:()->[NXDownload]) async {
        let age = days(owner)
        guard age > 0 else { return }
        let key = "media-retention-scan."+owner
        let now = Date()
        guard now.timeIntervalSince1970 - UserDefaults.standard.double(forKey:key) >= 86400 else { return }
        let list = files()
        guard !list.isEmpty,!Task.isCancelled else { return }
        let cutoff = now.addingTimeInterval(-Double(age)*86400)
        let result = await Task.detached(priority:.utility) { scan(list,purge:true,before:cutoff) }.value
        if !result.failed { UserDefaults.standard.set(now.timeIntervalSince1970,forKey:key) }
    }
}

struct NXStoragePanel: View {
    let owner:String
    let titles:[String:String]
    let accent:Color
    let files: @MainActor () -> [NXDownload]
    @Environment(\.nxTools) private var p
    @State private var stats = NXDownload.Stats()
    @State private var selectedChat:String?
    @State private var selectedKind:String?
    @State private var confirm = false
    @State private var busy = true
    @State private var days = 0
    @State private var pendingDays:Int?
    private func size(_ bytes:Int64) -> String {
        if bytes < 1024 { return String(bytes) + " Б" }
        if bytes < 1048576 { return String(bytes/1024) + " КБ" }
        return String(format:"%.1f МБ",Double(bytes)/1048576)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            VStack(spacing: 6) {
                Image(systemName: "arrow.down.circle").font(.title2).foregroundStyle(accent)
                if busy { ProgressView() } else { Text(size(stats.total)).font(.title.bold()).foregroundStyle(p.text) }
                Text("Полученные вложения").font(.subheadline).foregroundStyle(p.toolSecondary)
            }.padding(16).frame(maxWidth: .infinity).background(p.card, in: RoundedRectangle(cornerRadius: 18))
            Text("Только локальные копии из доступной истории. Сообщения, черновики и исходящие файлы сохранятся. Если срок хранения на сервере истёк, скачать файл снова не получится.").font(.footnote).foregroundStyle(p.toolSecondary)
            if stats.failed { Text("Не все файлы удалось удалить.").foregroundStyle(Color.red) }
            if confirm {
                Text("Удалить копии · " + (selectedChat.flatMap { titles[$0] } ?? selectedKind ?? (selectedChat == nil ? "Все вложения" : "Выбранный чат"))).font(.headline)
                HStack {
                    Button("Отмена") { confirm = false }
                    Spacer()
                    Button("Удалить копии") { Task { await scan(true) } }.foregroundStyle(Color.red)
                }.disabled(busy)
            } else {
                if stats.total > 0 {
                    row("Все вложения",stats.total,nil,nil)
                    Text("По типу").font(.headline)
                    ForEach(stats.byKind.keys.sorted(),id: \.self) { key in
                        row(key,stats.byKind[key] ?? 0,nil,key)
                    }
                    Text("По чатам").font(.headline)
                    ForEach(stats.byChat.keys.sorted { (stats.byChat[$0] ?? 0) > (stats.byChat[$1] ?? 0) },id: \.self) { key in
                        row(titles[key] ?? "Чат",stats.byChat[key] ?? 0,key,nil)
                    }
                }
                Text("Автоочистка").font(.headline)
                Text("При открытии Nexus удалять загруженные копии старше выбранного срока. Возраст считается со дня загрузки.").font(.footnote).foregroundStyle(p.toolSecondary)
                NXToolTabs(titles: ["Выкл.", "7 дн.", "30 дн.", "90 дн."], selected: [0,7,30,90].firstIndex(of: days) ?? 0) { i in
                    let n = [0,7,30,90][i]
                    if n == 0 { setDays(0) } else if n != days { pendingDays = n } else { pendingDays = nil }
                }.disabled(busy)
                if let n = pendingDays {
                    Text("Удалять вложения старше " + String(n) + " дней?").font(.subheadline)
                    HStack {
                        Button("Отмена") { pendingDays = nil }
                        Spacer()
                        Button("Включить") { setDays(n) }.foregroundStyle(Color.red)
                    }
                }
            }
        }.task(id:owner) { days = NXDownload.days(owner); await scan(false) }
    }
    private func row(_ title:String,_ bytes:Int64,_ chat:String?,_ kind:String?) -> some View {
        Button {
            pendingDays = nil; selectedChat = chat; selectedKind = kind; confirm = true
        } label: {
            HStack {
                Text(title).lineLimit(1)
                Spacer()
                Text(size(bytes)).font(.subheadline).foregroundStyle(p.toolSecondary)
                Image(systemName:"trash").foregroundStyle(p.toolSecondary)
            }.padding(14).frame(minHeight:52).foregroundStyle(p.text).background(p.card,in:RoundedRectangle(cornerRadius:16))
        }.buttonStyle(.plain).disabled(busy)
    }
    private func setDays(_ n:Int) {
        days = n;pendingDays = nil
        UserDefaults.standard.set(n,forKey:"media-retention-days."+owner)
        UserDefaults.standard.removeObject(forKey:"media-retention-scan."+owner)
    }
    @MainActor private func scan(_ purge:Bool) async {
        guard !owner.isEmpty else { return }
        busy = true
        let list = files(),chat = selectedChat,kind = selectedKind
        stats = await Task.detached(priority:.utility) { NXDownload.scan(list,purge:purge,chat:chat,kind:kind) }.value
        busy = false;confirm = false
    }
}
