import XCTest
import CoreData
import CoreLocation
@testable import FogOfWalk

// `AtlasModel` is `@MainActor @Observable`, so its tests are `async` and run inside
// `MainActor.run`, as `ExplorationStoreTests` explains.

final class AtlasModelTests: XCTestCase {

    // MARK: - Helpers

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

    private let calendar = Calendar.current
    /// Noon, so day arithmetic stays clear of midnight.
    private var now: Date {
        calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date()
    }

    private func daysAgo(_ days: Int) -> Date {
        calendar.date(byAdding: .day, value: -days, to: now) ?? now
    }

    private func cell(_ x: Int32, _ y: Int32 = 0, first: Date?, last: Date? = nil,
                      locality: String? = "Springfield", state: String? = "Oregon",
                      country: String? = "United States") -> AtlasCell {
        AtlasCell(id: CellID(x: x, y: y), firstVisited: first, lastVisited: last ?? first,
                  locality: locality, state: state, country: country)
    }

    // MARK: - Periods

    func testPeriodsStartWhereTheMapHighlightDoes() async {
        await MainActor.run {
            XCTAssertEqual(AtlasRange.today.cutoffDate(now: now, calendar: calendar),
                           HighlightRange.today.cutoffDate(now: now, calendar: calendar))
            XCTAssertEqual(AtlasRange.week.cutoffDate(now: now, calendar: calendar),
                           HighlightRange.week.cutoffDate(now: now, calendar: calendar))
            XCTAssertEqual(AtlasRange.month.cutoffDate(now: now, calendar: calendar),
                           HighlightRange.month.cutoffDate(now: now, calendar: calendar))
            XCTAssertNil(AtlasRange.allTime.cutoffDate(now: now, calendar: calendar))
        }
    }

    func testCellKindFollowsFirstAndLastVisit() async {
        await MainActor.run {
            let cutoff = AtlasRange.week.cutoffDate(now: now, calendar: calendar)
            XCTAssertEqual(cell(0, first: daysAgo(1)).kind(since: cutoff), .new)
            XCTAssertEqual(cell(0, first: daysAgo(20), last: daysAgo(2)).kind(since: cutoff), .visitedAgain)
            XCTAssertEqual(cell(0, first: daysAgo(20)).kind(since: cutoff), .before)
            XCTAssertEqual(cell(0, first: nil).kind(since: cutoff), .before)
            XCTAssertEqual(AtlasCell(id: CellID(x: 0, y: 0), firstVisited: daysAgo(20), lastVisited: nil,
                                     locality: nil, state: nil, country: nil).kind(since: cutoff), .before,
                           "A cell with no last visit was last visited when it was discovered")
        }
    }

    // MARK: - Counts

    func testTotalsCountDiscoveredAndVisitedPerPeriod() async {
        await MainActor.run {
            let atlas = Atlas(cells: [
                cell(0, first: now),                              // discovered today
                cell(1, first: daysAgo(10), last: daysAgo(2)),    // discovered this month, back this week
                cell(2, first: daysAgo(40)),                      // old, not revisited
                cell(3, first: daysAgo(40), last: now),           // old, revisited today
            ])
            let counts = { (range: AtlasRange) -> [Int] in
                let total = atlas.total(since: range.cutoffDate(now: self.now, calendar: self.calendar))
                return [total.discovered, total.visited]
            }
            XCTAssertEqual(counts(.today), [1, 2])
            XCTAssertEqual(counts(.week), [1, 3])
            XCTAssertEqual(counts(.month), [2, 3])
            XCTAssertEqual(counts(.allTime), [4, 4], "All time, every area was discovered and visited")
        }
    }

    func testAreaShrinksWithLatitude() async {
        await MainActor.run {
            let step = kCellSizeMeters / GridMath.metersPerDegree
            let equator = cell(0, 0, first: now).squareKilometers
            let north = cell(0, Int32(60 / step), first: now).squareKilometers
            XCTAssertEqual(equator, 0.0025, accuracy: 0.00001)
            XCTAssertEqual(north, 0.00125, accuracy: 0.00001)

            let total = Atlas(cells: [cell(0, 0, first: now), cell(1, 0, first: daysAgo(40), last: now)])
                .total(since: AtlasRange.today.cutoffDate(now: now, calendar: calendar))
            XCTAssertEqual(total.visitedSquareKilometers, 0.005, accuracy: 0.00001)
            XCTAssertEqual(total.discoveredSquareKilometers, 0.0025, accuracy: 0.00001)
        }
    }

    // MARK: - Places

