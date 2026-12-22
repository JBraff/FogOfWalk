import XCTest
@testable import FogOfWalk

// A plain value type on the app's default main actor, so the methods are synchronous.
@MainActor
final class TrackedTimeTests: XCTestCase {
    private let hour: TimeInterval = 60 * 60
    /// On an hour boundary, so each offset below lands in a known bucket.
    private let noon = Date(timeIntervalSinceReferenceDate: 800_000 * 3_600)

    func testTotalsCountThePastDayAndPartOfTheHourItStartsIn() {
        var tracked = TrackedTime()
        tracked.add(600, to: .walkingPace, at: noon.addingTimeInterval(-23.5 * hour))
        tracked.add(300, to: .walkingPace, at: noon.addingTimeInterval(-2 * hour))
        tracked.add(120, to: .faster, at: noon.addingTimeInterval(-2 * hour))
        tracked.add(60, to: .nearRest, at: noon.addingTimeInterval(10 * 60))

        let totals = tracked.totals(now: noon.addingTimeInterval(15 * 60))
        XCTAssertEqual(totals[.walkingPace] ?? 0, 300 + 600 * 0.75, accuracy: 0.001,
                       "The window starts a quarter of the way into the oldest hour")
        XCTAssertEqual(totals[.faster] ?? 0, 120, accuracy: 0.001)
        XCTAssertEqual(totals[.nearRest] ?? 0, 60, accuracy: 0.001, "The current hour counts in full")
        XCTAssertEqual(totals[.noFix] ?? 0, 0, accuracy: 0.001)
        XCTAssertEqual(tracked.totals(now: noon.addingTimeInterval(22 * hour))[.walkingPace] ?? 0, 300, accuracy: 0.001,
                       "The oldest hour has left the day and the next is still whole")
    }

    func testDelayedLowerAccuracyExitSpansMidnightAndDayBoundary() {
        var tracked = TrackedTime()
        tracked.addLowerAccuracy(seconds: 26 * hour, endingAt: noon)
        XCTAssertEqual(tracked.totals(now: noon)[.lowerAccuracy], 24 * hour)
        XCTAssertEqual(tracked.totals(inPast: 7 * 24 * hour, now: noon)[.lowerAccuracy], 26 * hour)
    }

    func testSevenDayTotalsIncludeEarlierDays() {
        var tracked = TrackedTime()
        tracked.add(600, to: .walkingPace, at: noon.addingTimeInterval(-6.5 * 24 * hour))
        tracked.add(300, to: .walkingPace, at: noon.addingTimeInterval(-30 * hour))
        tracked.add(60, to: .walkingPace, at: noon)

        XCTAssertEqual(tracked.totals(now: noon)[.walkingPace] ?? 0, 60, accuracy: 0.001)
        XCTAssertEqual(tracked.totals(inPast: TrackedTime.retention, now: noon)[.walkingPace] ?? 0, 960, accuracy: 0.001)
        XCTAssertEqual(tracked.totals(inPast: 30 * TrackedTime.day, now: noon), tracked.totals(inPast: TrackedTime.retention, now: noon),
                       "A window longer than a week sees only the week that is kept")
    }

    func testHoursOlderThanAWeekAreDroppedAndTheRestSurvivesCoding() throws {
        var tracked = TrackedTime()
        tracked.add(600, to: .walkingPace, at: noon.addingTimeInterval(-8 * 24 * hour))
        tracked.add(300, to: .walkingPace, at: noon.addingTimeInterval(-6 * 24 * hour))
        tracked.add(60, to: .noFix, at: noon)

        var expected = TrackedTime()
        expected.add(300, to: .walkingPace, at: noon.addingTimeInterval(-6 * 24 * hour))
        expected.add(60, to: .noFix, at: noon)
        XCTAssertEqual(tracked, expected)
        XCTAssertEqual(try JSONDecoder().decode(TrackedTime.self, from: JSONEncoder().encode(tracked)), tracked)
    }
}
