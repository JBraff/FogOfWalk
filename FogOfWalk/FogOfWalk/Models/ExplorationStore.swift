import CoreData
import CoreLocation
import MapKit
import Observation

/// The visit date that puts a cell in the highlight.
enum HighlightBasis {
    case firstVisited
    case lastVisited
}

@MainActor
@Observable
final class ExplorationStore {
    private(set) var container: NSPersistentContainer

    /// Set if Core Data failed to load and recovery could not safely complete. The app stays
    /// open, but new exploration cannot be saved this launch.
    private(set) var loadError: Error?

    /// In-memory cache of visited cells — O(1) fog lookups.
    private(set) var visitedCellsCache: Set<CellID> = []
    /// In-memory cache of recently visited cells for the active highlight period.
    private(set) var recentCellsCache: Set<CellID> = []
    /// Cells already walked on the current local day. A repeat visit to one of these
    /// writes nothing, so Core Data sees at most one update per cell per day.
    private(set) var walkedTodayCache: Set<CellID> = []
    var walkedTodayCount: Int { walkedTodayCache.count }
    /// Monotonically increasing counter — increments on every `loadRecentCells` call
    /// so `MapContainerView.updateUIView` can detect highlight changes even when the
    /// cell count is unchanged (e.g., toggling on/off with 0 cells today).
    private(set) var recentCellsGeneration: UInt64 = 0
    /// Increments each time a backup import (Merge or Replace) or Clear Flight Data rewrites
    /// the cells, which can change them without changing how many there are. Recording a
    /// walk does not advance it.
    private(set) var historyGeneration: UInt64 = 0
    private(set) var totalVisitedCount: Int = 0
    private(set) var todayVisitedCount: Int = 0
    private var hasConfigured = false
    /// True when highlighting is active (loadRecentCells was called with a non-nil date).
    /// Used by addCell to insert new cells into recentCellsCache even when the cache is
    /// currently empty (e.g., early in the day before any cells are visited).
    private var isHighlightActive = false
    private var highlightCutoff: Date?
    private var highlightBasis: HighlightBasis = .firstVisited
    /// Days the active highlight covers, counting today. The day rollover moves the cutoff
    /// forward by keeping this length.
    private var highlightDays = 1

    /// Injectable clock, required to test day-rollover behavior deterministically.
    var nowProvider: () -> Date = { Date() }
    /// The calendar day (start-of-day) the caches were last computed for.
    /// `.distantPast` forces the first refresh to do a real recount.
    private var cacheDay: Date = .distantPast

    /// Called after a new cell is successfully persisted. Used by LocalityGeocoder.
    var onNewCell: ((VisitedCell) -> Void)?

    /// The Core Data view context. Use for queries in DiscoveryStatsModel and LocalityGeocoder.
    var viewContext: NSManagedObjectContext { container.viewContext }

    /// Set when the on-disk store could not be opened, whether recovery succeeded or stopped.
    /// The UI shows the storage outcome once per launch.
    private(set) var recoveryNotice: StoreRecoveryNotice?

