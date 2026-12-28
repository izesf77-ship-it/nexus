import Foundation

struct NXPublicSticker: Codable, Equatable, Identifiable, Sendable {
    let id, packId, format, sha256, preview: String
    let width, height: Int
    let emoji, keywords: [String]
    func matches(_ term: String) -> Bool {
        let q = term.replacingOccurrences(of: "\u{FE0F}", with: "")
        return q.isEmpty || (emoji + keywords).contains {
            $0.replacingOccurrences(of: "\u{FE0F}", with: "").localizedCaseInsensitiveContains(q)
        }
    }
}

struct NXPublicPack: Codable, Equatable, Identifiable, Sendable {
    let id, title, description, author, license, attribution, source, licenseUrl, category, cover: String
    let version, count: Int
    let stickers: [NXPublicSticker]
    func ref(for item: NXPublicSticker) -> NXStickerPackRef? {
        guard item.packId == id, stickers.contains(item) else { return nil }
        return NXStickerPackRef(id: id, title: title, author: author, revision: version,
                                builtIn: true, stickerIDs: [item.id]).validated()
    }
}

struct NXPublicCatalog: Codable, Sendable {
    var version = 0
    var packs: [NXPublicPack] = []
    static func digest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    func validate() throws {
        var ids = Set<String>()
        guard (0...1000000).contains(version), packs.count <= 256 else { throw NXMediaError.tooLarge }
        for p in packs {
            guard p.id.hasPrefix("builtin-public-"), p.id.utf8.count<=64, ids.insert(p.id).inserted,
                  (1...1000000).contains(p.version), (1...100).contains(p.count), p.count == p.stickers.count,
                  p.title.count<=80, !p.title.isEmpty, p.author.count<=80, !p.license.isEmpty,
                  p.stickers.contains(where: { $0.id == p.cover }) else { throw NXMediaError.hashMismatch }
            for i in p.stickers {
                guard i.packId == p.id, ids.insert(i.id).inserted, !i.id.isEmpty, i.id.count<=96,
                      (1...512).contains(i.width), (1...512).contains(i.height),
                      ["png","webp"].contains(i.format), Self.digest(i.sha256), Self.digest(i.preview),
                      (i.format == "png") == (i.preview == i.sha256),
                      i.keywords.count<=100, i.emoji.count<=100 else { throw NXMediaError.hashMismatch }
            }
        }
    }
}

struct NXPublicPrefs: Codable, Equatable, Sendable {
    var installed: [String] = []
    var favorites: [String] = []
    var order: [String] = []
    func validated() throws -> Self {
        for a in [installed, favorites, order] {
            guard a.count<=2048, Set(a).count==a.count, a.allSatisfy({ !$0.isEmpty && $0.utf8.count<=128 }) else {
                throw NXMediaError.hashMismatch
            }
        }
        return self
    }
    func applying(_ desired: Self, over original: Self) -> Self {
        func update(_ current: [String], _ from: [String], _ to: [String]) -> [String] {
            if from == to { return current }
            let removed = Set(from).subtracting(to)
            let additions = Set(to).subtracting(from)
            let allowed = Set(current).subtracting(removed).union(additions)
            let known = Set(to)
            return to.filter { allowed.contains($0) } + current.filter { !known.contains($0) && allowed.contains($0) }
        }
        return Self(installed: update(installed,original.installed,desired.installed),
                    favorites: update(favorites,original.favorites,desired.favorites),
                    order: update(order,original.order,desired.order))
    }
}

