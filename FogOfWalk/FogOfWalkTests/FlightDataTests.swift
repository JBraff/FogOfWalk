import XCTest
import CoreData
import CoreLocation
@testable import FogOfWalk

// All tests are `async` and work inside `MainActor.run` — see the header of
// ExplorationStoreTests.swift for the iOS 26+ simulator dealloc crash this avoids.
final class FlightDataTests: XCTestCase {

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

    /// Builds a history along the equator, one sample a second, as the cells it would add.
    private struct Track {
        let start: Date
        var seconds: TimeInterval = 0
        var meters: Double = 0
        var visits: [FlightData.Visit] = []
        private var seen: Set<CellID> = []

        init(start: Date) { self.start = start }

        /// The cells added by the most recent `move`.
        private(set) var lastLeg: Set<CellID> = []

        mutating func move(for duration: Int, at speed: Double, locality: String? = nil) {
            lastLeg = []
            for _ in 0..<duration {
                seconds += 1
                meters += speed
                let cell = CellID(x: Int32(meters / kCellSizeMeters), y: 0)
                guard seen.insert(cell).inserted else { continue }
                visits.append(.init(cell: cell, firstVisited: start.addingTimeInterval(seconds),
                                    locality: locality))
                lastLeg.insert(cell)
            }
        }

        /// A stretch with nothing recorded, such as a phone that found no position.
        mutating func gap(for duration: TimeInterval, covering distance: Double) {
            seconds += duration
            meters += distance
        }
    }

    // MARK: - Finding flights

    func testAFullyRecordedFlightIsFoundBetweenItsTaxiing() async {
        await MainActor.run {
            var track = Track(start: start)
            track.move(for: 60, at: 5, locality: "Springfield")
            let departure = track.lastLeg
            track.move(for: 60, at: 70, locality: "Springfield")      // takeoff run and climb
            let takeoff = track.lastLeg
            track.move(for: 600, at: 230)
            let cruise = track.lastLeg
            track.move(for: 60, at: 70, locality: "Shelbyville")      // approach and landing roll
            let landing = track.lastLeg
            track.move(for: 60, at: 5, locality: "Shelbyville")
            let arrival = track.lastLeg

            let flights = FlightData.findFlights(in: track.visits.shuffled())
            XCTAssertEqual(flights.count, 1)
            let flight = flights[0]
            XCTAssertTrue(flight.cells.isSuperset(of: cruise))
            XCTAssertTrue(flight.cells.isDisjoint(with: departure.union(arrival)))
            // Speed is measured over `speedWindow`, so that much of each end may be kept.
            let kept = takeoff.union(landing).subtracting(flight.cells)
            XCTAssertLessThanOrEqual(kept.count, 2 * Int(FlightData.speedWindow))
            XCTAssertEqual(flight.origin, "Springfield")
            XCTAssertEqual(flight.destination, "Shelbyville")
        }
    }

    func testAHighSpeedTrainIsNotAFlight() async {
        await MainActor.run {
            var track = Track(start: start)
            track.move(for: 120, at: 2)
            track.move(for: 1_500, at: 89)
            track.move(for: 120, at: 2)
            XCTAssertEqual(FlightData.findFlights(in: track.visits), [])
        }
    }

    func testAFlightWithNothingRecordedInTheAirRemovesNothing() async {
        await MainActor.run {
            var track = Track(start: start)
            track.move(for: 120, at: 2)
            track.gap(for: 7_200, covering: 1_600_000)
            track.move(for: 120, at: 2)
            XCTAssertEqual(FlightData.findFlights(in: track.visits), [])
        }
    }

    func testCellsRecordedInTheAirBetweenGapsAreRemoved() async {
        await MainActor.run {
            var track = Track(start: start)
            track.move(for: 120, at: 2, locality: "Ogdenville")
            track.gap(for: 1_800, covering: 400_000)
            track.move(for: 120, at: 230)
            let airborne = track.lastLeg
            track.gap(for: 1_800, covering: 400_000)
            track.move(for: 120, at: 2, locality: "Shelbyville")

            let flights = FlightData.findFlights(in: track.visits)
            XCTAssertEqual(flights.map(\.cells), [airborne])
            XCTAssertEqual(flights.first?.origin, "Ogdenville")
            XCTAssertEqual(flights.first?.destination, "Shelbyville")
        }
    }

    /// The last cells before tracking stopped mid-flight are in the air, even though the next
    /// cell, days later, is not far enough away to look like flying.
    func testAFlightThatStopsRecordingInTheAirIsRemovedToItsLastCell() async {
        await MainActor.run {
            var track = Track(start: start)
            track.move(for: 120, at: 2)
            track.gap(for: 1_800, covering: 400_000)
            track.move(for: 100, at: 230)
            let airborne = track.lastLeg
            track.gap(for: 3 * 86_400, covering: 400_000)
            track.move(for: 120, at: 2)
            XCTAssertEqual(FlightData.findFlights(in: track.visits).map(\.cells), [airborne])
        }
    }

