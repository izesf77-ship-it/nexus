import SwiftUI
import Foundation
import NexusCore

struct NXDesignFixture: View {
    @State private var step = 0
    @State private var store = NXDaily()
    let api = APIClient(baseURL: URL(string: "http://127.0.0.1:1")!)
    let chats = ["Саша", "Дизайн приложения и план следующего запуска", "Катя", "Команда",
                 "Фотографии", "Друзья", "Поездка"].enumerated().map {
        NXDailyChat(id: String($0.offset), title: $0.element)
    }
    let text = "Захвати с собой на встречу эскизы новой обложки"
    var body: some View {
        let p = NXPalette(dark: step >= 10)
        VStack(spacing: 0) {
            Button { step = (step + 1) % 20 } label: {
                Text("QA-" + String(step)).frame(maxWidth: .infinity, minHeight: 40)
            }
            panel(p).id(step).frame(maxWidth: .infinity, maxHeight: .infinity)
        }.background(p.bg).environment(\.nx, p)
        .onAppear {
            store.bind(owner: "layout", raw: "") { _ in true }
            store.edit {
                $0.folders = [NXFolder(name: "Команда", chats: ["1", "3"]), NXFolder(name: "Близкие", chats: ["0", "2"])]
                $0.entries = [NXEntry(kind: .task, text: text, tag: "Работа"),
                              NXEntry(kind: .note, text: "Кофейня у парка открыта до 20:00"),
                              NXEntry(kind: .send, text: "Встречаемся в кофейне в 11?", chat: "0", date: Date().addingTimeInterval(3600))]
            }
        }
    }
    @ViewBuilder func panel(_ p: NXPalette) -> some View {
        let n = step % 10
        if n < 3 {
            NXDaybook(store: store, chats: chats, accent: p.accent, close: {}, page: n)
        } else if n == 3 {
            NXFolderEditor(initial: store.value.folders.first ?? NXFolder(name: "", chats: []), store: store, chats: chats, accent: p.accent, close: {})
        } else if n < 7 {
            NXEntryEditor(store: store, initialText: text, chat: "0", reply: nil,
                          kind: n == 4 ? .note : (n == 5 ? .reminder : .send), saved: {})
        } else if n == 7 {
            NXTranscriptPanel(russian: true, choose: { _ in }, status: "", busy: false, retry: {}, words: text, close: {})
        } else if n == 8 {
            if #available(iOS 18, *) { NXLocalTranslation(source: "Could you bring the new cover sketches to the meeting?") }
        } else {
            ScrollView { NXStoragePanel(owner: "layout", titles: [:], accent: p.accent, files: { [] }).padding(16) }
        }
    }
}
