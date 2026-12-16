import CoreData
import CoreLocation
import MapKit
import Observation

// MARK: - Protocol (enables mock injection in tests)

protocol GeocoderProtocol {
    func reverseGeocodeLocation(_ location: CLLocation) async throws -> [CLPlacemark]
}

extension CLGeocoder: GeocoderProtocol {}

// MARK: - LocalityGeocoder

@MainActor
@Observable
final class LocalityGeocoder {

    /// Progress of `relabelLegacyCells`, shown in Admin Mode settings.
    enum RelabelStatus: Equatable {
        /// Not started this launch; it starts at launch, so after a reset it waits for the next one.
        case waiting
        /// `done` of `total` labelled areas looked up again, counting earlier launches.
        case running(done: Int, total: Int)
        /// Waiting to retry after a failed lookup (see `relabelRetryWait`).
        case paused(done: Int, total: Int)
        case done
    }

    // MARK: - Private types

    private struct PendingCluster {
        let coord: CLLocationCoordinate2D
        let bucket: BucketKey
        var objectIDs: [NSManagedObjectID]
        let context: NSManagedObjectContext
        /// Launch backfill work, which yields to newly walked cells (see `enqueue`).
        let isBackfill: Bool
        /// Relabel work (see `relabelLegacyCells`), which replaces labels already stored.
        var isRelabel = false
    }

    private struct BucketKey: Hashable, Comparable {
        let lat: Int
        let lon: Int

        init(_ coord: CLLocationCoordinate2D) {
            lat = Int(floor(coord.latitude / LocalityGeocoder.clusterDegrees))
            lon = Int(floor(coord.longitude / LocalityGeocoder.clusterDegrees))
        }

        /// Reads `description` back; nil for anything else.
        init?(_ text: String) {
            let parts = text.split(separator: ",")
            guard parts.count == 2, let lat = Int(parts[0]), let lon = Int(parts[1]) else { return nil }
            self.lat = lat
            self.lon = lon
        }

        var description: String { "\(lat),\(lon)" }

        static func < (a: BucketKey, b: BucketKey) -> Bool {
            a.lat != b.lat ? a.lat < b.lat : a.lon < b.lon
        }
    }

    /// The labels one placemark writes to every cell in its cluster.
    private struct Labels {
        let name: String
        let state: String
        let country: String?
    }

    // MARK: - State

    private var queue: [PendingCluster] = []
    private var isProcessing = false
    /// Guards against re-enqueuing untagged cells on every app foreground.
    private var hasBackfilled = false
    /// Labels already fetched this launch, by cluster. A walk adds a cell every 50 m, and a
    /// request per cell keeps the radio awake for the whole walk, so later cells in the same
    /// cluster reuse the first answer. Failed lookups are not cached.
    private var labelCache: [BucketKey: Labels] = [:]
    /// Areas still to relabel this launch, in key order. Fed to the queue one at a time, only
    /// when nothing else is waiting.
    @ObservationIgnored private var relabelQueue: [PendingCluster] = []
    /// Guards against restarting the relabel on every app foreground.
    @ObservationIgnored private var hasStartedRelabel = false
    /// Advanced by `resetRelabel`, so a lookup already in flight does not record progress.
    @ObservationIgnored private var relabelGeneration = 0
    /// The wait before retrying a failed relabel lookup; the relabel holds back while it is set.
    @ObservationIgnored private var relabelRetry: Task<Void, Never>?
    /// Failed lookups in a row, which set how long the relabel waits before retrying.
    @ObservationIgnored private var relabelFailures = 0
    private(set) var relabelStatus: RelabelStatus

    /// Maximum number of pending clusters, so the queue cannot grow unboundedly when many
    /// cells are untagged. Backfill may fill it, but a newly walked cell then displaces the
    /// newest backfill cluster; only a queue full of walked cells drops new ones.
    static let maxQueueSize = 200

    /// Cluster size for walked cells and the backfill: about 500 m north-south, narrower
    /// east-west away from the equator, matching the exploration grid's degree-based geometry.
    /// One size means a walked cell whose lookup failed gets the same precision when the
    /// backfill retries it. Every untagged cell in a cluster receives the representative
    /// cell's placemark, so this must stay well below town scale: at 0.5° (~55 km) a whole
    /// region was labelled with one town's name. Clusters beyond `maxQueueSize` are picked
    /// up on later launches, since their cells stay untagged.
    static let clusterDegrees = 500 / GridMath.metersPerDegree