    func testCellsVisitedOnAnotherDayAreKeptUnlessThatDayWasAlsoAFlight() async {
        await MainActor.run {
            var track = Track(start: start)
            track.move(for: 120, at: 2)
            track.gap(for: 1_800, covering: 400_000)
            track.move(for: 120, at: 230)
            let airborne = track.lastLeg
            track.gap(for: 1_800, covering: 400_000)
            track.move(for: 120, at: 2)

            var visits = track.visits
            let first = visits.firstIndex { airborne.contains($0.cell) }!
            // Walked a week later.
            visits[first].daysVisited = 2
            visits[first].lastVisited = start.addingTimeInterval(7 * 86_400)
            // Flown over again during the same stretch.
            visits[first + 1].daysVisited = 2
            visits[first + 1].lastVisited = visits[first + 5].firstVisited

            let removed = FlightData.findFlights(in: visits).first?.cells
            XCTAssertEqual(removed, airborne.subtracting([visits[first].cell]))
        }
    }

    /// Merging two backups keeps the later visit date but the larger day count, so a square
    /// flown over in one history and walked a week later in the other still counts one day.
    func testASquareWalkedLaterIsKeptAfterABackupMergeLeftItsDayCountAtOne() async throws {
        try await MainActor.run {
            let container = makeInMemoryContainer()
            let store = ExplorationStore(container: container)
            var track = Track(start: start)
            track.move(for: 120, at: 2)
            track.gap(for: 1_800, covering: 400_000)
            track.move(for: 120, at: 230)
            let airborne = track.lastLeg
            track.gap(for: 1_800, covering: 400_000)
            track.move(for: 120, at: 2)
            let walked = try XCTUnwrap(track.visits.first { airborne.contains($0.cell) })
            store.configure()
            func backup(_ visit: FlightData.Visit, at date: Date) -> BackupVisitedCell {
                BackupVisitedCell(cellX: visit.cell.x, cellY: visit.cell.y, cellSizeMeters: kCellSizeMeters,
                                  firstVisited: date, locality: nil, lastVisited: date, daysVisited: 1)
            }
            try store.addCells(track.visits.map { backup($0, at: $0.firstVisited) })
            try store.addCells([backup(walked, at: start.addingTimeInterval(7 * 86_400))])

            let scan = try FlightData.scan(store: store, landmarkStore: LandmarkStore(container: container,
                                                                                    defaults: nil))
            XCTAssertEqual(scan.cells, airborne.subtracting([walked.cell]))
        }
    }

    /// A second flight's departure is known only from the jump between two airports. A
    /// square walked at the first airport after its last new cell was not walked in the air.
    func testASquareWalkedBeforeALaterDepartureIsNotTakenForFlownOver() async {
        await MainActor.run {
            var track = Track(start: start)
            track.move(for: 120, at: 2)
            track.gap(for: 1_800, covering: 400_000)
            track.move(for: 120, at: 230)        // an approach over the arrival airport
            let approach = track.lastLeg
            track.gap(for: 1_800, covering: 400_000)
            track.move(for: 120, at: 2)

            // Days later: back at that airport, then a flight with nothing recorded in the air.
            track.gap(for: 5 * 86_400, covering: 0)
            track.move(for: 120, at: 2)
            let departure = track.visits.last!.firstVisited
            track.gap(for: 1_800, covering: 400_000)
            track.move(for: 120, at: 2)

            var visits = track.visits
            let walked = visits.firstIndex { approach.contains($0.cell) }!
            visits[walked].daysVisited = 2
            visits[walked].lastVisited = departure.addingTimeInterval(60)

            let flights = FlightData.findFlights(in: visits)
            XCTAssertEqual(flights.map(\.cells), [approach.subtracting([visits[walked].cell])])
        }
    }

    /// A backup import stamps cells that had no date with the time of the import. Far from
    /// where recording resumes, they must not look like a flight home.
    func testCellsDatedTogetherByAnImportAreNotAFlight() async {
        await MainActor.run {
            var visits = (0..<200).map { index in
                FlightData.Visit(cell: CellID(x: 100_000 + Int32(index), y: 0),
                                 firstVisited: start.addingTimeInterval(Double(index) / 10_000))
            }
            var track = Track(start: start.addingTimeInterval(6 * 3_600))
            track.move(for: 600, at: 2)
            visits += track.visits
            XCTAssertEqual(FlightData.findFlights(in: visits), [])
        }
    }

    // MARK: - Removing

    private func landmark(_ id: String, at cell: CellID) -> WikidataLandmark {
        let centre = GridMath.center(for: cell)
        return WikidataLandmark(id: id, name: id, description: nil, lat: centre.latitude,
                                lon: centre.longitude, category: "museum", imageURL: nil)
    }

