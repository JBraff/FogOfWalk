import CoreData
import CoreLocation
import Foundation
import Observation

// The atlas is the places part of the stats sheet and the screen it opens on: every city,
// state and country explored, all time, sorted by the ground uncovered or by how often it is walked.

// MARK: - Supporting types

enum AtlasLevel: String, CaseIterable, Identifiable {
    case cities
    case states
    case countries

    var id: Self { self }

    var title: String {
        switch self {
        case .cities:    "Cities"
        case .states:    "States"
        case .countries: "Countries"
        }
    }

    /// The small label above a place's name on its share image.
    var kicker: String {
        switch self {
        case .cities:    "CITY"
        case .states:    "STATE"
        case .countries: "COUNTRY"
        }
    }
}

/// Which count orders the place cards, chosen above them.
enum AtlasSort {
    /// Most areas uncovered.
    case discovered
    /// Most days walked there (`AtlasDays`).
    case popular
}

/// How many different days a place was walked, estimated from what each cell records: a
/// day counts when a cell was first or last walked on it, and a place has at least as many
/// days as its most-walked cell. A day spent only on streets already walked, and neither
/// their first nor their latest visit, is missed. A drive across a large city counts 1.
struct AtlasDays {
    private var days = Set<Date>()
    private var mostWalkedCell = 0

    mutating func add(_ cell: AtlasCell) {
        if let day = cell.firstDay { days.insert(day) }
        if let day = cell.lastDay { days.insert(day) }
        mostWalkedCell = max(mostWalkedCell, cell.daysVisited)
    }

    var count: Int { max(days.count, mostWalkedCell) }
}

/// One visited cell with the fields the atlas reads. The labels are already resolved: a
/// named locality, a canonical US state name and a known country, or nil.
struct AtlasCell {
    let id: CellID
    let firstVisited: Date?
    /// Distinct days the cell was walked, at least 1.
    let daysVisited: Int
    /// Starts of the local days of the first and latest visits.
    let firstDay: Date?
    let lastDay: Date?
    let locality: String?
    let state: String?
    let country: String?
    let squareKilometers: Double

    /// A missing `lastVisited` means the cell was last walked when it was discovered.
    init(id: CellID, firstVisited: Date?, lastVisited: Date? = nil, daysVisited: Int = 1,
         locality: String?, state: String?, country: String?, calendar: Calendar = .current) {
        self.id = id
        self.firstVisited = firstVisited
        self.daysVisited = max(daysVisited, 1)
        firstDay = firstVisited.map { calendar.startOfDay(for: $0) }
        lastDay = lastVisited.map { calendar.startOfDay(for: $0) } ?? firstDay
        self.locality = locality
        self.state = state
        self.country = country
        squareKilometers = GridMath.squareKilometers(of: id)
    }
}

/// Text the atlas screen and the share image both use.
enum AtlasFormat {
    static func areas(_ count: Int, locale: Locale = .current) -> String {
        "\(count.formatted(.number.locale(locale))) \(count == 1 ? "area" : "areas")"
    }

    /// One decimal below 10 km², whole numbers from there. A few cells are a few thousandths
    /// of a square kilometre, which reads better as "under 0.1" than as "0.0".
    static func squareKilometers(_ value: Double, locale: Locale = .current) -> String {
        let tenth = (0.1).formatted(.number.precision(.fractionLength(1)).locale(locale))
        if value > 0, value < 0.1 { return "<\(tenth) km²" }
        let digits = value < 9.95 ? 1 : 0
        return value.formatted(.number.precision(.fractionLength(digits)).locale(locale)) + " km²"
    }
}

/// A city, state or country with its all-time facts.
struct AtlasPlace: Identifiable {
    let level: AtlasLevel
    let name: String
    /// Tells apart places that share a name, such as two cities called Portland.
    let key: String
    /// Positions of the place's cells in `Atlas.cells`.
    let cellIndices: [Int]
    let firstVisit: Date?
    let squareKilometers: Double
    /// Days walked there (`AtlasDays`).
    let days: Int
    /// Distinct US states and cities inside the place: states for a country only, cities
    /// for a state or country.
    let stateCount: Int
    let cityCount: Int

    var id: String { "\(level.rawValue)/\(key)" }
    var areaCount: Int { cellIndices.count }
}

// MARK: - Atlas

/// Every visited cell grouped into cities, states and countries.
///
/// States are the 50 US states and countries are resolved labels, as in the stats sheet. A
/// city is a locality name within its state and country, so two cities that share a name
/// stay apart. A cell without a label is left out of that level's places.
struct Atlas {
    let cells: [AtlasCell]
    private let placesByLevel: [AtlasLevel: [AtlasPlace]]

    /// A city's identity. Same-named cities in one country outside the US are not told apart.
    private struct City: Hashable {
        let name: String
        let state: String?
        let country: String?

        init?(_ cell: AtlasCell) {
            guard let name = cell.locality else { return nil }
            self.name = name
            state = cell.state
            country = cell.country
        }

        var key: String { "\(name)|\(state ?? "")|\(country ?? "")" }
    }

