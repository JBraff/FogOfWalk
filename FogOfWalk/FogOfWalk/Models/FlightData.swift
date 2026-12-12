import CoreData
import CoreLocation

enum FlightDataError: LocalizedError {
    case storageUnavailable

    var errorDescription: String? {
        "Exploration storage has unsaved changes or is unavailable. Restart the app and try again."
    }
}

/// Removes exploration recorded from a plane.
enum FlightData {
    /// What `remove` deleted.
    struct Removal: Equatable {
        let cells: Int
        let landmarks: Int
    }

    /// Deletes `cells` and returns to not found every landmark that no remaining cell is
    /// near, in one save on the stores' shared view context. A failed save changes nothing.
    /// Landmarks are chosen by position, not by date, because one near a flight's cells may
    /// have been found later, when the map first showed it.
    @MainActor
    @discardableResult
    static func remove(cells: Set<CellID>, from store: ExplorationStore,
                       landmarkStore: LandmarkStore) throws -> Removal {
        if let loadError = store.loadError { throw loadError }
        let context = store.viewContext
        guard context === landmarkStore.viewContext, !context.hasChanges else {
            throw FlightDataError.storageUnavailable
        }
        guard let minX = cells.map(\.x).min(), let maxX = cells.map(\.x).max(),
              let minY = cells.map(\.y).min(), let maxY = cells.map(\.y).max() else {
            return Removal(cells: 0, landmarks: 0)
        }
        // Fetch only the cells' bounding box: a takeoff's few cells must not load the history.
        let request = VisitedCell.fetchRequest()
        request.predicate = NSPredicate(
            format: "cellSizeMeters == %f AND cellX >= %d AND cellX <= %d AND cellY >= %d AND cellY <= %d",
            kCellSizeMeters, minX, maxX, minY, maxY)
        let rows = try context.fetch(request).filter { cells.contains(CellID(x: $0.cellX, y: $0.cellY)) }
        guard !rows.isEmpty else { return Removal(cells: 0, landmarks: 0) }
        let landmarks = landmarkStore.landmarksFound(
            onlyNear: cells, keeping: store.visitedCellsCache.subtracting(cells))
        do {
            for row in rows { context.delete(row) }
            for landmark in landmarks {
                landmark.isDiscovered = false
                landmark.firstDiscovered = nil
            }
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        store.reloadAfterReplacement()
        landmarkStore.reloadAfterReplacement()
        return Removal(cells: rows.count, landmarks: landmarks.count)
    }
}

// MARK: - Past flights

extension FlightData {
    /// One visited cell, as the scan for past flights reads it.
    struct Visit: Equatable {
        let cell: CellID
        let firstVisited: Date
        var lastVisited: Date? = nil
        var daysVisited: Int32 = 1
        var locality: String? = nil
    }

    /// A flight found in the history, with the cells recording it.
    struct PastFlight: Identifiable, Equatable {
        let start: Date
        let end: Date
        /// Place names of the nearest kept cells before and after, when known.
        let origin: String?
        let destination: String?
        let cells: Set<CellID>
        var id: Date { start }
    }

    /// Speeds are measured between cells at least this far apart in time. Consecutive cells
    /// can be a second apart, where the 50 m grid alone could add 70 m/s.
    static let speedWindow: TimeInterval = 30
    /// A shorter burst of cells is measured only against the cells before and after it.
    static let minimumBurst: TimeInterval = 10
    /// Faster than any airliner, so a jump this fast is a change of data, not a flight.
    static let maximumSpeed = 400.0
    static let minimumFlightMeters = 50_000.0
    /// The cell at either end of a flight is removed only when the cell next to it is this
    /// close in time. After a longer gap the plane may have been on the ground there.
    static let certainEndInterval: TimeInterval = 120

