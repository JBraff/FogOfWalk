import XCTest
import CoreData
import CoreLocation
@testable import FogOfWalk

// All tests are `async` and work inside `MainActor.run` — see the header of
// ExplorationStoreTests.swift for the iOS 26+ simulator dealloc crash this avoids.
final class FlightModeTests: XCTestCase {

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeInMemoryContainer() -> NSPersistentContainer {
        let container = NSPersistentContainer(name: "FogOfWalk")
        let description = NSPersistentStoreDescription()
        description.type = NSInMemoryStoreType
        container.persistentStoreDescriptions = [description]
        container.loadPersistentStores { _, error in
            if let error { XCTFail("In-memory store failed: \(error)") }
        }
        return container
    }

    /// A sample at the centre of cell (x, 16), `seconds` after `start`. Near (0°, 0°) one
    /// cell is about 50 m on both axes.
    private func sample(x: Int32, speed: CLLocationSpeed, at seconds: TimeInterval,
                        accuracy: CLLocationAccuracy = 10) -> CLLocation {
        CLLocation(coordinate: GridMath.center(for: CellID(x: x, y: 16)), altitude: 0,
                   horizontalAccuracy: accuracy, verticalAccuracy: -1, course: -1, speed: speed,
                   timestamp: start.addingTimeInterval(seconds))
    }

    func testOnlyPlaneSpeedStartsFlightModeAndItLastsUntilTaxiSpeed() async {
        await MainActor.run {
            let mode = FlightMode(defaults: nil)
            // Motorway and high-speed train speeds are recorded.
            XCTAssertTrue(mode.shouldRecord(sample(x: 0, speed: 35, at: 0)).record)
            XCTAssertTrue(mode.shouldRecord(sample(x: 1, speed: 89, at: 1)).record)
            XCTAssertFalse(mode.isInFlight)

            // One fast sample is skipped but may be an error; the second starts flight mode.
            XCTAssertFalse(mode.shouldRecord(sample(x: 3, speed: 100, at: 2)).record)
            XCTAssertFalse(mode.isInFlight)
            XCTAssertFalse(mode.shouldRecord(sample(x: 6, speed: 100, at: 3)).record)
            XCTAssertEqual(mode.since, start.addingTimeInterval(3))
            // The descent and landing roll are slower than a train but still in flight.
            XCTAssertFalse(mode.shouldRecord(sample(x: 8, speed: 70, at: 4)).record)
            XCTAssertFalse(mode.shouldRecord(sample(x: 9, speed: 30, at: 5)).record)
            XCTAssertTrue(mode.isInFlight)

            XCTAssertTrue(mode.shouldRecord(sample(x: 10, speed: 12, at: 6)).record)
            XCTAssertNil(mode.since)
        }
    }

    func testStartingFlightModeReportsTheTakeoffCells() async {
        await MainActor.run {
            let mode = FlightMode(defaults: nil)
            @MainActor func record(x: Int32, speed: CLLocationSpeed, at seconds: TimeInterval) {
                XCTAssertTrue(mode.shouldRecord(sample(x: x, speed: speed, at: seconds)).record)
                mode.noteNewCell(CellID(x: x, y: 16))
            }
            record(x: 0, speed: 45, at: 0)       // a fast drive long before the flight
            record(x: 1, speed: 8, at: 700)      // taxiing
            record(x: 2, speed: 45, at: 760)     // takeoff run
            record(x: 3, speed: 85, at: 780)     // climbing
            _ = mode.shouldRecord(sample(x: 9, speed: 110, at: 800))
            // Fixes stopped during the climb; the window still reaches back from the last cell.
            let entry = mode.shouldRecord(sample(x: 9_000, speed: 230, at: 2_000))
            XCTAssertFalse(entry.record)
            XCTAssertEqual(entry.takeoff, [CellID(x: 2, y: 16), CellID(x: 3, y: 16)])
            // Reported once: later flight samples remove nothing more.
            XCTAssertEqual(mode.shouldRecord(sample(x: 20, speed: 230, at: 801)).takeoff, [])
        }
    }

