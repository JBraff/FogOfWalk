import XCTest

/// The map's one button opens the stats sheet, whose tabs are the only way into Settings.
final class StatsSheetTabsTests: XCTestCase {
    @MainActor
    func testMapButtonOpensAtlasAndSettingsIsATab() {
        continueAfterFailure = false
        allowLocationIfAsked()
        let app = XCUIApplication()
        app.launch()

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

    // Regression: a replacement in the Settings tab left the Atlas on a place it removed,
    // with Show on Map still offered. The fixture swaps Alder's cell for Birch's at the same count.
    @MainActor
    func testReplacementInSettingsReturnsTheAtlasToItsList() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-atlas-replacement-fixture"]
        app.launch()

        let alder = app.staticTexts["Alder"]
        XCTAssertTrue(alder.waitForExistence(timeout: 10))
        alder.tap()
        XCTAssertTrue(app.navigationBars["Alder"].waitForExistence(timeout: 5))

        app.tabBars.buttons["Settings"].tap()
        app.buttons["Replace With Fictional History"].tap()
        app.tabBars.buttons["Atlas"].tap()

        XCTAssertTrue(app.navigationBars["Atlas"].waitForExistence(timeout: 5),
                      "The Atlas must go back to its list after a replacement")
        XCTAssertFalse(app.navigationBars["Alder"].exists)
        XCTAssertTrue(app.staticTexts["Birch"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Alder"].exists)
    }

    // The share image needs a map snapshot, so this test needs the network.
    @MainActor
    func testTappingTheShareImageShowsItFullScreen() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-atlas-replacement-fixture"]
        app.launch()

        let alder = app.staticTexts["Alder"]
        XCTAssertTrue(alder.waitForExistence(timeout: 10))
        alder.tap()

        let image = app.buttons["atlasShareImage"]
        XCTAssertTrue(image.waitForExistence(timeout: 30), "The share image must load")
        image.tap()

        let fullScreen = app.images["atlasFullScreenImage"]
        XCTAssertTrue(fullScreen.waitForExistence(timeout: 5), "Tapping the image must show it full screen")

        app.buttons["atlasFullScreenClose"].tap()
        XCTAssertTrue(fullScreen.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Alder"].exists, "Closing must return to the place screen")

        image.tap()
        XCTAssertTrue(fullScreen.waitForExistence(timeout: 5))
        XCTAssertEqual(fullScreen.value as? String, "Fit to screen")
        fullScreen.pinch(withScale: 3, velocity: 1)
        XCTAssertEqual(fullScreen.value as? String, "Zoomed in", "Pinching must zoom the image")
        fullScreen.tap()
        XCTAssertTrue(fullScreen.exists, "A tap while zoomed must zoom out, not close")
        XCTAssertTrue(waitForValue("Fit to screen", of: fullScreen))

        fullScreen.doubleTap()
        XCTAssertTrue(waitForValue("Zoomed in", of: fullScreen), "Double-tap must zoom in")
        fullScreen.doubleTap()
        XCTAssertTrue(waitForValue("Fit to screen", of: fullScreen), "Double-tap must zoom back out")

        fullScreen.tap()
        XCTAssertTrue(fullScreen.waitForNonExistence(timeout: 5), "A tap when not zoomed must close it")
    }

    @MainActor
    private func waitForValue(_ value: String, of element: XCUIElement) -> Bool {
        let predicate = NSPredicate(format: "value == %@", value)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
                                timeout: 5) == .completed
    }

    /// A fresh simulator asks for location on first launch; answering keeps the map usable.
    /// The monitor runs only when that alert blocks a tap, so an answered simulator waits for nothing.
    @MainActor
    private func allowLocationIfAsked() {
        addUIInterruptionMonitor(withDescription: "Location permission") { alert in
            for label in ["Allow While Using App", "Allow Once"] where alert.buttons[label].exists {
                alert.buttons[label].tap()
                return true
            }
            return false
        }
    }
}
