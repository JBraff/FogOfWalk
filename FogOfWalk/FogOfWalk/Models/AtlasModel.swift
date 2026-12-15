import CoreData
import CoreLocation
import Foundation
import Observation

// The atlas is an admin-mode prototype of the places part of the stats sheet: every city,
// state and country explored, with the areas discovered and visited in a chosen period.

// MARK: - Supporting types

enum AtlasRange: String, CaseIterable, Identifiable {
    case today
    case week
    case month
    case allTime

    var id: Self { self }

    var title: String {
        highlightRange?.title ?? "All time"
    }

    /// Heads the line under the summary cards.
    var periodTitle: String {
        switch self {
        case .today:   "Today"
        case .week:    "Past 7 days"
        case .month:   "Past 30 days"
        case .allTime: "All time"
        }
    }

    /// The periods match the map's highlight ranges, so the counts agree with the map.
    private var highlightRange: HighlightRange? {
        switch self {
        case .today:   .today
        case .week:    .week
        case .month:   .month
        case .allTime: nil
        }
    }

    /// Start of the first covered day; nil for all time.
    func cutoffDate(now: Date = Date(), calendar: Calendar = .current) -> Date? {
        highlightRange?.cutoffDate(now: now, calendar: calendar)
    }
}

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

/// Which count orders the place cards. Tapping a summary card chooses it.
enum AtlasSort {
    case visited
    case discovered
}

/// How a footprint draws a cell for the chosen period.
enum AtlasCellKind {
    /// Explored before the period and not visited in it.
    case before
    /// Explored before the period and visited again in it.
    case visitedAgain
    /// First visited in the period.
    case new
}

/// One visited cell with the fields the atlas reads. The labels are already resolved: a
/// named locality, a canonical US state name and a known country, or nil.
struct AtlasCell {
    let id: CellID
    let firstVisited: Date?
    let lastVisited: Date?
    let locality: String?
    let state: String?
    let country: String?
    let squareKilometers: Double

    init(id: CellID, firstVisited: Date?, lastVisited: Date?,
         locality: String?, state: String?, country: String?) {
        self.id = id
        self.firstVisited = firstVisited
        self.lastVisited = lastVisited
        self.locality = locality
        self.state = state
        self.country = country
        squareKilometers = GridMath.squareKilometers(of: id)
    }