struct NXPublicLibrary {
    let api: APIClient
    let owner: String
    let seed: Data?
    let crypto: CryptoPrimitives
    private struct Remote: Codable { let revision: Int64; let blob: Data }
    private struct Asset: Decodable { let data: Data }
    private struct Local: Codable { var prefs = NXPublicPrefs(); var recent: [String] = [] }
    private var aad: Data { Data(("nexus-sticker-library-v1|" + owner).utf8) }
    private var localAAD: Data { Data(("nexus-sticker-local-v1|" + owner).utf8) }
    private func key() throws -> Data {
        guard let seed, let k = NXStickerPackCrypto.deriveAccountKey(seed: seed, userID: owner, crypto: crypto)
        else { throw NXMediaError.hashMismatch }
        return k
    }
    private func digest(_ b: Data) -> String {
        (crypto.sha256(b) ?? Data()).map { String(format:"%02x",$0) }.joined()
    }
    private func file(_ name: String) throws -> URL {
        let scope = digest(Data(owner.utf8))
        guard scope.count == 64, !owner.isEmpty else { throw NXMediaError.hashMismatch }
        let folder = try NexusPaths.appDirectory().appendingPathComponent("stickers-public-v1/"+scope,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        return folder.appendingPathComponent(name)
    }
    private func seal<T: Encodable>(_ value:T, aad:Data) throws -> Data {
        let nonce = NXMediaCipher.randomData(12)
        let bytes = try JSONEncoder().encode(value)
        guard bytes.count <= 131044, let sealed = crypto.chachaSeal(key:try key(),nonce:nonce,aad:aad,plaintext:bytes)
        else { throw NXMediaError.tooLarge }
        return nonce+sealed
    }
    private func open<T: Decodable>(_ bytes:Data, aad:Data) throws -> T {
        guard (30...131072).contains(bytes.count),
              let plain=crypto.chachaOpen(key:try key(),nonce:Data(bytes.prefix(12)),aad:aad,sealed:Data(bytes.dropFirst(12)))
        else { throw NXMediaError.hashMismatch }
        return try JSONDecoder().decode(T.self,from:plain)
    }
    private func local() -> Local {
        guard let url=try? file("preferences"), let b=try? Data(contentsOf:url),
              let state:Local=try? open(b,aad:localAAD) else { return Local() }
        return state
    }
    private func store(_ state:Local) throws {
        try seal(state,aad:localAAD).write(to:file("preferences"),options:.atomic)
    }
    func recent() -> [String] { local().recent }
    func record(_ id:String) {
        var state=local()
        state.recent = [id] + Array(state.recent.filter { $0 != id }.prefix(23))
        try? store(state)
    }
    func cachedPrefs() -> NXPublicPrefs { local().prefs }
    func catalog(offline:Bool=false) async throws -> NXPublicCatalog {
        let url = try file("catalog.json")
        if !offline {
            do {
                let fresh:NXPublicCatalog = try await api.request("GET","/v1/stickers/catalog",body:Optional<String>.none,authenticated:false)
                try fresh.validate()
                try JSONEncoder().encode(fresh).write(to:url,options:.atomic)
                return fresh
            } catch {
                if !FileManager.default.fileExists(atPath:url.path) { throw error }
            }
        }
        let value=try JSONDecoder().decode(NXPublicCatalog.self,from:Data(contentsOf:url))
        try value.validate()
        return value
    }
    private func remote() async throws -> (Int64,NXPublicPrefs) {
        let r:Remote=try await api.request("GET","/v1/stickers/library",body:Optional<String>.none)
        if r.revision==0 && r.blob.isEmpty { return (0,NXPublicPrefs()) }
        let v:NXPublicPrefs=try open(r.blob,aad:aad)
        return (r.revision,try v.validated())
    }
    func sync(from original:NXPublicPrefs?=nil, to desired:NXPublicPrefs?=nil) async throws -> NXPublicPrefs {
        for attempt in 0..<3 {
            let (revision,current)=try await remote()
            var result=current
            if let original,let desired {
                result=try current.applying(desired,over:original).validated()
                if result != current {
                    let change=Remote(revision:revision,blob:try seal(result,aad:aad))
                    do {
                        let ack:Remote=try await api.request("PUT","/v1/stickers/library",body:change)
                        guard ack.revision==revision+1,ack.blob==change.blob else { throw NXMediaError.hashMismatch }
                    } catch let error as APIError where error.code=="library_conflict" && attempt<2 { continue }
                }
            }
            var state=local()
            state.prefs=result
            try store(state)
            return result
        }
        throw NXMediaError.hashMismatch
    }
    func asset(_ item:NXPublicSticker, preview:Bool, offline:Bool=false) async throws -> Data {
        let h=preview ? item.preview : item.sha256
        guard NXPublicCatalog.digest(h) else { throw NXMediaError.hashMismatch }
        let path=try file(h)
        func valid(_ bytes:Data) -> Bool {
            guard bytes.count<=524288, digest(bytes)==h else { return false }
            if preview || item.format=="png" { return NXStickerStill.valid(bytes,mime:"image/png") }
            return NXStickerStill.motion(bytes, width:item.width,height:item.height)
        }
        if let bytes=try? Data(contentsOf:path),valid(bytes) { return bytes }
        guard !offline else { throw NXMediaError.missingFile }
        let response:Asset=try await api.request("GET","/v1/stickers/assets/"+h,body:Optional<String>.none,authenticated:false)
        guard valid(response.data) else { throw NXMediaError.hashMismatch }
        try response.data.write(to:path,options:.atomic)
        return response.data
    }
    func install(_ pack:NXPublicPack) async throws {
        for start in stride(from:0,to:pack.stickers.count,by:4) {
            try Task.checkCancellation()
            try await withThrowingTaskGroup(of:Void.self) { group in
                for item in pack.stickers.dropFirst(start).prefix(4) {
                    group.addTask {
                        _ = try await self.asset(item,preview:true)
                        if item.format=="webp" { _ = try await self.asset(item,preview:false) }
                    }
                }
                try await group.waitForAll()
            }
        }
    }
    func evict(_ pack:NXPublicPack) {
        for i in pack.stickers { for h in Set([i.preview,i.sha256]) where NXPublicCatalog.digest(h) {
            if let url=try? file(h) { try? FileManager.default.removeItem(at:url) }
        }}
    }
    func upgrade(_ preview:Data, ref:NXStickerPackRef?) async -> Data? {
        guard let ref,ref.builtIn,ref.id.hasPrefix("builtin-public-"),ref.stickerIDs.count==1,
              let doc=try? await catalog(offline:true),
              let pack=doc.packs.first(where: { $0.id==ref.id && $0.version==ref.revision }),
              let item=pack.stickers.first(where: { $0.id==ref.stickerIDs[0] && $0.format=="webp" }),
              item.preview==digest(preview) else { return nil }
        return try? await asset(item,preview:false,offline:true)
    }
}
