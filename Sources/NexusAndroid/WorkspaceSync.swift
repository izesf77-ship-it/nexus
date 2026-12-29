import Foundation
#if canImport(NexusCore)
import NexusCore
#endif

/// The only payload shared between devices. The send queue and timers are
/// intentionally not representable here, even if a remote document is malformed.
struct NXWorkspace: Codable, Equatable {
    struct Note: Codable, Equatable {
        var text:String
        var tag:String
        var task:Bool
        var done:Bool
        var chat:String?
    }
    var version = 1
    var drafts:[String:String] = [:]
    var notes:[String:Note] = [:]
    var folders:[String:NXFolder] = [:]

    enum Failure:Error { case invalid, conflict, unavailable, large, changed }

    static func allowed(_ key:String) -> Bool {
        key.utf8.count == 26 && key.utf8.allSatisfy { "0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8.contains($0) }
    }
    func validate() throws {
        guard version == 1, notes.count <= 4000, drafts.count <= 1000, folders.count <= 200,
              drafts.allSatisfy({ Self.allowed($0.key) && !$0.value.isEmpty && $0.value.utf8.count <= 16000 }),
              notes.allSatisfy({ UUID(uuidString:$0.key) != nil && !$0.value.text.isEmpty && $0.value.tag.count <= 32 }),
              folders.allSatisfy({ $0.key == $0.value.id && UUID(uuidString:$0.key) != nil && !$0.value.name.isEmpty && $0.value.name.count <= 30 })
        else { throw Failure.invalid }
    }
    static func current(_ data:NXDailyData, _ drafts:[String:String]) -> Self {
        var snapshot = Self()
        snapshot.drafts = drafts.filter { Self.allowed($0.key) && !$0.value.isEmpty }
        for f in data.folders { snapshot.folders[f.id] = f }
        for e in data.entries where e.kind == .task || e.kind == .note {
            snapshot.notes[e.id] = Note(text:e.text,tag:e.tag,task:e.kind == .task,done:e.done,chat:e.chat)
        }
        return snapshot
    }

    /// Three-way reconciliation against the last locally authenticated snapshot.
    /// A concurrent draft overwrite must preserve both versions. Structural
    /// conflicts require explicit resolution, never a last-writer-wins overwrite.
    func merging(_ other:Self, base:Self) throws -> Self {
        func union<T:Equatable>(_ ours:[String:T],_ theirs:[String:T],_ previous:[String:T]) throws -> [String:T] {
            var out = theirs
            for key in Set(ours.keys).union(previous.keys) where ours[key] != previous[key] {
                guard theirs[key] == previous[key] || theirs[key] == ours[key] else { throw Failure.conflict }
                out[key] = ours[key]
            }
            return out
        }
        var result = other
        result.notes = try union(notes,other.notes,base.notes)
        result.folders = try union(folders,other.folders,base.folders)
        for key in Set(drafts.keys).union(base.drafts.keys) where drafts[key] != base.drafts[key] {
            if other.drafts[key] == base.drafts[key] {
                result.drafts[key] = drafts[key]
            } else if let local = drafts[key], local != other.drafts[key] {
                let copy = Note(text:local,tag:"Черновик",task:false,done:false,chat:key)
                if !result.notes.values.contains(copy) { result.notes[UUID().uuidString.lowercased()] = copy }
            }
        }
        try result.validate()
        return result
    }

    func apply(to local:inout NXDailyData,revision:Int64) {
        var remaining = notes
        var entries:[NXEntry] = []
        func restore(_ key:String,_ n:Note) -> NXEntry {
            NXEntry(id:key,kind:n.task ? .task : .note,text:n.text,chat:n.chat,tag:n.tag,done:n.done)
        }
        for e in local.entries {
            if e.kind == .send || e.kind == .reminder { entries.append(e) }
            else if let n = remaining.removeValue(forKey:e.id) { entries.append(restore(e.id,n)) }
        }
        local.entries = remaining.keys.sorted().compactMap { key in remaining[key].map { restore(key,$0) } } + entries
        var added = folders
        let kept = local.folders.compactMap { added.removeValue(forKey:$0.id) }
        local.folders = kept + added.values.sorted { $0.name < $1.name }
        local.base = self
        local.revision = revision
    }
}

struct NXSyncAdapter {
    let owner:String
    let api:APIClient
    let key: @MainActor () -> SavedHistory?
    let read: @MainActor () -> [String:String]
    let commit: @MainActor (String,[String:String]) -> Bool
    private struct Remote:Codable { var revision:Int64;var blob:Data }

    @MainActor func sync(_ store:NXDaily) async throws {
        guard store.owner == owner,let history = key() else { throw NXWorkspace.Failure.unavailable }
        let path = "/v1/users/me/workspace"
        let base = store.value.base ?? NXWorkspace()
        let revision = store.value.revision ?? 0
        let local = NXWorkspace.current(store.value,read())
        try local.validate()
        let response:Remote = try await api.request("GET",path,body:Optional<String>.none)
        guard store.owner == owner, response.revision >= revision, response.revision < Int64.max,
              response.blob.count <= 524288 else { throw NXWorkspace.Failure.invalid }
        let remote:NXWorkspace
        if response.revision == 0 && response.blob.isEmpty { remote = NXWorkspace() }
        else {
            guard let raw = history.open(response.blob,chatID:"workspace.v1/"+String(response.revision),sender:owner) else {
                throw NXWorkspace.Failure.invalid
            }
            remote = try JSONDecoder().decode(NXWorkspace.self,from:raw)
            try remote.validate()
        }
        let next = try local.merging(remote,base:base)
        var rev = response.revision
        if next != remote {
            let raw = try JSONEncoder().encode(next)
            guard raw.count <= 524254 else { throw NXWorkspace.Failure.large }
            guard let sealed = history.seal(raw,chatID:"workspace.v1/"+String(rev + 1)) else { throw NXWorkspace.Failure.invalid }
            let ack:Remote = try await api.request("PUT",path,body:Remote(revision:rev,blob:sealed))
            guard ack.revision == rev + 1, ack.blob == sealed else { throw NXWorkspace.Failure.invalid }
            rev = ack.revision
        }
        guard !Task.isCancelled, store.owner == owner, key() != nil, local == NXWorkspace.current(store.value,read()) else {
            throw NXWorkspace.Failure.changed
        }
        var data = store.value
        next.apply(to:&data,revision:rev)
        let bytes = try JSONEncoder().encode(data)
        guard bytes.count <= 2000000,let raw = String(data:bytes,encoding:.utf8),commit(raw,next.drafts) else {
            throw NXWorkspace.Failure.unavailable
        }
        store.accept(data)
    }
}
