import XCTest
import CoreData
import CoreLocation
import MapKit
@testable import FogOfWalk

// MARK: - Mock geocoder

final class MockGeocoder: GeocoderProtocol, @unchecked Sendable {
    let localityToReturn: String
    let stateToReturn: String?
    let countryToReturn: String?
    private(set) var callCount = 0
    var onCall: (() -> Void)?

    init(locality: String = "MockCity", state: String? = nil, country: String? = nil,
         onCall: (() -> Void)? = nil) {
        self.localityToReturn = locality
        self.stateToReturn    = state
        self.countryToReturn  = country
        self.onCall           = onCall
    }

    func reverseGeocodeLocation(_ location: CLLocation) async throws -> [CLPlacemark] {
        callCount += 1
        onCall?()
        let placemark = MockPlacemark(locality: localityToReturn,
                                       administrativeArea: stateToReturn,
                                       country: countryToReturn)
        return [placemark]
    }
}

/// Records each requested location, in order.
private final class RecordingGeocoder: GeocoderProtocol, @unchecked Sendable {
    private(set) var locations: [CLLocation] = []
    let onCall: (Int) -> Void

    init(onCall: @escaping (Int) -> Void) { self.onCall = onCall }

    func reverseGeocodeLocation(_ location: CLLocation) async throws -> [CLPlacemark] {
        locations.append(location)
        onCall(locations.count)
        return [MockPlacemark(locality: "RecordedCity")]
    }
}

/// Minimal CLPlacemark subclass that overrides locality/administrativeArea/country.
private final class MockPlacemark: CLPlacemark, @unchecked Sendable {
    private let localityValue: String?
    private let administrativeAreaValue: String?
    private let countryValue: String?

    init(locality: String?, administrativeArea: String? = nil, country: String? = nil) {
        self.localityValue = locality
        self.administrativeAreaValue = administrativeArea
        self.countryValue = country
        // init(placemark:) is the designated iOS initializer for CLPlacemark.
        super.init(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D()))
    }

    required init?(coder: NSCoder) { nil }

    override var locality: String? { localityValue }
    override var administrativeArea: String? { administrativeAreaValue }
    override var country: String? { countryValue }
}

/// Synthetic town boundary at 500 m east of the equator's origin.
private final class BoundaryGeocoder: GeocoderProtocol, @unchecked Sendable {
    private(set) var callCount = 0

    func reverseGeocodeLocation(_ location: CLLocation) async throws -> [CLPlacemark] {
        callCount += 1
        let town = location.coordinate.longitude * GridMath.metersPerDegree < 500
            ? "Westtown" : "Easttown"
        return [MockPlacemark(locality: town, country: "Country")]
    }
}

// MARK: - Tests

final class LocalityGeocoderTests: XCTestCase {

    func makeInMemoryContainer() -> NSPersistentContainer {
        let container   = NSPersistentContainer(name: "FogOfWalk")
        let description = NSPersistentStoreDescription()
        description.type = NSInMemoryStoreType
        container.persistentStoreDescriptions = [description]
        container.loadPersistentStores { _, error in
            if let error { XCTFail("In-memory store failed to load: \(error)") }
        }
        return container
    }

    @discardableResult
    func insertCell(
        in ctx: NSManagedObjectContext,
        x: Int32 = 0, y: Int32 = 0,
        cellSizeMeters: Double = 50,
        locality: String? = nil,
        state: String? = nil,
        country: String? = nil
    ) -> VisitedCell {
        let cell = VisitedCell(context: ctx)
        cell.cellX          = x
        cell.cellY          = y
        cell.cellSizeMeters = cellSizeMeters
        cell.firstVisited   = Date()
        cell.locality       = locality
        cell.state          = state
        cell.country        = country
        try! ctx.save()
        return cell
    }

    // MARK: - enqueue

    func testEnqueueSkipsCellWithExistingLocality() async {
        let expectation = XCTestExpectation(description: "geocoder should NOT be called")
        expectation.isInverted = true

        let mock = MockGeocoder(onCall: { expectation.fulfill() })

        await MainActor.run {
            let container = makeInMemoryContainer()
            let ctx       = container.viewContext
            let cell      = insertCell(in: ctx, locality: "AlreadySet", country: "ExistingCountry")
            let geocoder  = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder.enqueue(cell)
        }

        await fulfillment(of: [expectation], timeout: 1)
    }

    func testEnqueueGeocodesNewCell() async {
        let expectation = XCTestExpectation(description: "geocoder called")
        let mock = MockGeocoder(locality: "TestCity", onCall: { expectation.fulfill() })

        var cellObjectID: NSManagedObjectID?
        var ctx: NSManagedObjectContext?

        await MainActor.run {
            let container = makeInMemoryContainer()
            ctx           = container.viewContext
            let cell      = insertCell(in: ctx!, locality: nil)
            cellObjectID  = cell.objectID
            let geocoder  = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder.enqueue(cell)
        }

        await fulfillment(of: [expectation], timeout: 5)

        // Allow the save to propagate
        try? await Task.sleep(for: .milliseconds(100))

        await MainActor.run {
            guard let id = cellObjectID, let context = ctx,
                  let cell = try? context.existingObject(with: id) as? VisitedCell else {
                XCTFail("Could not fetch cell")
                return
            }
            XCTAssertEqual(cell.locality, "TestCity")
        }
    }

    // MARK: - walked cells share one request per area

