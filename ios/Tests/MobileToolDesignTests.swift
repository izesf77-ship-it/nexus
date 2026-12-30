import XCTest
import SwiftUI
import UIKit
@testable import Nexus

/// Hosted production views with synthetic data. No live session, keychain,
/// reminder creation, speech permission request or network access.
final class MobileToolDesignTests: XCTestCase {
    func testEveryBuiltInAccentCanCarryNormalText() {
        for theme in NXThemeCatalog.builtIn {
            for tone in [theme.light, theme.dark] {
                let ink = NXColorMath.readableTextStrict(on: tone.accent)
                XCTAssertGreaterThanOrEqual(NXColorMath.contrastRatio(ink, tone.accent), 4.5, theme.name)
            }
        }
    }

    @MainActor func testMobileSheets() async throws {
        let store = NXDaily()
        store.bind(owner: "layout", raw: "") { _ in true }
        let chats = ["Саша", "Дизайн приложения и план следующего запуска", "Катя", "Команда",
                     "Фотографии", "Друзья", "Поездка"].enumerated().map {
            NXDailyChat(id: String($0.offset), title: $0.element)
        }
        let folder = NXFolder(name: "Команда", chats: ["1", "3"])
        XCTAssertTrue(store.edit { $0.folders = [folder, NXFolder(name: "Близкие", chats: ["0", "2"])] })
        let api = APIClient(baseURL: URL(string: "http://127.0.0.1:1")!)
        let text = "Захвати с собой на встречу эскизы новой обложки"
        XCTAssertTrue(store.edit {
            $0.entries = [NXEntry(kind: .task, text: text, tag: "Работа"),
                          NXEntry(kind: .note, text: "Кофейня у парка открыта до 20:00"),
                          NXEntry(kind: .send, text: "Встречаемся в кофейне в 11?", chat: "0", date: Date().addingTimeInterval(3600))]
        })
        for dark in [false, true] {
            let scenes: [(String, AnyView)] = [
                ("folders", AnyView(NXDaybook(store: store, chats: chats, accent: NXColor.accent, close: {}))),
                ("journal", AnyView(NXDaybook(store: store, chats: chats, accent: NXColor.accent, close: {}, page: 1))),
                ("queue", AnyView(NXDaybook(store: store, chats: chats, accent: NXColor.accent, close: {}, page: 2))),
                ("selection", AnyView(NXFolderEditor(initial: folder, store: store, chats: chats, accent: NXColor.accent, close: {}))),
                ("notes", AnyView(NXEntryEditor(store: store, initialText: text, chat: nil, reply: nil, kind: .note, saved: {}))),
                ("reminder", AnyView(NXEntryEditor(store: store, initialText: text, chat: "0", reply: nil, kind: .reminder, saved: {}))),
                ("scheduled", AnyView(NXEntryEditor(store: store, initialText: "Встречаемся в кофейне в 11?", chat: "0", reply: nil, kind: .send, saved: {}))),
                ("expiry", AnyView(NXTimers(api: api, chats: chats, accent: NXColor.accent))),
                ("speech", AnyView(NXTranscriptPanel(russian: true, choose: { _ in }, status: "", busy: false, retry: {}, words: text, close: {}))),
                ("storage", AnyView(ScrollView { NXStoragePanel(owner: "layout", titles: [:], accent: NXColor.accent, files: { [] }).padding(16) }.background(NXColor.bg)))
            ]
            for (name, view) in scenes { try await capture(view, name, dark) }
            if #available(iOS 18, *) {
                try await capture(AnyView(NXLocalTranslation(source: "Could you bring the new cover sketches to the meeting?")), "translation", dark)
            }
        }
    }

    @MainActor private func capture(_ view: AnyView, _ name: String, _ dark: Bool) async throws {
        let frame = CGRect(x: 0, y: 0, width: dark ? 320 : 393, height: dark ? 568 : 760)
        let host = UIHostingController(rootView: view.environment(\.locale, Locale(identifier: "ru_RU"))
            .environment(\.dynamicTypeSize, dark ? .xLarge : .large).preferredColorScheme(dark ? .dark : .light))
        let window = UIWindow(frame: frame)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 300_000_000)
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        XCTAssertEqual(image.size.width, frame.width)
        let screenshot = XCTAttachment(image: image)
        screenshot.name = "NexusTools-" + name + (dark ? "-compact-dark" : "-light")
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}

extension MobileToolDesignTests {
    @MainActor func testUnifiedSearchLayouts() async throws {
        let api = APIClient(baseURL: URL(string: "http://127.0.0.1:1")!)
        let chats = ["Любовь", "Любимые места", "Избранное", "Студия"].enumerated().map { index, title in
            let id = String(index)
            let message = ChatMessage(id: "m" + id, chatId: id, seq: 1, senderId: "me",
                text: ["Люблю лето", "Моё любимое место в городе", "Любимый рецепт пирога", "Я люблю этот проект"][index],
                createdAt: Date().addingTimeInterval(-Double(index)*86400), status: .sent)
            return NXSearchChat(id: id, title: title, saved: index == 2, rows: [message])
        }
        for dark in [false, true] {
            let view = VStack(spacing: 0) {
                HStack {
                    NXSearchField(text: .constant("Люб"), placeholder: "Чаты, сообщения, @username")
                    Image(systemName: "xmark").frame(width: 44, height: 44).background(NXColor.field, in: Circle())
                }.padding(.horizontal, 16)
                NXLocalSearchPanel(owner: "me", query: "Люб", revision: 1, chats: chats, titles: ["0","1"],
                    models: [:], api: api, start: { _ in XCTFail() }, accent: NXColor.accent,
                    ink: NXColor.text, secondary: NXColor.textSecondary, open: { _, _ in XCTFail() })
            }.background(NXColor.card)
            try await capture(AnyView(view), "search", dark)
        }
    }
}
