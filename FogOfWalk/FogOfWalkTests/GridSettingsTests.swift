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
        }
    }

    func testHighlightIsOnByDefault() async {
        await MainActor.run {
            XCTAssertEqual(GridSettings(defaults: makeDefaults()).todayHighlight, .newToday)
            XCTAssertEqual(GridSettings(defaults: nil).todayHighlight, .newToday)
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

    func testAdminModeIsOffByDefaultAndPersists() async {
        await MainActor.run {
            let defaults = makeDefaults()
            let settings = GridSettings(defaults: defaults)
            XCTAssertFalse(settings.adminMode)
            settings.adminMode = true
            XCTAssertTrue(GridSettings(defaults: defaults).adminMode)
            settings.adminMode = false
            XCTAssertFalse(GridSettings(defaults: defaults).adminMode)
        }
    }

    func testSevenQuickTapsUnlockAdminMode() async {
        await MainActor.run {
            var unlock = AdminUnlock()
            let start = Date()
            for i in 0..<6 {
                XCTAssertFalse(unlock.tap(at: start.addingTimeInterval(Double(i))))
            }
            XCTAssertTrue(unlock.tap(at: start.addingTimeInterval(6)))
            XCTAssertFalse(unlock.tap(at: start.addingTimeInterval(7)), "The count starts over after unlocking")
        }
    }

    func testFlightsShowOnlyInAdminModeOrTheStudyApp() async {
        await MainActor.run {
            XCTAssertFalse(SettingsView.showsAdminSettings(adminMode: false, isStudyApp: false))
            XCTAssertTrue(SettingsView.showsAdminSettings(adminMode: true, isStudyApp: false))
            XCTAssertTrue(SettingsView.showsAdminSettings(adminMode: false, isStudyApp: true))
        }
    }

    func testRelabelStatusText() async {
        await MainActor.run {
            XCTAssertEqual(SettingsView.relabelStatusText(.waiting), "Not started")
            XCTAssertEqual(SettingsView.relabelStatusText(.running(done: 340, total: 1200)),
                           "Running, 340 of \(1200.formatted()) areas")
            XCTAssertEqual(SettingsView.relabelStatusText(.paused(done: 2, total: 3)), "Paused, 2 of 3 areas")
            XCTAssertEqual(SettingsView.relabelStatusText(.done), "Done")
        }
    }

    func testSlowTapStartsTheCountAgain() async {
        await MainActor.run {
            var unlock = AdminUnlock()
            let start = Date()
            for i in 0..<6 {
                XCTAssertFalse(unlock.tap(at: start.addingTimeInterval(Double(i))))
            }
            let late = start.addingTimeInterval(5 + AdminUnlock.maxGap + 1)
            XCTAssertFalse(unlock.tap(at: late), "A slow seventh tap does not unlock")
            for i in 1..<6 {
                XCTAssertFalse(unlock.tap(at: late.addingTimeInterval(Double(i))))
            }
            XCTAssertTrue(unlock.tap(at: late.addingTimeInterval(6)))
        }
    }

    func testTapFlipsBetweenDiscoveredAndVisited() async {
        await MainActor.run {
            XCTAssertEqual(TodayHighlight.off.flipped, .newToday)
            XCTAssertEqual(TodayHighlight.newToday.flipped, .walkedToday)
            XCTAssertEqual(TodayHighlight.walkedToday.flipped, .newToday)
            XCTAssertEqual(TodayHighlight.newToday.basis, .firstVisited)
            XCTAssertEqual(TodayHighlight.walkedToday.basis, .lastVisited)
        }
    }

    func testCountUsesTravelNeutralWording() async {
        await MainActor.run {
            XCTAssertEqual(TodayHighlight.off.countText(count: 3), "3 discovered today")
            XCTAssertEqual(TodayHighlight.newToday.countText(count: 3), "3 discovered")
            XCTAssertEqual(TodayHighlight.walkedToday.countText(count: 7), "7 visited")
            XCTAssertEqual(TodayHighlight.newToday.accessibilityLabel(count: 3, range: .week),
                           "Highlighting 3 discovered in the last 7 days. Tap to highlight visited areas instead.")
            XCTAssertEqual(TodayHighlight.walkedToday.accessibilityLabel(count: 7, range: .today),
                           "Highlighting 7 visited today. Tap to highlight discovered areas instead.")
            for mode in [TodayHighlight.off, .newToday, .walkedToday] {
                for range in HighlightRange.allCases {
                    let label = mode.accessibilityLabel(count: 3, range: range)
                    XCTAssertFalse(label.lowercased().contains("walk"), label)
                }
            }
        }
    }

    func testHighlightRangeDefaultsToTodayAndPersists() async {
        await MainActor.run {
            let defaults = makeDefaults()
            let settings = GridSettings(defaults: defaults)
            XCTAssertEqual(settings.highlightRange, .today)
            settings.highlightRange = .month
            XCTAssertEqual(GridSettings(defaults: defaults).highlightRange, .month)
        }
    }

    func testUnknownStoredRangeFallsBackToToday() async {
        await MainActor.run {
            let defaults = makeDefaults()
            defaults.set("fortnight", forKey: "com.fogofwalk.highlightRange")
            XCTAssertEqual(GridSettings(defaults: defaults).highlightRange, .today)
        }
    }

    func testHighlightRangeCoversTodayWeekAndMonthLikeTheStatsScreen() async {
        await MainActor.run {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 15))!
            func day(_ d: Int, _ m: Int = 12) -> Date {
                calendar.date(from: DateComponents(year: 2026, month: m, day: d))!
            }
            XCTAssertEqual(HighlightRange.allCases.map(\.days), [1, 7, 30])
            XCTAssertEqual(HighlightRange.today.cutoffDate(now: now, calendar: calendar), day(5))
            XCTAssertEqual(HighlightRange.week.cutoffDate(now: now, calendar: calendar), day(29, 11))
            XCTAssertEqual(HighlightRange.month.cutoffDate(now: now, calendar: calendar), day(6, 11))
        }
    }

    func testCutoffFollowsTheRangeAndIsNilWhenOff() async {
        await MainActor.run {
            let settings = GridSettings(defaults: makeDefaults())
            settings.todayHighlight = .walkedToday
            settings.highlightRange = .week
            XCTAssertEqual(settings.highlightCutoffDate, HighlightRange.week.cutoffDate())
            settings.todayHighlight = .off
            XCTAssertNil(settings.highlightCutoffDate)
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