    func testSpeedIsDerivedFromPositionsWhenASampleReportsNone() async {
        await MainActor.run {
            let mode = FlightMode(defaults: nil)
            XCTAssertTrue(mode.shouldRecord(sample(x: 0, speed: -1, at: 0)).record)
            // Too soon to judge: a second sample moments later is recorded as before.
            XCTAssertTrue(mode.shouldRecord(sample(x: 400, speed: -1, at: 2)).record)
            XCTAssertFalse(mode.isInFlight)
            // 20 km in a minute from the first sample, and again in the next.
            XCTAssertFalse(mode.shouldRecord(sample(x: 400, speed: -1, at: 60)).record)
            XCTAssertFalse(mode.shouldRecord(sample(x: 800, speed: -1, at: 120)).record)
            XCTAssertTrue(mode.isInFlight)
            // A coarse fix nearby may still be moving fast, so it cannot end the flight.
            XCTAssertFalse(mode.shouldRecord(sample(x: 802, speed: -1, at: 180, accuracy: 3_000)).record)
            XCTAssertTrue(mode.isInFlight)
            // Nor can the next fix, measured from the coarse one.
            XCTAssertFalse(mode.shouldRecord(sample(x: 804, speed: -1, at: 240)).record)
            // Two good fixes a minute apart that barely moved: landed.
            XCTAssertTrue(mode.shouldRecord(sample(x: 806, speed: -1, at: 300)).record)
            XCTAssertFalse(mode.isInFlight)
        }
    }

    func testASingleFastSampleDoesNotStartFlightMode() async {
        await MainActor.run {
            let mode = FlightMode(defaults: nil)
            XCTAssertTrue(mode.shouldRecord(sample(x: 0, speed: 33, at: 0)).record)
            XCTAssertFalse(mode.shouldRecord(sample(x: 40, speed: 140, at: 1)).record)
            XCTAssertTrue(mode.shouldRecord(sample(x: 2, speed: 33, at: 2)).record)
            XCTAssertFalse(mode.shouldRecord(sample(x: 40, speed: 140, at: 3)).record)
            XCTAssertFalse(mode.isInFlight)
        }
    }

    /// One wrong position looks fast twice: on the way out and on the way back.
    func testAPositionErrorAndTheReturnFromItDoNotStartFlightMode() async {
        await MainActor.run {
            let mode = FlightMode(defaults: nil)
            XCTAssertTrue(mode.shouldRecord(sample(x: 0, speed: 60, at: -5)).record)
            mode.noteNewCell(CellID(x: 0, y: 16))
            XCTAssertTrue(mode.shouldRecord(sample(x: 0, speed: -1, at: 0)).record)
            for (x, seconds) in [(Int32(40), 10.0), (0, 20), (40, 30), (0, 40)] {
                let outlier = mode.shouldRecord(sample(x: x, speed: -1, at: seconds))
                XCTAssertFalse(outlier.record)
                XCTAssertEqual(outlier.takeoff, [])
            }
            XCTAssertFalse(mode.isInFlight)
            // The same holds for a wrong position that reports a speed.
            XCTAssertFalse(mode.shouldRecord(sample(x: 40, speed: 200, at: 41)).record)
            XCTAssertFalse(mode.shouldRecord(sample(x: 0, speed: 200, at: 42)).record)
            XCTAssertFalse(mode.isInFlight)
            XCTAssertTrue(mode.shouldRecord(sample(x: 0, speed: 1, at: 43)).record)
        }
    }

    /// Fixes with no speed between two that have one are part of the same takeoff.
    func testTakeoffCellsWithoutASpeedAreRemovedToo() async {
        await MainActor.run {
            let mode = FlightMode(defaults: nil)
            XCTAssertTrue(mode.shouldRecord(sample(x: 0, speed: 60, at: 0)).record)
            mode.noteNewCell(CellID(x: 0, y: 16))
            XCTAssertTrue(mode.shouldRecord(sample(x: 3, speed: -1, at: 3)).record)
            mode.noteNewCell(CellID(x: 3, y: 16))
            _ = mode.shouldRecord(sample(x: 9, speed: 110, at: 5))
            XCTAssertEqual(mode.shouldRecord(sample(x: 14, speed: 110, at: 6)).takeoff,
                           [CellID(x: 0, y: 16), CellID(x: 3, y: 16)])
        }
    }

    func testACoarseFixFarAwayDoesNotStartFlightMode() async {
        await MainActor.run {
            let mode = FlightMode(defaults: nil)
            XCTAssertTrue(mode.shouldRecord(sample(x: 0, speed: -1, at: 0)).record)
            // 5 km away in 20 seconds, but the fix is only good to 5 km.
            XCTAssertTrue(mode.shouldRecord(sample(x: 100, speed: -1, at: 20, accuracy: 5_000)).record)
            XCTAssertFalse(mode.isInFlight)
        }
    }