    func testCellsGroupIntoCitiesStatesAndCountries() async {
        await MainActor.run {
            let atlas = Atlas(cells: [
                cell(0, first: daysAgo(30), locality: "Portland", state: "Oregon"),
                cell(1, first: daysAgo(5), locality: "Portland", state: "Oregon"),
                cell(2, first: daysAgo(3), locality: "Eugene", state: "Oregon"),
                cell(3, first: daysAgo(2), locality: "Seattle", state: "Washington"),
                cell(4, first: daysAgo(1), locality: "Kyoto", state: nil, country: "Japan"),
                cell(5, first: daysAgo(1), locality: nil, state: nil, country: nil),
            ])
            XCTAssertEqual(Set(atlas.places(.cities).map(\.name)), ["Portland", "Eugene", "Seattle", "Kyoto"])
            XCTAssertEqual(Set(atlas.places(.states).map(\.name)), ["Oregon", "Washington"])
            XCTAssertEqual(Set(atlas.places(.countries).map(\.name)), ["United States", "Japan"])

            let oregon = atlas.places(.states).first { $0.name == "Oregon" }
            XCTAssertEqual(oregon?.areaCount, 3)
            XCTAssertEqual(oregon?.cityCount, 2)
            XCTAssertEqual(oregon?.stateCount, 0)
            XCTAssertEqual(oregon?.firstVisit, daysAgo(30))

            let unitedStates = atlas.places(.countries).first { $0.name == "United States" }
            XCTAssertEqual(unitedStates?.areaCount, 4)
            XCTAssertEqual(unitedStates?.stateCount, 2)
            XCTAssertEqual(unitedStates?.cityCount, 3)

            let portland = atlas.places(.cities).first { $0.name == "Portland" }
            XCTAssertEqual(portland.map { atlas.cellIDs(of: $0) }, [CellID(x: 0, y: 0), CellID(x: 1, y: 0)])
            XCTAssertEqual(portland?.cityCount, 0)

            XCTAssertEqual(atlas.total(since: nil).visited, 6, "An unresolved cell still counts in the total")
        }
    }

    func testCitiesThatShareANameStayApart() async {
        await MainActor.run {
            let atlas = Atlas(cells: [
                cell(0, first: now, locality: "Portland", state: "Oregon"),
                cell(1, first: now, locality: "Portland", state: "Oregon"),
                cell(2, first: now, locality: "Portland", state: "Maine"),
                // Geocoded before states and countries were recorded.
                cell(3, first: now, locality: "Portland", state: nil, country: nil),
                cell(4, first: now, locality: "Bend", state: nil, country: nil),
            ])
            let portlands = atlas.places(.cities).filter { $0.name == "Portland" }.sorted { $0.areaCount > $1.areaCount }
            XCTAssertEqual(portlands.map(\.areaCount), [3, 1],
                           "The unlabelled cell joins the larger Portland instead of making a third card")
            XCTAssertEqual(Set(portlands.map(\.id)).count, 2)
            XCTAssertEqual(atlas.places(.cities).filter { $0.name == "Bend" }.map(\.areaCount), [1],
                           "With no namesake, unlabelled cells are their own city")
            XCTAssertEqual(atlas.places(.countries).first?.cityCount, 2)
            XCTAssertEqual(atlas.rows(.cities, since: nil, sort: .visited).map(\.place.name),
                           ["Portland", "Bend", "Portland"])
        }
    }

    func testRowsListPlacesVisitedInThePeriodLargestFirst() async {
        await MainActor.run {
            var cells: [AtlasCell] = []
            // Alder: 3 visited this week, 1 of them new. Birch: 2 visited, both new.
            cells += [cell(0, first: daysAgo(40), last: daysAgo(1), locality: "Alder"),
                      cell(1, first: daysAgo(40), last: daysAgo(1), locality: "Alder"),
                      cell(2, first: daysAgo(1), locality: "Alder")]
            cells += [cell(3, first: daysAgo(2), locality: "Birch"),
                      cell(4, first: daysAgo(2), locality: "Birch")]
            // Cedar was not visited this week.
            cells += [cell(5, first: daysAgo(40), locality: "Cedar")]
            let atlas = Atlas(cells: cells)
            let week = AtlasRange.week.cutoffDate(now: now, calendar: calendar)

            let byVisited = atlas.rows(.cities, since: week, sort: .visited)
            XCTAssertEqual(byVisited.map(\.place.name), ["Alder", "Birch"])
            XCTAssertEqual(byVisited.map(\.counts.visited), [3, 2])
            XCTAssertEqual(byVisited.map(\.counts.discovered), [1, 2])

            XCTAssertEqual(atlas.rows(.cities, since: week, sort: .discovered).map(\.place.name),
                           ["Birch", "Alder"])
            XCTAssertEqual(atlas.rows(.cities, since: nil, sort: .visited).map(\.place.name),
                           ["Alder", "Birch", "Cedar"])
            XCTAssertTrue(atlas.rows(.cities, since: AtlasRange.today.cutoffDate(now: now, calendar: calendar),
                                     sort: .visited).isEmpty)
        }
    }

