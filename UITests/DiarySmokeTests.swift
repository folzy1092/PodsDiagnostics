import XCTest

final class DiarySmokeTests: XCTestCase {
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<4 {
            if element.exists && element.isHittable { return }
            app.swipeUp()
        }
        XCTAssertTrue(element.exists && element.isHittable)
    }

    @MainActor
    func testObservationCanBeSavedWithoutOpeningAudio() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let start = app.buttons["p0-start"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        start.tap()

        let confirmed = app.buttons["p0-confirm"]
        let begin = app.buttons["p0-begin"]
        reveal(begin, in: app)
        XCTAssertFalse(begin.isEnabled)
        XCTAssertTrue(confirmed.isHittable)
        confirmed.tap()
        XCTAssertTrue(confirmed.isSelected)
        XCTAssertTrue(begin.isEnabled)
        begin.tap()

        // A UIKit touch-down must remain disabled until the real five-second stabilization ends.
        let mark = app.buttons["p0-mark"]
        XCTAssertTrue(mark.waitForExistence(timeout: 10))
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: mark)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 12), .completed)
        mark.tap()
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Затихло"), object: mark)
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 5), .completed)
        let finish = app.buttons["p0-finish"]
        XCTAssertTrue(finish.waitForExistence(timeout: 12))
        reveal(finish, in: app)
        finish.tap()

        let unanswered = app.buttons["p0-save-unanswered"]
        reveal(unanswered, in: app)
        unanswered.tap()
        XCTAssertTrue(app.navigationBars["Результат"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertEqual(app.state, .runningForeground)
    }
}