    /// - Parameter storeURL: Overrides the default SQLite location. Tests use this to
    ///   exercise recovery against a real on-disk store.
    init(storeURL: URL? = nil,
         copyStoreFile: (URL, URL) throws -> Void = ExplorationStore.copyStoreFile) {
        let c = NSPersistentContainer(name: "FogOfWalk")
        let description = c.persistentStoreDescriptions.first ?? NSPersistentStoreDescription()
        if let storeURL { description.url = storeURL }
        description.shouldMigrateStoreAutomatically = true
        description.shouldInferMappingModelAutomatically = true
        c.persistentStoreDescriptions = [description]
        container = c

        if let error = Self.loadStores(c) {
            loadError = error
            var backups: [URL] = []
            if !Self.isUnreadableStoreError(error) {
                // Possibly transient (I/O, permissions, file protection, disk full): the same
                // file may open next launch, so keep it untouched and only disable writes.
                print("Core Data failed to load: \(error.localizedDescription). Store left untouched.")
            } else if let url = description.url {
                print("Core Data failed to load: \(error.localizedDescription). Attempting recovery.")
                do {
                    // Every existing file must be copied before any original is removed.
                    // In particular, the WAL may hold the only copy of recent visits.
                    backups = try Self.backUpStoreFiles(at: url, copyFile: copyStoreFile)
                    try c.persistentStoreCoordinator.destroyPersistentStore(at: url, type: .sqlite)
                    loadError = Self.loadStores(c)
                } catch {
                    // Stop on backup/reset failure. Do not fall back to deleting originals.
                    print("Core Data recovery stopped: \(error.localizedDescription)")
                    loadError = error
                }
            }
            recoveryNotice = StoreRecoveryNotice(backupURLs: backups, storeIsUsable: loadError == nil)
        }
        c.viewContext.automaticallyMergesChangesFromParent = true
    }

    /// Call after the UI has shown `recoveryNotice` so it is not shown again this launch.
    func acknowledgeRecoveryNotice() {
        recoveryNotice = nil
    }

    /// Loads the container's stores synchronously (the SQLite default) and returns the
    /// first error, if any.
    private static func loadStores(_ container: NSPersistentContainer) -> Error? {
        final class ErrorBox { var error: Error? }
        let box = ErrorBox()
        container.loadPersistentStores { _, error in
            if let error, box.error == nil { box.error = error }
        }
        return box.error
    }

