import CoreLocation

/// The single recording path: location sample → cell → landmark discovery. It is wired
/// in `FogOfWalkApp.init` for both app identities, so recording never depends on the
/// map view existing (iOS can relaunch the app in the background with no scene).
@MainActor
struct ExplorationRecorder {
    let store: ExplorationStore
    let landmarks: LandmarkStore
    /// Bundled landmark data ingested around each new cell. Nil disables walk-time ingest.
    var landmarkSource: (any LandmarkDataProviding)? = nil
    var diagnostics: LocationDiagnosticRecording = LocationStudyDiagnostics.shared
    /// Skips samples recorded from a plane. Nil records every sample.
    var flightMode: FlightMode? = nil

    /// Connects everything that must happen per recorded location or new cell. Call once,
    /// at app launch, before any view exists.
    static func connect(location: LocationService,
                        store: ExplorationStore,
                        landmarks: LandmarkStore,
                        geocoder: LocalityGeocoder,
                        landmarkSource: (any LandmarkDataProviding)?,
                        flightMode: FlightMode? = nil) {
        let recorder = ExplorationRecorder(store: store, landmarks: landmarks,
                                           landmarkSource: landmarkSource, flightMode: flightMode)
        location.onLocationUpdate = { recorder.record($0) }
        store.onNewCell = { [geocoder] cell in geocoder.enqueue(cell) }
    }

    /// Whether the visible fog needs refreshing.
    @discardableResult
    func record(_ location: CLLocation) -> Bool {
        store.configure()
        let dayRollover = store.refreshForDayChangeIfNeeded()
        if let flightMode {
            let wasInFlight = flightMode.isInFlight
            let (record, takeoff) = flightMode.shouldRecord(location)
            if flightMode.isInFlight != wasInFlight {
                diagnostics.recordLifecycle("flight_mode", detail: wasInFlight ? "ended" : "started")
            }
            guard record else { return removeTakeoff(takeoff) || dayRollover }
        }
        let cell = GridMath.cellID(for: location.coordinate)
        let highlightGeneration = store.recentCellsGeneration
        let isNew = store.addCell(cell)
        if isNew { flightMode?.noteNewCell(cell) }
        // Only real delivered samples become cells; no interpolation or haptics.
        var discoveries = 0
        if isNew {
            if let landmarkSource {
                do {
                    discoveries += try landmarks.ingestLandmarks(
                        near: cell, from: landmarkSource, visitedCells: store.visitedCellsCache).count
                } catch {
                    // The bucket stays retryable on the next new cell. Log it so a Study capture
                    // can tell a failed ingest from an area with no landmarks.
                    print("ExplorationRecorder: walk-time landmark ingest failed: \(error)")
                    diagnostics.recordLifecycle("landmark_ingest_failed",
                                                detail: (error as NSError).domain
                                                    + " \((error as NSError).code)")
                }
            }
            discoveries += landmarks.checkDiscovery(newCell: cell).count
        }
        diagnostics.recordDownstream(cell: cell, isNew: isNew,
                                     discoveries: discoveries, dayRollover: dayRollover)
        return isNew || dayRollover || store.recentCellsGeneration != highlightGeneration
    }

    /// Removes the cells a takeoff added before its speed gave the flight away. Returns
    /// whether any were removed. After a failure they stay until Clear Flight Data.
    private func removeTakeoff(_ cells: Set<CellID>) -> Bool {
        guard !cells.isEmpty else { return false }
        do {
            return try FlightData.remove(cells: cells, from: store, landmarkStore: landmarks).cells > 0
        } catch {
            print("ExplorationRecorder: takeoff removal failed: \(error)")
            return false
        }
    }
}
