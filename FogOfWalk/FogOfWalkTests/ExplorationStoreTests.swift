import XCTest
import CoreData
import MapKit
@testable import FogOfWalk

// NOTE: All test methods are `async` so they run inside a Swift Task. This is
// necessary on the iOS 26 beta simulator to avoid a Swift-runtime crash that
// occurs when a @MainActor @Observable object is deallocated from a non-Task
// XCTest context (swift_task_deinitOnExecutorImpl / TaskLocal heap corruption).

final class ExplorationStoreTests: XCTestCase {

    // MARK: - Helpers

    /// Returns a fresh NSPersistentContainer backed by an in-memory store.
    /// NSPersistentContainer(name:) finds the compiled model in the host-app
    /// bundle automatically when tests run inside the FogOfWalk host application.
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

    // MARK: - Tests

    // MARK: - On-disk load failure and recovery

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fog-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testHealthyOnDiskStoreHasNoRecoveryNotice() async throws {
        let url = try makeTempDirectory().appendingPathComponent("Fog.sqlite")
        await MainActor.run {
            let store = ExplorationStore(storeURL: url)
            XCTAssertNil(store.recoveryNotice)
            XCTAssertNil(store.loadError)
        }
    }

    /// Regression: recovery copied only the main `.sqlite` (losing WAL-resident writes),
    /// overwrote any earlier `.bak`, and never told the user their history was reset.
    func testUnreadableStoreIsBackedUpWithSidecarsReplacedAndReported() async throws {
        let dir = try makeTempDirectory()
        let url = dir.appendingPathComponent("Fog.sqlite")
        let mainBytes = Data("not a sqlite database".utf8)
        let walBytes = Data("recent writes".utf8)
        try mainBytes.write(to: url)
        try walBytes.write(to: URL(fileURLWithPath: url.path + "-wal"))

        await MainActor.run {
            let store = ExplorationStore(storeURL: url)
            guard let notice = store.recoveryNotice else {
                return XCTFail("An unreadable store must produce a recovery notice")
            }
            XCTAssertTrue(notice.storeIsUsable)
            XCTAssertNil(store.loadError)

            let names = notice.backupURLs.map(\.lastPathComponent)
            XCTAssertEqual(names.count, 2, "Main file and WAL must both be copied: \(names)")
            XCTAssertTrue(names.allSatisfy { $0.hasPrefix("Fog.sqlite.corrupt-") })
            let mainCopy = notice.backupURLs.first { !$0.lastPathComponent.hasSuffix("-wal") }!
            let walCopy  = notice.backupURLs.first { $0.lastPathComponent.hasSuffix("-wal") }!
            XCTAssertEqual(try? Data(contentsOf: mainCopy), mainBytes)
            XCTAssertEqual(try? Data(contentsOf: walCopy), walBytes)

            // The replacement store works.
            store.configure()
            XCTAssertTrue(store.addCell(CellID(x: 1, y: 1)))

            store.acknowledgeRecoveryNotice()
            XCTAssertNil(store.recoveryNotice)
        }
    }