    func testRemoveDeletesCellsAndTheLandmarksOnlyTheyFound() async throws {
        try await MainActor.run {
            let container = makeInMemoryContainer()
            let store = ExplorationStore(container: container)
            let landmarks = LandmarkStore(container: container, defaults: nil)
            let walked = CellID(x: 16, y: 16), flown = CellID(x: 5_000, y: 16)
            let besideWalked = CellID(x: 17, y: 16)
            store.configure()
            store.loadRecentCells(since: .distantPast)
            for cell in [walked, flown, besideWalked] { store.addCell(cell) }
            // "Shared" is within reach of both the walked cell and the removed one beside it.
            landmarks.addLandmarks([landmark("Walked", at: walked), landmark("Flown", at: flown),
                                    landmark("Shared", at: besideWalked)],
                                   visitedCells: store.visitedCellsCache)
            XCTAssertEqual(landmarks.totalDiscovered, 3)
            let generation = store.recentCellsGeneration

            let removal = try FlightData.remove(cells: [flown, besideWalked, CellID(x: 9, y: 9)],
                                                from: store, landmarkStore: landmarks)

            XCTAssertEqual(removal, FlightData.Removal(cells: 2, landmarks: 1))
            XCTAssertEqual(store.visitedCellsCache, [walked])
            XCTAssertEqual(store.totalVisitedCount, 1)
            XCTAssertEqual(store.recentCellsCache, [walked])
            XCTAssertNotEqual(store.recentCellsGeneration, generation, "The map must repaint")
            XCTAssertEqual(try container.viewContext.count(for: VisitedCell.fetchRequest()), 1)
            let flownLandmark = try XCTUnwrap(landmarks.allLandmarks.first { $0.identifier == "Flown" })
            XCTAssertFalse(flownLandmark.isDiscovered)
            XCTAssertNil(flownLandmark.firstDiscovered)
            XCTAssertEqual(landmarks.totalDiscovered, 2)
            // The launch sweep finds nothing to restore, and a real visit finds it again.
            XCTAssertEqual(landmarks.sweepAllUndiscovered(visitedCells: store.visitedCellsCache), [])
            XCTAssertEqual(landmarks.checkDiscovery(newCell: flown).map(\.identifier), ["Flown"])
        }
    }

    func testAFailedRemovalChangesNothing() async throws {
        try await MainActor.run {
            let container = makeInMemoryContainer()
            let store = ExplorationStore(container: container)
            let landmarks = LandmarkStore(container: container, defaults: nil)
            let flown = CellID(x: 5_000, y: 16)
            store.configure()
            store.addCell(flown)
            landmarks.addLandmarks([landmark("Flown", at: flown)], visitedCells: store.visitedCellsCache)
            let persistentStore = try XCTUnwrap(container.persistentStoreCoordinator.persistentStores.first)
            persistentStore.isReadOnly = true

            XCTAssertThrowsError(try FlightData.remove(cells: [flown], from: store, landmarkStore: landmarks))

            XCTAssertEqual(store.visitedCellsCache, [flown])
            XCTAssertEqual(landmarks.totalDiscovered, 1)
            XCTAssertFalse(container.viewContext.hasChanges)
            persistentStore.isReadOnly = false
            XCTAssertEqual(try container.viewContext.count(for: VisitedCell.fetchRequest()), 1)
        }
    }

    func testScanReportsWhatRemovingTheStoredFlightsWouldDelete() async throws {
        try await MainActor.run {
            let container = makeInMemoryContainer()
            let store = ExplorationStore(container: container)
            let landmarks = LandmarkStore(container: container, defaults: nil)
            var track = Track(start: start)
            track.move(for: 120, at: 2)
            track.gap(for: 1_800, covering: 400_000)
            track.move(for: 120, at: 230)
            let airborne = track.lastLeg
            track.gap(for: 1_800, covering: 400_000)
            track.move(for: 120, at: 2)
            store.configure()
            for visit in track.visits {
                store.nowProvider = { visit.firstVisited }
                store.refreshForDayChangeIfNeeded()
                store.addCell(visit.cell)
            }
            landmarks.addLandmarks([landmark("Flown", at: airborne.first!),
                                    landmark("Walked", at: track.visits[0].cell)],
                                   visitedCells: store.visitedCellsCache)

            let scan = try FlightData.scan(store: store, landmarkStore: landmarks)

            XCTAssertEqual(scan.flights.count, 1)
            XCTAssertEqual(scan.cells, airborne)
            XCTAssertEqual(scan.landmarks, 1)
            XCTAssertEqual(store.totalVisitedCount, track.visits.count, "A scan removes nothing")
            XCTAssertEqual(FlightCleanupControls.title(for: scan.flights[0]), "\(airborne.count) squares")
            XCTAssertEqual(FlightCleanupControls.counts(squares: 1, landmarks: 1),
                           "1 square and 1 found landmark")
        }
    }
}
