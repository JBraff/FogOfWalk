import SwiftUI
import MapKit

struct MapContainerView: UIViewRepresentable {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(ExplorationStore.self)       private var store
    @Environment(GridSettings.self)           private var gridSettings
    @Environment(LocationService.self)        private var locationService
    @Environment(LandmarkStore.self)          private var landmarkStore
    @Environment(LandmarkSearchService.self)  private var searchService

    var onLandmarkTapped: ((String) -> Void)?
    var navigateTo: MapNavigationTarget?
    /// Mirrors `store.recentCellsGeneration` so SwiftUI diffs this representable's value
    /// on a day-rollover highlight rebuild even when no other input changed, forcing
    /// `updateUIView` to run and pick up the new snapshot.
    var highlightGeneration: UInt64 = 0
    /// Mirrors `store.visitedCellsCache.count` for the same reason: recording happens outside
    /// the map (see `ExplorationRecorder`), and this input guarantees `updateUIView` runs and
    /// pushes a fresh fog snapshot when a cell is added.
    var visitedCellCount: Int = 0
    /// Explicit inputs ensure ingest and discovery refresh annotations even without a new cell.
    var landmarkGeneration: UInt64 = 0
    var showsLandmarks: Bool = false
    /// Mirrors `gridSettings.fogStyle` so a style change re-runs `updateUIView`.
    var fogStyle: FogStyle = .original
    /// Mirrors `gridSettings.showLocationMarker` so the toggle re-runs `updateUIView`.
    var showsLocationMarker: Bool = true
    /// Mirrors `gridSettings.boostVisitedAreas` so the toggle re-runs `updateUIView`.
    var boostsVisitedAreas: Bool = false