    /// Finds flights from the times cells were first visited, with `FlightMode`'s speeds: a
    /// stretch moving at `takeoffSpeed` or more throughout that reaches `entrySpeed` and
    /// covers `minimumFlightMeters`. Cells visited again later are kept, unless that visit
    /// was also from the air; a visit later the same day leaves no trace to tell by. Flights
    /// with nothing to remove are left out.
    static func findFlights(in visits: [Visit]) -> [PastFlight] {
        let sorted = withoutBulkCells(visits.sorted { $0.firstVisited < $1.firstVisited })
        guard !sorted.isEmpty else { return [] }
        func time(_ index: Int) -> Date { sorted[index].firstVisited }

        // Anchors are cells at least `speedWindow` apart; `speeds[k]` is between k and k + 1.
        // A burst is a stretch of cells with no gap that long. Its last cell is always an
        // anchor, so the cells before a gap are measured with the burst and not across the gap.
        var anchors: [Int] = []
        var burstStart = 0
        for index in sorted.indices {
            let endsBurst = index + 1 == sorted.count
                || time(index + 1).timeIntervalSince(time(index)) >= speedWindow
            if index == burstStart || time(index).timeIntervalSince(time(anchors[anchors.count - 1])) >= speedWindow {
                anchors.append(index)
            } else if endsBurst {
                if anchors[anchors.count - 1] != burstStart {
                    anchors[anchors.count - 1] = index
                } else if time(index).timeIntervalSince(time(burstStart)) >= minimumBurst {
                    anchors.append(index)
                }
            }
            if endsBurst { burstStart = index + 1 }
        }
        func seconds(_ k: Int) -> TimeInterval {
            time(anchors[k + 1]).timeIntervalSince(time(anchors[k]))
        }
        let speeds = (0..<anchors.count - 1).map { k in
            meters(sorted[anchors[k]].cell, sorted[anchors[k + 1]].cell) / seconds(k)
        }

        // Each run is a stretch of anchors `from...to` with every speed between at flying pace.
        var runs: [(from: Int, to: Int)] = []
        var k = 0
        while k < speeds.count {
            guard (FlightMode.takeoffSpeed...maximumSpeed).contains(speeds[k]) else { k += 1; continue }
            var end = k
            while end + 1 < speeds.count,
                  (FlightMode.takeoffSpeed...maximumSpeed).contains(speeds[end + 1]) { end += 1 }
            if speeds[k...end].contains(where: { $0 >= FlightMode.entrySpeed }),
               meters(sorted[anchors[k]].cell, sorted[anchors[end + 1]].cell) >= minimumFlightMeters {
                runs.append((k, end + 1))
            }
            k = end + 1
        }

        // The cells of each run that were in the air, as a range of `sorted`.
        var flown: [(from: Int, to: Int, cells: ClosedRange<Int>)] = []
        for run in runs {
            var first = anchors[run.from], last = anchors[run.to]
            // An end cell is in the air only if it was moving at flight speed moments away.
            if !(speeds[run.from] >= FlightMode.entrySpeed && seconds(run.from) <= certainEndInterval) {
                first += 1
            }
            if !(speeds[run.to - 1] >= FlightMode.entrySpeed && seconds(run.to - 1) <= certainEndInterval) {
                last -= 1
            }
            if first <= last { flown.append((run.from, run.to, first...last)) }
        }
        // The times a later visit to a cell was also from the air: within a stretch of those
        // cells recorded without a gap. In a gap, or beside a kept end cell, the phone may
        // have been on the ground.
        var airborne: [ClosedRange<Date>] = []
        for (_, _, cells) in flown {
            var start = cells.lowerBound
            for index in cells where index == cells.upperBound
                || time(index + 1).timeIntervalSince(time(index)) >= speedWindow {
                airborne.append(time(start)...time(index))
                start = index + 1
            }
        }
        func isRemovable(_ visit: Visit) -> Bool {
            // A later visit counts whatever the day count says: a backup merge keeps the
            // later date of two histories but the larger count, not their sum.
            guard let last = visit.lastVisited, last != visit.firstVisited else {
                return visit.daysVisited <= 1
            }
            return visit.daysVisited <= 2 && airborne.contains { $0.contains(last) }
        }
        return flown.compactMap { from, to, range -> PastFlight? in
            let cells = Set(sorted[range].lazy.filter(isRemovable).map(\.cell))
            guard !cells.isEmpty else { return nil }
            let before = range.lowerBound - 1, after = range.upperBound + 1
            return PastFlight(
                start: time(anchors[from]),
                end: time(anchors[to]),
                origin: before >= 0 ? sorted[before].locality : nil,
                destination: after < sorted.count ? sorted[after].locality : nil,
                cells: cells)
        }
    }

    /// Drops cells stamped six or more to a second: a backup import dating undated cells, not
    /// movement. Their times say nothing about speed, so they are never part of a flight.
    private static func withoutBulkCells(_ sorted: [Visit]) -> [Visit] {
        var bulk = IndexSet()
        for index in sorted.indices.dropLast(5)
        where sorted[index + 5].firstVisited.timeIntervalSince(sorted[index].firstVisited) < 1 {
            bulk.insert(integersIn: index...index + 5)
        }
        return sorted.indices.filter { !bulk.contains($0) }.map { sorted[$0] }
    }

    /// Great-circle distance between two cell centres.
    private static func meters(_ a: CellID, _ b: CellID) -> Double {
        let (from, to) = (GridMath.center(for: a), GridMath.center(for: b))
        return CLLocation(latitude: from.latitude, longitude: from.longitude)
            .distance(from: CLLocation(latitude: to.latitude, longitude: to.longitude))
    }

    /// The past flights in the store and what removing them would delete.
    struct Scan: Equatable {
        let flights: [PastFlight]
        let cells: Set<CellID>
        let landmarks: Int
    }

    @MainActor
    static func scan(store: ExplorationStore, landmarkStore: LandmarkStore) throws -> Scan {
        if let loadError = store.loadError { throw loadError }
        let request = VisitedCell.fetchRequest()
        request.predicate = NSPredicate(format: "cellSizeMeters == %f", kCellSizeMeters)
        let visits = try store.viewContext.fetch(request).compactMap { row in
            row.firstVisited.map {
                Visit(cell: CellID(x: row.cellX, y: row.cellY), firstVisited: $0,
                      lastVisited: row.lastVisited, daysVisited: row.daysVisited,
                      locality: row.locality)
            }
        }
        let flights = findFlights(in: visits)
        let cells = flights.reduce(into: Set<CellID>()) { $0.formUnion($1.cells) }
        let landmarks = landmarkStore.landmarksFound(
            onlyNear: cells, keeping: store.visitedCellsCache.subtracting(cells))
        return Scan(flights: flights, cells: cells, landmarks: landmarks.count)
    }
}
