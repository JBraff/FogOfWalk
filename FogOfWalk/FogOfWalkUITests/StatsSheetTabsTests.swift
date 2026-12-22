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

    // Saved tracked time is passed as launch arguments, which override the app's defaults.
    @MainActor
    func testAdminSettingsShowWhatUnpausedTrackingWasDoing() {
        continueAfterFailure = false
        allowLocationIfAsked()
        let hour = Int(Date().timeIntervalSinceReferenceDate / 3_600)
        let saved = #"{"hours":{"\#(hour)":{"nearRest":18300,"walkingPace":4200,"faster":1500,"noFix":0,"lowerAccuracy":600},"\#(hour - 72)":{"walkingPace":3600}}}"#
        let app = XCUIApplication()
        app.launchArguments = ["-com.fogofwalk.adminMode", "YES",
                               "-com.fogofwalk.pauseWhenStill.trackedTime",
                               "<" + saved.utf8.map { String(format: "%02x", $0) }.joined() + ">"]
        app.launch()

        XCTAssertTrue(app.buttons["openAtlas"].waitForExistence(timeout: 10))
        app.buttons["openAtlas"].tap()
        app.tabBars.buttons["Settings"].tap()
        let tracked = app.descendants(matching: .any)["pauseWhenStillTrackedTime"]
        for _ in 0..<4 where !tracked.exists { app.swipeUp() }
        XCTAssertTrue(tracked.waitForExistence(timeout: 5), "Admin Settings must show the tracking breakdown")
        for part in ["Full accuracy requested, 6 hr, 40 min", "Lower accuracy near rest, 10 min",
                     "Near where it last rested, 5 hr, 5 min", "At walking pace, 1 hr, 10 min",
                     "Faster, 25 min", "Waiting for a location, 0 min"] {
            XCTAssertTrue(tracked.label.contains(part), "\(part) missing from: \(tracked.label)")
        }
        let week = app.descendants(matching: .any)["pauseWhenStillTrackedTimeWeek"]
        for _ in 0..<4 where !week.isHittable { app.swipeUp() }
        XCTAssertTrue(week.waitForExistence(timeout: 5), "Admin Settings must show the 7-day breakdown")
        XCTAssertTrue(week.label.contains("past 7 days"), week.label)
        XCTAssertTrue(week.label.contains("Full accuracy requested, 7 hr, 40 min"), week.label)
        XCTAssertTrue(week.label.contains("Lower accuracy near rest, 10 min"), week.label)
        XCTAssertTrue(week.label.contains("At walking pace, 2 hr, 10 min"),
                      "The week adds the hour from three days ago: \(week.label)")
    }

    // Regression: a replacement in the Settings tab left the Atlas showing a place it removed.
    // The fixture swaps Alder's cell for Birch's at the same count.
    @MainActor
    func testReplacementInSettingsRefreshesTheAtlas() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-atlas-replacement-fixture"]
        app.launch()

        XCTAssertTrue(app.staticTexts["Alder"].waitForExistence(timeout: 10))

        app.tabBars.buttons["Settings"].tap()
        app.buttons["Replace With Fictional History"].tap()
        app.tabBars.buttons["Atlas"].tap()

        XCTAssertTrue(app.navigationBars["Atlas"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Birch"].waitForExistence(timeout: 5),
                      "The Atlas must show the places after a replacement")
        XCTAssertFalse(app.staticTexts["Alder"].exists)
    }

    // The share image needs a map snapshot, so this test needs the network.
    @MainActor
    func testTappingAPlaceShowsItsImageFullScreen() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-atlas-replacement-fixture"]
        app.launch()

        let alder = app.staticTexts["Alder"]
        XCTAssertTrue(alder.waitForExistence(timeout: 10))
        alder.tap()

        // The pager also makes the page beside the one on screen, so each image is found by its place.
        let fullScreen = fullScreenImage(of: "Alder", in: app)
        XCTAssertTrue(fullScreen.waitForExistence(timeout: 30), "Tapping a place must show its image full screen")
        XCTAssertTrue(app.buttons["atlasShare"].exists, "Share must be offered with the image")

        app.buttons["atlasFullScreenClose"].tap()
        XCTAssertTrue(fullScreen.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Atlas"].exists, "Closing must return to the Atlas")

        alder.tap()
        XCTAssertTrue(fullScreen.waitForExistence(timeout: 5), "The image made earlier opens again")
        app.buttons["Vivid"].tap()
        XCTAssertTrue(fullScreen.waitForExistence(timeout: 30), "The other look must load")
        app.buttons["Original"].tap()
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

        alder.tap()
        XCTAssertTrue(fullScreen.waitForExistence(timeout: 5))
        // Regression: making the images beside the new place while the pager settled left it
        // resting part way between two places.
        let cedar = fullScreenImage(of: "Cedar", in: app)
        fullScreen.swipeLeft()
        XCTAssertTrue(cedar.waitForExistence(timeout: 30), "Swiping left must show the next place")
        XCTAssertTrue(waitForWholePage(cedar), "The pager must come to rest on the next place")
        let dogwood = fullScreenImage(of: "Dogwood", in: app)
        cedar.swipeLeft()
        XCTAssertTrue(dogwood.waitForExistence(timeout: 30), "Swiping left again must show the place after")
        XCTAssertTrue(waitForWholePage(dogwood), "The pager must come to rest on the place after")
        dogwood.swipeRight()
        XCTAssertTrue(waitForWholePage(cedar), "Swiping right must come back to rest on the previous place")
        cedar.swipeRight()
        XCTAssertTrue(waitForHittable(fullScreen), "Swiping right must go back to the first place")

        app.buttons["atlasShowOnMap"].tap()
        XCTAssertTrue(fullScreen.waitForNonExistence(timeout: 5), "Show on Map must close the image")
    }

    @MainActor
    private func fullScreenImage(of place: String, in app: XCUIApplication) -> XCUIElement {
        app.images.matching(NSPredicate(format: "identifier == 'atlasFullScreenImage' AND label == %@",
                                        "Share image for \(place)")).firstMatch
    }

    @MainActor
    private func waitForHittable(_ element: XCUIElement) -> Bool {
        XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"),
                                                         object: element)],
                         timeout: 5) == .completed
    }

    /// Waits for the image to be centred on screen, as on a page the pager has come to rest on.
    @MainActor
    private func waitForWholePage(_ element: XCUIElement) -> Bool {
        let predicate = NSPredicate { object, _ in
            guard let element = object as? XCUIElement, element.exists else { return false }
            // Centred on screen: an image taller than 4:5 is fitted to the height, so it need
            // not reach the screen's edges.
            let screen = XCUIApplication().windows.firstMatch.frame
            return abs(element.frame.midX - screen.midX) < 1
        }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
                                timeout: 5) == .completed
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