    // MARK: - Dependencies

    private let geocoder: any GeocoderProtocol
    /// Keeps the relabel's progress between launches.
    @ObservationIgnored private let defaults: UserDefaults
    /// Signals completed failure recovery for deterministic tests.
    private let onSaveFailure: ((Error) -> Void)?
    let requestDelay: Duration
    /// The relabel's wait after its first failed lookup.
    let relabelRetryDelay: Duration

    // MARK: - Init

    init(geocoder: any GeocoderProtocol = CLGeocoder(), requestDelay: Duration = .seconds(1),
         relabelRetryDelay: Duration = .seconds(60 * 60),
         defaults: UserDefaults = .standard, onSaveFailure: ((Error) -> Void)? = nil) {
        self.geocoder = geocoder
        self.defaults = defaults
        relabelStatus = defaults.bool(forKey: Self.relabelDoneKey) ? .done : .waiting
        self.requestDelay = requestDelay
        self.relabelRetryDelay = relabelRetryDelay
        self.onSaveFailure = onSaveFailure
    }

    // MARK: - Public API

    /// Enqueue a single newly-discovered cell for geocoding. It is queued ahead of any
    /// launch backfill, and when the queue is full it displaces the newest backfill cluster,
    /// whose cells stay untagged and are retried on a later launch. A cell joins a waiting
    /// walked cluster for the same area instead of adding a request of its own.
    func enqueue(_ cell: VisitedCell) {
        guard cell.locality == nil || Self.resolvedCountry(cell.country) == nil else { return }
        guard let ctx = cell.managedObjectContext else { return }
        let coord = GridMath.center(for: CellID(x: cell.cellX, y: cell.cellY))
        let bucket = BucketKey(coord)
        if let waiting = queue.firstIndex(where: {
            !$0.isBackfill && $0.bucket == bucket && $0.context === ctx
        }) {
            queue[waiting].objectIDs.append(cell.objectID)
            return
        }
        if queue.count >= Self.maxQueueSize {
            guard let last = queue.lastIndex(where: { $0.isBackfill }) else { return }
            queue.remove(at: last)
        }
        let index = queue.firstIndex(where: { $0.isBackfill }) ?? queue.endIndex
        queue.insert(PendingCluster(coord: coord, bucket: bucket, objectIDs: [cell.objectID],
                                    context: ctx, isBackfill: false), at: index)
        processNext()
    }

    /// Backfill all untagged cells for the given cell size, clustering nearby cells to minimise geocode requests.
    /// Runs at most once per app lifecycle — repeated calls (e.g. on app foreground) are no-ops.
    func geocodeUntaggedCells(context: NSManagedObjectContext) {
        guard !hasBackfilled else { return }
        hasBackfilled = true
        let request = VisitedCell.fetchRequest()
        request.predicate = NSPredicate(
            format: "cellSizeMeters == %f AND (locality == nil OR state == nil OR country == nil OR country ==[c] 'Unknown' OR country == '')",
            kCellSizeMeters
        )
        guard let cells = try? context.fetch(request), !cells.isEmpty else { return }

        // Group nearby cells to limit CLGeocoder requests; a bucket can cross a town boundary.
        var buckets: [BucketKey: [VisitedCell]] = [:]
        for cell in cells {
            let coord = GridMath.center(for: CellID(x: cell.cellX, y: cell.cellY))
            buckets[BucketKey(coord), default: []].append(cell)
        }

        for (key, group) in buckets {
            guard let rep = group.first else { continue }
            guard queue.count < Self.maxQueueSize else { break }
            let coord = GridMath.center(for: CellID(x: rep.cellX, y: rep.cellY))
            queue.append(PendingCluster(
                coord: coord,
                bucket: key,
                objectIDs: group.map { $0.objectID },
                context: context,
                isBackfill: true
            ))
        }

        processNext()
    }

    /// The last area relabelled, so a later launch carries on after it.
    static let relabelCursorKey = "localityRelabel.cursor"
    /// Set once every labelled area has been looked up again.
    static let relabelDoneKey = "localityRelabel.done"
    /// Slower than other lookups: Apple limits an app to about 50 a minute, and the relabel
    /// asks for every labelled area.
    static let relabelRequestDelay: Duration = .seconds(2)

