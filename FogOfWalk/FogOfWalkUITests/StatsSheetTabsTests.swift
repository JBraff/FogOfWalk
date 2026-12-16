import XCTest

/// The map's one button opens the stats sheet, whose tabs are the only way into Settings.
final class StatsSheetTabsTests: XCTestCase {
    @MainActor
    func testMapButtonOpensAtlasAndSettingsIsATab() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        allowLocationIfAsked()

        let open = app.buttons["openAtlas"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Settings"].exists, "The map must not have its own Settings button")
        open.tap()

        XCTAssertTrue(app.navigationBars["Atlas"].waitForExistence(timeout: 5),
                      "The sheet must open on the Atlas")
        app.tabBars.buttons["Stats"].tap()
        XCTAssertTrue(app.navigationBars["Stats"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["fogStyle"].exists, "Settings must show its controls")

        app.navigationBars["Settings"].buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForNonExistence(timeout: 5),
                      "Done in Settings must close the whole sheet")
        XCTAssertTrue(app.tabBars.firstMatch.waitForNonExistence(timeout: 5))
    }

    /// A fresh simulator asks for location on first launch; answering keeps the map usable.
    @MainActor
    private func allowLocationIfAsked() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for label in ["Allow While Using App", "Allow Once"] {
            let button = springboard.alerts.buttons[label]
            if button.waitForExistence(timeout: 2) {
                button.tap()
                return
            }
        }
    }
}
