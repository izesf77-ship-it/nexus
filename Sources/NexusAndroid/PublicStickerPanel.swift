import Foundation
import SwiftUI
#if canImport(NexusCore)
import NexusCore
#endif
#if os(Android)
import SkipFuse
#endif

struct NXStickerSurface: View {
    let bytes: Data
    let size: CGFloat
    @AppStorage("nexus.animations") private var animations = true
    #if os(Android)
    @Environment(\.scenePhase) private var phase
    @State private var rendered: Data?
    private static let bridge: AnyDynamicObject? = try? AnyDynamicObject(forStaticsOfClassName:"nexus.android.StickerBridge")
    var body: some View {
        Group {
            if let img = NXImageTools.image(from:rendered ?? bytes) {
                img.resizable().scaledToFit()
            } else { Color.clear }
        }.frame(width:size,height:size)
        .task(id: phase == .active && animations) {
            guard phase == .active, animations, bytes.starts(with: Data("RIFF".utf8)), let bridge=Self.bridge else { return }
            let key=UUID().uuidString
            let started:Bool? = try? bridge.startWebp(key,bytes.base64EncodedString(),min(320,Int(size*2)))
            guard started==true else { return }
            defer { let _:Bool? = try? bridge.stopWebp(key) }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds:50_000_000) } catch { return }
                let frame:String? = try? bridge.readWebp(key)
                if let frame, !frame.isEmpty,let next=Data(base64Encoded:frame) { rendered=next }
            }
        }
    }
    #elseif canImport(NexusCore)
    // Skip also compiles an Apple host pass without the iOS app target.
    var body: some View {
        Group {
            if let img = NXImageTools.image(from:bytes) { img.resizable().scaledToFit() }
            else { Color.clear }
        }.frame(width:size,height:size)
    }
    #else
    var body: some View { NXStickerRasterView(data:bytes,size:size,play:animations) }
    #endif
}

struct NXPublicTile: View {
    let library:NXPublicLibrary
    let item:NXPublicSticker
    let size:CGFloat
    let play:Bool
    @State private var bytes:Data?
    var body: some View {
        Group {
            if let bytes { NXStickerSurface(bytes:bytes,size:size).id(item.id + String(bytes.count)) }
            else { Text(item.emoji.first ?? "✨").font(.system(size:size*0.52)) }
        }.frame(width:size,height:size)
        .task(id:item.sha256+String(play)) {
            do {
                let png=try await library.asset(item,preview:true)
                guard !Task.isCancelled else { return }
                bytes=png
                if play && item.format=="webp" {
                    let webp=try await library.asset(item,preview:false)
                    if !Task.isCancelled { bytes=webp }
                }
            } catch {}
        }
    }
}

struct NXPublicStickerPanel: View {
    let library:NXPublicLibrary
    let initial:String?
    let accent, ink, muted, background, field:Color
    let personal:()->Void
    let emoji:(String)->Void
    let send:(Data,NXStickerPackRef)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var catalog=NXPublicCatalog()
    @State private var prefs=NXPublicPrefs()
    @State private var recent:[String]=[]
    @State private var tab="Стикеры"
    @State private var selected="Каталог"
    @State private var category="Все"
    @State private var query=""
    @State private var notice=""
    @State private var busy=false
    @State private var ready=false
    @State private var preview:NXPublicSticker?
    @State private var info=false
    @State private var reload=0