    /// Look up every labelled area again, once, and replace its labels. Cells labelled before
    /// 500 m areas took one answer for a ~55 km area, so a whole region could carry one town's
    /// name. Runs behind walked cells and the backfill, one area at a time in key order, and
    /// keeps the last area done in `defaults`, so later launches carry on where it stopped. A
    /// failed lookup pauses it, then retries that area (see `relabelRetryWait`). Repeated calls
    /// in one launch are no-ops.
    func relabelLegacyCells(context: NSManagedObjectContext) {
        guard !hasStartedRelabel, !defaults.bool(forKey: Self.relabelDoneKey) else { return }
        hasStartedRelabel = true
        let request = VisitedCell.fetchRequest()
        request.predicate = NSPredicate(format: "cellSizeMeters == %f AND locality != nil", kCellSizeMeters)
        request.propertiesToFetch = ["cellX", "cellY"]
        guard let cells = try? context.fetch(request) else { return }

        let cursor = defaults.string(forKey: Self.relabelCursorKey).flatMap(BucketKey.init)
        var buckets: [BucketKey: [VisitedCell]] = [:]
        var doneKeys: Set<BucketKey> = []
        for cell in cells {
            let key = BucketKey(GridMath.center(for: CellID(x: cell.cellX, y: cell.cellY)))
            // Areas walked after the cursor's was done were labelled at 500 m already.
            if let cursor, key <= cursor {
                doneKeys.insert(key)
                continue
            }
            buckets[key, default: []].append(cell)
        }
        guard !buckets.isEmpty else {
            defaults.set(true, forKey: Self.relabelDoneKey)
            relabelStatus = .done
            return
        }
        relabelStatus = .running(done: doneKeys.count, total: doneKeys.count + buckets.count)
        relabelQueue = buckets.keys.sorted().map { key in
            let group = buckets[key]!
            return PendingCluster(coord: GridMath.center(for: CellID(x: group[0].cellX, y: group[0].cellY)),
                                  bucket: key, objectIDs: group.map(\.objectID), context: context,
                                  isBackfill: true, isRelabel: true)
        }
        processNext()
    }

    /// Start the relabel over on the next launch, for labels a backup import brought back.
    func resetRelabel() {
        defaults.removeObject(forKey: Self.relabelCursorKey)
        defaults.removeObject(forKey: Self.relabelDoneKey)
        relabelQueue.removeAll()
        relabelGeneration += 1
        relabelRetry?.cancel()
        relabelRetry = nil
        relabelFailures = 0
        relabelStatus = .waiting
    }

    /// How long the relabel waits after `failures` failed lookups in a row: `relabelRetryDelay`,
    /// doubling after each further failure up to eight times as long (an hour, then 2, 4 and 8
    /// hours by default). Apple's limit usually clears within the first wait.
    func relabelRetryWait(failures: Int) -> Duration {
        relabelRetryDelay * (1 << min(max(failures - 1, 0), 3))
    }

    /// The trimmed country name, or nil for a missing, blank, or legacy "Unknown" label.
    /// Shared with `DiscoveryStatsModel` so statistics and retries agree on what is unresolved.
    static func resolvedCountry(_ raw: String?) -> String? {
        guard let country = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !country.isEmpty,
              country.caseInsensitiveCompare("Unknown") != .orderedSame else { return nil }
        return country
    }

    // MARK: - Private

    private func processNext() {
        guard !isProcessing else { return }
        let cluster: PendingCluster
        if !queue.isEmpty {
            cluster = queue.removeFirst()
        } else if !relabelQueue.isEmpty, relabelRetry == nil {
            cluster = relabelQueue.removeFirst()
        } else {
            return
        }
        isProcessing = true
        let generation = relabelGeneration
        // Strong capture is intentional: the task must run to completion even if the caller
        // released its reference (e.g. in tests). The task is short-lived — no retain cycle.
        Task {
            let (requested, succeeded) = await geocodeCluster(cluster)
            if cluster.isRelabel, generation == relabelGeneration {
                if succeeded {
                    relabelFailures = 0
                    defaults.set(cluster.bucket.description, forKey: Self.relabelCursorKey)
                    if relabelQueue.isEmpty {
                        defaults.set(true, forKey: Self.relabelDoneKey)
                        relabelStatus = .done
                    } else if case .running(let done, let total) = relabelStatus {
                        relabelStatus = .running(done: done + 1, total: total)
                    }
                } else {
                    // Often Apple's rate limit: wait, then ask for this area again.
                    relabelQueue.insert(cluster, at: 0)
                    relabelFailures += 1
                    pauseRelabel(for: relabelRetryWait(failures: relabelFailures))
                }
            }
            // The delay paces requests to Apple; a cluster answered from the cache made none.
            if requested, requestDelay > .zero {
                try? await Task.sleep(for: cluster.isRelabel ? max(requestDelay, Self.relabelRequestDelay) : requestDelay)
            }
            isProcessing = false
            processNext()
        }
    }