    func testFlightModeSurvivesARelaunch() async {
        await MainActor.run {
            let suite = "fog-flight-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            XCTAssertFalse(FlightMode(defaults: defaults).isInFlight)
            let first = FlightMode(defaults: defaults)
            _ = first.shouldRecord(sample(x: 0, speed: 230, at: -1))
            _ = first.shouldRecord(sample(x: 5, speed: 230, at: 0))

            let relaunched = FlightMode(defaults: defaults)
            XCTAssertEqual(relaunched.since, start)
            // A first sample with no speed cannot end the flight.
            XCTAssertFalse(relaunched.shouldRecord(sample(x: 50, speed: -1, at: 600)).record)
            XCTAssertTrue(relaunched.shouldRecord(sample(x: 51, speed: 3, at: 4_000)).record)
            XCTAssertFalse(FlightMode(defaults: defaults).isInFlight)
        }
    }

    /// Flight mode the app never saw end, such as a phone switched off before landing, must
    /// not keep dropping samples that have no speed.
    func testFlightModeLeftOnForADayEnds() async {
        await MainActor.run {
            let mode = FlightMode(defaults: nil)
            _ = mode.shouldRecord(sample(x: 0, speed: 230, at: 0))
            _ = mode.shouldRecord(sample(x: 5, speed: 230, at: 1))
            XCTAssertTrue(mode.isInFlight)
            XCTAssertTrue(mode.shouldRecord(sample(x: 9, speed: -1, at: 25 * 3_600)).record)
            XCTAssertFalse(mode.isInFlight)
        }
    }

    // MARK: - Recording

    func testRecorderSkipsAFlightAndRemovesItsTakeoff() async {
        await MainActor.run {
            let container = makeInMemoryContainer()
            let store = ExplorationStore(container: container)
            let landmarks = LandmarkStore(container: container, defaults: nil)
            let diagnostics = FlightTestDiagnostics()
            let mode = FlightMode(defaults: nil)
            let recorder = ExplorationRecorder(store: store, landmarks: landmarks,
                                               diagnostics: diagnostics, flightMode: mode)
            func landmark(_ id: String, x: Int32) -> WikidataLandmark {
                let centre = GridMath.center(for: CellID(x: x, y: 16))
                return WikidataLandmark(id: id, name: id, description: nil, lat: centre.latitude,
                                        lon: centre.longitude, category: "museum", imageURL: nil)
            }
            landmarks.addLandmarks([landmark("Terminal", x: 0), landmark("Climb", x: 300),
                                    landmark("Cruise", x: 5_000)], visitedCells: [])

            recorder.record(sample(x: 0, speed: 5, at: 0))        // taxiing
            recorder.record(sample(x: 100, speed: 60, at: 60))    // takeoff run
            recorder.record(sample(x: 300, speed: 90, at: 90))    // climbing
            XCTAssertEqual(store.totalVisitedCount, 3)
            XCTAssertEqual(landmarks.totalDiscovered, 2)

            recorder.record(sample(x: 4_000, speed: 230, at: 119))
            XCTAssertTrue(recorder.record(sample(x: 5_000, speed: 230, at: 120)),
                          "Removing the takeoff must ask for a fog repaint")
            recorder.record(sample(x: 6_000, speed: 230, at: 125))
            XCTAssertEqual(store.visitedCellsCache, [CellID(x: 0, y: 16)])
            XCTAssertEqual(landmarks.allLandmarks.filter(\.isDiscovered).map(\.identifier), ["Terminal"])
            XCTAssertEqual(landmarks.totalDiscovered, 1)
            XCTAssertEqual(diagnostics.lifecycle, ["flight_mode started"])

            recorder.record(sample(x: 90_000, speed: 4, at: 7_200))   // taxiing after landing
            XCTAssertEqual(store.visitedCellsCache, [CellID(x: 0, y: 16), CellID(x: 90_000, y: 16)])
            XCTAssertEqual(diagnostics.lifecycle, ["flight_mode started", "flight_mode ended"])
        }
    }
}

private final class FlightTestDiagnostics: LocationDiagnosticRecording {
    private(set) var lifecycle: [String] = []
    func recordLifecycle(_ name: String, detail: String?) { lifecycle.append("\(name) \(detail ?? "")") }
    func recordBatch(_ locations: [CLLocation], receivedAt: Date, sessionStartedAt: Date?) {}
    func recordDownstream(cell: CellID, isNew: Bool, discoveries: Int, dayRollover: Bool) {}
}