    /// Whether a load error means the store's contents can never be opened by this model
    /// (corrupt or not a database, or a model change migration cannot handle). Only then
    /// may recovery back up and replace the store. Anything else might be transient and
    /// must leave the store untouched.
    static func isUnreadableStoreError(_ error: Error) -> Bool {
        let current = error as NSError
        // Migration/store errors can wrap I/O, permission, or disk-full failures. Classify
        // the cause before the wrapper, and preserve ambiguous or mixed failures.
        var causes = current.userInfo[NSDetailedErrorsKey] as? [NSError] ?? []
        if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
            causes.append(underlying)
        }
        if !causes.isEmpty {
            return causes.allSatisfy { isUnreadableStoreError($0) }
        }
        let cocoaCodes: Set<Int> = [
            NSFileReadCorruptFileError,
            NSPersistentStoreIncompatibleSchemaError,
            NSPersistentStoreIncompatibleVersionHashError,
            NSMigrationMissingSourceModelError,
            NSMigrationMissingMappingModelError,
            NSInferredMappingModelError,
        ]
        let sqliteCorrupt = 11, sqliteNotADatabase = 26
        let sqliteCode = current.domain == NSSQLiteErrorDomain
            ? current.code : (current.userInfo[NSSQLiteErrorDomain] as? Int)
        if let sqliteCode {
            return sqliteCode == sqliteCorrupt || sqliteCode == sqliteNotADatabase
        }
        // NSMigrationError alone is generic, so it cannot authorize a reset.
        return current.domain == NSCocoaErrorDomain && cocoaCodes.contains(current.code)
    }

    /// Suffixes of the SQLite store file and its sidecars. The WAL may hold the only copy
    /// of recent visits, so every one of these must be backed up together.
    nonisolated static let storeFileSuffixes = ["", "-wal", "-shm"]

    nonisolated static func copyStoreFile(from source: URL, to destination: URL) throws {
        try FileManager.default.copyItem(at: source, to: destination)
    }

    /// The SQLite store file and its sidecars.
    static func storeFiles(at url: URL) -> [URL] {
        storeFileSuffixes.map { URL(fileURLWithPath: url.path + $0) }
    }

    /// Copies every existing store file to a unique sibling, without overwriting a backup.
    /// Throws on any inspection/copy failure; the caller must then preserve all originals.
    static func backUpStoreFiles(at url: URL, now: Date = Date(),
                                 copyFile: (URL, URL) throws -> Void = copyStoreFile) throws -> [URL] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let fm = FileManager.default
        let suffixes = storeFileSuffixes
        let timestamp = formatter.string(from: now)
        var stamp = timestamp
        while suffixes.contains(where: { fm.fileExists(atPath: url.path + ".corrupt-\(stamp)" + $0) }) {
            stamp = timestamp + "-" + UUID().uuidString
        }
        var copies: [URL] = []
        for (file, suffix) in zip(storeFiles(at: url), suffixes) {
            do {
                _ = try fm.attributesOfItem(atPath: file.path)
            } catch let error as NSError where error.domain == NSCocoaErrorDomain
                && error.code == NSFileReadNoSuchFileError {
                continue
            }
            let copy = URL(fileURLWithPath: url.path + ".corrupt-\(stamp)" + suffix)
            try copyFile(file, copy)
            copies.append(copy)
        }
        return copies
    }

    /// Testability hook — inject a pre-configured container (e.g. in-memory).
    init(container: NSPersistentContainer) {
        self.container = container
        container.viewContext.automaticallyMergesChangesFromParent = true
    }

    // MARK: - Cache Management

    /// Call on app launch to populate the in-memory cache from Core Data.
    func configure() {
        guard loadError == nil, !hasConfigured else { return }
        reloadCache()
    }

    private func reloadCache() {
        let request = NSFetchRequest<VisitedCell>(entityName: "VisitedCell")
        request.predicate = NSPredicate(format: "cellSizeMeters == %f", kCellSizeMeters)
        do {
            let cells = try container.viewContext.fetch(request)
            backfillLastVisited(cells)
            visitedCellsCache = Set(cells.map { CellID(x: $0.cellX, y: $0.cellY) })
            totalVisitedCount = visitedCellsCache.count
            hasConfigured     = true

            let startOfToday = Calendar.current.startOfDay(for: nowProvider())
            todayVisitedCount = fetchTodayCount(since: startOfToday)
            walkedTodayCache  = Set(cells.lazy
                .filter { ($0.lastVisited ?? .distantPast) >= startOfToday }
                .map { CellID(x: $0.cellX, y: $0.cellY) })
            cacheDay          = startOfToday
        } catch {
            print("ExplorationStore: cache reload failed: \(error)")
        }
    }

    /// Cells recorded before model version 4 have no `lastVisited`; their only known
    /// visit is the first. Runs once in practice: later launches find nothing to fill.
    private func backfillLastVisited(_ cells: [VisitedCell]) {
        var changed = false
        for cell in cells where cell.lastVisited == nil && cell.firstVisited != nil {
            cell.lastVisited = cell.firstVisited
            changed = true
        }
        guard changed else { return }
        do {
            try container.viewContext.save()
        } catch {
            // Queries treat the cells as not walked recently; the next launch retries.
            print("ExplorationStore: lastVisited backfill failed: \(error)")
            container.viewContext.rollback()
        }
    }

    private func fetchWalkedCells(since startOfDay: Date) -> Set<CellID> {
        let request = NSFetchRequest<VisitedCell>(entityName: "VisitedCell")
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "cellSizeMeters == %f", kCellSizeMeters),
            NSPredicate(format: "lastVisited >= %@", startOfDay as NSDate)
        ])
        let cells = (try? container.viewContext.fetch(request)) ?? []
        return Set(cells.map { CellID(x: $0.cellX, y: $0.cellY) })
    }

    private func fetchTodayCount(since startOfToday: Date) -> Int {
        let todayRequest = NSFetchRequest<VisitedCell>(entityName: "VisitedCell")
        todayRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "cellSizeMeters == %f", kCellSizeMeters),
            NSPredicate(format: "firstVisited >= %@", startOfToday as NSDate)
        ])
        return (try? container.viewContext.count(for: todayRequest)) ?? 0
    }

    /// Call on every plausible "time may have advanced" trigger (new location, scene
    /// becoming active, calendar day change notification). Cheap no-op within the same
    /// day. Returns whether a rollover actually happened, since backgrounded callers
    /// (no view update in flight) need to know whether to force a fog repaint.
    @discardableResult
    func refreshForDayChangeIfNeeded() -> Bool {
        guard hasConfigured else { return false }
        let today = Calendar.current.startOfDay(for: nowProvider())
        guard today != cacheDay else { return false }

        todayVisitedCount = fetchTodayCount(since: today)
        walkedTodayCache  = fetchWalkedCells(since: today)
        cacheDay          = today
        if isHighlightActive {
            loadRecentCells(since: Self.cutoff(daysEndingToday: highlightDays, today: today),
                            basis: highlightBasis, days: highlightDays)
        }
        return true
    }

    // MARK: - Recent cells

    /// Also invalidates fog snapshots for count-neutral replacements with highlighting off.
    func reloadAfterReplacement() {
        historyGeneration &+= 1
        reloadCache()
        loadRecentCells(since: highlightCutoff, basis: highlightBasis, days: highlightDays)
    }

    /// Loads the highlight the settings describe. Call it right after changing the mode or
    /// range, so the count and the map never show the previous window under the new label.
    func reloadHighlight(using settings: GridSettings) {
        loadRecentCells(since: settings.highlightCutoffDate,
                        basis: settings.todayHighlight.basis,
                        days: settings.highlightRange.days)
    }

    private static func cutoff(daysEndingToday days: Int, today: Date) -> Date {
        Calendar.current.date(byAdding: .day, value: -(days - 1), to: today) ?? today
    }

    /// Populates `recentCellsCache` with cells whose `basis` date is on or after `cutoffDate`.
    /// Pass nil (for `.off`) to clear the cache. `days` is how many days, counting today, the
    /// cutoff reaches back, so the day rollover can keep the window's length. A multi-day
    /// cutoff without `days` shrinks to today at the next rollover; prefer
    /// `reloadHighlight(using:)`.
    func loadRecentCells(since cutoffDate: Date?, basis: HighlightBasis = .firstVisited,
                         days: Int = 1) {
        guard let cutoff = cutoffDate else {
            recentCellsCache = []
            isHighlightActive = false
            highlightCutoff = nil
            recentCellsGeneration &+= 1
            return
        }
        guard hasConfigured else { return }
        let request = NSFetchRequest<VisitedCell>(entityName: "VisitedCell")
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "cellSizeMeters == %f", kCellSizeMeters),
            NSPredicate(format: "%K >= %@",
                        basis == .firstVisited ? "firstVisited" : "lastVisited", cutoff as NSDate)
        ])
        do {
            let cells = try container.viewContext.fetch(request)
            recentCellsCache = Set(cells.map { CellID(x: $0.cellX, y: $0.cellY) })
            isHighlightActive = true
            highlightCutoff = cutoff
            highlightBasis = basis
            highlightDays = days
            recentCellsGeneration &+= 1
        } catch {
            print("ExplorationStore: recent cells load failed: \(error)")
            recentCellsCache = []
            isHighlightActive = false
            highlightCutoff = nil
            recentCellsGeneration &+= 1
        }
    }

    // MARK: - Write

    /// Records a walked sample's cell. Returns true only when the cell is new. The first
    /// sample in a known cell on a new day updates its `lastVisited` and `daysVisited`;
    /// any other repeat sample does no Core Data work. Callers refresh the day first.
    @discardableResult
    func addCell(_ cell: CellID) -> Bool {
        guard loadError == nil, !walkedTodayCache.contains(cell) else { return false }
        guard !visitedCellsCache.contains(cell) else {
            recordRepeatVisit(cell)
            return false
        }

        let ctx    = container.viewContext
        let entity = VisitedCell(context: ctx)
        let now    = nowProvider()
        entity.cellX          = cell.x
        entity.cellY          = cell.y
        entity.cellSizeMeters = kCellSizeMeters
        entity.firstVisited   = now
        entity.lastVisited    = now
        entity.daysVisited    = 1

        do {
            try ctx.save()
            visitedCellsCache.insert(cell)
            walkedTodayCache.insert(cell)
            totalVisitedCount = visitedCellsCache.count
            todayVisitedCount += 1
            // A newly walked cell is always "recent" while the highlight is active.
            // Use the isHighlightActive flag rather than recentCellsCache.isEmpty so that
            // cells are tracked even when the cache is empty (e.g., early in the day).
            if isHighlightActive {
                recentCellsCache.insert(cell)
            }
            onNewCell?(entity)
            return true
        } catch {
            print("ExplorationStore: save failed: \(error)")
            ctx.rollback()
            return false
        }
    }

    /// Marks a known cell as walked today. Returns whether it was saved; a failed save is
    /// retried by the cell's next sample, as for a new cell.
    @discardableResult
    private func recordRepeatVisit(_ cell: CellID) -> Bool {
        let ctx = container.viewContext
        let request = NSFetchRequest<VisitedCell>(entityName: "VisitedCell")
        request.predicate = NSPredicate(format: "cellSizeMeters == %f AND cellX == %d AND cellY == %d",
                                        kCellSizeMeters, cell.x, cell.y)
        request.fetchLimit = 1
        let now = nowProvider()
        do {
            guard let entity = try ctx.fetch(request).first else { return false }
            if let last = entity.lastVisited, last >= Calendar.current.startOfDay(for: now) {
                walkedTodayCache.insert(cell)
                return false
            }
            entity.lastVisited = now
            entity.daysVisited += 1
            try ctx.save()
            walkedTodayCache.insert(cell)
            // Advance the generation: the visited count is unchanged, so it alone tells
            // the map to repaint.
            if isHighlightActive, highlightBasis == .lastVisited,
               recentCellsCache.insert(cell).inserted {
                recentCellsGeneration &+= 1
            }
            return true
        } catch {
            print("ExplorationStore: repeat visit save failed: \(error)")
            ctx.rollback()
            return false
        }
    }

    /// Merge-imports backup cell records. Inserts cells absent locally (matched by grid
    /// coordinate at the current cell size); for cells that already exist, keeps the earlier
    /// of the two `firstVisited` dates, the later `lastVisited` and the larger `daysVisited`
    /// (adding the counts would double-count days both histories share), without touching
    /// `locality` — `state`/`country` are handled the same way, set only when a cell is newly
    /// inserted and never overwritten on merge for existing cells. Returns the number of
    /// newly inserted cells.
    ///
    /// Throws if the Core Data save fails, so a real failure is distinguishable from the
    /// legitimate "nothing new to merge" case (which returns 0). Fetch failures and the
    /// empty-input early return are not treated as failures — they aren't caused by this
    /// merge and there is nothing to roll back.
    @discardableResult
    func addCells(_ records: [BackupVisitedCell]) throws -> Int {
        if let loadError { throw loadError }
        guard !records.isEmpty else { return 0 }

        let ctx = container.viewContext
        let request = NSFetchRequest<VisitedCell>(entityName: "VisitedCell")
        request.predicate = NSPredicate(format: "cellSizeMeters == %f", kCellSizeMeters)
        let existing: [VisitedCell]
        do {
            existing = try ctx.fetch(request)
        } catch {
            print("ExplorationStore: addCells fetch failed: \(error)")
            return 0
        }

        var byID: [CellID: VisitedCell] = [:]
        for cell in existing {
            byID[CellID(x: cell.cellX, y: cell.cellY)] = cell
        }

        var addedCount = 0
        for record in records {
            let id = CellID(x: record.cellX, y: record.cellY)
            if let existingCell = byID[id] {
                if let imported = record.firstVisited,
                   let current = existingCell.firstVisited,
                   imported < current {
                    existingCell.firstVisited = imported
                }
                if let imported = record.lastVisited ?? record.firstVisited,
                   imported > (existingCell.lastVisited ?? .distantPast) {
                    existingCell.lastVisited = imported
                }
                if let days = record.daysVisited, days > existingCell.daysVisited {
                    existingCell.daysVisited = days
                }
                continue
            }

            let entity = VisitedCell(context: ctx)
            entity.cellX          = record.cellX
            entity.cellY          = record.cellY
            entity.cellSizeMeters = kCellSizeMeters
            entity.firstVisited   = record.firstVisited ?? nowProvider()
            entity.lastVisited    = record.lastVisited ?? entity.firstVisited
            entity.daysVisited    = max(record.daysVisited ?? 1, 1)
            entity.locality       = record.locality
            entity.state          = record.state
            entity.country        = record.country
            byID[id] = entity
            addedCount += 1
        }

        guard ctx.hasChanges else { return 0 }

        do {
            try ctx.save()
        } catch {
            print("ExplorationStore: addCells save failed: \(error)")
            ctx.rollback()
            throw error
        }

        historyGeneration &+= 1
        reloadCache()
        if let highlightCutoff {
            loadRecentCells(since: highlightCutoff, basis: highlightBasis, days: highlightDays)
        }
        return addedCount
    }

    func isVisited(_ cell: CellID) -> Bool {
        visitedCellsCache.contains(cell)
    }

    // MARK: - Query

    /// Visited cells inside a circle (city % numerator).
    func visitedCellCount(in circle: CLCircularRegion) -> Int {
        let center = CLLocation(latitude: circle.center.latitude, longitude: circle.center.longitude)
        return visitedCellsCache.lazy.filter { cell in
            let coord = GridMath.center(for: cell)
            return CLLocation(latitude: coord.latitude, longitude: coord.longitude)
                .distance(from: center) <= circle.radius
        }.count
    }

    // MARK: - Delete

    func deleteAllCells() {
        guard loadError == nil else { return }
        let isInMemory = container.persistentStoreCoordinator.persistentStores.contains {
            $0.type == NSInMemoryStoreType
        }

        var deleteSucceeded = false

        if !isInMemory {
            let request     = NSFetchRequest<NSFetchRequestResult>(entityName: "VisitedCell")
            let batchDelete = NSBatchDeleteRequest(fetchRequest: request)
            batchDelete.resultType = .resultTypeObjectIDs
            do {
                let result = try container.viewContext.execute(batchDelete) as? NSBatchDeleteResult
                let ids    = result?.result as? [NSManagedObjectID] ?? []
                NSManagedObjectContext.mergeChanges(
                    fromRemoteContextSave: [NSDeletedObjectsKey: ids],
                    into: [container.viewContext]
                )
                deleteSucceeded = true
            } catch {
                print("ExplorationStore: batch delete failed: \(error)")
            }
        } else {
            let fallback = NSFetchRequest<NSManagedObject>(entityName: "VisitedCell")
            do {
                let objects = try container.viewContext.fetch(fallback)
                objects.forEach { container.viewContext.delete($0) }
                try container.viewContext.save()
                deleteSucceeded = true
            } catch {
                print("ExplorationStore: in-memory delete failed: \(error)")
                container.viewContext.rollback()
            }
        }

        guard deleteSucceeded else { return }
        visitedCellsCache.removeAll()
        recentCellsCache.removeAll()
        walkedTodayCache.removeAll()
        isHighlightActive = false
        highlightCutoff = nil
        recentCellsGeneration &+= 1
        totalVisitedCount = 0
        todayVisitedCount = 0
        hasConfigured     = false
        cacheDay          = .distantPast
    }
}

/// Describes the outcome after a store failed to open.
struct StoreRecoveryNotice: Equatable {
    /// Complete backup copies, when all existing files were successfully copied.
    let backupURLs: [URL]
    /// False when recovery stopped or the fresh store failed to open.
    let storeIsUsable: Bool
}
