import XCTest
@testable import FogOfWalk

// All tests are `async` and work inside `MainActor.run` — see the header of
// ExplorationStoreTests.swift for the iOS 26+ simulator dealloc crash this avoids.
final class GridSettingsTests: XCTestCase {

    private func makeDefaults() -> UserDefaults {
        let name = "fog-grid-settings-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    func testEarlierHighlightSettingBecomesNewToday() async {
        await MainActor.run {
            for (legacy, expected) in [(true, TodayHighlight.newToday), (false, .off)] {
                let defaults = makeDefaults()
                defaults.set(legacy, forKey: "com.fogofwalk.highlightToday")
                XCTAssertEqual(GridSettings(defaults: defaults).todayHighlight, expected)
            }
            XCTAssertEqual(GridSettings(defaults: makeDefaults()).todayHighlight, .off)
        }
    }

    func testTodayHighlightPersistsAndOverridesTheEarlierSetting() async {
        await MainActor.run {
            let defaults = makeDefaults()
            defaults.set(true, forKey: "com.fogofwalk.highlightToday")
            let settings = GridSettings(defaults: defaults)
            settings.todayHighlight = .walkedToday
            XCTAssertEqual(GridSettings(defaults: defaults).todayHighlight, .walkedToday)
            settings.todayHighlight = .off
            XCTAssertEqual(GridSettings(defaults: defaults).todayHighlight, .off)
            XCTAssertNil(settings.highlightCutoffDate)
        }
    }

    func testTapCyclesOffNewWalked() async {
        await MainActor.run {
            XCTAssertEqual(TodayHighlight.off.next, .newToday)
            XCTAssertEqual(TodayHighlight.newToday.next, .walkedToday)
            XCTAssertEqual(TodayHighlight.walkedToday.next, .off)
            XCTAssertEqual(TodayHighlight.newToday.basis, .firstVisited)
            XCTAssertEqual(TodayHighlight.walkedToday.basis, .lastVisited)
        }
    }

    func testTodayCountUsesTravelNeutralWording() async {
        await MainActor.run {
            XCTAssertEqual(TodayHighlight.off.countText(newToday: 3, visitedToday: 7), "3 new today")
            XCTAssertEqual(TodayHighlight.newToday.countText(newToday: 3, visitedToday: 7), "3 new today")
            XCTAssertEqual(TodayHighlight.walkedToday.countText(newToday: 3, visitedToday: 7),
                           "7 visited today")
            XCTAssertEqual(TodayHighlight.newToday.accessibilityLabel(newToday: 3, visitedToday: 7),
                           "Highlighting 3 new today. Tap to highlight every area visited today.")
            XCTAssertEqual(TodayHighlight.walkedToday.accessibilityLabel(newToday: 3, visitedToday: 7),
                           "Highlighting 7 visited today. Tap to turn off.")
            for mode in [TodayHighlight.off, .newToday, .walkedToday] {
                let label = mode.accessibilityLabel(newToday: 3, visitedToday: 7)
                XCTAssertFalse(label.lowercased().contains("walk"), label)
            }
        }
    }

    func testLocationMarkerDefaultsToShownAndPersists() async {
        await MainActor.run {
            let defaults = makeDefaults()
            XCTAssertTrue(GridSettings(defaults: defaults).showLocationMarker)
            let settings = GridSettings(defaults: defaults)
            settings.showLocationMarker = false
            XCTAssertFalse(GridSettings(defaults: defaults).showLocationMarker)
            settings.showLocationMarker = true
            XCTAssertTrue(GridSettings(defaults: defaults).showLocationMarker)
        }
    }

    func testBoostVisitedAreasDefaultsToOn() async {
        await MainActor.run {
            XCTAssertTrue(GridSettings(defaults: makeDefaults()).boostVisitedAreas)
            XCTAssertTrue(GridSettings(defaults: nil).boostVisitedAreas)
        }
    }

    func testBoostVisitedAreasEnablesOnUpgradeAndPersistsLaterChoices() async {
        await MainActor.run {
            for previousChoice in [false, true] {
                let defaults = makeDefaults()
                defaults.set(previousChoice, forKey: "com.fogofwalk.boostVisitedAreas")

                let settings = GridSettings(defaults: defaults)
                XCTAssertTrue(settings.boostVisitedAreas)
                settings.boostVisitedAreas = false
                XCTAssertFalse(GridSettings(defaults: defaults).boostVisitedAreas)
                settings.boostVisitedAreas = true
                XCTAssertTrue(GridSettings(defaults: defaults).boostVisitedAreas)
            }
        }
    }

    func testFogStyleDefaultsToOriginalAndPersists() async {
        await MainActor.run {
            let defaults = makeDefaults()
            XCTAssertEqual(GridSettings(defaults: defaults).fogStyle, .original)
            let settings = GridSettings(defaults: defaults)
            settings.fogStyle = .trail
            XCTAssertEqual(GridSettings(defaults: defaults).fogStyle, .trail)
            settings.fogStyle = .spotlight
            XCTAssertEqual(GridSettings(defaults: defaults).fogStyle, .spotlight)

            defaults.set("unknown", forKey: "com.fogofwalk.fogStyle")
            XCTAssertEqual(GridSettings(defaults: defaults).fogStyle, .original)
            XCTAssertEqual(FogStyle.allCases.map(\.title), ["Original", "Trail", "Spotlight"])
        }
    }
}
