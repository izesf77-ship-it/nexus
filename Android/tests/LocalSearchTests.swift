import XCTest
@testable import Nexus

final class LocalSearchTests: XCTestCase {
    struct Row: NXSearchRow {
        var id: String
        var chatId: String
        var text: String
        var createdAt = Date(timeIntervalSince1970: 1)
        var searchable = true
        var hasCaption = false
    }
    func testCaptionsScopeAndPrivacy() {
        let chats = [
            NXSearchChat(id: "a", title: "Имя", saved: false, rows: [
                Row(id: "1", chatId: "a", text: "мои билеты"),
                Row(id: "2", chatId: "a", text: "билет отменён", searchable: false),
                Row(id: "3", chatId: "elsewhere", text: "билет")
            ]),
            NXSearchChat(id: "b", title: "Избранное", saved: true, rows: [
                Row(id: "1", chatId: "b", text: "Фото 🎫 Билет в музей",
                    createdAt: Date(timeIntervalSince1970: 2), hasCaption: true)
            ])
        ]
        let all = NXLocalSearch.find("  БИЛЕТ\n", chats: chats, savedOnly: false)
        XCTAssertEqual(all.map(\.chat), ["b", "a"])
        XCTAssertEqual(all.first?.match, "Билет")
        XCTAssertEqual(all.first?.caption, true)
        XCTAssertEqual(Set(all.map(\.id)).count, 2)
        XCTAssertEqual(NXLocalSearch.find("билет", chats: chats, savedOnly: true).map(\.chat), ["b"])
        XCTAssertTrue(NXLocalSearch.find(" ", chats: chats, savedOnly: false).isEmpty)
    }

    func testEditedAndDeletedHitsDisappearAndUnicodeSnippetsStayWhole() {
        let prefix = String(repeating: "👩‍🚀", count: 40)
        let rows = [Row(id: "1", chatId: "a", text: "цена"), Row(id: "1", chatId: "a", text: "новая"),
                    Row(id: "2", chatId: "a", text: "цена"), Row(id: "2", chatId: "a", text: "", searchable: false),
                    Row(id: "3", chatId: "a", text: prefix + "цена 300")]
        let hits = NXLocalSearch.find("цена", chats: [NXSearchChat(id: "a", title: "A", saved: false, rows: rows)], savedOnly: false)
        XCTAssertEqual(hits.map(\.message), ["3"])
        XCTAssertEqual(hits.first?.before, "…" + String(prefix.suffix(28)))
        XCTAssertEqual(hits.first?.after, " 300")
    }
}
