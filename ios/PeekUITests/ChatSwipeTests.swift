import XCTest

final class ChatSwipeTests: XCTestCase {
    @MainActor
    func testSwipeBack() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["QA_PAGE"] = "chats"
        app.launchArguments = ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"]
        app.launch()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Александра Крылова")).firstMatch
        let header = app.buttons["Аудиозвонок"]
        func snap(_ name: String) {
            let item = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            item.name = name
            item.lifetime = .keepAlways
            add(item)
        }
        XCTAssertTrue(row.waitForExistence(timeout: 45))
        snap("chats")
        for (tab, filename) in [("Новости","news"), ("Настройки","settings"), ("Профиль","profile"), ("Чаты","list2")] {
            let item = app.buttons[tab].firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 10))
            item.tap()
            sleep(2)
            snap(filename)
        }
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        for attempt in 1...2 {
            row.tap()
            XCTAssertTrue(header.waitForExistence(timeout: 12))
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.008, dy: 0.62))
            if attempt == 1 {
                snap("dialog")
                let short = app.coordinate(withNormalizedOffset: CGVector(dx: 0.11, dy: 0.62))
                start.press(forDuration: 0.08, thenDragTo: short, withVelocity: .slow, thenHoldForDuration: 0.45)
                XCTAssertTrue(header.isHittable)
            }
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.62))
            start.press(forDuration: 0.06, thenDragTo: end)
            XCTAssertTrue(row.waitForExistence(timeout: 8))
            XCTAssertTrue(row.isHittable)
            XCTAssertFalse(header.exists)
            snap("returned-\(attempt)")
        }
    }
}