    /// Recenter zooms in to about this width when the map is zoomed out further.
    static let neighborhoodMeters: CLLocationDistance = 1_500

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store, gridSettings: gridSettings,
                    landmarkStore: landmarkStore, searchService: searchService)
    }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()

        // Map fills the container.
        let mapView               = HeadingMapView(frame: container.bounds)
        mapView.sceneActive       = scenePhase == .active
        mapView.delegate          = context.coordinator
        mapView.showsCompass      = false   // Replaced by the compass button below the tracking button.
        mapView.autoresizingMask  = [.flexibleWidth, .flexibleHeight]
        container.addSubview(mapView)

        // Recenter without entering heading-up tracking. The compass appears only
        // after the user manually rotates the map.
        let trackingButton = Self.makeTrackingButton(for: mapView, coordinator: context.coordinator)
        context.coordinator.trackingButton = trackingButton
        let markerButton   = Self.makeMarkerButton(settings: gridSettings)
        context.coordinator.markerButton = markerButton
        let compassButton  = MKCompassButton(mapView: mapView)
        compassButton.compassVisibility = .adaptive
        compassButton.translatesAutoresizingMaskIntoConstraints = false

        Self.applyLocationDisplay(to: mapView, trackingButton: trackingButton,
                                  markerButton: markerButton,
                                  enabled: locationService.usesMapLocation)
        locationService.installStudyMapControl { [weak mapView, weak trackingButton, weak markerButton] enabled in
            guard let mapView else { return }
            Self.applyLocationDisplay(to: mapView, trackingButton: trackingButton,
                                      markerButton: markerButton, enabled: enabled)
        }

        // Fog is rendered by MapKit as an MKOverlay — no UIView sibling needed.
        // MapKit handles all pan/zoom compositing natively.
        let fogOverlay = FogOverlay()
        mapView.addOverlay(fogOverlay, level: .aboveLabels)
        context.coordinator.fogOverlay = fogOverlay
        context.coordinator.mapView = mapView
        context.coordinator.isDark = colorScheme == .dark

        // Native annotations stay above the fog and move with MapKit at a fixed size.
        context.coordinator.onLandmarkTapped = onLandmarkTapped

        // Controls remain above the map and its annotations.
        container.addSubview(trackingButton)
        container.addSubview(markerButton)
        container.addSubview(compassButton)
        let guide = container.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            trackingButton.topAnchor.constraint(equalTo: guide.topAnchor, constant: 12),
            trackingButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -12),
            trackingButton.widthAnchor.constraint(equalToConstant: 44),
            trackingButton.heightAnchor.constraint(equalToConstant: 44),
            markerButton.centerYAnchor.constraint(equalTo: trackingButton.centerYAnchor),
            markerButton.trailingAnchor.constraint(equalTo: trackingButton.leadingAnchor, constant: -8),
            markerButton.widthAnchor.constraint(equalToConstant: 44),
            markerButton.heightAnchor.constraint(equalToConstant: 44),
            compassButton.topAnchor.constraint(equalTo: trackingButton.bottomAnchor, constant: 8),
            compassButton.centerXAnchor.constraint(equalTo: trackingButton.centerXAnchor),
        ])

        return container
    }

    static func makeTrackingButton(for mapView: MKMapView, coordinator: Coordinator? = nil) -> UIButton {
        let button = UIButton(type: .system)
        updateTrackingButton(button, mode: mapView.userTrackingMode)
        button.accessibilityLabel = "Recenter on my location"
        button.addAction(UIAction { [weak mapView, weak coordinator] _ in
            guard let mapView else { return }
            recenter(mapView, coordinator: coordinator)
        }, for: .touchUpInside)
        styleControl(button)
        return button
    }

    /// Centers on the user and follows. From farther out than a neighborhood it first
    /// zooms in, then follows once that animation ends; closer zooms are kept.
    static func recenter(_ mapView: MKMapView, coordinator: Coordinator?) {
        guard mapView.showsUserLocation else { return }
        if let coordinator, let user = mapView.userLocation.location?.coordinate,
           let region = recenterRegion(from: mapView.region, user: user) {
            coordinator.followsAfterRecenterZoom = true
            mapView.setRegion(region, animated: true)
        } else {
            mapView.setUserTrackingMode(.follow, animated: true)
        }
    }

    /// The neighborhood-scale region to zoom to, or nil when the map already shows a
    /// neighborhood or less across its narrower side.
    static func recenterRegion(from current: MKCoordinateRegion,
                               user: CLLocationCoordinate2D) -> MKCoordinateRegion? {
        let height = current.span.latitudeDelta * 111_000
        let width  = current.span.longitudeDelta * 111_320 * cos(current.center.latitude * .pi / 180)
        // The margin keeps a repeat tap from re-zooming after MapKit fits the region.
        guard min(width, height) > neighborhoodMeters * 1.1 else { return nil }
        return MKCoordinateRegion(center: user, latitudinalMeters: neighborhoodMeters,
                                  longitudinalMeters: neighborhoodMeters)
    }

    static func updateTrackingButton(_ button: UIButton, mode: MKUserTrackingMode) {
        let follows = mode != .none
        button.setImage(UIImage(systemName: follows ? "location.fill" : "location"), for: .normal)
        button.accessibilityValue = follows ? "Following location" : "Not following location"
    }

    static func makeMarkerButton(settings: GridSettings) -> UIButton {
        let button = UIButton(type: .system)
        updateMarkerButton(button, shows: settings.showLocationMarker)
        button.addAction(UIAction { [weak settings] _ in
            settings?.showLocationMarker.toggle()
        }, for: .touchUpInside)
        styleControl(button)
        return button
    }

    static func updateMarkerButton(_ button: UIButton, shows: Bool) {
        button.setImage(UIImage(systemName: shows ? "eye" : "eye.slash"), for: .normal)
        button.accessibilityLabel = shows ? "Hide my location marker" : "Show my location marker"
    }

    /// Hides the blue dot, its accuracy ring and direction pointer without turning MapKit's
    /// user location off, so follow and recenter keep working.
    static func applyLocationMarker(_ shows: Bool, on mapView: MKMapView) {
        mapView.view(for: mapView.userLocation)?.isHidden = !shows
    }

    private static func styleControl(_ button: UIButton) {
        button.backgroundColor    = .systemBackground.withAlphaComponent(0.9)
        button.layer.cornerRadius = 8
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    /// Shows or hides the blue dot and its location buttons together. Study's automatic
    /// pause/resume and tracking-OFF modes turn MapKit's user location off, so the buttons
    /// would have nothing to act on.
    static func applyLocationDisplay(to mapView: MKMapView, trackingButton: UIView?,
                                     markerButton: UIView? = nil, enabled: Bool) {
        if enabled {
            let wasDisabled = !mapView.showsUserLocation
            mapView.showsUserLocation = true
            if wasDisabled { mapView.userTrackingMode = .follow }
        } else {
            mapView.userTrackingMode = .none
            mapView.showsUserLocation = false
        }
        (mapView as? HeadingMapView)?.locationDisplayEnabled = enabled
        trackingButton?.isHidden = !enabled
        markerButton?.isHidden = !enabled
        if let button = trackingButton as? UIButton {
            updateTrackingButton(button, mode: mapView.userTrackingMode)
        }
    }

    /// Turns MapKit's own location request off while the app is in the background and
    /// restores it, with the tracking mode it had, on return. Recording never depends on it:
    /// `LocationService` keeps delivering samples, and the blue dot is not visible anyway.
    static func pauseLocationDisplay(_ paused: Bool, on mapView: MKMapView,
                                     coordinator: Coordinator, allowed: Bool) {
        if paused {
            guard coordinator.pausedTrackingMode == nil, mapView.showsUserLocation else { return }
            coordinator.pausedTrackingMode = mapView.userTrackingMode
            mapView.showsUserLocation = false
        } else if let mode = coordinator.pausedTrackingMode {
            coordinator.pausedTrackingMode = nil
            // Study may have switched the map's location off while the app was away.
            guard allowed else { return }
            mapView.showsUserLocation = true
            mapView.userTrackingMode = mode
        }
    }

    /// Moves the map to a stats-sheet target and leaves follow mode, so the map stays where
    /// it was sent instead of snapping back to the user. Tapping the tracking button resumes.
    static func navigate(_ mapView: MKMapView, to target: MapNavigationTarget) {
        mapView.setUserTrackingMode(.none, animated: false)
        mapView.setRegion(MKCoordinateRegion(center: target.center, span: target.span),
                          animated: true)
    }

    func updateUIView(_ container: UIView, context: Context) {
        guard let mapView = container.subviews.first as? MKMapView else { return }
        (mapView as? HeadingMapView)?.sceneActive = scenePhase == .active
        Self.pauseLocationDisplay(scenePhase == .background, on: mapView,
                                  coordinator: context.coordinator,
                                  allowed: locationService.usesMapLocation)
        context.coordinator.sceneChanged(to: scenePhase, mapView: mapView)
        context.coordinator.store         = store
        context.coordinator.gridSettings  = gridSettings
        context.coordinator.landmarkStore = landmarkStore
        context.coordinator.searchService = searchService

        context.coordinator.onLandmarkTapped = onLandmarkTapped

        Self.applyLocationMarker(showsLocationMarker, on: mapView)
        if let markerButton = context.coordinator.markerButton {
            Self.updateMarkerButton(markerButton, shows: showsLocationMarker)
        }

        // Recording is wired once in FogOfWalkApp.init; the map only reflects the store.
        // `visitedCellCount`/`highlightGeneration` inputs make SwiftUI re-run this method
        // when a new cell or highlight rebuild lands.
        let coordinator = context.coordinator

        // Navigate to target if it's new
        if let target = navigateTo, target.id != coordinator.lastNavigationTargetID {
            Self.navigate(mapView, to: target)
            coordinator.zoomsInOnNextFix = false
            coordinator.lastNavigationTargetID = target.id
        }

        // If the cache was populated after the renderer was created (e.g.
        // initial Core Data load completing after makeUIView), push the
        // updated cells to the fog renderer.
        coordinator.isDark = colorScheme == .dark
        coordinator.refreshFogIfChanged(in: scenePhase)
        // A new cell re-runs this method; rebuild pins only when landmark state changed.
        // Region changes refresh pins through `regionDidChangeAnimated`.
        coordinator.refreshLandmarksIfChanged(in: mapView.region, mapView: mapView)
    }

    static func dismantleUIView(_ container: UIView, coordinator: Coordinator) {
        (container.subviews.first as? HeadingMapView)?.locationDisplayEnabled = false
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, MKMapViewDelegate {
        var store:        ExplorationStore
        var gridSettings: GridSettings
        var landmarkStore: LandmarkStore
        var searchService: LandmarkSearchService

        weak var trackingButton: UIButton?
        weak var markerButton: UIButton?

        /// Set while recenter's zoom-in animates; follow starts when it ends, so entering
        /// follow mode does not cut the zoom short.
        var followsAfterRecenterZoom = false
        /// Set when the app opens. MapKit starts at country scale and follow mode keeps
        /// whatever zoom the map has, so opening zooms a far-out map to a neighborhood once
        /// a location is known. iOS often launches the app in the background to record,
        /// so this waits for the app to be opened rather than for the first fix.
        var zoomsInOnNextFix = false
        private var lastScenePhase: ScenePhase?

        // Fog is now an MKOverlay; MapKit holds the strong references.
        weak var fogOverlay:          FogOverlay?
        weak var fogRenderer:         FogOverlayRenderer?
        /// Read for the zoom scale, which sizes the area redrawn around a new cell.
        weak var mapView:             MKMapView?
        /// Whether the map is in dark mode; set from `updateUIView`.
        var isDark = false
        var onLandmarkTapped: ((String) -> Void)?
        private(set) var landmarkAnnotations: [String: LandmarkAnnotation] = [:]

        /// Tracks the cell count at the last fog snapshot push so `updateUIView`
        /// can detect when the cache was populated after the renderer was created.
        var lastSnapshotCellCount: Int = -1

        /// Tracks the recent-cell generation so `updateUIView` can detect highlight changes
        /// even when the cell count is unchanged (e.g., toggling on/off with 0 cells today).
        var lastRecentCellGeneration: UInt64 = 0

        /// The appearance and cells of the last fog push, used to redraw only what changed.
        /// Holding these makes the store's next insert copy its set once, no more than the
        /// snapshot rebuild that follows already costs.
        private(set) var lastAppearance: FogAppearance?
        private var lastVisitedCells: Set<CellID> = []
        private var lastRecentCells:  Set<CellID> = []

        /// More changed cells than this redraw every tile instead of one area per cell.
        static let maxPartialRedrawCells = 64

        var currentAppearance: FogAppearance {
            FogAppearance(style: gridSettings.fogStyle,
                          highlightActive: gridSettings.todayHighlight != .off,
                          isDark: isDark,
                          boostVisited: gridSettings.boostVisitedAreas)
        }

        /// The tracking mode to restore after a background pause of MapKit's user location;
        /// nil when not paused. See `MapContainerView.pauseLocationDisplay`.
        var pausedTrackingMode: MKUserTrackingMode?

        /// Tracks the last navigation target ID applied so `updateUIView` only animates once per tap.
        var lastNavigationTargetID: UUID?

        /// The landmark inputs pins were last built from. Pins depend only on these and the
        /// region, so `updateUIView` can skip the rebuild when neither changed.
        struct LandmarkRenderState: Equatable {
            let showLandmarks: Bool
            let generation: UInt64
        }
        private(set) var lastLandmarkRenderState: LandmarkRenderState?

        private var currentLandmarkRenderState: LandmarkRenderState {
            LandmarkRenderState(showLandmarks: gridSettings.showLandmarks,
                                generation: landmarkStore.renderGeneration)
        }

        init(store: ExplorationStore, gridSettings: GridSettings,
             landmarkStore: LandmarkStore, searchService: LandmarkSearchService) {
            self.store         = store
            self.gridSettings  = gridSettings
            self.landmarkStore = landmarkStore
            self.searchService = searchService
        }

        // MARK: - Fog tile management

        /// Creates a fresh CellSnapshot from the current cache and marks fog tiles as needing
        /// redisplay: only the area around changed cells when a few cells changed and the
        /// appearance did not, otherwise every tile. Safe to call from the main thread at any
        /// time; no-ops gracefully if the renderer hasn't been created yet.
        func invalidateFogTiles() {
            let visited    = store.visitedCellsCache
            let recent     = store.recentCellsCache
            let appearance = currentAppearance
            var zoomScale: MKZoomScale?
            if let mapView { zoomScale = Self.zoomScale(of: mapView) }
            let dirty = appearance == lastAppearance
                ? Self.fogDirtyRect(changedCells: Self.changedCells(
                                        visited: (lastVisitedCells, visited),
                                        recent: (lastRecentCells, recent)),
                                    zoomScale: zoomScale,
                                    minPoints: appearance.minCellScreenPoints)
                : nil
            fogRenderer?.snapshot   = CellSnapshot(cells: visited, recentCells: recent)
            fogRenderer?.appearance = appearance
            if let dirty { fogRenderer?.setNeedsDisplay(dirty) } else { fogRenderer?.setNeedsDisplay() }
            recordFogPush(visited: visited, recent: recent, appearance: appearance)
        }

        private func recordFogPush(visited: Set<CellID>, recent: Set<CellID>, appearance: FogAppearance) {
            lastVisitedCells         = visited
            lastRecentCells          = recent
            lastAppearance           = appearance
            lastSnapshotCellCount    = visited.count
            lastRecentCellGeneration = store.recentCellsGeneration
        }

        /// Cells whose drawing may differ between two pushes: new visited cells and cells
        /// that entered or left the highlight. Nil when too many changed to redraw piecemeal,
        /// or when cells were removed (an import or reset), which redraws everything.
        static func changedCells(visited: (old: Set<CellID>, new: Set<CellID>),
                                 recent: (old: Set<CellID>, new: Set<CellID>)) -> [CellID]? {
            guard visited.new.count >= visited.old.count,
                  visited.new.count - visited.old.count <= maxPartialRedrawCells else { return nil }
            let added = visited.new.subtracting(visited.old)
            guard added.count == visited.new.count - visited.old.count else { return nil }
            let highlight = recent.new.symmetricDifference(recent.old)
            guard added.count + highlight.count <= maxPartialRedrawCells else { return nil }
            return Array(added.union(highlight))
        }

        /// The map area to redraw for `changedCells`: their squares, padded by the farthest
        /// any style draws past a cell at the current zoom. Nil means redraw everything.
        static func fogDirtyRect(changedCells: [CellID]?, zoomScale: MKZoomScale?,
                                 minPoints: CGFloat) -> MKMapRect? {
            guard let changedCells, let zoomScale, zoomScale > 0 else { return nil }
            var rect = MKMapRect.null
            for cell in changedCells {
                let b = GridMath.bounds(for: cell)
                let a = MKMapPoint(b.min), c = MKMapPoint(b.max)
                let square = MKMapRect(x: min(a.x, c.x), y: min(a.y, c.y),
                                       width: abs(c.x - a.x), height: abs(c.y - a.y))
                // A trail line runs to the neighbouring cell, so pad by at least one cell.
                let side = max(square.width, square.height)
                let reach = SoftFogRenderer.reachPoints(cellPoints: CGFloat(side * Double(zoomScale)),
                                                        minPoints: minPoints)
                let pad = max(side, Double(reach) / Double(zoomScale))
                rect = rect.union(square.insetBy(dx: -pad, dy: -pad))
            }
            return rect
        }

        /// Screen points per map point, the scale MapKit passes to `draw(_:zoomScale:in:)`.
        static func zoomScale(of mapView: MKMapView) -> MKZoomScale? {
            let width = mapView.visibleMapRect.size.width
            guard width > 0, mapView.bounds.width > 0 else { return nil }
            return MKZoomScale(mapView.bounds.width / width)
        }

        /// Pushes a snapshot only when cells or the highlight changed since the last one.
        /// Returns whether it did. A snapshot re-indexes every visited cell, so cells recorded
        /// in the background wait: the scene-phase change on return re-runs `updateUIView`,
        /// which pushes them once.
        @discardableResult
        func refreshFogIfChanged(in phase: ScenePhase) -> Bool {
            guard phase != .background else { return false }
            guard store.visitedCellsCache.count != lastSnapshotCellCount
                || store.recentCellsGeneration != lastRecentCellGeneration
                || currentAppearance != lastAppearance else { return false }
            invalidateFogTiles()
            return true
        }

        /// Removes the current FogOverlay and adds a new one with a fresh snapshot.
        func replaceFogOverlay(mapView: MKMapView) {
            if let old = fogOverlay {
                mapView.removeOverlay(old)
            }
            fogRenderer = nil
            let new = FogOverlay()
            fogOverlay = new
            mapView.addOverlay(new, level: .aboveLabels)
            // lastRenderedCellSize is updated in mapView(_:rendererFor:) when MapKit
            // calls back to create the renderer for the newly added overlay.
        }

        // MARK: - Landmark refresh

        /// Rebuilds pins only if landmark state changed since the last refresh. Returns
        /// whether it did.
        @discardableResult
        func refreshLandmarksIfChanged(in region: MKCoordinateRegion, mapView: MKMapView) -> Bool {
            guard currentLandmarkRenderState != lastLandmarkRenderState else { return false }
            refreshLandmarks(in: region, mapView: mapView)
            return true
        }

        func refreshLandmarks(in region: MKCoordinateRegion, mapView: MKMapView) {
            lastLandmarkRenderState = currentLandmarkRenderState
            let widestSpan = max(region.span.latitudeDelta, region.span.longitudeDelta)
            let landmarks = gridSettings.showLandmarks && widestSpan <= GridMath.maxIngestSpanDegrees
                ? landmarkStore.landmarksForDisplay(in: region) : []
            let wantedIDs = Set(landmarks.map { $0.identifier })
            let removed = landmarkAnnotations.values.filter { !wantedIDs.contains($0.identifier) }
            mapView.removeAnnotations(removed)
            for annotation in removed { landmarkAnnotations.removeValue(forKey: annotation.identifier) }

            var added: [LandmarkAnnotation] = []
            for landmark in landmarks {
                let pin = LandmarkPin(landmark: landmark)
                if let annotation = landmarkAnnotations[pin.identifier] {
                    if annotation.update(pin: pin) {
                        // In-place discovery updates include visible views. Reused/offscreen
                        // views are configured from the latest annotation in viewFor.
                        (mapView.view(for: annotation) as? LandmarkAnnotationView)?.configure(traits: mapView.traitCollection)
                    }
                } else {
                    let annotation = LandmarkAnnotation(pin: pin)
                    landmarkAnnotations[pin.identifier] = annotation
                    added.append(annotation)
                }
            }
            mapView.addAnnotations(added)
        }

        // MARK: - MKMapViewDelegate

        func mapView(_ mapView: MKMapView, didChange mode: MKUserTrackingMode, animated: Bool) {
            if let trackingButton { MapContainerView.updateTrackingButton(trackingButton, mode: mode) }
        }

        func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
            zoomInIfOpened(mapView)
        }

        /// Re-arms the zoom-in each time the app comes to the foreground.
        func sceneChanged(to phase: ScenePhase, mapView: MKMapView) {
            let wasActive = lastScenePhase == .active
            lastScenePhase = phase
            guard phase == .active, !wasActive else { return }
            zoomsInOnNextFix = true
            zoomInIfOpened(mapView)
        }

        /// Zooms to a neighborhood around the user and follows, like the recenter button,
        /// but only while the app is open and the map is zoomed out farther than that.
        func zoomInIfOpened(_ mapView: MKMapView) {
            guard zoomsInOnNextFix, lastScenePhase == .active, mapView.showsUserLocation,
                  let user = mapView.userLocation.location?.coordinate else { return }
            zoomsInOnNextFix = false
            guard MapContainerView.recenterRegion(from: mapView.region, user: user) != nil else { return }
            MapContainerView.recenter(mapView, coordinator: self)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MKUserLocation {
                let identifier = "heading-user-location"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier)
                            as? HeadingUserLocationView)
                    ?? HeadingUserLocationView(annotation: annotation, reuseIdentifier: identifier)
                view.annotation = annotation
                view.isHidden = !gridSettings.showLocationMarker
                view.applyStackingPriority()
                view.setHeading((mapView as? HeadingMapView)?.headingController.heading,
                                mapHeading: mapView.camera.heading)
                return view
            }
            guard annotation is LandmarkAnnotation else { return nil }
            let identifier = LandmarkAnnotationView.reuseID
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier)
                        as? LandmarkAnnotationView)
                ?? LandmarkAnnotationView(annotation: annotation, reuseIdentifier: identifier)
            view.annotation = annotation
            view.configure(traits: mapView.traitCollection)
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard let annotation = view.annotation as? LandmarkAnnotation else { return }
            mapView.deselectAnnotation(annotation, animated: false)
            guard annotation.pin.isDiscovered else { return }
            onLandmarkTapped?(annotation.identifier)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let fogOverlay = overlay as? FogOverlay else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let visited    = store.visitedCellsCache
            let recent     = store.recentCellsCache
            let appearance = currentAppearance
            let renderer = FogOverlayRenderer(overlay: fogOverlay,
                                              snapshot: CellSnapshot(cells: visited, recentCells: recent),
                                              appearance: appearance)
            fogRenderer = renderer
            recordFogPush(visited: visited, recent: recent, appearance: appearance)
            return renderer
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            if followsAfterRecenterZoom {
                followsAfterRecenterZoom = false
                if mapView.showsUserLocation { mapView.setUserTrackingMode(.follow, animated: true) }
            }
            let region = mapView.region

            refreshLandmarks(in: region, mapView: mapView)

            searchService.searchIfNeeded(region: region,
                                        landmarkStore: landmarkStore,
                                        visitedCells: store.visitedCellsCache)
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
            (mapView as? HeadingMapView)?.updateHeadingMarker()
        }
    }
}

/// Isolate landmark dependencies to the map while retaining explicit representable inputs
/// on every supported iOS version. Count-neutral changes also invalidate this child.
struct LandmarkMapView: View {
    @Environment(LandmarkStore.self) private var landmarks
    @Environment(GridSettings.self) private var settings
    var onLandmarkTapped: ((String) -> Void)?
    var navigateTo: MapNavigationTarget?
    var highlightGeneration: UInt64
    var visitedCellCount: Int

    var body: some View {
        MapContainerView(onLandmarkTapped: onLandmarkTapped, navigateTo: navigateTo,
            highlightGeneration: highlightGeneration, visitedCellCount: visitedCellCount,
            landmarkGeneration: landmarks.renderGeneration, showsLandmarks: settings.showLandmarks,
            fogStyle: settings.fogStyle, showsLocationMarker: settings.showLocationMarker,
            boostsVisitedAreas: settings.boostVisitedAreas)
    }
}