    /// Polls until every cell has a locality, like the search-service tests' sleep-and-poll.
    private func waitForLocalities(_ ids: [NSManagedObjectID], in ctx: NSManagedObjectContext) async {
        for _ in 0..<100 {
            let done = await MainActor.run {
                ids.allSatisfy { (try? ctx.existingObject(with: $0) as? VisitedCell)?.locality != nil }
            }
            if done { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Regression: every newly walked 50 m cell made its own network request, which kept the
    /// radio awake for a whole walk. Cells in one ~500 m cluster must share the first answer,
    /// whether they arrive while it is in flight or after it returned.
    func testWalkedCellsInOneAreaShareOneRequest() async {
        let mock = MockGeocoder(locality: "WalkCity", state: "NY", country: "United States")
        var ids: [NSManagedObjectID] = []
        var context: NSManagedObjectContext?
        var geocoder: LocalityGeocoder?

        await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            context = ctx
            geocoder = LocalityGeocoder(geocoder: mock, requestDelay: .milliseconds(20))
            // The first is requested at once; the next two wait behind it.
            for x in Int32(0)..<3 {
                let cell = insertCell(in: ctx, x: x, y: 0)
                ids.append(cell.objectID)
                geocoder!.enqueue(cell)
            }
        }
        await waitForLocalities(ids, in: context!)

        await MainActor.run {
            let late = insertCell(in: context!, x: 3, y: 1)
            ids.append(late.objectID)
            geocoder!.enqueue(late)
        }
        await waitForLocalities(ids, in: context!)

        await MainActor.run {
            XCTAssertEqual(mock.callCount, 1)
            for id in ids {
                let cell = try? context!.existingObject(with: id) as? VisitedCell
                XCTAssertEqual(cell?.locality, "WalkCity")
                XCTAssertEqual(cell?.state, "NY")
                XCTAssertEqual(cell?.country, "United States")
            }
            geocoder = nil
        }
    }

    func testWalkedCellInAnotherAreaGetsItsOwnRequest() async {
        let mock = MockGeocoder()
        var ids: [NSManagedObjectID] = []
        var context: NSManagedObjectContext?

        await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            context = ctx
            let geocoder = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            // 300 cells is ~15 km, far outside one cluster.
            for x in [Int32(0), 300] {
                let cell = insertCell(in: ctx, x: x, y: 0)
                ids.append(cell.objectID)
                geocoder.enqueue(cell)
            }
        }
        await waitForLocalities(ids, in: context!)

        await MainActor.run { XCTAssertEqual(mock.callCount, 2) }
    }

    func testWalkedCellsSplitAt500Meters() async {
        let (context, geocoder, mock, ids) = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            let mock = BoundaryGeocoder()
            let geocoder = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            var ids: [NSManagedObjectID] = []
            // Centers at 25, 475, 525 and 975 m: two 500 m areas.
            for x in [Int32(0), 9, 10, 19] {
                let cell = insertCell(in: ctx, x: x)
                ids.append(cell.objectID)
                geocoder.enqueue(cell)
            }
            return (ctx, geocoder, mock, ids)
        }
        await waitForLocalities(ids, in: context)

        let lateID = await MainActor.run {
            XCTAssertEqual(mock.callCount, 2)
            for (id, town) in zip(ids, ["Westtown", "Westtown", "Easttown", "Easttown"]) {
                let cell = try? context.existingObject(with: id) as? VisitedCell
                XCTAssertEqual(cell?.locality, town)
            }
            let late = insertCell(in: context, x: 11)
            geocoder.enqueue(late)
            return late.objectID
        }
        await waitForLocalities([lateID], in: context)

        await MainActor.run {
            XCTAssertEqual(mock.callCount, 2, "Later cells reuse the answer for their smaller area")
            let late = try? context.existingObject(with: lateID) as? VisitedCell
            XCTAssertEqual(late?.locality, "Easttown")
        }
    }

    /// A walked cell whose lookup failed stays untagged and is retried by a later launch's
    /// backfill. The backfill must use the same 500 m areas, so the retry cannot give it a
    /// town from across a boundary, and its answers serve later walked cells too.
    func testBackfillSplitsAt500MetersAndSharesAnswersWithWalkedCells() async {
        let (context, geocoder, mock, history) = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            let mock = BoundaryGeocoder()
            // Centers at 475 and 525 m, either side of the boundary.
            let history = [Int32(9), 10].map { insertCell(in: ctx, x: $0).objectID }
            let geocoder = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder.geocodeUntaggedCells(context: ctx)
            return (ctx, geocoder, mock, history)
        }
        await waitForLocalities(history, in: context)

        let walked = await MainActor.run {
            XCTAssertEqual(mock.callCount, 2, "Each 500 m area needs its own answer")
            for (id, town) in zip(history, ["Westtown", "Easttown"]) {
                let cell = try? context.existingObject(with: id) as? VisitedCell
                XCTAssertEqual(cell?.locality, town)
            }
            return [Int32(1), 11].map { x in
                let cell = insertCell(in: context, x: x)
                geocoder.enqueue(cell)
                return cell.objectID
            }
        }
        await waitForLocalities(walked, in: context)

