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
    var inline = false
    var resize: (Int)->Void = { _ in }
    @FocusState private var searching: Bool
    @State private var showSuggestions = true
    @Environment(\.dismiss) private var dismiss
    @State private var catalog=NXPublicCatalog()
    @State private var prefs=NXPublicPrefs()
    @State private var recent:[String]=[]
    @State private var tab="Стикеры"
    @State private var selected="Лента"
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
        VStack(spacing:6) {
            rail
            if tab != "Эмодзи" {
                search
                if !notice.isEmpty {
                    Button { reload+=1 } label: {
                        Text(notice).font(.caption).foregroundStyle(muted).padding(.horizontal,12)
                    }
                }
            }
            GeometryReader { area in
                content(width:area.size.width)
                    .frame(width:area.size.width,height:area.size.height)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(ink)
        #if os(iOS)
        // Keep the controls above the home indicator, but continue the same
        // material to the bottom edge. A presented pack still has four corners.
        .clipShape(panelShape)
        .background {
            glass.clipShape(panelShape)
                .ignoresSafeArea(.container, edges: inline ? .bottom : [])
        }
        #else
        .background { glass }
        .clipShape(RoundedRectangle(cornerRadius:inline ? 0 : 22))
        .background { if inline { background.ignoresSafeArea(edges:.bottom) } }
        #endif
        .overlay(alignment:.bottom) {
            switcher.background {
                if inline {
                    #if os(iOS)
                    // The fade and the material must both cover the inset.
                    LinearGradient(colors:[background.opacity(0), background, background],
                                   startPoint:.top,endPoint:.bottom)
                        .padding(.top,-14).ignoresSafeArea(.container,edges:.bottom)
                        .allowsHitTesting(false)
                    #else
                    LinearGradient(colors:[background.opacity(0), background.opacity(0.94)],
                                   startPoint:.top,endPoint:.bottom)
                        .padding(.top,-14).allowsHitTesting(false)
                    #endif
                }
            }
        }
        .task(id:reload) { await refresh() }
        .onChange(of:searching) { _, value in if value { resize(2) } }
        .sheet(item:$preview) { item in
            previewMenu(item)
        }
    }

    #if os(iOS)
    private var panelShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius:22, bottomLeadingRadius:inline ? 0 : 22,
                               bottomTrailingRadius:inline ? 0 : 22, topTrailingRadius:22)
    }
    #endif

    @ViewBuilder private var glass:some View {
        #if canImport(NexusCore)
        background.opacity(0.94)
        #else
        Rectangle().fill(.ultraThinMaterial).overlay { background.opacity(0.76) }
        #endif
    }

    private func navigate(_ page:String) {
        searching=false
        query=""
        tab="Стикеры"
        selected=page
        info=false
        category="Все"
    }

    private func railButton(_ icon:String,_ title:String,_ page:String)->some View {
        Button { navigate(page) } label: {
            Image(systemName:icon).font(.system(size:18,weight:.medium))
                .foregroundStyle(selected==page && tab=="Стикеры" ? accent : muted)
                .frame(width:40,height:42)
                .background(selected==page && tab=="Стикеры" ? accent.opacity(0.13) : Color.clear,in:Circle())
        }.accessibilityLabel(Text(title))
    }

    private var rail:some View {
        VStack(spacing:1) {
            Capsule().fill(muted.opacity(0.45)).frame(width:34,height:4).padding(.top,5)
            HStack(spacing:0) {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:2) {
                        railButton("plus.circle","Каталог","Каталог")
                        railButton("square.grid.2x2","Все стикеры","Лента")
                        railButton("bookmark","Избранное","Избранное")
                        railButton("clock","Недавние","Недавние")
                        ForEach(railPacks) { pack in
                            Button { navigate(pack.id) } label: {
                                cover(pack,30).frame(width:42,height:42)
                                    .background(selected==pack.id ? accent.opacity(0.16) : Color.clear,in:RoundedRectangle(cornerRadius:11))
                            }.accessibilityLabel(Text(pack.title))
                        }
                    }.padding(.horizontal,7)
                }
                if busy { ProgressView().padding(.horizontal,5) }
                if !inline {
                    Button { dismiss() } label: { Image(systemName:"xmark").frame(width:40,height:42) }
                        .accessibilityLabel("Закрыть")
                }
            }.frame(height:42)
        }
        .background(ink.opacity(0.035))
        .simultaneousGesture(DragGesture(minimumDistance:16).onEnded { v in
            let dy=v.translation.height
            guard inline, abs(dy)>36,abs(dy)>abs(v.translation.width)*1.4 else { return }
            searching=false
            resize(dy<0 ? 2 : -1)
        })
    }

    private var railPacks:[NXPublicPack] {
        let local=installed
        return local + Array(packs.filter { !prefs.installed.contains($0.id) }.prefix(max(0,7-local.count)))
    }

    private var switcher: some View {
        ZStack {
            HStack(spacing:0) {
                ForEach(["GIF","Стикеры","Эмодзи"],id:\.self) { name in
                    Button { navigate("Лента");tab=name } label: {
                        Text(name).font(.system(size:14,weight:.semibold)).lineLimit(1)
                            .padding(.horizontal,11).frame(height:37)
                            .background(tab==name ? ink.opacity(0.14) : Color.clear,in:Capsule())
                    }.accessibilityLabel(Text(name))
                }
            }.padding(3).background { glass }.clipShape(Capsule())
                .overlay { Capsule().stroke(ink.opacity(0.12),lineWidth:1) }
            HStack {
                Spacer()
                Button(action:personal) {
                    #if canImport(NexusCore)
                    Image(systemName:"nx.gear").font(.system(size:20))
                    #else
                    Image(systemName:"gearshape").font(.system(size:20))
                    #endif
                }.frame(width:44,height:44).background { glass }.clipShape(Circle())
                    .overlay { Circle().stroke(ink.opacity(0.12),lineWidth:1) }
                    .accessibilityLabel("Мои стикеры и управление наборами")
            }.padding(.horizontal,9)
        }.padding(.bottom,8)
            .foregroundStyle(ink)
            .buttonStyle(.plain)
    }

    @ViewBuilder private func content(width:CGFloat)->some View {
        let side=min(90,max(34,(width-28)/5))
            if tab=="Эмодзи" {
                ScrollView {
                    LazyVStack(spacing:12) {
                        ForEach(["😀😃😄😁😆😅","😂🤣🥲😊😇🙂","🙃😉😍🥰😘😜","🤪😎🥳🤩🧐🤓","😢😭😡🥺😴🤔","👍👎👏🙌🙏🤝","💜❤️💔💕🔥✨","🐱🐶🐹🐰🦊🐻","☕🍕🍰🍉🍓🍿","🌞🌙⭐🌈🎉🚀"],id:\.self) { line in
                            HStack {
                                ForEach(line.map { String($0) },id:\.self) { icon in
                                    Button { emoji(icon);if !inline { dismiss() } } label: {
                                        Text(icon).font(.system(size:29)).frame(maxWidth:.infinity,minHeight:44)
                                    }
                                }
                            }
                        }
                    }.padding(16).padding(.bottom,60)
                }
            } else if tab=="Стикеры" && term.isEmpty && selected=="Лента" {
                feed(side)
            } else if selected=="Каталог" && term.isEmpty && tab=="Стикеры" {
                catalogBody
            } else { results(side) }
    }

    private func previewMenu(_ item:NXPublicSticker)->some View {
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

    private var search:some View {
        HStack(spacing:7) {
            Image(systemName:"magnifyingglass").foregroundStyle(muted)
            TextField("Поиск",text:$query).focused($searching)
                .textInputAutocapitalization(.never).autocorrectionDisabled().font(.system(size:16))
                .frame(maxWidth:searching || !query.isEmpty ? .infinity : 65)
            if searching || !query.isEmpty {
                Button { query=""; searching=false } label: {
                    Image(systemName:"xmark").foregroundStyle(muted).frame(width:34,height:36)
                }.accessibilityLabel("Очистить поиск")
            } else {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:0) {
                        ForEach(["❤️","👍","👎","🎉","👋","😂","😭","🔥","😎","🤔"],id:\.self) { e in
                            Button { query=e } label: { Text(e).font(.system(size:17)).frame(width:35,height:36) }
                        }
                    }
                }
            }
        }.padding(.horizontal,12).frame(height:37)
            .background(ink.opacity(0.085),in:Capsule()).padding(.horizontal,12)
    }

    private func pill(_ name:String,_ on:Bool,_ act:@escaping ()->Void)->some View {
        Button(action:act) {
            Text(name).font(.system(size:14,weight:.semibold)).lineLimit(1)
                .foregroundStyle(on ? accent : muted).padding(.horizontal,11).frame(height:38)
                .background(on ? accent.opacity(0.13) : Color.clear,in:Capsule())
        }
    }
    private func sectionName(_ text:String)->some View {
        Text(text.uppercased()).font(.system(size:12,weight:.semibold))
            .foregroundStyle(muted).multilineTextAlignment(.center)
            .frame(maxWidth:.infinity).padding(.vertical,8)
    }

    private func feed(_ side:CGFloat)->some View {
        let lookup=Dictionary(uniqueKeysWithValues:packs.flatMap(\.stickers).map { ($0.id,$0) })
        let stars=prefs.favorites.compactMap { lookup[$0] }
        let history=recent.compactMap { lookup[$0] }
        let featured=packs.compactMap { $0.stickers.first }
        let sets=installed
        return ScrollView {
            LazyVStack(spacing:3) {
                if !ready && packs.isEmpty { ProgressView().padding(10) }
                if showSuggestions && !featured.isEmpty {
                    sectionName("Рекомендуемые").overlay(alignment:.trailing) {
                        Button { showSuggestions=false } label: {
                            Image(systemName:"xmark").font(.system(size:12)).foregroundStyle(muted).frame(width:36,height:32)
                        }.accessibilityLabel("Скрыть рекомендации")
                    }
                    ScrollView(.horizontal,showsIndicators:false) {
                        LazyHStack(spacing:5) {
                            ForEach(featured) { s in cell(s,44) }
                        }
                    }.frame(height:47)
                }
                if !stars.isEmpty {
                    sectionName("Избранные стикеры")
                    rows(stars,side,section:"favorites")
                }
                sectionName("Недавние")
                rows(history,side,section:"recent",create:true)
                ForEach(sets.isEmpty ? Array(packs.prefix(2)) : sets) { pack in
                    Button { navigate(pack.id) } label: { sectionName(pack.title+"  ›") }
                    rows(pack.stickers,side,section:pack.id)
                }
                Button("Все наборы") { navigate("Каталог") }.foregroundStyle(accent).padding(12)
            }.padding(.horizontal,10).padding(.bottom,68)
        }
    }

    // LazyVStack flattens nested ForEach views. Offsets alone collide across packs.
    private struct GridRow: Identifiable {
        let id: String
        let start: Int
    }

    private func rows(_ list:[NXPublicSticker],_ side:CGFloat,section:String,create:Bool=false)->some View {
        let count=list.count+(create ? 1 : 0)
        let keys = stride(from:0,to:count,by:5).map { GridRow(id:section + ":" + String($0),start:$0) }
        return ForEach(keys) { row in
            HStack(spacing:2) {
                ForEach(0..<5,id:\.self) { column in
                    let i=row.start+column-(create ? 1 : 0)
                    if i<0 {
                        Button(action:personal) {
                            VStack(spacing:1) {
                                Image(systemName:"plus").font(.system(size:19))
                                Text("Создать").font(.system(size:10,weight:.medium)).lineLimit(1)
                            }.frame(width:side,height:side)
                                .background(ink.opacity(0.07),in:RoundedRectangle(cornerRadius:15))
                        }.accessibilityLabel("Создать стикер")
                    } else if i<list.count { cell(list[i],side) }
                    else { Color.clear.frame(width:side,height:side) }
                }
            }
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
                }.padding(.horizontal,14).padding(.bottom,70)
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
    private func results(_ side:CGFloat)->some View {
        let list=matches
        return ScrollView {
            LazyVStack(spacing:12) {
                if let p=current, term.isEmpty, tab=="Стикеры" { details(p) }
                else {
                    Text((tab=="GIF" ? "Анимации" : (term.isEmpty ? selected : "Найдено"))+" · "+String(list.count))
                        .font(.subheadline.weight(.semibold)).foregroundStyle(muted)
                }
                if ready && list.isEmpty { Text("Здесь пока пусто").foregroundStyle(muted).padding(30) }
                rows(list,side,section:"results")
            }.padding(.horizontal,10).padding(.bottom,70)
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
    private func cell(_ item:NXPublicSticker,_ side:CGFloat)->some View {
        NXPublicTile(library:library,item:item,size:side,play:true)
            .id(item.id)
            .onTapGesture { pick(item) }
            .onLongPressGesture(minimumDuration:0.35) { preview=item }
            .accessibilityLabel(Text(item.emoji.joined()))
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
                recent=library.recent()
                send(bytes,ref)
                if inline { searching=false;resize(1) } else { dismiss() }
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
        if let local=try? await library.catalog(offline:true) { catalog=local }
        do {
            notice=""
            catalog=try await library.catalog()
            ready=true
            if current==nil && selected.hasPrefix("builtin-public-") { selected="Каталог";notice="Набор пока недоступен" }
            let original=prefs
            if let synced=try? await library.sync(), !busy, prefs==original { prefs=synced }
        } catch { ready=true;notice="Каталог недоступен. Повторить" }
    }
}