    /// Exercise both total and partial copy failures through the actual recovery path.
    func testBackupFailurePreservesEveryOriginalAndDisablesWrites() async throws {
        for failingSuffix in ["", "-wal", "-shm"] {
            let url = try makeTempDirectory().appendingPathComponent("Fog.sqlite")
            let originals = ["": Data("not a sqlite database".utf8),
                             "-wal": Data("only copy of recent visits".utf8),
                             "-shm": Data("shared memory".utf8)]
            for (suffix, bytes) in originals {
                try bytes.write(to: URL(fileURLWithPath: url.path + suffix))
            }
            try await MainActor.run {
                var copied: [URL] = []
                let failure = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
                let store = ExplorationStore(storeURL: url) { source, destination in
                    if source.path == url.path + failingSuffix { throw failure }
                    try FileManager.default.copyItem(at: source, to: destination)
                    copied.append(destination)
                }
                XCTAssertEqual((store.loadError as NSError?)?.code, failure.code)
                XCTAssertEqual(store.recoveryNotice?.storeIsUsable, false)
                XCTAssertEqual(copied.count, ["", "-wal", "-shm"].firstIndex(of: failingSuffix))
                for (suffix, bytes) in originals {
                    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: url.path + suffix)), bytes)
                }
                XCTAssertTrue(store.container.persistentStoreCoordinator.persistentStores.isEmpty)
                store.configure()
                XCTAssertFalse(store.addCell(CellID(x: 1, y: 1)))
                XCTAssertTrue(store.visitedCellsCache.isEmpty)
                XCTAssertThrowsError(try store.addCells([
                    BackupVisitedCell(cellX: 1, cellY: 1, cellSizeMeters: kCellSizeMeters,
                                      firstVisited: nil, locality: nil, state: nil, country: nil)
                ]))
                store.acknowledgeRecoveryNotice()
                XCTAssertNil(store.recoveryNotice)
                XCTAssertNotNil(store.loadError, "Acknowledging the alert must not re-enable writes")
            }
        }
    }

    /// Regression: recovery destroyed the store after any load error once the copies
    /// succeeded, so a transient failure on a healthy file wiped the user's history.
    func testOnlyUnreadableStoreErrorsPermitReset() async {
        await MainActor.run {
            func wrapped(_ underlying: NSError) -> NSError {
                NSError(domain: NSCocoaErrorDomain, code: NSPersistentStoreOpenError,
                        userInfo: [NSUnderlyingErrorKey: underlying])
            }
            let resettable: [NSError] = [
                NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError),
                NSError(domain: NSCocoaErrorDomain, code: NSPersistentStoreIncompatibleVersionHashError),
                NSError(domain: NSCocoaErrorDomain, code: NSMigrationMissingSourceModelError),
                NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                        userInfo: [NSSQLiteErrorDomain: 26]),
                wrapped(NSError(domain: NSSQLiteErrorDomain, code: 11)),
            ]
            let transient: [NSError] = [
                NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError),
                NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError),
                NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                        userInfo: [NSSQLiteErrorDomain: 14]), // SQLITE_CANTOPEN
                wrapped(NSError(domain: NSSQLiteErrorDomain, code: 10)), // SQLITE_IOERR
                NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)),
            ]
            for error in resettable {
                XCTAssertTrue(ExplorationStore.isUnreadableStoreError(error), "\(error)")
            }
            for error in transient {
                XCTAssertFalse(ExplorationStore.isUnreadableStoreError(error), "\(error)")
            }
        }
    }

    /// Generic migration failures do not establish corruption. Their underlying cause must
    /// permit reset, including when Core Data wraps it in another store or migration error.
    func testMigrationErrorsRequireDefinitiveUnreadableCause() async {
        await MainActor.run {
            func migration(_ underlying: NSError) -> NSError {
                NSError(domain: NSCocoaErrorDomain, code: NSMigrationError,
                        userInfo: [NSUnderlyingErrorKey: underlying])
            }
            let preserved = [
                NSError(domain: NSSQLiteErrorDomain, code: 10), // SQLITE_IOERR
                NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError),
                NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError),
                NSError(domain: "UnknownStorageError", code: 1),
            ]
            for cause in preserved {
                XCTAssertFalse(ExplorationStore.isUnreadableStoreError(migration(cause)))
                XCTAssertFalse(ExplorationStore.isUnreadableStoreError(migration(migration(cause))))
                let incompatible = NSError(domain: NSCocoaErrorDomain,
                                           code: NSPersistentStoreIncompatibleVersionHashError,
                                           userInfo: [NSUnderlyingErrorKey: cause])
                XCTAssertFalse(ExplorationStore.isUnreadableStoreError(incompatible),
                               "A wrapper must not override an environmental or unknown cause")
            }
            XCTAssertFalse(ExplorationStore.isUnreadableStoreError(
                NSError(domain: NSCocoaErrorDomain, code: NSMigrationError)))
            for cause in [NSError(domain: NSSQLiteErrorDomain, code: 11),
                          NSError(domain: NSSQLiteErrorDomain, code: 26),
                          NSError(domain: NSCocoaErrorDomain, code: NSMigrationMissingMappingModelError)] {
                XCTAssertTrue(ExplorationStore.isUnreadableStoreError(migration(migration(cause))))
            }
            let corrupt = NSError(domain: NSSQLiteErrorDomain, code: 11)
            let mixed = NSError(domain: NSCocoaErrorDomain, code: NSMigrationError,
                                userInfo: [NSDetailedErrorsKey: [corrupt, preserved[0]]])
            XCTAssertFalse(ExplorationStore.isUnreadableStoreError(mixed))
            let both = NSError(domain: NSCocoaErrorDomain, code: NSMigrationError,
                               userInfo: [NSUnderlyingErrorKey: corrupt,
                                          NSDetailedErrorsKey: [preserved[0]]])
            XCTAssertFalse(ExplorationStore.isUnreadableStoreError(both))
            let sqliteIO = NSError(domain: NSCocoaErrorDomain,
                                   code: NSPersistentStoreIncompatibleVersionHashError,
                                   userInfo: [NSSQLiteErrorDomain: 10])
            XCTAssertFalse(ExplorationStore.isUnreadableStoreError(sqliteIO))
            let unreadable = NSError(domain: NSCocoaErrorDomain, code: NSMigrationError,
                                     userInfo: [NSDetailedErrorsKey: [corrupt]])
            XCTAssertTrue(ExplorationStore.isUnreadableStoreError(unreadable))
        }
    }

    /// A healthy store that cannot be opened right now must be left exactly as it was.
    func testUnopenableHealthyStoreIsLeftUntouchedAndDisablesWrites() async throws {
        let dir = try makeTempDirectory()
        let url = dir.appendingPathComponent("Fog.sqlite")
        try await MainActor.run {
            let store = ExplorationStore(storeURL: url)
            store.configure()
            XCTAssertTrue(store.addCell(CellID(x: 7, y: 7)))
            for persistent in store.container.persistentStoreCoordinator.persistentStores {
                try store.container.persistentStoreCoordinator.remove(persistent)
            }
        }
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        let mainBytes = try Data(contentsOf: url)
        // No read permission on the directory or files: an environmental failure, not corruption.
        for name in before {
            try FileManager.default.setAttributes([.posixPermissions: 0o000],
                                                  ofItemAtPath: dir.appendingPathComponent(name).path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            for name in before {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                       ofItemAtPath: dir.appendingPathComponent(name).path)
            }
        }

        await MainActor.run {
            let store = ExplorationStore(storeURL: url) { _, _ in
                XCTFail("A store that is not unreadable must not be copied or reset")
            }
            XCTAssertNotNil(store.loadError)
            XCTAssertEqual(store.recoveryNotice?.storeIsUsable, false)
            XCTAssertEqual(store.recoveryNotice?.backupURLs, [])
            store.configure()
            XCTAssertFalse(store.addCell(CellID(x: 1, y: 1)))
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        for name in before {
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: dir.appendingPathComponent(name).path)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), before)
        XCTAssertEqual(try Data(contentsOf: url), mainBytes)
        await MainActor.run {
            let reopened = ExplorationStore(storeURL: url)
            XCTAssertNil(reopened.loadError)
            reopened.configure()
            XCTAssertEqual(reopened.visitedCellsCache, [CellID(x: 7, y: 7)],
                           "History must survive once the store can be opened again")
        }
    }

    func testStoreBackupNeverOverwritesAnEarlierBackup() async throws {
        let url = try makeTempDirectory().appendingPathComponent("Fog.sqlite")
        try Data("first".utf8).write(to: url)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        try await MainActor.run {
            let first = try ExplorationStore.backUpStoreFiles(at: url, now: now)
            try? Data("second".utf8).write(to: url)
            let second = try ExplorationStore.backUpStoreFiles(at: url, now: now)
            XCTAssertEqual(first.count, 1)
            XCTAssertEqual(second.count, 1)
            XCTAssertNotEqual(first, second)
            XCTAssertEqual(try? Data(contentsOf: first[0]), Data("first".utf8))
            XCTAssertEqual(try? Data(contentsOf: second[0]), Data("second".utf8))
        }
    }

    func testLoadErrorIsNilOnSuccess() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            XCTAssertNil(store.loadError, "loadError should be nil when Core Data loads successfully")
        }
    }

    func testAddCellReturnsTrueForNewCell() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            let result = store.addCell(CellID(x: 0, y: 0))
            XCTAssertTrue(result, "addCell should return true for a new cell")
        }
    }

    func testAddCellReturnsFalseForDuplicate() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            let cell = CellID(x: 1, y: 2)
            store.addCell(cell)
            let second = store.addCell(cell)
            XCTAssertFalse(second, "addCell should return false for a duplicate")
        }
    }

    func testAddCellUpdatesCacheAndCount() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            let cell = CellID(x: 5, y: 7)
            store.addCell(cell)
            XCTAssertTrue(store.visitedCellsCache.contains(cell))
            XCTAssertEqual(store.totalVisitedCount, 1)
        }
    }

    func testDeleteAllCellsClearsEverything() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            store.addCell(CellID(x: 0, y: 0))
            store.addCell(CellID(x: 1, y: 1))
            XCTAssertEqual(store.totalVisitedCount, 2)

            store.deleteAllCells()

            XCTAssertEqual(store.totalVisitedCount, 0)
            XCTAssertTrue(store.visitedCellsCache.isEmpty)
        }
    }

    func testIsVisitedReflectsCache() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            let cell  = CellID(x: 3, y: 4)
            XCTAssertFalse(store.isVisited(cell))
            store.addCell(cell)
            XCTAssertTrue(store.isVisited(cell))
        }
    }

    func testVisitedCellCountUsesGeodesicDistance() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()

            let cupertino = CLLocationCoordinate2D(latitude: 37.3230, longitude: -122.0322)
            let circle = CLCircularRegion(center: cupertino, radius: 500, identifier: "test")

            // Add a cell at the center — should be counted.
            let centerCell = GridMath.cellID(for: cupertino)
            store.addCell(centerCell)

            // Add a cell far away — should NOT be counted.
            let farCell = CellID(x: centerCell.x + 1000, y: centerCell.y + 1000)
            store.addCell(farCell)

            let visited = store.visitedCellCount(in: circle)
            XCTAssertEqual(visited, 1, "Only the nearby cell should be inside the circle")
        }
    }

    func testVisitedCellPersistsStateAndCountry() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            let ctx = store.viewContext

            let cell = VisitedCell(context: ctx)
            cell.cellX          = 5
            cell.cellY          = 5
            cell.cellSizeMeters = kCellSizeMeters
            cell.firstVisited   = Date()
            cell.state          = "California"
            cell.country        = "United States"
            try? ctx.save()

            let request = NSFetchRequest<VisitedCell>(entityName: "VisitedCell")
            let fetched = try? ctx.fetch(request)
            XCTAssertEqual(fetched?.first?.state, "California")
            XCTAssertEqual(fetched?.first?.country, "United States")
        }
    }

    // MARK: - onNewCell callback

    func testOnNewCellCallbackFiresForNewCell() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()

            var received: VisitedCell?
            store.onNewCell = { received = $0 }

            let cell = CellID(x: 10, y: 20)
            store.addCell(cell)

            XCTAssertNotNil(received, "onNewCell should fire for a new cell")
            XCTAssertEqual(received?.cellX, 10)
            XCTAssertEqual(received?.cellY, 20)
        }
    }

    func testOnNewCellCallbackNotFiredForDuplicate() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()

            var callCount = 0
            store.onNewCell = { _ in callCount += 1 }

            let cell = CellID(x: 1, y: 2)
            store.addCell(cell)
            store.addCell(cell)

            XCTAssertEqual(callCount, 1, "onNewCell should not fire for a duplicate")
        }
    }

    // MARK: - Issue #4: delete/cache mismatch

    func testDeleteAllCellsPersistsDeletionToStore() async {
        let container = makeInMemoryContainer()

        await MainActor.run {
            let store1 = ExplorationStore(container: container)
            store1.configure()
            store1.addCell(CellID(x: 0, y: 0))
            store1.addCell(CellID(x: 1, y: 1))
            XCTAssertEqual(store1.totalVisitedCount, 2)
            store1.deleteAllCells()
            XCTAssertEqual(store1.totalVisitedCount, 0)
        }

        // A new instance on the same container must also see zero cells.
        await MainActor.run {
            let store2 = ExplorationStore(container: container)
            store2.configure()
            XCTAssertEqual(store2.totalVisitedCount, 0,
                "Deleted cells must not reappear in a new store instance")
            XCTAssertTrue(store2.visitedCellsCache.isEmpty)
        }
    }

    func testConfigureLoadsCacheFromCoreData() async {
        let container = makeInMemoryContainer()

        await MainActor.run {
            // Populate via one store instance.
            let store1 = ExplorationStore(container: container)
            store1.configure()
            store1.addCell(CellID(x: 0, y: 0))
            store1.addCell(CellID(x: 1, y: 0))
        }

        // New instance on the same container should load from Core Data.
        await MainActor.run {
            let store2 = ExplorationStore(container: container)
            XCTAssertEqual(store2.totalVisitedCount, 0, "Cache should be empty before configure()")
            store2.configure()
            XCTAssertEqual(store2.totalVisitedCount, 2, "Cache should be restored from Core Data")
        }
    }

    // MARK: - Recent cells

    func testLoadRecentCellsWithNilCutoffClearsCache() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            store.addCell(CellID(x: 0, y: 0))
            // Prime the cache with a non-nil cutoff first.
            store.loadRecentCells(since: Date.distantPast)
            XCTAssertFalse(store.recentCellsCache.isEmpty, "Should have recent cells")
            // Now clear with nil.
            store.loadRecentCells(since: nil)
            XCTAssertTrue(store.recentCellsCache.isEmpty,
                          "nil cutoff should clear recentCellsCache")
        }
    }

    func testLoadRecentCellsPopulatesFromCoreData() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            let cell = CellID(x: 3, y: 7)
            store.addCell(cell)
            // Load with a past cutoff that includes the just-added cell.
            store.loadRecentCells(since: Date.distantPast)
            XCTAssertTrue(store.recentCellsCache.contains(cell),
                          "Recently added cell should appear in recentCellsCache")
        }
    }

    func testLoadRecentCellsExcludesOldCells() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            store.addCell(CellID(x: 1, y: 1))
            // Use a cutoff in the far future — nothing should qualify.
            store.loadRecentCells(since: Date.distantFuture)
            XCTAssertTrue(store.recentCellsCache.isEmpty,
                          "Future cutoff should exclude all existing cells")
        }
    }

    func testAddCellUpdatesRecentCacheWhenActive() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            // Add a seed cell so loadRecentCells returns a non-empty set.
            store.addCell(CellID(x: 0, y: 0))
            store.loadRecentCells(since: Date.distantPast)
            XCTAssertFalse(store.recentCellsCache.isEmpty, "Seed cell should populate recent cache")
            // Now adding a new cell should also update the recent cache.
            let cell = CellID(x: 9, y: 9)
            store.addCell(cell)
            XCTAssertTrue(store.recentCellsCache.contains(cell),
                          "addCell should insert into recentCellsCache when it is non-empty")
        }
    }

    func testAddCellDoesNotPopulateRecentCacheWhenEmpty() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            // Do not call loadRecentCells — cache remains empty.
            let cell = CellID(x: 2, y: 2)
            store.addCell(cell)
            XCTAssertTrue(store.recentCellsCache.isEmpty,
                          "addCell should not populate recentCellsCache when highlight is off")
        }
    }

    /// Regression test for the isHighlightActive bug: before the fix, addCell checked
    /// `recentCellsCache.isEmpty` instead of `isHighlightActive`, so cells walked early
    /// in the day (before any cells matched the cutoff) were never added to recentCellsCache.
    func testAddCellUpdatesRecentCacheWhenActiveButInitiallyEmpty() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            // Enable highlight for today — cache starts empty (no cells walked yet today).
            store.loadRecentCells(since: Calendar.current.startOfDay(for: Date()))
            XCTAssertTrue(store.recentCellsCache.isEmpty,
                          "Cache starts empty with no cells walked today")
            // Walk a new cell — it should be added to recentCellsCache because isHighlightActive is true.
            let cell = CellID(x: 9, y: 9)
            store.addCell(cell)
            XCTAssertTrue(store.recentCellsCache.contains(cell),
                          "addCell should insert into recentCellsCache when highlight is active, even if cache was initially empty")
        }
    }

    func testRecentCellsGenerationIncrementsOnLoadRecentCells() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            let gen0 = store.recentCellsGeneration
            store.loadRecentCells(since: Date.distantPast)
            XCTAssertGreaterThan(store.recentCellsGeneration, gen0,
                                 "recentCellsGeneration should increment after loadRecentCells with a date")
            let gen1 = store.recentCellsGeneration
            store.loadRecentCells(since: nil)
            XCTAssertGreaterThan(store.recentCellsGeneration, gen1,
                                 "recentCellsGeneration should increment even when clearing via nil cutoff")
        }
    }

    func testRecentCellsGenerationIncrementsOnDeleteAll() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            store.addCell(CellID(x: 0, y: 0))
            store.loadRecentCells(since: Date.distantPast)
            let gen = store.recentCellsGeneration
            store.deleteAllCells()
            XCTAssertGreaterThan(store.recentCellsGeneration, gen,
                                 "recentCellsGeneration should increment on deleteAllCells")
        }
    }

    // MARK: - Today count

    func testTodayVisitedCountStartsAtZero() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            XCTAssertEqual(store.todayVisitedCount, 0)
        }
    }

    func testAddCellIncrementsTodayCount() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            store.addCell(CellID(x: 0, y: 0))
            store.addCell(CellID(x: 1, y: 0))
            XCTAssertEqual(store.todayVisitedCount, 2)
        }
    }

    func testAddCellDoesNotIncrementTodayCountForDuplicate() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            let cell = CellID(x: 0, y: 0)
            store.addCell(cell)
            store.addCell(cell)
            XCTAssertEqual(store.todayVisitedCount, 1)
        }
    }

    func testDeleteAllCellsResetsTodayCount() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            store.addCell(CellID(x: 0, y: 0))
            XCTAssertEqual(store.todayVisitedCount, 1)
            store.deleteAllCells()
            XCTAssertEqual(store.todayVisitedCount, 0)
        }
    }

    func testConfigureLoadsTodayCountFromCoreData() async {
        let container = makeInMemoryContainer()

        await MainActor.run {
            let store1 = ExplorationStore(container: container)
            store1.configure()
            store1.addCell(CellID(x: 0, y: 0))
            store1.addCell(CellID(x: 1, y: 0))
        }

        await MainActor.run {
            let store2 = ExplorationStore(container: container)
            store2.configure()
            XCTAssertEqual(store2.todayVisitedCount, 2,
                "todayVisitedCount should be restored from Core Data on configure()")
        }
    }

    // MARK: - Day rollover

    func testTodayCountResetsAfterDayChange() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let day1 = Calendar.current.startOfDay(for: Date())
            store.nowProvider = { day1 }
            store.configure()
            store.addCell(CellID(x: 0, y: 0))
            store.addCell(CellID(x: 1, y: 0))
            XCTAssertEqual(store.todayVisitedCount, 2)

            let day2 = Calendar.current.date(byAdding: .day, value: 1, to: day1)!
            store.nowProvider = { day2 }
            let rolled = store.refreshForDayChangeIfNeeded()

            XCTAssertTrue(rolled, "refreshForDayChangeIfNeeded should report a rollover")
            XCTAssertEqual(store.todayVisitedCount, 0, "today count should reset on day change")
            XCTAssertEqual(store.totalVisitedCount, 2, "total count must be unaffected by rollover")
        }
    }

    func testAddCellAfterDayChangeCountsOnlyNewDay() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let day1 = Calendar.current.startOfDay(for: Date())
            store.nowProvider = { day1 }
            store.configure()
            store.addCell(CellID(x: 0, y: 0))

            let day2 = Calendar.current.date(byAdding: .day, value: 1, to: day1)!
            store.nowProvider = { day2 }
            store.refreshForDayChangeIfNeeded()

            store.addCell(CellID(x: 5, y: 5))
            XCTAssertEqual(store.todayVisitedCount, 1,
                "only the cell added after rollover should count toward the new day")
        }
    }

    func testHighlightCacheRebuiltAfterDayChange() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let day1 = Calendar.current.startOfDay(for: Date())
            store.nowProvider = { day1 }
            store.configure()
            store.loadRecentCells(since: day1)
            store.addCell(CellID(x: 0, y: 0))
            XCTAssertFalse(store.recentCellsCache.isEmpty)

            let priorGeneration = store.recentCellsGeneration
            let day2 = Calendar.current.date(byAdding: .day, value: 1, to: day1)!
            store.nowProvider = { day2 }
            store.refreshForDayChangeIfNeeded()

            XCTAssertTrue(store.recentCellsCache.isEmpty,
                "yesterday's cells must not remain in the highlight cache")
            XCTAssertEqual(store.recentCellsGeneration, priorGeneration &+ 1,
                "highlight rebuild should advance the generation exactly once")
        }
    }

    func testRefreshForDayChangeIsNoOpWithinSameDay() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let day1 = Calendar.current.startOfDay(for: Date())
            store.nowProvider = { day1 }
            store.configure()
            store.addCell(CellID(x: 0, y: 0))

            let countBefore = store.todayVisitedCount
            let generationBefore = store.recentCellsGeneration
            let rolled = store.refreshForDayChangeIfNeeded()

            XCTAssertFalse(rolled, "no rollover should be reported within the same day")
            XCTAssertEqual(store.todayVisitedCount, countBefore)
            XCTAssertEqual(store.recentCellsGeneration, generationBefore)
        }
    }

    func testHighlightNotArmedIsNotRebuiltOnDayChange() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let day1 = Calendar.current.startOfDay(for: Date())
            store.nowProvider = { day1 }
            store.configure()
            store.addCell(CellID(x: 0, y: 0))
            // Never arm the highlight — recentCellsCache stays empty and inactive.

            let day2 = Calendar.current.date(byAdding: .day, value: 1, to: day1)!
            store.nowProvider = { day2 }
            store.refreshForDayChangeIfNeeded()

            XCTAssertTrue(store.recentCellsCache.isEmpty,
                "a disarmed highlight must not be armed by a day change")
        }
    }

    func testDeleteAllCellsClearsRecentCache() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            store.addCell(CellID(x: 0, y: 0))
            store.loadRecentCells(since: Date.distantPast)
            XCTAssertFalse(store.recentCellsCache.isEmpty)
            store.deleteAllCells()
            XCTAssertTrue(store.recentCellsCache.isEmpty,
                          "deleteAllCells should also clear recentCellsCache")
        }
    }

    func testImportRebuildsActiveHighlightUsingItsOriginalCutoff() async throws {
        try await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let cutoff = Date(timeIntervalSince1970: 5_000)
            store.nowProvider = { cutoff.addingTimeInterval(500) }
            store.configure()
            store.loadRecentCells(since: cutoff)
            let generation = store.recentCellsGeneration
            let added = try store.addCells([
                BackupVisitedCell(cellX: 1, cellY: 1, cellSizeMeters: kCellSizeMeters,
                                  firstVisited: cutoff, locality: nil),
                BackupVisitedCell(cellX: 2, cellY: 2, cellSizeMeters: kCellSizeMeters,
                                  firstVisited: cutoff.addingTimeInterval(-1), locality: nil)
            ])
            XCTAssertEqual(added, 2)
            XCTAssertEqual(store.recentCellsCache, [CellID(x: 1, y: 1)])
            XCTAssertGreaterThan(store.recentCellsGeneration, generation)
            let beforeMerge = store.recentCellsGeneration
            let merged = try store.addCells([
                BackupVisitedCell(cellX: 1, cellY: 1, cellSizeMeters: kCellSizeMeters,
                                  firstVisited: cutoff.addingTimeInterval(-100), locality: nil)
            ])
            XCTAssertEqual(merged, 0)
            XCTAssertEqual(store.totalVisitedCount, 2)
            XCTAssertTrue(store.recentCellsCache.isEmpty)
            XCTAssertGreaterThan(store.recentCellsGeneration, beforeMerge)
        }
    }

    func testImportDoesNotRearmDisabledHighlight() async throws {
        try await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            store.loadRecentCells(since: .distantPast)
            store.loadRecentCells(since: nil)
            let generation = store.recentCellsGeneration
            _ = try store.addCells([
                BackupVisitedCell(cellX: 1, cellY: 1, cellSizeMeters: kCellSizeMeters,
                                  firstVisited: Date(), locality: nil)
            ])
            XCTAssertTrue(store.recentCellsCache.isEmpty)
            XCTAssertEqual(store.recentCellsGeneration, generation)
        }
    }

    func testAddCellsInsertsNewCellsAndReturnsCount() async throws {
        try await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()

            let records = [
                BackupVisitedCell(cellX: 1, cellY: 1, cellSizeMeters: kCellSizeMeters,
                                   firstVisited: Date(timeIntervalSince1970: 1_000), locality: "Town A"),
                BackupVisitedCell(cellX: 2, cellY: 2, cellSizeMeters: kCellSizeMeters,
                                   firstVisited: Date(timeIntervalSince1970: 2_000), locality: nil)
            ]

            let added = try store.addCells(records)

            XCTAssertEqual(added, 2)
            XCTAssertEqual(store.totalVisitedCount, 2)
            XCTAssertTrue(store.visitedCellsCache.contains(CellID(x: 1, y: 1)))
            XCTAssertTrue(store.visitedCellsCache.contains(CellID(x: 2, y: 2)))
        }
    }

    func testAddCellsSkipsExistingCellButKeepsEarlierDate() async throws {
        try await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            store.nowProvider = { Date(timeIntervalSince1970: 5_000) }
            store.addCell(CellID(x: 3, y: 3))

            let request = NSFetchRequest<VisitedCell>(entityName: "VisitedCell")
            let before = try? store.viewContext.fetch(request)
            XCTAssertEqual(before?.first?.firstVisited, Date(timeIntervalSince1970: 5_000))

            let earlierRecord = BackupVisitedCell(cellX: 3, cellY: 3, cellSizeMeters: kCellSizeMeters,
                                                   firstVisited: Date(timeIntervalSince1970: 1_000),
                                                   locality: nil)
            let added = try store.addCells([earlierRecord])

            XCTAssertEqual(added, 0, "Existing cell should not count as newly added")
            XCTAssertEqual(store.totalVisitedCount, 1, "No duplicate row should be created")

            let after = try? store.viewContext.fetch(request)
            XCTAssertEqual(after?.first?.firstVisited, Date(timeIntervalSince1970: 1_000),
                            "Merge should keep the earlier firstVisited date")
        }
    }

    func testAddCellsCarriesStateAndCountryThrough() async throws {
        try await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()

            let record = BackupVisitedCell(cellX: 8, cellY: 8, cellSizeMeters: kCellSizeMeters,
                                            firstVisited: Date(timeIntervalSince1970: 1_000),
                                            locality: "Metropolis", state: "New York", country: "United States")

            _ = try store.addCells([record])

            let request = NSFetchRequest<VisitedCell>(entityName: "VisitedCell")
            request.predicate = NSPredicate(format: "cellX == 8 AND cellY == 8")
            let fetched = try? store.viewContext.fetch(request)
            XCTAssertEqual(fetched?.first?.state, "New York")
            XCTAssertEqual(fetched?.first?.country, "United States")
        }
    }

    /// Returns an in-memory container whose store is read-only, so fetches succeed but any
    /// `save()` deterministically fails — the cleanest way to exercise the save-failure path
    /// without depending on Core Data's internal error timing.
    func makeReadOnlyInMemoryContainer() -> NSPersistentContainer {
        let container   = NSPersistentContainer(name: "FogOfWalk")
        let description = NSPersistentStoreDescription()
        description.type = NSInMemoryStoreType
        description.isReadOnly = true
        container.persistentStoreDescriptions = [description]
        container.loadPersistentStores { _, error in
            if let error { XCTFail("Read-only in-memory store failed to load: \(error)") }
        }
        return container
    }

    // MARK: - Repeat visits

    @MainActor
    private func storedCell(_ cell: CellID, in store: ExplorationStore) -> VisitedCell? {
        let request = NSFetchRequest<VisitedCell>(entityName: "VisitedCell")
        request.predicate = NSPredicate(format: "cellX == %d AND cellY == %d", cell.x, cell.y)
        return try? store.viewContext.fetch(request).first
    }

    /// Counts Core Data saves on `context` while `body` runs.
    private func saveCount(in context: NSManagedObjectContext, during body: () -> Void) -> Int {
        var saves = 0
        let token = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextDidSave, object: context, queue: nil) { _ in saves += 1 }
        body()
        NotificationCenter.default.removeObserver(token)
        return saves
    }

    func testNewCellStartsWithOneDayAndLastVisitedNow() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let now = Date(timeIntervalSince1970: 1_000_000)
            store.nowProvider = { now }
            store.configure()
            let cell = CellID(x: 4, y: 4)
            XCTAssertTrue(store.addCell(cell))
            let stored = storedCell(cell, in: store)
            XCTAssertEqual(stored?.firstVisited, now)
            XCTAssertEqual(stored?.lastVisited, now)
            XCTAssertEqual(stored?.daysVisited, 1)
            XCTAssertTrue(store.walkedTodayCache.contains(cell))
        }
    }

    func testRepeatSamplesOnTheSameDayDoNotWrite() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            let cell = CellID(x: 1, y: 1)
            store.addCell(cell)
            let saves = saveCount(in: store.viewContext) {
                for _ in 0..<5 { XCTAssertFalse(store.addCell(cell)) }
            }
            XCTAssertEqual(saves, 0)
            XCTAssertEqual(storedCell(cell, in: store)?.daysVisited, 1)
        }
    }

    func testFirstSampleOnANewDayUpdatesLastVisitedOnce() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let day1 = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_000_000))
            let day2 = Calendar.current.date(byAdding: .day, value: 1, to: day1)!
                .addingTimeInterval(3_600)
            store.nowProvider = { day1 }
            store.configure()
            let cell = CellID(x: 2, y: 3)
            store.addCell(cell)

            store.nowProvider = { day2 }
            store.refreshForDayChangeIfNeeded()
            XCTAssertFalse(store.walkedTodayCache.contains(cell))
            var saves = saveCount(in: store.viewContext) {
                XCTAssertFalse(store.addCell(cell), "a repeat visit is not a new cell")
            }
            XCTAssertEqual(saves, 1)
            let stored = storedCell(cell, in: store)
            XCTAssertEqual(stored?.firstVisited, day1)
            XCTAssertEqual(stored?.lastVisited, day2)
            XCTAssertEqual(stored?.daysVisited, 2)
            XCTAssertEqual(store.todayVisitedCount, 0, "a repeat visit is not new today")
            XCTAssertEqual(store.totalVisitedCount, 1)

            store.nowProvider = { day2.addingTimeInterval(600) }
            saves = saveCount(in: store.viewContext) { store.addCell(cell) }
            XCTAssertEqual(saves, 0)
            XCTAssertEqual(storedCell(cell, in: store)?.daysVisited, 2)
        }
    }

    func testRelaunchOnTheSameDayDoesNotCountTheDayAgain() async {
        let container = makeInMemoryContainer()
        let day1 = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_000_000))
        let day2 = Calendar.current.date(byAdding: .day, value: 1, to: day1)!
        let cell = CellID(x: 6, y: 6)
        await MainActor.run {
            let store = ExplorationStore(container: container)
            store.nowProvider = { day1 }
            store.configure()
            store.addCell(cell)
            store.nowProvider = { day2 }
            store.refreshForDayChangeIfNeeded()
            store.addCell(cell)
        }
        await MainActor.run {
            let relaunched = ExplorationStore(container: container)
            relaunched.nowProvider = { day2.addingTimeInterval(60) }
            relaunched.configure()
            XCTAssertTrue(relaunched.walkedTodayCache.contains(cell))
            let saves = saveCount(in: relaunched.viewContext) { relaunched.addCell(cell) }
            XCTAssertEqual(saves, 0)
            XCTAssertEqual(storedCell(cell, in: relaunched)?.daysVisited, 2)
        }
    }

    func testConfigureFillsMissingLastVisitedFromFirstVisited() async {
        await MainActor.run {
            let container = makeInMemoryContainer()
            let first = Date(timeIntervalSince1970: 1_000)
            let legacy = VisitedCell(context: container.viewContext)
            legacy.cellX = 1; legacy.cellY = 2
            legacy.cellSizeMeters = kCellSizeMeters
            legacy.firstVisited = first
            legacy.locality = "Somewhere"
            try? container.viewContext.save()

            let store = ExplorationStore(container: container)
            store.configure()
            XCTAssertEqual(legacy.lastVisited, first)
            XCTAssertEqual(legacy.daysVisited, 1)
            XCTAssertEqual(legacy.locality, "Somewhere")
            XCTAssertFalse(legacy.hasChanges, "the backfill must be saved")
        }
    }

    /// An on-disk store written with model version 3 opens under the current model with its
    /// cells intact and the upgrade defaults applied.
    func testVersion3StoreMigratesWithHistoryIntact() async throws {
        let url = try makeTempDirectory().appendingPathComponent("Fog.sqlite")
        let first = Date(timeIntervalSince1970: 2_000)
        let bundle = Bundle(for: ExplorationStore.self)
        let v3URL = try XCTUnwrap(bundle.url(forResource: "FogOfWalk 3", withExtension: "mom",
                                             subdirectory: "FogOfWalk.momd"))
        let v3Model = try XCTUnwrap(NSManagedObjectModel(contentsOf: v3URL))
        let old = NSPersistentContainer(name: "FogOfWalk", managedObjectModel: v3Model)
        let description = NSPersistentStoreDescription(url: url)
        old.persistentStoreDescriptions = [description]
        old.loadPersistentStores { _, error in XCTAssertNil(error) }
        let row = NSEntityDescription.insertNewObject(forEntityName: "VisitedCell",
                                                      into: old.viewContext)
        row.setValue(Int32(7), forKey: "cellX")
        row.setValue(Int32(8), forKey: "cellY")
        row.setValue(kCellSizeMeters, forKey: "cellSizeMeters")
        row.setValue(first, forKey: "firstVisited")
        row.setValue("Town", forKey: "locality")
        row.setValue("Country", forKey: "country")
        try old.viewContext.save()
        for store in old.persistentStoreCoordinator.persistentStores {
            try old.persistentStoreCoordinator.remove(store)
        }

        await MainActor.run {
            let store = ExplorationStore(storeURL: url)
            XCTAssertNil(store.loadError)
            XCTAssertNil(store.recoveryNotice)
            store.configure()
            XCTAssertEqual(store.totalVisitedCount, 1)
            let cell = storedCell(CellID(x: 7, y: 8), in: store)
            XCTAssertEqual(cell?.firstVisited, first)
            XCTAssertEqual(cell?.lastVisited, first)
            XCTAssertEqual(cell?.daysVisited, 1)
            XCTAssertEqual(cell?.locality, "Town")
            XCTAssertEqual(cell?.country, "Country")
        }
    }

    func testRepeatVisitSaveFailureIsRetriedByTheNextSample() async {
        await MainActor.run {
            let container = makeInMemoryContainer()
            let day1 = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_000_000))
            let day2 = Calendar.current.date(byAdding: .day, value: 1, to: day1)!
            let store = ExplorationStore(container: container)
            store.nowProvider = { day1 }
            store.configure()
            let cell = CellID(x: 9, y: 9)
            store.addCell(cell)
            store.nowProvider = { day2 }
            store.refreshForDayChangeIfNeeded()

            // Make the store read-only for one sample so its save fails.
            let persistentStore = container.persistentStoreCoordinator.persistentStores[0]
            persistentStore.isReadOnly = true
            store.addCell(cell)
            XCTAssertFalse(store.walkedTodayCache.contains(cell))
            persistentStore.isReadOnly = false
            store.addCell(cell)
            XCTAssertTrue(store.walkedTodayCache.contains(cell))
            XCTAssertEqual(storedCell(cell, in: store)?.daysVisited, 2)
        }
    }

    func testWalkedTodayHighlightIncludesRepeatVisits() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let day1 = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_000_000))
            let day2 = Calendar.current.date(byAdding: .day, value: 1, to: day1)!
            let day3 = Calendar.current.date(byAdding: .day, value: 1, to: day2)!
            store.nowProvider = { day1 }
            store.configure()
            let old = CellID(x: 1, y: 1), other = CellID(x: 2, y: 2), new = CellID(x: 3, y: 3)
            store.addCell(old)
            store.addCell(other)

            store.nowProvider = { day2 }
            store.refreshForDayChangeIfNeeded()
            store.addCell(old)
            store.loadRecentCells(since: day2, basis: .firstVisited)
            XCTAssertTrue(store.recentCellsCache.isEmpty, "new-today ignores repeat visits")
            store.loadRecentCells(since: day2, basis: .lastVisited)
            XCTAssertEqual(store.recentCellsCache, [old])

            let generation = store.recentCellsGeneration
            store.addCell(other)
            XCTAssertEqual(store.recentCellsCache, [old, other])
            XCTAssertEqual(store.recentCellsGeneration, generation &+ 1,
                           "a repeat visit repaints without changing the visited count")
            store.addCell(new)
            XCTAssertEqual(store.recentCellsCache, [old, other, new])
            XCTAssertEqual(store.walkedTodayCount, 3)
            XCTAssertEqual(store.todayVisitedCount, 1)

            store.nowProvider = { day3 }
            store.refreshForDayChangeIfNeeded()
            XCTAssertTrue(store.recentCellsCache.isEmpty)
            store.addCell(old)
            XCTAssertEqual(store.recentCellsCache, [old], "the day rollover keeps the walked basis")
        }
    }

    func testNewTodayHighlightIgnoresRepeatVisits() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let day1 = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_000_000))
            let day2 = Calendar.current.date(byAdding: .day, value: 1, to: day1)!
            store.nowProvider = { day1 }
            store.configure()
            store.addCell(CellID(x: 1, y: 1))
            store.nowProvider = { day2 }
            store.refreshForDayChangeIfNeeded()
            store.loadRecentCells(since: day2)
            let generation = store.recentCellsGeneration
            store.addCell(CellID(x: 1, y: 1))
            XCTAssertTrue(store.recentCellsCache.isEmpty)
            XCTAssertEqual(store.recentCellsGeneration, generation)
        }
    }

    func testMultiDayHighlightWindowCoversDiscoveredAndVisitedCells() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let calendar = Calendar.current
            let day1 = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_000_000))
            func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: day1)! }
            let ancient = CellID(x: 1, y: 1), early = CellID(x: 2, y: 2), recent = CellID(x: 3, y: 3)

            store.nowProvider = { day(0) }
            store.configure()
            store.addCell(ancient)
            store.nowProvider = { day(5) }
            store.refreshForDayChangeIfNeeded()
            store.addCell(early)
            store.nowProvider = { day(14) }
            store.refreshForDayChangeIfNeeded()
            store.addCell(recent)
            store.addCell(ancient)          // a repeat visit: discovered on day 0, visited on day 14

            // The 7-day window ending day 14 starts on day 8.
            let cutoff = day(8)
            store.loadRecentCells(since: cutoff, basis: .firstVisited, days: 7)
            XCTAssertEqual(store.recentCellsCache, [recent], "discovered: first visits in the window")
            store.loadRecentCells(since: cutoff, basis: .lastVisited, days: 7)
            XCTAssertEqual(store.recentCellsCache, [recent, ancient], "visited: any visit in the window")

            // The window keeps its length when the day rolls over: day 16's window starts on day 10.
            store.nowProvider = { day(16) }
            store.refreshForDayChangeIfNeeded()
            XCTAssertEqual(store.recentCellsCache, [recent, ancient])
            store.nowProvider = { day(21) }
            store.refreshForDayChangeIfNeeded()
            XCTAssertEqual(store.recentCellsCache, [], "day 14 is outside the window ending day 21")
        }
    }

    func testReloadHighlightUsingSettingsFollowsTheModeAndRange() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            let cell = CellID(x: 1, y: 1)
            store.addCell(cell)

            let settings = GridSettings(defaults: nil)
            settings.todayHighlight = .off
            store.reloadHighlight(using: settings)
            XCTAssertTrue(store.recentCellsCache.isEmpty)

            for mode in [TodayHighlight.newToday, .walkedToday] {
                for range in HighlightRange.allCases {
                    settings.todayHighlight = mode
                    settings.highlightRange = range
                    store.reloadHighlight(using: settings)
                    XCTAssertEqual(store.recentCellsCache, [cell], "\(mode) over \(range)")
                }
            }
        }
    }

    func testImportAndReplacementKeepTheWindowLengthAcrossTheNextRollover() async throws {
        try await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let calendar = Calendar.current
            let day1 = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_000_000))
            func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: day1)! }
            let kept = CellID(x: 1, y: 1)
            store.nowProvider = { day(10) }
            store.configure()
            store.addCell(kept)
            store.loadRecentCells(since: day(4), basis: .lastVisited, days: 7)

            _ = try store.addCells([BackupVisitedCell(cellX: 9, cellY: 9, cellSizeMeters: kCellSizeMeters,
                                                      firstVisited: day(0), locality: nil)])
            store.reloadAfterReplacement()

            // Day 12's seven-day window starts on day 6, so the day-10 visit is still in it.
            store.nowProvider = { day(12) }
            store.refreshForDayChangeIfNeeded()
            XCTAssertEqual(store.recentCellsCache, [kept],
                           "an import or replacement must not shrink the window to today")
        }
    }

    // The stats sheet resets its Atlas on this, since an import can keep the count.
    func testImportsAndReplacementAdvanceTheHistoryGenerationButWalksDoNot() async throws {
        try await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            store.configure()
            let before = store.historyGeneration
            store.addCell(CellID(x: 1, y: 1))
            XCTAssertEqual(store.historyGeneration, before, "Recording a walk is not an import")

            // A merge that only moves an existing cell's dates keeps the count.
            _ = try store.addCells([BackupVisitedCell(cellX: 1, cellY: 1, cellSizeMeters: kCellSizeMeters,
                                                      firstVisited: Date(timeIntervalSince1970: 0),
                                                      locality: nil)])
            XCTAssertEqual(store.historyGeneration, before &+ 1)
            store.reloadAfterReplacement()
            XCTAssertEqual(store.historyGeneration, before &+ 2)
        }
    }

    func testRepeatVisitJoinsAMultiDayVisitedWindowButNotADiscoveredOne() async {
        await MainActor.run {
            let store = ExplorationStore(container: makeInMemoryContainer())
            let calendar = Calendar.current
            let day1 = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_000_000))
            func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: day1)! }
            let cell = CellID(x: 1, y: 1)
            store.nowProvider = { day(0) }
            store.configure()
            store.addCell(cell)
            store.nowProvider = { day(20) }
            store.refreshForDayChangeIfNeeded()

            store.loadRecentCells(since: day(14), basis: .firstVisited, days: 7)
            store.addCell(cell)
            XCTAssertTrue(store.recentCellsCache.isEmpty, "discovered ignores a repeat visit")

            store.loadRecentCells(since: day(14), basis: .lastVisited, days: 7)
            XCTAssertEqual(store.recentCellsCache, [cell], "visited includes the repeat visit")
        }
    }

    func testAddCellsThrowsOnSaveFailure() async throws {
        try await MainActor.run {
            let store = ExplorationStore(container: makeReadOnlyInMemoryContainer())
            store.configure()

            let records = [BackupVisitedCell(cellX: 1, cellY: 1, cellSizeMeters: kCellSizeMeters,
                                              firstVisited: Date(timeIntervalSince1970: 1_000), locality: nil)]

            XCTAssertThrowsError(try store.addCells(records),
                                 "A save failure must surface as a thrown error, not a silent 0")
        }
    }
}