    init(cells: [AtlasCell] = []) {
        self.cells = cells
        var cities: [City: [Int]] = [:]
        var states: [String: [Int]] = [:]
        var countries: [String: [Int]] = [:]
        for (index, cell) in cells.enumerated() {
            if let city = City(cell) { cities[city, default: []].append(index) }
            if let state = cell.state { states[state, default: []].append(index) }
            if let country = cell.country { countries[country, default: []].append(index) }
        }
        // Cells still waiting for their state and country belong with the city of that
        // name, the largest one if there are several, rather than on a card of their own.
        for (city, indices) in cities where city.state == nil && city.country == nil {
            let namesakes = cities.keys.filter { $0.name == city.name && $0 != city }
            guard let home = namesakes.max(by: {
                let (a, b) = (cities[$0]?.count ?? 0, cities[$1]?.count ?? 0)
                return a != b ? a < b : $0.key > $1.key
            }) else { continue }
            cities[home, default: []].append(contentsOf: indices)
            cities[city] = nil
        }

        func place(_ level: AtlasLevel, name: String, key: String, indices: [Int]) -> AtlasPlace {
            var states = Set<String>(), cities = Set<City>()
            var firstVisit: Date?
            var area = 0.0
            var days = AtlasDays()
            for index in indices {
                let cell = cells[index]
                if level == .countries, let state = cell.state { states.insert(state) }
                if level != .cities, let city = City(cell) { cities.insert(city) }
                if let first = cell.firstVisited, first < (firstVisit ?? .distantFuture) { firstVisit = first }
                area += cell.squareKilometers
                days.add(cell)
            }
            return AtlasPlace(level: level, name: name, key: key, cellIndices: indices, firstVisit: firstVisit,
                              squareKilometers: area, days: days.count, stateCount: states.count, cityCount: cities.count)
        }
        placesByLevel = [
            .cities: cities.map { place(.cities, name: $0.name, key: $0.key, indices: $1.sorted()) },
            .states: states.map { place(.states, name: $0, key: $0, indices: $1) },
            .countries: countries.map { place(.countries, name: $0, key: $0, indices: $1) },
        ]
    }

    func places(_ level: AtlasLevel) -> [AtlasPlace] {
        placesByLevel[level] ?? []
    }

    /// The level's places, largest first by `sort`, then by the other count.
    func places(_ level: AtlasLevel, sortedBy sort: AtlasSort) -> [AtlasPlace] {
        places(level).sorted { a, b in
            if sort == .popular, a.days != b.days { return a.days > b.days }
            if a.areaCount != b.areaCount { return a.areaCount > b.areaCount }
            if a.days != b.days { return a.days > b.days }
            // Ties sort by name so the cards keep their order between refreshes.
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.key < b.key : order == .orderedAscending
        }
    }

    func cellIDs(of place: AtlasPlace) -> [CellID] {
        place.cellIndices.map { cells[$0].id }
    }
}

// MARK: - AtlasModel

@MainActor
@Observable
final class AtlasModel {
    private(set) var atlas = Atlas()
    private(set) var placesByLevel: [AtlasLevel: [AtlasPlace]] = [:]

    var sort: AtlasSort = .popular { didSet { resort() } }
    var level: AtlasLevel = .cities

    var places: [AtlasPlace] { placesByLevel[level] ?? [] }

    /// The visited-cell count and `ExplorationStore.historyGeneration` the atlas was last read at.
    @ObservationIgnored private var loadedState: (cellCount: Int, historyGeneration: UInt64)?

    /// Loads the atlas unless it was already read at `cellCount` cells and the same
    /// `ExplorationStore.historyGeneration`. Coming back from a share image or another tab
    /// re-runs the atlas's task, and rereading every cell is only worth it when something was
    /// added or imported. A failed read is tried again next time.
    func loadIfChanged(context: NSManagedObjectContext, cellCount: Int, historyGeneration: UInt64) {
        guard loadedState?.cellCount != cellCount
                || loadedState?.historyGeneration != historyGeneration,
              load(context: context) else { return }
        loadedState = (cellCount, historyGeneration)
    }

    /// Returns false, leaving the atlas as it was, when the cells could not be read.
    @discardableResult
    func load(context: NSManagedObjectContext) -> Bool {
        let request = VisitedCell.fetchRequest()
        request.predicate = NSPredicate(format: "cellSizeMeters == %f", kCellSizeMeters)
        guard let stored = try? context.fetch(request) else { return false }
        // A few distinct labels repeat across thousands of cells, so each is normalized once.
        var states: [String: String?] = [:]
        atlas = Atlas(cells: stored.map { cell in
            let id = CellID(x: cell.cellX, y: cell.cellY)
            let center = GridMath.center(for: id)
            var state: String?
            if let raw = cell.state, USState.couldContain(latitude: center.latitude, longitude: center.longitude) {
                if let known = states[raw] {
                    state = known
                } else {
                    state = USState.canonicalFullName(for: raw)
                    states[raw] = state
                }
            }
            // The geocoder writes "Unknown" where it found no name; the rule that drops an
            // unresolved country drops that too.
            return AtlasCell(id: id, firstVisited: cell.firstVisited, lastVisited: cell.lastVisited,
                             daysVisited: Int(cell.daysVisited),
                             locality: LocalityGeocoder.resolvedCountry(cell.locality), state: state,
                             country: LocalityGeocoder.resolvedCountry(cell.country))
        })
        resort()
        return true
    }

    private func resort() {
        placesByLevel = Dictionary(uniqueKeysWithValues: AtlasLevel.allCases.map {
            ($0, atlas.places($0, sortedBy: sort))
        })
    }
}