    func testEqualCountsSortByName() async {
        await MainActor.run {
            let atlas = Atlas(cells: [cell(0, first: now, locality: "Zebra"), cell(1, first: now, locality: "Apple")])
            XCTAssertEqual(atlas.rows(.cities, since: nil, sort: .visited).map(\.place.name), ["Apple", "Zebra"])
        }
    }

    func testFootprintMarksEachCellForThePeriod() async {
        await MainActor.run {
            let atlas = Atlas(cells: [cell(0, first: daysAgo(40)), cell(1, first: daysAgo(40), last: now),
                                      cell(2, first: now)])
            let place = atlas.places(.cities)[0]
            let today = AtlasRange.today.cutoffDate(now: now, calendar: calendar)
            XCTAssertEqual(atlas.footprint(of: place, since: today).map(\.kind), [.before, .visitedAgain, .new])
            XCTAssertEqual(atlas.footprint(of: place, since: nil).map(\.kind), [.before, .before, .before])
        }
    }

    // MARK: - Loading

    func testLoadReadsStoredCellsAndNormalizesLabels() async {
        await MainActor.run {
            let container = makeInMemoryContainer()
            let context = container.viewContext
            let cellSize = kCellSizeMeters
            let (today, old) = (now, daysAgo(40))
            let insert = { (latitude: Double, longitude: Double, size: Double, first: Date,
                            locality: String?, state: String?, country: String?) in
                let id = GridMath.cellID(for: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
                let stored = VisitedCell(context: context)
                stored.cellX = id.x
                stored.cellY = id.y
                stored.cellSizeMeters = size
                stored.firstVisited = first
                stored.lastVisited = today
                stored.locality = locality
                stored.state = state
                stored.country = country
            }
            insert(37.80, -122.27, cellSize, old, "Oakland", "CA", "United States")
            insert(37.87, -122.27, cellSize, today, "Berkeley", "California", "United States")
            insert(43.65, -79.38, cellSize, today, "Toronto", "ON", "Canada")
            insert(-31.95, 115.86, cellSize, today, "Perth", "WA", "Australia")
            insert(37.70, -122.90, cellSize, today, "Unknown", "Unknown", "Unknown")
            insert(37.81, -122.27, 500, today, "Oakland", "CA", "United States")
            try? context.save()

            let model = AtlasModel()
            model.range = .today
            model.load(context: context)

            XCTAssertEqual(model.atlas.cells.count, 5, "Only 50 m cells are read")
            XCTAssertEqual(model.atlas.places(.states).map(\.name), ["California"],
                           "CA and California are one state; a Canadian province and Western Australia are not states")
            XCTAssertEqual(Set(model.atlas.places(.countries).map(\.name)), ["United States", "Canada", "Australia"])
            XCTAssertEqual(Set(model.atlas.places(.cities).map(\.name)), ["Oakland", "Berkeley", "Toronto", "Perth"],
                           "The geocoder's Unknown label is not a city")
            XCTAssertEqual(model.atlas.places(.countries).first { $0.name == "Australia" }?.stateCount, 0)
            XCTAssertEqual(model.total, model.atlas.total(since: model.cutoff))
            XCTAssertEqual(model.total.visited, 5)
            XCTAssertEqual(model.total.discovered, 4)
            XCTAssertEqual(model.rowsByLevel[.cities]?.count, 4)

            model.level = .states
            XCTAssertEqual(model.rows.map(\.place.name), ["California"])
            XCTAssertEqual(model.rows.first?.counts.discovered, 1)
        }
    }

    func testChangingThePeriodOrSortRecounts() async {
        await MainActor.run {
            let container = makeInMemoryContainer()
            let context = container.viewContext
            let cellSize = kCellSizeMeters
            for (x, first, last, locality) in [(Int32(0), daysAgo(40), daysAgo(3), "Alder"),
                                               (1, daysAgo(40), daysAgo(3), "Alder"),
                                               (2, daysAgo(3), daysAgo(3), "Birch")] {
                let stored = VisitedCell(context: context)
                stored.cellX = x
                stored.cellSizeMeters = cellSize
                stored.firstVisited = first
                stored.lastVisited = last
                stored.locality = locality
            }
            try? context.save()

            let model = AtlasModel()
            model.load(context: context)
            model.range = .today
            XCTAssertTrue(model.rows.isEmpty)

            model.range = .week
            XCTAssertEqual(model.rows.map(\.place.name), ["Alder", "Birch"])
            model.sort = .discovered
            XCTAssertEqual(model.rows.map(\.place.name), ["Birch", "Alder"])

            model.range = .allTime
            XCTAssertEqual(model.effectiveSort, .visited)
            XCTAssertEqual(model.rows.map(\.place.name), ["Alder", "Birch"],
                           "All time ignores the discovered sort: both counts are the same")
        }
    }
}
