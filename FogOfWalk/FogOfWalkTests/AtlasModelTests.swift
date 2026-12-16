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

    private func cell(_ x: Int32, _ y: Int32 = 0, first: Date?, last: Date? = nil, days: Int = 1,
                      locality: String? = "Springfield", state: String? = "Oregon",
                      country: String? = "United States") -> AtlasCell {
        AtlasCell(id: CellID(x: x, y: y), firstVisited: first, lastVisited: last, daysVisited: days,
                  locality: locality, state: state, country: country)
    }

    // MARK: - Counts

    /// Days walked in the one city the cells make.
    private func days(_ cells: [AtlasCell]) -> Int? {
        Atlas(cells: cells).places(.cities).first?.days
    }

    func testEachFirstAndLatestVisitDayCountsOnce() async {
        await MainActor.run {
            XCTAssertEqual(days([cell(0, first: now), cell(1, first: daysAgo(10), last: daysAgo(3)),
                                 cell(2, first: daysAgo(40), days: 0)]), 4)
        }
    }

    func testDaysCountTheDifferentDaysAPlaceWasWalked() async {
        await MainActor.run {
            // A day in Paris, then a day in Nice: each city has one day, France has two.
            let atlas = Atlas(cells: (0..<30).map { cell(Int32($0), first: daysAgo(5), locality: "Paris",
                                                         state: nil, country: "France") }
                                + (0..<5).map { cell(Int32(100 + $0), first: daysAgo(2), locality: "Nice",
                                                     state: nil, country: "France") })
            XCTAssertEqual(atlas.places(.cities).map(\.days), [1, 1])
            XCTAssertEqual(atlas.places(.countries).first?.days, 2)

            let drive = Atlas(cells: (0..<500).map { cell(Int32($0), first: now) })
            XCTAssertEqual(drive.places(.cities).first?.days, 1, "A drive across a large city is one day")

            XCTAssertEqual(days([cell(0, first: daysAgo(3)), cell(1, first: daysAgo(1))]), 2,
                           "Different streets on different days are different days")
            XCTAssertEqual(days([cell(0, first: daysAgo(30), last: now, days: 12)]), 12,
                           "A place has at least its most-walked area's days")
        }
    }

    func testAreaShrinksWithLatitude() async {
        await MainActor.run {
            let step = kCellSizeMeters / GridMath.metersPerDegree
            let equator = cell(0, 0, first: now).squareKilometers
            let north = cell(0, Int32(60 / step), first: now).squareKilometers
            XCTAssertEqual(equator, 0.0025, accuracy: 0.00001)
            XCTAssertEqual(north, 0.00125, accuracy: 0.00001)

            let place = Atlas(cells: [cell(0, 0, first: now), cell(1, 0, first: daysAgo(40))]).places(.cities).first
            XCTAssertEqual(place?.squareKilometers ?? 0, 0.005, accuracy: 0.00001)
        }
    }

    // MARK: - Places

    func testCellsGroupIntoCitiesStatesAndCountries() async {
        await MainActor.run {
            let atlas = Atlas(cells: [
                cell(0, first: daysAgo(30), days: 3, locality: "Portland", state: "Oregon"),
                cell(1, first: daysAgo(5), days: 2, locality: "Portland", state: "Oregon"),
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
            XCTAssertEqual(oregon?.days, 3)

            let unitedStates = atlas.places(.countries).first { $0.name == "United States" }
            XCTAssertEqual(unitedStates?.areaCount, 4)
            XCTAssertEqual(unitedStates?.stateCount, 2)
            XCTAssertEqual(unitedStates?.cityCount, 3)

            let portland = atlas.places(.cities).first { $0.name == "Portland" }
            XCTAssertEqual(portland.map { atlas.cellIDs(of: $0) }, [CellID(x: 0, y: 0), CellID(x: 1, y: 0)])
            XCTAssertEqual(portland?.cityCount, 0)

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
            XCTAssertEqual(atlas.places(.cities, sortedBy: .discovered).map(\.name),
                           ["Portland", "Bend", "Portland"])
        }
    }

    func testPopularSortPrefersOftenWalkedPlacesOverLargeOnes() async {
        await MainActor.run {
            // Alder: 60 areas crossed once. Birch: 12 areas walked on 5 days each.
            let cells = (0..<60).map { cell(Int32($0), first: daysAgo(40), locality: "Alder") }
                + (0..<12).map { cell(Int32(100 + $0), first: daysAgo(2), days: 5, locality: "Birch") }
            let atlas = Atlas(cells: cells)

            let discovered = atlas.places(.cities, sortedBy: .discovered)
            XCTAssertEqual(discovered.map(\.name), ["Alder", "Birch"])
            XCTAssertEqual(discovered.map(\.areaCount), [60, 12])
            XCTAssertEqual(discovered.map(\.days), [1, 5])
            XCTAssertEqual(atlas.places(.cities, sortedBy: .popular).map(\.name), ["Birch", "Alder"])
        }
    }

    func testEqualCountsSortByTheOtherCountThenName() async {
        await MainActor.run {
            let atlas = Atlas(cells: [cell(0, first: now, locality: "Zebra"), cell(1, first: now, locality: "Apple"),
                                      cell(2, first: now, days: 2, locality: "Mango")])
            XCTAssertEqual(atlas.places(.cities, sortedBy: .discovered).map(\.name), ["Mango", "Apple", "Zebra"])
            XCTAssertEqual(atlas.places(.cities, sortedBy: .popular).map(\.name), ["Mango", "Apple", "Zebra"])
            let even = Atlas(cells: (0..<10).map { cell(Int32($0), first: now, locality: "Small") }
                                 + (0..<12).map { cell(Int32(20 + $0), first: now, locality: "Large") })
            XCTAssertEqual(even.places(.cities, sortedBy: .popular).map(\.name), ["Large", "Small"],
                           "Equal days fall back to areas")
        }
    }

    // MARK: - Loading

    func testLoadReadsStoredCellsAndNormalizesLabels() async {
        await MainActor.run {
            let container = makeInMemoryContainer()
            let context = container.viewContext
            let cellSize = kCellSizeMeters
            let (today, old) = (now, daysAgo(40))
            let insert = { (latitude: Double, longitude: Double, size: Double, first: Date, days: Int32,
                            locality: String?, state: String?, country: String?) in
                let id = GridMath.cellID(for: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
                let stored = VisitedCell(context: context)
                stored.cellX = id.x
                stored.cellY = id.y
                stored.cellSizeMeters = size
                stored.firstVisited = first
                stored.lastVisited = today
                stored.daysVisited = days
                stored.locality = locality
                stored.state = state
                stored.country = country
            }
            insert(37.80, -122.27, cellSize, old, 7, "Oakland", "CA", "United States")
            insert(37.87, -122.27, cellSize, today, 1, "Berkeley", "California", "United States")
            insert(43.65, -79.38, cellSize, today, 1, "Toronto", "ON", "Canada")
            insert(-31.95, 115.86, cellSize, today, 1, "Perth", "WA", "Australia")
            insert(37.70, -122.90, cellSize, today, 1, "Unknown", "Unknown", "Unknown")
            insert(37.81, -122.27, 500, today, 1, "Oakland", "CA", "United States")
            try? context.save()

            let model = AtlasModel()
            model.load(context: context)

            XCTAssertEqual(model.atlas.cells.count, 5, "Only 50 m cells are read")
            XCTAssertEqual(model.atlas.places(.states).map(\.name), ["California"],
                           "CA and California are one state; a Canadian province and Western Australia are not states")
            XCTAssertEqual(Set(model.atlas.places(.countries).map(\.name)), ["United States", "Canada", "Australia"])
            XCTAssertEqual(Set(model.atlas.places(.cities).map(\.name)), ["Oakland", "Berkeley", "Toronto", "Perth"],
                           "The geocoder's Unknown label is not a city")
            XCTAssertEqual(model.atlas.places(.countries).first { $0.name == "Australia" }?.stateCount, 0)
            XCTAssertEqual(model.placesByLevel[.cities]?.count, 4)

            model.level = .states
            XCTAssertEqual(model.places.map(\.name), ["California"])
            XCTAssertEqual(model.places.first?.days, 7)
        }
    }

    func testChangingTheSortReordersThePlaces() async {
        await MainActor.run {
            let container = makeInMemoryContainer()
            let context = container.viewContext
            let cellSize = kCellSizeMeters
            for (x, days, locality) in [(Int32(0), Int32(1), "Alder"), (1, 1, "Alder"), (2, 4, "Birch")] {
                let stored = VisitedCell(context: context)
                stored.cellX = x
                stored.cellSizeMeters = cellSize
                stored.firstVisited = daysAgo(3)
                stored.lastVisited = daysAgo(3)
                stored.daysVisited = days
                stored.locality = locality
            }
            try? context.save()

            let model = AtlasModel()
            model.load(context: context)
            XCTAssertEqual(model.sort, .popular)
            XCTAssertEqual(model.places.map(\.name), ["Birch", "Alder"])
            model.sort = .discovered
            XCTAssertEqual(model.places.map(\.name), ["Alder", "Birch"])
        }
    }

    func testLoadIfChangedRereadsOnlyWhenTheCellCountChanges() async {
        await MainActor.run {
            let container = makeInMemoryContainer()
            let context = container.viewContext
            let insert = { (x: Int32, locality: String) in
                let stored = VisitedCell(context: context)
                stored.cellX = x
                stored.cellSizeMeters = kCellSizeMeters
                stored.firstVisited = self.daysAgo(1)
                stored.locality = locality
            }
            insert(0, "Alder")
            try? context.save()

            let model = AtlasModel()
            model.loadIfChanged(context: context, cellCount: 1, historyGeneration: 0)
            XCTAssertEqual(model.places.map(\.name), ["Alder"])

            insert(1, "Birch")
            try? context.save()
            model.loadIfChanged(context: context, cellCount: 1, historyGeneration: 0)
            XCTAssertEqual(model.places.map(\.name), ["Alder"], "Same count: coming back to the atlas does not reread")
            model.loadIfChanged(context: context, cellCount: 2, historyGeneration: 0)
            XCTAssertEqual(Set(model.places.map(\.name)), ["Alder", "Birch"])
        }
    }

    // A backup replacement can change the cells at the same count; it advances the store's
    // history generation, which makes the atlas reread.
    func testLoadIfChangedRereadsWhenTheHistoryGenerationChanges() async {
        await MainActor.run {
            let container = makeInMemoryContainer()
            let context = container.viewContext
            let stored = VisitedCell(context: context)
            stored.cellX = 0
            stored.cellSizeMeters = kCellSizeMeters
            stored.firstVisited = self.daysAgo(1)
            stored.locality = "Alder"
            try? context.save()

            let model = AtlasModel()
            model.loadIfChanged(context: context, cellCount: 1, historyGeneration: 0)
            XCTAssertEqual(model.places.map(\.name), ["Alder"])

            stored.locality = "Birch"
            try? context.save()
            model.loadIfChanged(context: context, cellCount: 1, historyGeneration: 0)
            XCTAssertEqual(model.places.map(\.name), ["Alder"])
            model.loadIfChanged(context: context, cellCount: 1, historyGeneration: 1)
            XCTAssertEqual(model.places.map(\.name), ["Birch"])
        }
    }
}
