import XCTest

final class ChatPeekUITests: XCTestCase {
    @MainActor
    func testHoldAndPreview() {
        let app = XCUIApplication()
        app.launchEnvironment["QA_PAGE"] = "chats"
        app.launchArguments = ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"]
        app.launch()
        func snapshot(_ name: String) {
            let item = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            item.name = name
            item.lifetime = .keepAlways
            add(item)
        }
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Александра Крылова")).firstMatch
        guard row.waitForExistence(timeout: 45) else { snapshot("missing"); XCTFail(app.debugDescription); return }
        snapshot("chats")
        row.press(forDuration: 1.1)
        let preview = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Предпросмотр")).firstMatch
        guard preview.waitForExistence(timeout: 10) else { snapshot("no-menu"); XCTFail(app.debugDescription); return }
        sleep(1)
        snapshot("menu")
        preview.tap()
        let open = app.buttons["Открыть чат"]
        XCTAssertTrue(open.waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["2 непрочитанных"].exists)
        XCTAssertTrue(app.staticTexts["Привет! Встретимся завтра в 12?"].exists)
        snapshot("sheet")
        app.buttons["Закрыть"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertFalse(open.exists)
    }
}
