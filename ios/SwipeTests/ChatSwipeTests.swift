import XCTest

final class ChatSwipeTests: XCTestCase {
    @MainActor func testReturnFromTranscriptAndJump() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["NEXUS_TEST_LOCAL_SWIPE"] = "1"
        app.launch()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Тест свайпа.")).firstMatch
        let back = app.buttons["Назад"].firstMatch
        let jump = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "В конец переписки")).firstMatch

        func drag(_ x: CGFloat, _ y: CGFloat, _ endX: CGFloat, _ endY: CGFloat) {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: endX, dy: endY))
            from.press(forDuration: 0.06, thenDragTo: to)
        }
        func shot(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        for index in 0..<2 {
            row.tap()
            XCTAssertTrue(back.waitForExistence(timeout: 8))
            // Vertical pan within the real transcript must not pop the chat.
            drag(0.55, 0.28, 0.55, 0.78)
            XCTAssertTrue(jump.waitForExistence(timeout: 6))
            XCTAssertTrue(back.exists)
            if index == 0 {
                shot("Swipe-history")
                jump.tap()
                XCTAssertTrue(jump.waitForNonExistence(timeout: 6))
                shot("Swipe-bottom")
            }
            // Exercise the interactive UINavigationController gesture, never the back button.
            drag(0.009, 0.47, 0.87, 0.47)
            XCTAssertTrue(row.waitForExistence(timeout: 6))
            XCTAssertFalse(back.exists)
            shot("Swipe-list-\(index)")
        }
    }
}