    /// Holds the relabel back for `wait`, unless `resetRelabel` cancels it first. A suspended
    /// app retries when it next runs after the wait has passed.
    private func pauseRelabel(for wait: Duration) {
        if case .running(let done, let total) = relabelStatus {
            relabelStatus = .paused(done: done, total: total)
        }
        relabelRetry = Task {
            do { try await Task.sleep(for: wait) } catch { return }
            relabelRetry = nil
            if case .paused(let done, let total) = relabelStatus {
                relabelStatus = .running(done: done, total: total)
            }
            processNext()
        }
    }

    /// Whether a geocoder request was made, and whether the cluster's labels were looked up
    /// and saved (an empty answer counts, as there is nothing to write).
    private func geocodeCluster(_ cluster: PendingCluster) async -> (requested: Bool, succeeded: Bool) {
        if let cached = labelCache[cluster.bucket] {
            return (false, apply(cached, to: cluster))
        }
        let location = CLLocation(latitude: cluster.coord.latitude, longitude: cluster.coord.longitude)
        do {
            let placemarks = try await geocoder.reverseGeocodeLocation(location)
            guard let p = placemarks.first else { return (true, true) }
            let labels = Labels(
                name: p.locality ?? p.subAdministrativeArea ?? p.administrativeArea ?? "Unknown",
                state: p.administrativeArea ?? "Unknown",
                country: Self.resolvedCountry(p.country))
            labelCache[cluster.bucket] = labels
            return (true, apply(labels, to: cluster))
        } catch CLError.geocodeFoundNoResult {
            // Somewhere Apple has no name for, such as open water: nothing to write, and asking
            // again would hold the relabel on this area for good.
            return (true, true)
        } catch {
            // Silently swallow: unlabelled cells are retried on the next launch, and relabel
            // work after a pause (see `processNext`).
            return (true, false)
        }
    }

    /// Returns whether the context saved.
    @discardableResult
    private func apply(_ labels: Labels, to cluster: PendingCluster) -> Bool {
        let (name, state, country) = (labels.name, labels.state, labels.country)
        let ctx = cluster.context
        let hadPendingChanges = ctx.hasChanges
        var touched: [(cell: VisitedCell, pendingChanges: [String: Any])] = []
        for id in cluster.objectIDs {
            guard let cell = try? ctx.existingObject(with: id) as? VisitedCell else { continue }
            if cluster.isRelabel {
                // Replace the name and state together, so a cell never pairs one town's name
                // with another place's state, and never with "Unknown". Keep a known country
                // when the answer has none.
                guard name != "Unknown", state != "Unknown" else { continue }
                let newCountry = country ?? cell.country
                guard cell.locality != name || cell.state != state || cell.country != newCountry else { continue }
                touched.append((cell, cell.changedValues()))
                cell.locality = name
                cell.state = state
                cell.country = newCountry
                continue
            }
            guard cell.locality == nil || cell.state == nil
                || (country != nil && Self.resolvedCountry(cell.country) == nil) else { continue }
            touched.append((cell, cell.changedValues()))
            if cell.locality == nil { cell.locality = name }
            if cell.state    == nil { cell.state    = state }
            // Missing countries must remain retryable, including the old Unknown sentinel.
            // Never replace an existing known country with a clustered lookup. Trade-off:
            // a cluster Apple never assigns a country (open water) is re-requested on each
            // launch, bounded by `maxQueueSize`.
            if let country, Self.resolvedCountry(cell.country) == nil {
                cell.country = country
            }
        }
        guard ctx.hasChanges else { return true }
        do {
            try ctx.save()
            return true
        } catch {
            // There are no awaits between the snapshot above and this recovery.
            // Whole-context rollback is safe only if the cluster started from a clean
            // context; otherwise refresh just touched cells and restore their prior edits.
            if !hadPendingChanges {
                ctx.rollback()
            } else {
                for (cell, pendingChanges) in touched {
                    ctx.refresh(cell, mergeChanges: false)
                    cell.setValuesForKeys(pendingChanges)
                }
            }
            onSaveFailure?(error)
            return false
        }
    }
}