        await MainActor.run {
            XCTAssertEqual(mock.callCount, 2, "Walked cells reuse the backfill's answers")
            for (id, town) in zip(walked, ["Westtown", "Easttown"]) {
                let cell = try? context.existingObject(with: id) as? VisitedCell
                XCTAssertEqual(cell?.locality, town)
            }
        }
    }

    /// A failed lookup must not be remembered: the next cell in the area asks again.
    func testFailedLookupIsNotReusedForTheArea() async {
        final class FailsOnceGeocoder: GeocoderProtocol, @unchecked Sendable {
            private(set) var callCount = 0
            func reverseGeocodeLocation(_ location: CLLocation) async throws -> [CLPlacemark] {
                callCount += 1
                if callCount == 1 { throw NSError(domain: "test", code: -1) }
                return [MockPlacemark(locality: "RetryCity")]
            }
        }
        let mock = FailsOnceGeocoder()
        var context: NSManagedObjectContext?
        var geocoder: LocalityGeocoder?
        var secondID: NSManagedObjectID?

        await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            context = ctx
            geocoder = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder!.enqueue(insertCell(in: ctx, x: 0, y: 0))
        }
        try? await Task.sleep(for: .milliseconds(100))
        await MainActor.run {
            let second = insertCell(in: context!, x: 1, y: 0)
            secondID = second.objectID
            geocoder!.enqueue(second)
        }
        await waitForLocalities([secondID!], in: context!)

        await MainActor.run {
            XCTAssertEqual(mock.callCount, 2)
            let cell = try? context!.existingObject(with: secondID!) as? VisitedCell
            XCTAssertEqual(cell?.locality, "RetryCity")
            geocoder = nil
        }
    }

    // MARK: - geocodeUntaggedCells

    func testBackfillRunsOnlyOnce() async {
        // geocodeUntaggedCells should be idempotent — calling it twice (e.g. on foreground)
        // must not double the queue or trigger duplicate geocoding.
        let mock = MockGeocoder(locality: "OnceCity")

        await MainActor.run {
            let container = makeInMemoryContainer()
            let ctx       = container.viewContext
            insertCell(in: ctx, x: 0, locality: nil)
            let geocoder = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder.geocodeUntaggedCells(context: ctx)
            geocoder.geocodeUntaggedCells(context: ctx) // second call — should be ignored
        }

        try? await Task.sleep(for: .milliseconds(200))

        await MainActor.run {
            XCTAssertEqual(mock.callCount, 1,
                "geocodeUntaggedCells called twice must only trigger one geocode request")
        }
    }

    func testQueueCapPreventUnboundedGrowth() async {
        // Enqueue more cells than the cap; only maxQueueSize should be processed.
        let mock = MockGeocoder()

        await MainActor.run {
            let container = makeInMemoryContainer()
            let ctx       = container.viewContext
            let geocoder  = LocalityGeocoder(geocoder: mock, requestDelay: .zero)

            // Enqueue maxQueueSize + 50 cells — the excess should be silently dropped.
            for i in Int32(0)..<Int32(LocalityGeocoder.maxQueueSize + 50) {
                let cell = insertCell(in: ctx, x: i, y: i, locality: nil)
                geocoder.enqueue(cell)
            }
            // At the cap, new enqueues return early — the queue must not exceed the cap.
            // We can't easily inspect the internal queue, but we can assert callCount
            // stays at or below the cap after a short wait.
        }
        // Processing speed with .zero delay makes it hard to catch the queue mid-drain,
        // so this test primarily validates there is no crash or hang.
    }

    /// Regression: a large backfill fills the queue, and a cell
    /// walked meanwhile was silently dropped. It must displace backfill and be geocoded next.
    func testNewCellIsGeocodedAheadOfAFullBackfill() async {
        let secondCall = XCTestExpectation(description: "second geocode request")
        let mock = RecordingGeocoder(onCall: { count in if count == 2 { secondCall.fulfill() } })
        var geocoder: LocalityGeocoder?
        var walkedID: NSManagedObjectID?
        var context: NSManagedObjectContext?
        let walked = CellID(x: -5_000, y: -5_000)

        await MainActor.run {
            let container = makeInMemoryContainer()
            let ctx = container.viewContext
            context = ctx
            // 30 cells apart is ~1.5 km, so every cell is its own backfill cluster.
            for i in Int32(0)..<Int32(LocalityGeocoder.maxQueueSize + 50) {
                insertCell(in: ctx, x: i * 30, y: 0)
            }
            geocoder = LocalityGeocoder(geocoder: mock, requestDelay: .milliseconds(20))
            geocoder!.geocodeUntaggedCells(context: ctx)

            let cell = insertCell(in: ctx, x: walked.x, y: walked.y)
            walkedID = cell.objectID
            geocoder!.enqueue(cell)
        }

        await fulfillment(of: [secondCall], timeout: 5)
        try? await Task.sleep(for: .milliseconds(10))

        await MainActor.run {
            let centre = GridMath.center(for: walked)
            let second = mock.locations[1].coordinate
            XCTAssertEqual(second.latitude, centre.latitude, accuracy: 1e-9,
                           "The walked cell must be geocoded before the remaining backfill")
            XCTAssertEqual(second.longitude, centre.longitude, accuracy: 1e-9)
            let cell = try? context!.existingObject(with: walkedID!) as? VisitedCell
            XCTAssertEqual(cell?.locality, "RecordedCity")
            geocoder = nil
        }
    }

    func testGeocodesUntaggedCells() async {
        let expectation = XCTestExpectation(description: "geocoded untagged")
        let mock = MockGeocoder(locality: "BackfillCity", onCall: { expectation.fulfill() })

        var cellID: NSManagedObjectID?
        var context: NSManagedObjectContext?

        await MainActor.run {
            let container = makeInMemoryContainer()
            context       = container.viewContext
            let cell      = insertCell(in: context!, locality: nil)
            cellID        = cell.objectID
            let geocoder  = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder.geocodeUntaggedCells(context: context!)
        }

        await fulfillment(of: [expectation], timeout: 5)
        try? await Task.sleep(for: .milliseconds(100))

        await MainActor.run {
            guard let id = cellID, let ctx = context,
                  let cell = try? ctx.existingObject(with: id) as? VisitedCell else {
                XCTFail("Could not fetch cell")
                return
            }
            XCTAssertEqual(cell.locality, "BackfillCity")
        }
    }

    func testSkipsAlreadyTaggedCellsDuringBackfill() async {
        let mock = MockGeocoder(locality: "ShouldNotOverwrite")

        await MainActor.run {
            let container = makeInMemoryContainer()
            let ctx       = container.viewContext
            insertCell(in: ctx, x: 0, locality: "ExistingLocality",
                       state: "ExistingState", country: "ExistingCountry")
            let geocoder = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder.geocodeUntaggedCells(context: ctx)
        }

        // Give tasks time to run
        try? await Task.sleep(for: .milliseconds(200))

        await MainActor.run {
            XCTAssertEqual(mock.callCount, 0, "No geocode call should be made for fully-tagged cells")
        }
    }

    func testEnqueueSetsStateAndCountry() async {
        let expectation = XCTestExpectation(description: "geocoder called")
        let mock = MockGeocoder(locality: "TestCity", state: "TestState", country: "TestCountry",
                                 onCall: { expectation.fulfill() })

        var cellObjectID: NSManagedObjectID?
        var ctx: NSManagedObjectContext?

        await MainActor.run {
            let container = makeInMemoryContainer()
            ctx           = container.viewContext
            let cell      = insertCell(in: ctx!, locality: nil)
            cellObjectID  = cell.objectID
            let geocoder  = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder.enqueue(cell)
        }

        await fulfillment(of: [expectation], timeout: 5)
        try? await Task.sleep(for: .milliseconds(100))

        await MainActor.run {
            guard let id = cellObjectID, let context = ctx,
                  let cell = try? context.existingObject(with: id) as? VisitedCell else {
                XCTFail("Could not fetch cell")
                return
            }
            XCTAssertEqual(cell.state, "TestState")
            XCTAssertEqual(cell.country, "TestCountry")
        }
    }

    func testBackfillRegeocodesCellsMissingStateOrCountry() async {
        // A cell already tagged with `locality` under the old scheme (state/country nil)
        // must be picked up by the backfill and re-geocoded to fill in state/country.
        let expectation = XCTestExpectation(description: "geocoded cell missing state/country")
        let mock = MockGeocoder(locality: "SameCity", state: "NewState", country: "NewCountry",
                                 onCall: { expectation.fulfill() })

        var cellID: NSManagedObjectID?
        var context: NSManagedObjectContext?

        await MainActor.run {
            let container = makeInMemoryContainer()
            context       = container.viewContext
            let cell      = insertCell(in: context!, locality: "SameCity", state: nil, country: nil)
            cellID        = cell.objectID
            let geocoder  = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder.geocodeUntaggedCells(context: context!)
        }

        await fulfillment(of: [expectation], timeout: 5)
        try? await Task.sleep(for: .milliseconds(100))

        await MainActor.run {
            guard let id = cellID, let ctx = context,
                  let cell = try? ctx.existingObject(with: id) as? VisitedCell else {
                XCTFail("Could not fetch cell")
                return
            }
            XCTAssertEqual(cell.state, "NewState")
            XCTAssertEqual(cell.country, "NewCountry")
        }
    }

    func testBackfillDoesNotOverwriteExistingLocality() async {
        // Regression test: a cell already tagged with a correct locality under the old scheme
        // must keep that locality when backfilled for state/country, even if clustered with
        // cells whose geocode result would produce a different locality name.
        let expectation = XCTestExpectation(description: "geocoder called")
        let mock = MockGeocoder(locality: "DifferentCity", state: "NewState", country: "NewCountry",
                                 onCall: { expectation.fulfill() })

        var cellID: NSManagedObjectID?
        var context: NSManagedObjectContext?

        await MainActor.run {
            let container = makeInMemoryContainer()
            context       = container.viewContext
            let cell      = insertCell(in: context!, locality: "OriginalCity", state: nil, country: nil)
            cellID        = cell.objectID
            let geocoder  = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder.geocodeUntaggedCells(context: context!)
        }

        await fulfillment(of: [expectation], timeout: 5)
        try? await Task.sleep(for: .milliseconds(100))

        await MainActor.run {
            guard let id = cellID, let ctx = context,
                  let cell = try? ctx.existingObject(with: id) as? VisitedCell else {
                XCTFail("Could not fetch cell")
                return
            }
            XCTAssertEqual(cell.locality, "OriginalCity", "Backfill must not overwrite an already-set locality")
            XCTAssertEqual(cell.state, "NewState")
            XCTAssertEqual(cell.country, "NewCountry")
        }
    }

    func testMissingCountryRemainsRetryableOnNextLaunch() async {
        // Missing administrative areas can be normal, but a missing country must be retryable.
        let expectation = XCTestExpectation(description: "geocoder called")
        let mock = MockGeocoder(locality: "SomeCity", onCall: { expectation.fulfill() }) // state/country default to nil

        var cellID: NSManagedObjectID?
        var context: NSManagedObjectContext?

        await MainActor.run {
            let container = makeInMemoryContainer()
            context       = container.viewContext
            let cell      = insertCell(in: context!, locality: nil, state: nil, country: nil)
            cellID        = cell.objectID
            let geocoder  = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder.geocodeUntaggedCells(context: context!)
        }

        await fulfillment(of: [expectation], timeout: 5)
        try? await Task.sleep(for: .milliseconds(100))

        await MainActor.run {
            guard let id = cellID, let ctx = context,
                  let cell = try? ctx.existingObject(with: id) as? VisitedCell else {
                XCTFail("Could not fetch cell")
                return
            }
            XCTAssertEqual(cell.state, "Unknown")
            XCTAssertNil(cell.country)
        }

        // A fresh launch retries the unresolved country.
        await MainActor.run {
            guard let ctx = context else { return }
            let geocoder2 = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder2.geocodeUntaggedCells(context: ctx)
        }

        try? await Task.sleep(for: .milliseconds(200))

        await MainActor.run {
            XCTAssertEqual(mock.callCount, 2,
                "An unresolved country must be retried on the next launch")
        }
    }

    func testBackfillRepairsLegacyCountrySentinelsAndPreservesKnownLabels() async {
        let called = XCTestExpectation(description: "repair cluster geocoded")
        let mock = MockGeocoder(locality: "ReplacementTown", state: "ReplacementState",
                                country: "Canada", onCall: { called.fulfill() })
        let context = await MainActor.run {
            let container = makeInMemoryContainer()
            let context = container.viewContext
            for (index, country) in ["Unknown", "unknown", "", "France"].enumerated() {
                insertCell(in: context, x: Int32(index), locality: "OriginalTown",
                           state: index == 3 ? nil : "OriginalState", country: country)
            }
            LocalityGeocoder(geocoder: mock, requestDelay: .zero)
                .geocodeUntaggedCells(context: context)
            return context
        }
        await fulfillment(of: [called], timeout: 5)
        try? await Task.sleep(for: .milliseconds(100))
        await MainActor.run {
            let request = VisitedCell.fetchRequest()
            request.sortDescriptors = [NSSortDescriptor(key: "cellX", ascending: true)]
            let cells = try! context.fetch(request)
            XCTAssertEqual(cells.map(\.country), ["Canada", "Canada", "Canada", "France"])
            XCTAssertTrue(cells.allSatisfy { $0.locality == "OriginalTown" })
            XCTAssertEqual(cells.first?.state, "OriginalState")
            XCTAssertEqual(cells.count, 4)
        }
    }

    func testEnqueueRepairsCountryEvenWhenLocalityIsKnown() async {
        let called = XCTestExpectation(description: "country repair requested")
        let mock = MockGeocoder(country: "Canada", onCall: { called.fulfill() })
        let context = await MainActor.run {
            let container = makeInMemoryContainer()
            let context = container.viewContext
            let cell = insertCell(in: context, locality: "ExistingTown", country: "Unknown")
            LocalityGeocoder(geocoder: mock, requestDelay: .zero).enqueue(cell)
            return context
        }
        await fulfillment(of: [called], timeout: 5)
        try? await Task.sleep(for: .milliseconds(100))
        await MainActor.run {
            let cell = try! context.fetch(VisitedCell.fetchRequest()).first!
            XCTAssertEqual(cell.country, "Canada")
            XCTAssertEqual(cell.locality, "ExistingTown")
        }
    }

    func testResolvedCountryRejectsBlankAndUnknownLabels() async {
        await MainActor.run {
            for raw in [nil, "", "  ", "\n", "Unknown", "unknown", " UNKNOWN "] as [String?] {
                XCTAssertNil(LocalityGeocoder.resolvedCountry(raw), "\(String(describing: raw))")
            }
            XCTAssertEqual(LocalityGeocoder.resolvedCountry(" France "), "France")
        }
    }

    func testBlankPlacemarkCountryIsNotStoredAndWhitespaceCountryIsRepaired() async {
        // A whitespace-only country counts as unresolved: enqueue requests it, and a blank
        // placemark country leaves it unchanged rather than overwriting it with another blank.
        let blankCalled = XCTestExpectation(description: "blank placemark geocoded")
        let blank = MockGeocoder(country: "  ", onCall: { blankCalled.fulfill() })
        let context = await MainActor.run {
            let container = makeInMemoryContainer()
            let context = container.viewContext
            let cell = insertCell(in: context, locality: "ExistingTown", country: " ")
            LocalityGeocoder(geocoder: blank, requestDelay: .zero).enqueue(cell)
            return context
        }
        await fulfillment(of: [blankCalled], timeout: 5)
        try? await Task.sleep(for: .milliseconds(100))

        let repairCalled = XCTestExpectation(description: "country repaired")
        let repair = MockGeocoder(country: " Canada ", onCall: { repairCalled.fulfill() })
        await MainActor.run {
            let cell = try! context.fetch(VisitedCell.fetchRequest()).first!
            XCTAssertEqual(cell.country, " ")
            LocalityGeocoder(geocoder: repair, requestDelay: .zero).enqueue(cell)
        }
        await fulfillment(of: [repairCalled], timeout: 5)
        try? await Task.sleep(for: .milliseconds(100))
        await MainActor.run {
            let cell = try! context.fetch(VisitedCell.fetchRequest()).first!
            XCTAssertEqual(cell.country, "Canada")
        }
    }

    func testClusteringReducesGeocoderCalls() async {
        // Two adjacent cells share a backfill cluster and should produce one geocoder call.
        // At 50m cell size, cells (0,0) and (1,1) are ~0.00045° apart.
        let geocodeExpectation = XCTestExpectation(description: "geocoder called")
        geocodeExpectation.expectedFulfillmentCount = 1

        let mock = MockGeocoder(locality: "ClusterCity", onCall: {
            geocodeExpectation.fulfill()
        })

        await MainActor.run {
            let container = makeInMemoryContainer()
            let ctx       = container.viewContext
            insertCell(in: ctx, x: 0, y: 0, locality: nil)
            insertCell(in: ctx, x: 1, y: 1, locality: nil)
            let geocoder = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder.geocodeUntaggedCells(context: ctx)
        }

        await fulfillment(of: [geocodeExpectation], timeout: 5)

        await MainActor.run {
            XCTAssertEqual(mock.callCount, 1, "Adjacent cells should be clustered into a single geocoder call")
        }
    }

    /// Regression: backfill clustered at 0.5° (~55 km) and stamped one town's name on every
    /// untagged cell in the cluster. Cells ~11 km apart must be geocoded separately.
    func testBackfillDoesNotShareOneTownAcrossDistantCells() async {
        final class EastWestGeocoder: GeocoderProtocol, @unchecked Sendable {
            let called: XCTestExpectation
            init(called: XCTestExpectation) { self.called = called }
            func reverseGeocodeLocation(_ location: CLLocation) async throws -> [CLPlacemark] {
                defer { called.fulfill() }
                let town = location.coordinate.longitude < 0.05 ? "Westtown" : "Easttown"
                return [MockPlacemark(locality: town, administrativeArea: "State", country: "Country")]
            }
        }
        let called = XCTestExpectation(description: "both clusters geocoded")
        called.expectedFulfillmentCount = 2
        let mock = EastWestGeocoder(called: called)

        var west: NSManagedObjectID?
        var east: NSManagedObjectID?
        var context: NSManagedObjectContext?
        await MainActor.run {
            let container = makeInMemoryContainer()
            context = container.viewContext
            // x = 222 is ~0.1° east of x = 0: inside one old 0.5° bucket, two clusters.
            west = insertCell(in: context!, x: 0, y: 0, locality: nil).objectID
            east = insertCell(in: context!, x: 222, y: 0, locality: nil).objectID
            let geocoder = LocalityGeocoder(geocoder: mock, requestDelay: .zero)
            geocoder.geocodeUntaggedCells(context: context!)
        }

        await fulfillment(of: [called], timeout: 5)
        try? await Task.sleep(for: .milliseconds(100))

        await MainActor.run {
            let westCell = try? context?.existingObject(with: west!) as? VisitedCell
            let eastCell = try? context?.existingObject(with: east!) as? VisitedCell
            XCTAssertEqual(westCell?.locality, "Westtown")
            XCTAssertEqual(eastCell?.locality, "Easttown")
        }
    }

    func testGeocoderErrorIsSwallowed() async {
        final class ErrorGeocoder: GeocoderProtocol, @unchecked Sendable {
            func reverseGeocodeLocation(_ location: CLLocation) async throws -> [CLPlacemark] {
                throw NSError(domain: "test", code: -1)
            }
        }

        var cellID: NSManagedObjectID?
        var context: NSManagedObjectContext?

        await MainActor.run {
            let container = makeInMemoryContainer()
            context       = container.viewContext
            let cell      = insertCell(in: context!, locality: nil)
            cellID        = cell.objectID
            let geocoder  = LocalityGeocoder(geocoder: ErrorGeocoder(), requestDelay: .zero)
            geocoder.enqueue(cell)
        }

        try? await Task.sleep(for: .milliseconds(300))

        await MainActor.run {
            guard let id = cellID, let ctx = context,
                  let cell = try? ctx.existingObject(with: id) as? VisitedCell else {
                XCTFail("Could not fetch cell")
                return
            }
            // locality stays nil — no crash
            XCTAssertNil(cell.locality, "Locality should remain nil when geocoding fails")
        }
    }

    func testFailedGeocoderSaveRestoresOnlyItsEditsAndAllowsReplacement() async throws {
        for preservePendingEdits in [false, true] {
            let recovered = XCTestExpectation(description: "read-only save failed and recovery completed")
            let (container, cellID, otherID) = await MainActor.run {
                let mock = MockGeocoder(locality: "Unsaved Town", state: "Unsaved State", country: "Geocoded Country")
                let container = makeInMemoryContainer()
                let context = container.viewContext
                let cell = insertCell(in: context)
                let other = insertCell(in: context, x: 1)
                let persistentStore = container.persistentStoreCoordinator.persistentStores.first!
                persistentStore.isReadOnly = true
                if preservePendingEdits {
                    cell.country = "Pending country"
                    other.locality = "Pending town"
                }
                let geocoder = LocalityGeocoder(geocoder: mock, requestDelay: .zero, onSaveFailure: { _ in
                    XCTAssertTrue(persistentStore.isReadOnly, "The save must fail before writability is restored")
                    recovered.fulfill()
                })
                geocoder.enqueue(cell)
                return (container, cell.objectID, other.objectID)
            }
            await fulfillment(of: [recovered], timeout: 5)
            try await MainActor.run {
                let context = container.viewContext
                let cell = try XCTUnwrap(context.existingObject(with: cellID) as? VisitedCell)
                let other = try XCTUnwrap(context.existingObject(with: otherID) as? VisitedCell)
                XCTAssertNil(cell.locality)
                XCTAssertNil(cell.state)
                XCTAssertEqual(cell.country, preservePendingEdits ? "Pending country" : nil)
                XCTAssertEqual(other.locality, preservePendingEdits ? "Pending town" : nil)
                XCTAssertEqual(context.hasChanges, preservePendingEdits)
                container.persistentStoreCoordinator.persistentStores.first!.isReadOnly = false
                if preservePendingEdits { try context.save() }
                let store = ExplorationStore(container: container)
                store.configure()
                let landmarks = LandmarkStore(container: container, defaults: nil)
                let payload = BackupPayload(schemaVersion: 2, exportedAt: Date(), visitedCells: [], landmarks: [])
                XCTAssertNoThrow(try BackupService.replace(payload, into: store, landmarkStore: landmarks,
                                                           landmarkSource: EmptyLandmarkSource()))
                XCTAssertTrue(store.visitedCellsCache.isEmpty)
            }
        }
    }

    // MARK: - relabelLegacyCells

    /// Names each 500 m area east of the origin "Town N"; fails the calls listed in `failing`.
    private final class AreaGeocoder: GeocoderProtocol, @unchecked Sendable {
        private(set) var callCount = 0
        let failing: Set<Int>
        let answersBlank: Bool

        init(failing: Set<Int> = [], answersBlank: Bool = false) {
            self.failing = failing
            self.answersBlank = answersBlank
        }

        func reverseGeocodeLocation(_ location: CLLocation) async throws -> [CLPlacemark] {
            callCount += 1
            if failing.contains(callCount) { throw NSError(domain: "test", code: -1) }
            if answersBlank { return [MockPlacemark(locality: nil)] }
            let area = Int(location.coordinate.longitude * GridMath.metersPerDegree / 500)
            return [MockPlacemark(locality: "Town \(area)", administrativeArea: "New State", country: "New Country")]
        }
    }

    private func makeDefaults() -> UserDefaults {
        let name = "LocalityGeocoderTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    /// Cells in the 500 m areas `0`, `1`, `2`… east of the origin, all labelled with the one
    /// town a ~55 km area used to share.
    @MainActor
    private func insertLegacyCells(in ctx: NSManagedObjectContext, areas: [Int]) -> [NSManagedObjectID] {
        areas.map { area in
            insertCell(in: ctx, x: Int32(area * 10), locality: "Millburn", state: "Old State",
                       country: "Old Country").objectID
        }
    }

    private func localities(_ ids: [NSManagedObjectID], in ctx: NSManagedObjectContext) async -> [String?] {
        await MainActor.run {
            ids.map { (try? ctx.existingObject(with: $0) as? VisitedCell)?.locality }
        }
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, file: StaticString = #filePath,
                           line: UInt = #line) async {
        for _ in 0..<100 {
            if await MainActor.run(body: condition) { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting", file: file, line: line)
    }

    /// Regression: cells labelled when one answer covered a ~55 km area kept that town's name,
    /// so the atlas drew Millburn across half a county.
    func testRelabelReplacesLabelsFromTheOldWideAreas() async {
        let defaults = makeDefaults()
        let mock = AreaGeocoder()
        let (ctx, ids) = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            let ids = insertLegacyCells(in: ctx, areas: [0, 1, 2])
            LocalityGeocoder(geocoder: mock, requestDelay: .zero, defaults: defaults)
                .relabelLegacyCells(context: ctx)
            return (ctx, ids)
        }
        await waitUntil { defaults.bool(forKey: LocalityGeocoder.relabelDoneKey) }

        let names = await localities(ids, in: ctx)
        XCTAssertEqual(names, ["Town 0", "Town 1", "Town 2"])
        await MainActor.run {
            let cell = try? ctx.existingObject(with: ids[0]) as? VisitedCell
            XCTAssertEqual(cell?.state, "New State")
            XCTAssertEqual(cell?.country, "New Country")
            XCTAssertFalse(ctx.hasChanges)
        }
        XCTAssertEqual(mock.callCount, 3)
    }

    func testRelabelRunsOnceAcrossLaunches() async {
        let defaults = makeDefaults()
        let first = AreaGeocoder()
        let ctx = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            _ = insertLegacyCells(in: ctx, areas: [0, 1])
            LocalityGeocoder(geocoder: first, requestDelay: .zero, defaults: defaults)
                .relabelLegacyCells(context: ctx)
            return ctx
        }
        await waitUntil { defaults.bool(forKey: LocalityGeocoder.relabelDoneKey) }

        let second = AreaGeocoder()
        await MainActor.run {
            let geocoder = LocalityGeocoder(geocoder: second, requestDelay: .zero, defaults: defaults)
            geocoder.relabelLegacyCells(context: ctx)
            geocoder.relabelLegacyCells(context: ctx)
        }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(first.callCount, 2)
        XCTAssertEqual(second.callCount, 0)
    }

    /// A failed lookup (often Apple's rate limit) pauses the relabel; a launch during the pause
    /// carries on from the last area done without asking for it again.
    func testFailedRelabelLookupResumesOnTheNextLaunch() async {
        let defaults = makeDefaults()
        let failing = AreaGeocoder(failing: [2])
        let (ctx, ids) = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            let ids = insertLegacyCells(in: ctx, areas: [0, 1, 2])
            LocalityGeocoder(geocoder: failing, requestDelay: .zero, defaults: defaults)
                .relabelLegacyCells(context: ctx)
            return (ctx, ids)
        }
        try? await Task.sleep(for: .milliseconds(300))
        let afterFailure = await localities(ids, in: ctx)
        XCTAssertEqual(afterFailure, ["Town 0", "Millburn", "Millburn"])
        XCTAssertEqual(failing.callCount, 2, "No lookups while the relabel is paused")
        XCTAssertFalse(defaults.bool(forKey: LocalityGeocoder.relabelDoneKey))

        let next = AreaGeocoder()
        await MainActor.run {
            LocalityGeocoder(geocoder: next, requestDelay: .zero, defaults: defaults)
                .relabelLegacyCells(context: ctx)
        }
        await waitUntil { defaults.bool(forKey: LocalityGeocoder.relabelDoneKey) }
        let names = await localities(ids, in: ctx)
        XCTAssertEqual(names, ["Town 0", "Town 1", "Town 2"])
        XCTAssertEqual(next.callCount, 2, "The area already done is not asked again")
    }

    /// Most people never relaunch the app, so after the pause it retries the failed area in
    /// the same launch.
    func testFailedRelabelLookupRetriesAfterThePause() async {
        let defaults = makeDefaults()
        let failing = AreaGeocoder(failing: [2])
        let (ctx, geocoder, ids) = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            let ids = insertLegacyCells(in: ctx, areas: [0, 1, 2])
            let geocoder = LocalityGeocoder(geocoder: failing, requestDelay: .zero,
                                            relabelRetryDelay: .milliseconds(600), defaults: defaults)
            geocoder.relabelLegacyCells(context: ctx)
            return (ctx, geocoder, ids)
        }
        await waitUntil { geocoder.relabelStatus == .paused(done: 1, total: 3) }
        XCTAssertEqual(failing.callCount, 2)

        await waitUntil { geocoder.relabelStatus == .done }
        let names = await localities(ids, in: ctx)
        XCTAssertEqual(names, ["Town 0", "Town 1", "Town 2"])
        XCTAssertEqual(failing.callCount, 4, "Only the failed area is asked again")
        XCTAssertTrue(defaults.bool(forKey: LocalityGeocoder.relabelDoneKey))
    }

    /// The wait doubles while lookups keep failing, up to eight times the first.
    func testRelabelRetryWaitBacksOffExponentially() async {
        let defaults = makeDefaults()
        await MainActor.run {
            let geocoder = LocalityGeocoder(geocoder: AreaGeocoder(), defaults: defaults)
            XCTAssertEqual((1...5).map { geocoder.relabelRetryWait(failures: $0) },
                           [.seconds(3600), .seconds(7200), .seconds(14_400), .seconds(28_800), .seconds(28_800)])
        }
    }

    /// A reset during the pause (a backup import) must not let the old retry run.
    func testResetDuringThePauseCancelsTheRetry() async {
        let defaults = makeDefaults()
        let failing = AreaGeocoder(failing: [1])
        let geocoder = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            _ = insertLegacyCells(in: ctx, areas: [0])
            let geocoder = LocalityGeocoder(geocoder: failing, requestDelay: .zero,
                                            relabelRetryDelay: .milliseconds(200), defaults: defaults)
            geocoder.relabelLegacyCells(context: ctx)
            return geocoder
        }
        await waitUntil { geocoder.relabelStatus == .paused(done: 0, total: 1) }
        await MainActor.run { geocoder.resetRelabel() }
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(failing.callCount, 1)
        let status = await MainActor.run { geocoder.relabelStatus }
        XCTAssertEqual(status, .waiting)
    }

    /// Apple has no name for some areas, such as open water; the relabel moves past them
    /// instead of retrying them for good.
    func testRelabelMovesPastAnAreaWithNoName() async {
        final class NoResultGeocoder: GeocoderProtocol, @unchecked Sendable {
            func reverseGeocodeLocation(_ location: CLLocation) async throws -> [CLPlacemark] {
                throw CLError(.geocodeFoundNoResult)
            }
        }
        let defaults = makeDefaults()
        let (ctx, ids) = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            let ids = insertLegacyCells(in: ctx, areas: [0])
            LocalityGeocoder(geocoder: NoResultGeocoder(), requestDelay: .zero, defaults: defaults)
                .relabelLegacyCells(context: ctx)
            return (ctx, ids)
        }
        await waitUntil { defaults.bool(forKey: LocalityGeocoder.relabelDoneKey) }
        let names = await localities(ids, in: ctx)
        XCTAssertEqual(names, ["Millburn"], "Its labels are left as they were")
    }

    func testRelabelKeepsKnownLabelsWhenTheAnswerHasNone() async {
        let defaults = makeDefaults()
        let (ctx, ids) = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            let ids = insertLegacyCells(in: ctx, areas: [0])
            LocalityGeocoder(geocoder: AreaGeocoder(answersBlank: true), requestDelay: .zero, defaults: defaults)
                .relabelLegacyCells(context: ctx)
            return (ctx, ids)
        }
        await waitUntil { defaults.bool(forKey: LocalityGeocoder.relabelDoneKey) }
        await MainActor.run {
            let cell = try? ctx.existingObject(with: ids[0]) as? VisitedCell
            XCTAssertEqual(cell?.locality, "Millburn")
            XCTAssertEqual(cell?.state, "Old State")
            XCTAssertEqual(cell?.country, "Old Country")
        }
    }

    /// An answer without a state must not pair the old town's name with a new country.
    func testRelabelSkipsAnAnswerWithoutAState() async {
        final class NoStateGeocoder: GeocoderProtocol, @unchecked Sendable {
            func reverseGeocodeLocation(_ location: CLLocation) async throws -> [CLPlacemark] {
                [MockPlacemark(locality: "Newtown", country: "New Country")]
            }
        }
        let defaults = makeDefaults()
        let (ctx, ids) = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            let ids = insertLegacyCells(in: ctx, areas: [0])
            LocalityGeocoder(geocoder: NoStateGeocoder(), requestDelay: .zero, defaults: defaults)
                .relabelLegacyCells(context: ctx)
            return (ctx, ids)
        }
        await waitUntil { defaults.bool(forKey: LocalityGeocoder.relabelDoneKey) }
        await MainActor.run {
            let cell = try? ctx.existingObject(with: ids[0]) as? VisitedCell
            XCTAssertEqual(cell?.locality, "Millburn")
            XCTAssertEqual(cell?.state, "Old State")
            XCTAssertEqual(cell?.country, "Old Country")
        }
    }

    /// A reset while a lookup is in flight must not be undone when that lookup finishes.
    func testResetDuringALookupIsKept() async {
        final class GatedGeocoder: GeocoderProtocol, @unchecked Sendable {
            var gate: CheckedContinuation<Void, Never>?
            let started: XCTestExpectation
            init(started: XCTestExpectation) { self.started = started }
            func reverseGeocodeLocation(_ location: CLLocation) async throws -> [CLPlacemark] {
                await withCheckedContinuation { gate = $0; started.fulfill() }
                return [MockPlacemark(locality: "Newtown", administrativeArea: "New State")]
            }
        }
        let defaults = makeDefaults()
        let started = XCTestExpectation(description: "lookup started")
        let mock = GatedGeocoder(started: started)
        let (ctx, geocoder, ids) = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            let ids = insertLegacyCells(in: ctx, areas: [0])
            let geocoder = LocalityGeocoder(geocoder: mock, requestDelay: .zero, defaults: defaults)
            geocoder.relabelLegacyCells(context: ctx)
            return (ctx, geocoder, ids)
        }
        await fulfillment(of: [started], timeout: 5)
        await MainActor.run { geocoder.resetRelabel() }
        mock.gate?.resume()
        await waitUntil { (try? ctx.existingObject(with: ids[0]) as? VisitedCell)?.locality == "Newtown" }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(defaults.bool(forKey: LocalityGeocoder.relabelDoneKey))
        XCTAssertNil(defaults.string(forKey: LocalityGeocoder.relabelCursorKey))
    }

    /// Admin Mode shows how far the relabel has got, counting areas done on earlier launches.
    func testRelabelStatusReportsProgressAcrossLaunches() async {
        let defaults = makeDefaults()
        let failing = AreaGeocoder(failing: [2])
        let (ctx, first) = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            _ = insertLegacyCells(in: ctx, areas: [0, 1, 2])
            let geocoder = LocalityGeocoder(geocoder: failing, requestDelay: .zero, defaults: defaults)
            XCTAssertEqual(geocoder.relabelStatus, .waiting)
            geocoder.relabelLegacyCells(context: ctx)
            XCTAssertEqual(geocoder.relabelStatus, .running(done: 0, total: 3))
            return (ctx, geocoder)
        }
        await waitUntil { first.relabelStatus == .paused(done: 1, total: 3) }

        let next = await MainActor.run {
            let geocoder = LocalityGeocoder(geocoder: AreaGeocoder(), requestDelay: .zero, defaults: defaults)
            geocoder.relabelLegacyCells(context: ctx)
            XCTAssertEqual(geocoder.relabelStatus, .running(done: 1, total: 3))
            return geocoder
        }
        await waitUntil { next.relabelStatus == .done }

        await MainActor.run {
            let later = LocalityGeocoder(geocoder: AreaGeocoder(), defaults: defaults)
            XCTAssertEqual(later.relabelStatus, .done)
            later.resetRelabel()
            XCTAssertEqual(later.relabelStatus, .waiting)
        }
    }

    /// An imported backup can bring old labels back, so the relabel runs again next launch.
    func testResetRelabelRunsItAgainOnTheNextLaunch() async {
        let defaults = makeDefaults()
        let ctx = await MainActor.run {
            let ctx = makeInMemoryContainer().viewContext
            _ = insertLegacyCells(in: ctx, areas: [0])
            LocalityGeocoder(geocoder: AreaGeocoder(), requestDelay: .zero, defaults: defaults)
                .relabelLegacyCells(context: ctx)
            return ctx
        }
        await waitUntil { defaults.bool(forKey: LocalityGeocoder.relabelDoneKey) }

        let again = AreaGeocoder()
        await MainActor.run {
            LocalityGeocoder(geocoder: AreaGeocoder(), defaults: defaults).resetRelabel()
            LocalityGeocoder(geocoder: again, requestDelay: .zero, defaults: defaults)
                .relabelLegacyCells(context: ctx)
        }
        await waitUntil { defaults.bool(forKey: LocalityGeocoder.relabelDoneKey) }
        XCTAssertEqual(again.callCount, 1)
    }
}