    /// `cutoff` is the start of the period; nil means all time, where nothing is new.
    func kind(since cutoff: Date?) -> AtlasCellKind {
        guard let cutoff else { return .before }
        if let firstVisited, firstVisited >= cutoff { return .new }
        if let last = lastVisited ?? firstVisited, last >= cutoff { return .visitedAgain }
        return .before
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

/// Areas counted in a period, with their ground area.
struct AtlasCounts: Equatable {
    var visited = 0
    var discovered = 0
    var visitedSquareKilometers = 0.0
    var discoveredSquareKilometers = 0.0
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
    /// Distinct US states and cities inside the place: states for a country only, cities
    /// for a state or country.
    let stateCount: Int
    let cityCount: Int

    var id: String { "\(level.rawValue)/\(key)" }
    var areaCount: Int { cellIndices.count }
}

/// A place with its counts for the chosen period.
struct AtlasRow: Identifiable {
    let place: AtlasPlace
    let counts: AtlasCounts
    var id: String { place.id }
}

// MARK: - Atlas

/// Every visited cell grouped into cities, states and countries.
///
/// States are the 50 US states and countries are resolved labels, as in the stats sheet. A
/// city is a locality name within its state and country, so two cities that share a name
/// stay apart. A cell without a label is left out of that level's places and still counts
/// in the totals.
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
            for index in indices {
                let cell = cells[index]
                if level == .countries, let state = cell.state { states.insert(state) }
                if level != .cities, let city = City(cell) { cities.insert(city) }
                if let first = cell.firstVisited, first < (firstVisit ?? .distantFuture) { firstVisit = first }
                area += cell.squareKilometers
            }
            return AtlasPlace(level: level, name: name, key: key, cellIndices: indices, firstVisit: firstVisit,
                              squareKilometers: area, stateCount: states.count, cityCount: cities.count)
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

    /// Counts over every cell, including cells no place claims.
    func total(since cutoff: Date?) -> AtlasCounts {
        counts(of: cells.indices, since: cutoff)
    }

    /// The places visited in the period, largest first by `sort`. All time lists every place.
    func rows(_ level: AtlasLevel, since cutoff: Date?, sort: AtlasSort) -> [AtlasRow] {
        places(level)
            .map { AtlasRow(place: $0, counts: counts(of: $0.cellIndices, since: cutoff)) }
            .filter { $0.counts.visited > 0 }
            .sorted { a, b in
                let (first, second) = sort == .discovered
                    ? ((a.counts.discovered, b.counts.discovered), (a.counts.visited, b.counts.visited))
                    : ((a.counts.visited, b.counts.visited), (a.counts.discovered, b.counts.discovered))
                if first.0 != first.1 { return first.0 > first.1 }
                if second.0 != second.1 { return second.0 > second.1 }
                // Ties sort by name so the cards keep their order between refreshes.
                let order = a.place.name.localizedStandardCompare(b.place.name)
                return order == .orderedSame ? a.place.key < b.place.key : order == .orderedAscending
            }
    }

    /// The place's cells with how each is drawn for the period.
    func footprint(of place: AtlasPlace, since cutoff: Date?) -> [(id: CellID, kind: AtlasCellKind)] {
        place.cellIndices.map { (cells[$0].id, cells[$0].kind(since: cutoff)) }
    }

    func cellIDs(of place: AtlasPlace) -> [CellID] {
        place.cellIndices.map { cells[$0].id }
    }

    private func counts<S: Sequence>(of indices: S, since cutoff: Date?) -> AtlasCounts where S.Element == Int {
        var counts = AtlasCounts()
        for index in indices {
            let cell = cells[index]
            // All time, every area was both discovered and visited.
            let kind = cutoff == nil ? AtlasCellKind.new : cell.kind(since: cutoff)
            guard kind != .before else { continue }
            counts.visited += 1
            counts.visitedSquareKilometers += cell.squareKilometers
            if kind == .new {
                counts.discovered += 1
                counts.discoveredSquareKilometers += cell.squareKilometers
            }
        }
        return counts
    }
}

// MARK: - AtlasModel

@MainActor
@Observable
final class AtlasModel {
    private(set) var atlas = Atlas()
    private(set) var cutoff: Date?
    private(set) var total = AtlasCounts()
    private(set) var rowsByLevel: [AtlasLevel: [AtlasRow]] = [:]

    var range: AtlasRange = .month { didSet { recount() } }
    var sort: AtlasSort = .visited { didSet { recount() } }
    var level: AtlasLevel = .cities

    var rows: [AtlasRow] { rowsByLevel[level] ?? [] }

    /// All time, discovered and visited are the same number, so only visited orders the cards.
    var effectiveSort: AtlasSort { range == .allTime ? .visited : sort }

    func load(context: NSManagedObjectContext) {
        let request = VisitedCell.fetchRequest()
        request.predicate = NSPredicate(format: "cellSizeMeters == %f", kCellSizeMeters)
        guard let stored = try? context.fetch(request) else { return }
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
                             locality: LocalityGeocoder.resolvedCountry(cell.locality), state: state,
                             country: LocalityGeocoder.resolvedCountry(cell.country))
        })
        recount()
    }

    private func recount() {
        cutoff = range.cutoffDate()
        total = atlas.total(since: cutoff)
        rowsByLevel = Dictionary(uniqueKeysWithValues: AtlasLevel.allCases.map {
            ($0, atlas.rows($0, since: cutoff, sort: effectiveSort))
        })
    }
}
