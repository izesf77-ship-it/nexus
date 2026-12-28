import Foundation
import SwiftUI
#if canImport(NexusCore)
import NexusCore
#endif

extension ChatMessage: NXSearchRow {
    var searchable: Bool { status == .sent && !isDeleted && system == nil }
    var hasCaption: Bool { media != nil }
}

/// Shared iOS / Android results. Only chat and message IDs leave this view on selection.
struct NXLocalSearchPanel: View {
    let owner: String
    let query: String
    let revision: Int
    let chats: [NXSearchChat<ChatMessage>]
    let titles: [String]
    let accent: Color
    let ink: Color
    let secondary: Color
    let open: (String, String) -> Void
    @State private var savedOnly = false
    @State private var hits: [NXSearchHit] = []
    @State private var completed: Request?
    @State private var limit = 40

    private struct Request: Equatable {
        let owner: String
        let query: String
        let revision: Int
        let ids: [String]
        let saved: Bool
    }

    private var request: Request {
        Request(owner: owner, query: query, revision: revision, ids: chats.map(\.id), saved: savedOnly)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("На этом устройстве").font(.caption).foregroundStyle(secondary)
                Spacer()
                Button {
                    savedOnly.toggle()
                } label: {
                    Text(savedOnly ? "✓ Избранное" : "Избранное")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(accent.opacity(savedOnly ? 0.21 : 0.08), in: Capsule())
                        .foregroundStyle(accent)
                }.buttonStyle(.plain).frame(minHeight: 44)
            }.padding(.horizontal, 16)
            if completed != request {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if hits.isEmpty && titles.isEmpty {
                Text("В сохранённых на устройстве сообщениях и подписях совпадений нет")
                    .font(.subheadline).foregroundStyle(secondary).multilineTextAlignment(.center)
                    .padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(chats.filter { titles.contains($0.id) && (!savedOnly || $0.saved) }, id: \.id) { chat in
                            Button { open(chat.id, "") } label: {
                                Text(chat.title).font(.headline).foregroundStyle(ink)
                                    .lineLimit(1).frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                                    #if os(iOS)
                                    .contentShape(Rectangle())
                                    #endif
                            }.buttonStyle(.plain)
                            Divider()
                        }
                        Text("Найдено · " + String(hits.count)).font(.caption).foregroundStyle(secondary)
                            .padding(.vertical, 8)
                        ForEach(Array(hits.prefix(limit))) { hit in
                            Button { open(hit.chat, hit.message) } label: {
                                row(hit)
                            }.buttonStyle(.plain)
                            Divider()
                        }
                        if limit < hits.count {
                            Button("Показать ещё") { limit += 40 }
                                .foregroundStyle(accent).frame(maxWidth: .infinity, minHeight: 48)
                        }
                    }.padding(.horizontal, 16).padding(.bottom, 100)
                }.id(query)
            }
        }
        .task(id: request) {
            let ticket = request
            hits = []
            completed = nil
            limit = 40
            do { try await Task.sleep(nanoseconds: 160_000_000) } catch { return }
            guard !ticket.owner.isEmpty, !Task.isCancelled else { return }
            let snapshot = chats
            let work = Task.detached(priority: .userInitiated) {
                NXLocalSearch.find(ticket.query, chats: snapshot, savedOnly: ticket.saved)
            }
            let found = await withTaskCancellationHandler(operation: { await work.value },
                                                          onCancel: { work.cancel() })
            guard !Task.isCancelled, request == ticket else { return }
            hits = found
            completed = ticket
        }
    }

    private func row(_ hit: NXSearchHit) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(String(hit.title.prefix(1)).uppercased())
                .font(.headline).foregroundStyle(accent).frame(width: 44, height: 44)
                .background(accent.opacity(0.13), in: Circle())
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(hit.title).font(.headline).lineLimit(1).foregroundStyle(ink)
                    Spacer()
                    Text(NXDate.listStamp(hit.date)).font(.caption).foregroundStyle(secondary)
                }
                #if os(Android)
                Text((hit.caption ? "Подпись · " : "") + hit.before + hit.match + hit.after)
                    .foregroundStyle(secondary).font(.subheadline).lineLimit(3)
                #else
                (Text(hit.caption ? "Подпись · " : "").foregroundColor(accent)
                 + Text(hit.before).foregroundColor(secondary)
                 + Text(hit.match).bold().foregroundColor(accent)
                 + Text(hit.after).foregroundColor(secondary))
                    .font(.subheadline).lineLimit(3).multilineTextAlignment(.leading)
                #endif
            }
        }.padding(.vertical, 12)
        #if os(iOS)
        .contentShape(Rectangle())
        #endif
    }
}