    private var packs:[NXPublicPack] { catalog.packs }
    private var current:NXPublicPack? { packs.first { $0.id==selected } }
    private var term:String { query.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var installed:[NXPublicPack] {
        let rank=prefs.order + prefs.installed.filter { !prefs.order.contains($0) }
        return rank.compactMap { id in packs.first { $0.id==id && prefs.installed.contains(id) } }
    }
    private var categories:[String] {
        ["Все"]+Set(packs.map(\.category)).sorted()
    }
    private var matches:[NXPublicSticker] {
        let all=packs.flatMap(\.stickers)
        if !term.isEmpty { return all.filter { (tab != "GIF" || $0.format=="webp") && $0.matches(term) } }
        if tab=="GIF" { return all.filter { $0.format=="webp" } }
        if let current { return current.stickers }
        let lookup = Dictionary(uniqueKeysWithValues:all.map { ($0.id,$0) })
        return (selected=="Недавние" ? recent : prefs.favorites).compactMap { lookup[$0] }
    }

    var body: some View {
        VStack(spacing:8) {
            HStack(spacing:4) {
                ForEach(["Эмодзи","Стикеры","GIF"],id:\.self) { name in
                    pill(name,tab==name) { tab=name;query="";selected="Каталог" }
                }
                Spacer()
                Button { dismiss() } label: { Image(systemName:"xmark").frame(width:38,height:42).foregroundStyle(muted) }
                    .accessibilityLabel("Закрыть")
            }.padding(.horizontal,12)
            if tab=="Эмодзи" {
                ScrollView {
                    LazyVStack(spacing:12) {
                        ForEach(["😀😃😄😁😆😅","😂🤣🥲😊😇🙂","🙃😉😍🥰😘😜","🤪😎🥳🤩🧐🤓","😢😭😡🥺😴🤔","👍👎👏🙌🙏🤝","💜❤️💔💕🔥✨","🐱🐶🐹🐰🦊🐻","☕🍕🍰🍉🍓🍿","🌞🌙⭐🌈🎉🚀"],id:\.self) { line in
                            HStack {
                                ForEach(line.map { String($0) },id:\.self) { icon in
                                    Button { emoji(icon);dismiss() } label: {
                                        Text(icon).font(.system(size:29)).frame(maxWidth:.infinity,minHeight:44)
                                    }
                                }
                            }
                        }
                    }.padding(16)
                }
            } else {
                search
                if tab=="Стикеры" { strip }
                if !notice.isEmpty {
                    Button { reload+=1 } label: {
                        Text(notice).font(.caption).foregroundStyle(muted).padding(.horizontal,14)
                    }
                }
                if busy { ProgressView() }
                if selected=="Каталог" && term.isEmpty && tab=="Стикеры" { catalogBody }
                else { results }
            }
        }
        .buttonStyle(.plain)
        .padding(.top,10)
        .background(background)
        .foregroundStyle(ink)
        .task(id:reload) { await refresh() }
        .sheet(item:$preview) { item in
            VStack(spacing:18) {
                NXPublicTile(library:library,item:item,size:220,play:true)
                Text(item.emoji.joined(separator:" ")).font(.title2)
                Button(prefs.favorites.contains(item.id) ? "Убрать из избранного" : "В избранное") {
                    preview=nil; favorite(item)
                }
                Button("Открыть набор") { selected=item.packId;query="";tab="Стикеры";preview=nil }
                Button("Отправить") { preview=nil;pick(item) }
                Button("Закрыть") { preview=nil }
            }.foregroundStyle(accent).padding(20)
        }
    }
    private var search:some View {
        HStack {
            Image(systemName:"magnifyingglass").foregroundStyle(muted)
            TextField(tab=="GIF" ? "Поиск анимаций" : "Название, слово или эмодзи",text:$query)
                .textInputAutocapitalization(.never).autocorrectionDisabled().font(.system(size:15))
            if !query.isEmpty { Button { query="" } label: { Image(systemName:"xmark").foregroundStyle(muted) } }
        }.padding(.horizontal,12).frame(height:42).background(field,in:RoundedRectangle(cornerRadius:15)).padding(.horizontal,14)
    }
    private func pill(_ name:String,_ on:Bool,_ act:@escaping ()->Void)->some View {
        Button(action:act) {
            Text(name).font(.system(size:14,weight:.semibold)).lineLimit(1)
                .foregroundStyle(on ? accent : muted).padding(.horizontal,11).frame(height:38)
                .background(on ? accent.opacity(0.13) : Color.clear,in:Capsule())
        }
    }
    private var strip:some View {
        ScrollView(.horizontal,showsIndicators:false) {
            HStack(spacing:5) {
                pill("Мои",false,personal)
                ForEach(["Каталог","Недавние","Избранное"],id:\.self) { name in
                    pill(name,selected==name && term.isEmpty) { selected=name;query="";info=false }
                }
                ForEach(installed) { p in
                    Button { selected=p.id;query="";info=false } label: {
                        cover(p,38).padding(3).background(selected==p.id ? accent.opacity(0.15) : Color.clear,in:RoundedRectangle(cornerRadius:12))
                    }.accessibilityLabel(Text(p.title))
                }
            }.padding(.horizontal,12)
        }
    }
    @ViewBuilder private func cover(_ p:NXPublicPack,_ size:CGFloat)->some View {
        if let first=p.stickers.first(where:{ $0.id==p.cover }) {
            NXPublicTile(library:library,item:first,size:size,play:false)
        }
    }
    private var catalogBody:some View {
        VStack(spacing:5) {
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:2) { ForEach(categories,id:\.self) { c in pill(c,category==c) { category=c } } }.padding(.horizontal,10)
            }
            ScrollView {
                LazyVStack(spacing:12) {
                    if !ready { ProgressView().padding(24) }
                    if ready && packs.isEmpty {
                        Button("Обновить каталог") { reload+=1 }.foregroundStyle(accent).padding()
                        Button("Мои и встроенные стикеры",action:personal).foregroundStyle(accent)
                    }
                    ForEach(packs.filter { category=="Все" || category==$0.category }) { p in
                        VStack(spacing:8) {
                            HStack {
                                Button { selected=p.id;info=false } label: {
                                    HStack {
                                        cover(p,46)
                                        VStack(alignment:.leading,spacing:4) {
                                            Text(p.title).font(.system(size:16,weight:.semibold)).lineLimit(2)
                                            Text(p.category+" · "+String(p.count)).font(.caption).foregroundStyle(muted)
                                        }
                                    }
                                }
                                Spacer()
                                action(p)
                            }
                            Button { selected=p.id;info=false } label: {
                                HStack(spacing:6) {
                                    ForEach(Array(p.stickers.dropFirst().prefix(4))) { item in
                                        NXPublicTile(library:library,item:item,size:53,play:false).frame(maxWidth:.infinity)
                                    }
                                }
                            }
                        }.padding(12).background(field,in:RoundedRectangle(cornerRadius:20))
                    }
                }.padding(.horizontal,14).padding(.bottom,40)
            }
        }
    }
    private func action(_ p:NXPublicPack)->some View {
        let added=prefs.installed.contains(p.id)
        return Button {
            var next=prefs
            if added { next.installed.removeAll { $0==p.id };next.order.removeAll { $0==p.id } }
            else { next.installed.append(p.id);next.order.append(p.id) }
            save(next,install:added ? nil : p,remove:added ? p : nil)
        } label: {
            Text(added ? "Удалить" : "Добавить").font(.system(size:13,weight:.semibold))
                .foregroundStyle(added ? muted : accent).padding(.horizontal,11).frame(height:36)
                .background(accent.opacity(0.12),in:Capsule())
        }.disabled(busy)
    }
    private var results:some View {
        let list=matches
        return ScrollView {
            LazyVStack(spacing:12) {
                if let p=current, term.isEmpty, tab=="Стикеры" { details(p) }
                else {
                    Text((tab=="GIF" ? "Анимации" : (term.isEmpty ? selected : "Найдено"))+" · "+String(list.count))
                        .font(.subheadline.weight(.semibold)).foregroundStyle(muted)
                }
                if ready && list.isEmpty { Text("Здесь пока пусто").foregroundStyle(muted).padding(30) }
                ForEach(Array(stride(from:0,to:list.count,by:4)),id:\.self) { i in
                    HStack(spacing:2) {
                        ForEach(Array(list.dropFirst(i).prefix(4))) { item in cell(item) }
                        if list.count-i<4 { Spacer() }
                    }
                }
            }.padding(.horizontal,12).padding(.bottom,44)
        }.id(selected+term+tab)
    }
    private func details(_ p:NXPublicPack)->some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Button { selected="Каталог";info=false } label: { Image(systemName:"chevron.left").foregroundStyle(accent).frame(width:32,height:40) }
                Text(p.title).font(.headline)
                Spacer()
                action(p)
            }
            Text(p.author+" · "+p.license).font(.caption).foregroundStyle(muted)
            ScrollView(.horizontal,showsIndicators:false) {
                HStack {
                    pill("Об авторе",info) { info.toggle() }
                    pill("Поделиться",false) { preview=p.stickers.first }
                    if let pos=prefs.order.firstIndex(of:p.id) {
                        if pos>0 { pill("← Раньше",false) { move(pos,pos-1) } }
                        if pos+1<prefs.order.count { pill("Позже →",false) { move(pos,pos+1) } }
                    }
                }
            }
            if info {
                Text([p.description,p.attribution,p.source,p.licenseUrl].joined(separator:"\n"))
                    .font(.caption).foregroundStyle(muted)
            }
        }.padding(.vertical,6)
    }
    private func cell(_ item:NXPublicSticker)->some View {
        VStack(spacing:0) {
            NXPublicTile(library:library,item:item,size:65,play:true)
                .onTapGesture { pick(item) }
                .onLongPressGesture(minimumDuration:0.35) { preview=item }
                .accessibilityLabel(Text(item.emoji.joined()))
            Button { favorite(item) } label: {
                Image(systemName:prefs.favorites.contains(item.id) ? "heart.fill" : "heart")
                    .font(.system(size:14)).foregroundStyle(prefs.favorites.contains(item.id) ? accent : muted)
                    .frame(width:48,height:32)
            }.disabled(busy).accessibilityLabel("Избранное")
        }.frame(maxWidth:.infinity)
    }
    private func move(_ from:Int,_ to:Int) {
        var next=prefs;next.order.swapAt(from,to);save(next)
    }
    private func favorite(_ item:NXPublicSticker) {
        var next=prefs
        if next.favorites.contains(item.id) { next.favorites.removeAll { $0==item.id } }
        else { next.favorites.insert(item.id,at:0) }
        save(next)
    }
    private func pick(_ item:NXPublicSticker) {
        guard !busy,let pack=packs.first(where:{ $0.id==item.packId }),let ref=pack.ref(for:item) else { return }
        busy=true
        Task { @MainActor in
            defer { busy=false }
            do {
                let bytes=try await library.asset(item,preview:true,offline:true)
                library.record(item.id)
                send(bytes,ref)
                dismiss()
            } catch { notice="Дождитесь загрузки стикера или обновите каталог" }
        }
    }
    private func save(_ value:NXPublicPrefs,install:NXPublicPack?=nil,remove:NXPublicPack?=nil) {
        guard !busy else { return }
        busy=true
        Task { @MainActor in
            defer { busy=false }
            do {
                if let install { try await library.install(install) }
                prefs=try await library.sync(from:prefs,to:value)
                if let remove { library.evict(remove);selected="Каталог" }
                notice=""
            } catch { notice="Не удалось сохранить. Нажмите для обновления" }
        }
    }
    @MainActor private func refresh() async {
        prefs=library.cachedPrefs();recent=library.recent()
        if reload==0,let initial { selected=initial }
        do {
            catalog=try await library.catalog()
            ready=true
            if current==nil && selected.hasPrefix("builtin-public-") { selected="Каталог";notice="Набор пока недоступен" }
            let original=prefs
            if let synced=try? await library.sync(), !busy, prefs==original { prefs=synced }
        } catch { ready=true;notice="Каталог недоступен. Повторить" }
    }
}
