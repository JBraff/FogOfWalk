import XCTest
import MapKit
import SwiftUI
import CoreData
@testable import FogOfWalk

/// The map's tracking button and stats-sheet navigation. Study gating of the button is
/// covered with the rest of the Study map control in `StudyTrackingControlTests`.
///
/// Tests are `async` + `await MainActor.run { }` like the other MapKit tests.
final class MapLocationControlTests: XCTestCase {

    func testRepeatedRecenterTapsOnlyRequestFollow() async {
        await MainActor.run {
            let mapView = TrackingModeRecordingMapView()
            mapView.showsUserLocation = true
            let button = MapContainerView.makeTrackingButton(for: mapView)

            for _ in 0..<3 {
                button.sendActions(for: .touchUpInside)
            }

            XCTAssertEqual(mapView.requestedTrackingModes, [.follow, .follow, .follow])
            XCTAssertEqual(button.accessibilityLabel, "Recenter on my location")
            mapView.setUserTrackingMode(.none, animated: false) // Panning leaves follow.
            button.sendActions(for: .touchUpInside)
            XCTAssertEqual(mapView.requestedTrackingModes.suffix(2), [.none, .follow])
        }
    }

    func testButtonTracksFollowChangesFromRecenterPanningAndStatsNavigation() async {
        await MainActor.run {
            let container = NSPersistentContainer(name: "FogOfWalk")
            let description = NSPersistentStoreDescription()
            description.type = NSInMemoryStoreType
            container.persistentStoreDescriptions = [description]
            container.loadPersistentStores { _, error in XCTAssertNil(error) }
            let coordinator = MapContainerView.Coordinator(
                store: ExplorationStore(container: container), gridSettings: GridSettings(),
                landmarkStore: LandmarkStore(container: container), searchService: LandmarkSearchService())
            let map = FollowStateMapView()
            map.showsUserLocation = true
            let button = MapContainerView.makeTrackingButton(for: map)
            coordinator.trackingButton = button
            map.delegate = coordinator

            @MainActor func assertButton(following: Bool) {
                XCTAssertEqual(button.image(for: .normal),
                               UIImage(systemName: following ? "location.fill" : "location"))
                XCTAssertEqual(button.accessibilityValue,
                               following ? "Following location" : "Not following location")
            }
            assertButton(following: false)
            button.sendActions(for: .touchUpInside)
            XCTAssertEqual(map.userTrackingMode, .follow)
            assertButton(following: true)
            map.setUserTrackingMode(.none, animated: false) // MapKit's pan transition.
            assertButton(following: false)
            button.sendActions(for: .touchUpInside)
            assertButton(following: true)
            MapContainerView.navigate(map, to: MapNavigationTarget(
                center: CLLocationCoordinate2D(latitude: 40, longitude: -74),
                span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)))
            assertButton(following: false)
            map.delegate = nil
        }
    }

    func testRecenterZoomsInOnlyFromFartherThanANeighborhood() async {
        await MainActor.run {
            let user = CLLocationCoordinate2D(latitude: 40.7, longitude: -74)
            let continent = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 45, longitude: -100),
                                               span: MKCoordinateSpan(latitudeDelta: 40, longitudeDelta: 60))
            let region = MapContainerView.recenterRegion(from: continent, user: user)
            XCTAssertEqual(region?.center.latitude ?? 0, user.latitude, accuracy: 1e-9)
            XCTAssertEqual(region?.center.longitude ?? 0, user.longitude, accuracy: 1e-9)
            XCTAssertEqual((region?.span.latitudeDelta ?? 0) * 111_000,
                           MapContainerView.neighborhoodMeters, accuracy: 50)

            // Street level and a tall phone-shaped neighborhood view both keep their zoom.
            for (lat, lon) in [(0.004, 0.003), (0.03, 0.017)] {
                let near = MKCoordinateRegion(center: user,
                                              span: MKCoordinateSpan(latitudeDelta: lat, longitudeDelta: lon))
                XCTAssertNil(MapContainerView.recenterRegion(from: near, user: user))
            }
        }
    }

    func testRecenterFromFarOutZoomsThenFollows() async {
        await MainActor.run {
            let coordinator = makeLandmarkCoordinator()
            let map = RecenterMapView()
            map.showsUserLocation = true
            map.delegate = coordinator
            map.stubRegion = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 45, longitude: -100),
                span: MKCoordinateSpan(latitudeDelta: 40, longitudeDelta: 60))
            let button = MapContainerView.makeTrackingButton(for: map, coordinator: coordinator)

            button.sendActions(for: .touchUpInside)
            XCTAssertEqual(map.stubRegion.center.latitude, 40.7, accuracy: 1e-9)
            XCTAssertEqual(map.userTrackingMode, .none, "Follow waits for the zoom to finish")

            coordinator.mapView(map, regionDidChangeAnimated: true)
            XCTAssertEqual(map.userTrackingMode, .follow)
            XCTAssertFalse(coordinator.followsAfterRecenterZoom)

            // Already close: a later tap only follows, keeping the zoom.
            map.setUserTrackingMode(.none, animated: false)
            let close = map.stubRegion
            button.sendActions(for: .touchUpInside)
            XCTAssertEqual(map.userTrackingMode, .follow)
            XCTAssertEqual(map.stubRegion.span.latitudeDelta, close.span.latitudeDelta)
            map.delegate = nil
        }
    }

    func testOpeningZoomsInAFarOutMapEvenAfterABackgroundLaunch() async {
        await MainActor.run {
            let coordinator = makeLandmarkCoordinator()
            let map = RecenterMapView()
            map.showsUserLocation = true
            map.delegate = coordinator
            map.setUserTrackingMode(.follow, animated: false)
            let countryScale = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 45, longitude: -100),
                span: MKCoordinateSpan(latitudeDelta: 40, longitudeDelta: 60))
            map.stubRegion = countryScale

            // iOS launched the app in the background to record: fixes there change nothing.
            coordinator.sceneChanged(to: .background, mapView: map)
            coordinator.mapView(map, didUpdate: map.userLocation)
            XCTAssertEqual(map.stubRegion.span.latitudeDelta, countryScale.span.latitudeDelta)

            coordinator.sceneChanged(to: .active, mapView: map)
            XCTAssertEqual(map.stubRegion.center.latitude, 40.7, accuracy: 1e-9)
            XCTAssertEqual(map.stubRegion.span.latitudeDelta * 111_000,
                           MapContainerView.neighborhoodMeters, accuracy: 50)
            coordinator.mapView(map, regionDidChangeAnimated: true)
            XCTAssertEqual(map.userTrackingMode, .follow)

            // While open, later fixes keep a zoom the user chose.
            map.stubRegion = countryScale
            coordinator.mapView(map, didUpdate: map.userLocation)
            XCTAssertEqual(map.stubRegion.span.latitudeDelta, countryScale.span.latitudeDelta)

            // Each reopen zooms in again.
            coordinator.sceneChanged(to: .inactive, mapView: map)
            coordinator.sceneChanged(to: .background, mapView: map)
            coordinator.sceneChanged(to: .active, mapView: map)
            XCTAssertEqual(map.stubRegion.center.latitude, 40.7, accuracy: 1e-9)
            map.delegate = nil
        }
    }

    func testOpeningWaitsForAFixAndKeepsANeighborhoodZoom() async {
        await MainActor.run {
            let coordinator = makeLandmarkCoordinator()
            let map = RecenterMapView()
            map.showsUserLocation = true
            map.delegate = coordinator
            map.stubUser.fix = nil
            map.stubRegion = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 45, longitude: -100),
                span: MKCoordinateSpan(latitudeDelta: 40, longitudeDelta: 60))

            coordinator.sceneChanged(to: .active, mapView: map)
            XCTAssertEqual(map.stubRegion.center.latitude, 45)
            map.stubUser.fix = CLLocation(latitude: 40.7, longitude: -74)
            coordinator.mapView(map, didUpdate: map.userLocation)
            XCTAssertEqual(map.stubRegion.center.latitude, 40.7, accuracy: 1e-9)

            // A map already at neighborhood scale or closer is left alone on reopen.
            let street = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 41, longitude: -74),
                span: MKCoordinateSpan(latitudeDelta: 0.004, longitudeDelta: 0.003))
            map.stubRegion = street
            coordinator.sceneChanged(to: .background, mapView: map)
            coordinator.sceneChanged(to: .active, mapView: map)
            XCTAssertEqual(map.stubRegion.center.latitude, street.center.latitude)
            map.delegate = nil
        }
    }

    func testMarkerButtonTogglesTheSavedSettingAndHidesOnlyTheMarker() async {
        await MainActor.run {
            let coordinator = makeLandmarkCoordinator()
            let settings = coordinator.gridSettings
            let button = MapContainerView.makeMarkerButton(settings: settings)
            XCTAssertEqual(button.accessibilityLabel, "Hide my location marker")

            button.sendActions(for: .touchUpInside)
            XCTAssertFalse(settings.showLocationMarker)
            MapContainerView.updateMarkerButton(button, shows: settings.showLocationMarker)
            XCTAssertEqual(button.accessibilityLabel, "Show my location marker")
            XCTAssertEqual(button.image(for: .normal), UIImage(systemName: "eye.slash"))

            // The dot is dequeued hidden, while MapKit keeps the user location for recenter.
            let map = MKMapView()
            map.showsUserLocation = true
            let view = coordinator.mapView(map, viewFor: map.userLocation)
            XCTAssertEqual(view?.isHidden, true)
            XCTAssertTrue(map.showsUserLocation)
            settings.showLocationMarker = true
            XCTAssertEqual(coordinator.mapView(map, viewFor: map.userLocation)?.isHidden, false)
        }
    }

    func testDisabledMapLocationHidesBothLocationButtons() async {
        await MainActor.run {
            let mapView = MKMapView()
            let tracking = MapContainerView.makeTrackingButton(for: mapView)
            let marker = MapContainerView.makeMarkerButton(settings: GridSettings(defaults: nil))
            MapContainerView.applyLocationDisplay(to: mapView, trackingButton: tracking,
                                                  markerButton: marker, enabled: false)
            XCTAssertTrue(tracking.isHidden)
            XCTAssertTrue(marker.isHidden)
            MapContainerView.applyLocationDisplay(to: mapView, trackingButton: tracking,
                                                  markerButton: marker, enabled: true)
            XCTAssertFalse(marker.isHidden)
        }
    }

    func testRecenterDoesNothingWhenMapLocationIsDisabled() async {
        await MainActor.run {
            let mapView = TrackingModeRecordingMapView()
            let button = MapContainerView.makeTrackingButton(for: mapView)
            button.sendActions(for: .touchUpInside)
            XCTAssertTrue(mapView.requestedTrackingModes.isEmpty)
        }
    }

    func testNormalAppShowsTrackingButton() async {
        await MainActor.run {
            let mapView = MKMapView()
            let button  = MapContainerView.makeTrackingButton(for: mapView)

            MapContainerView.applyLocationDisplay(to: mapView, trackingButton: button, enabled: true)

            XCTAssertFalse(button.isHidden)
            XCTAssertTrue(mapView.showsUserLocation)
        }
    }

    /// MapKit's own location request must not keep running while the app is in the
    /// background, and returning must restore the blue dot and the mode the user left.
    func testBackgroundPausesMapLocationAndRestoresTrackingMode() async {
        await MainActor.run {
            let coordinator = makeLandmarkCoordinator()
            for mode in [MKUserTrackingMode.follow, .none] {
                let mapView = FollowStateMapView()
                mapView.showsUserLocation = true
                mapView.userTrackingMode = mode

                MapContainerView.pauseLocationDisplay(true, on: mapView,
                                                      coordinator: coordinator, allowed: true)
                XCTAssertFalse(mapView.showsUserLocation)
                // A repeated background update must not overwrite the remembered mode.
                mapView.userTrackingMode = .none
                MapContainerView.pauseLocationDisplay(true, on: mapView,
                                                      coordinator: coordinator, allowed: true)

                MapContainerView.pauseLocationDisplay(false, on: mapView,
                                                      coordinator: coordinator, allowed: true)
                XCTAssertTrue(mapView.showsUserLocation)
                XCTAssertEqual(mapView.userTrackingMode, mode)
            }
        }
    }

    func testForegroundDoesNotEnableMapLocationThatWasNeverPausedOrIsNoLongerAllowed() async {
        await MainActor.run {
            let coordinator = makeLandmarkCoordinator()
            let mapView = FollowStateMapView()

            // Study OFF: location display was already off, so there is nothing to restore.
            MapContainerView.pauseLocationDisplay(true, on: mapView,
                                                  coordinator: coordinator, allowed: false)
            MapContainerView.pauseLocationDisplay(false, on: mapView,
                                                  coordinator: coordinator, allowed: true)
            XCTAssertFalse(mapView.showsUserLocation)

            // Switched off while the app was away.
            mapView.showsUserLocation = true
            MapContainerView.pauseLocationDisplay(true, on: mapView,
                                                  coordinator: coordinator, allowed: true)
            MapContainerView.pauseLocationDisplay(false, on: mapView,
                                                  coordinator: coordinator, allowed: false)
            XCTAssertFalse(mapView.showsUserLocation)
        }
    }

    /// Cells recorded in the background must not rebuild the whole fog snapshot each time;
    /// one rebuild happens on return.
    func testFogSnapshotWaitsForForeground() async {
        await MainActor.run {
            let coordinator = makeLandmarkCoordinator()
            XCTAssertTrue(coordinator.refreshFogIfChanged(in: .active))
            XCTAssertFalse(coordinator.refreshFogIfChanged(in: .active))

            coordinator.store.addCell(CellID(x: 1, y: 1))
            coordinator.store.addCell(CellID(x: 2, y: 1))
            XCTAssertFalse(coordinator.refreshFogIfChanged(in: .background))
            XCTAssertTrue(coordinator.refreshFogIfChanged(in: .active))
            XCTAssertEqual(coordinator.lastSnapshotCellCount, 2)
            XCTAssertFalse(coordinator.refreshFogIfChanged(in: .inactive))
        }
    }

    /// A stats-sheet jump must stay where it was sent rather than snap back to the user.
    func testNavigationLeavesFollowMode() async {
        await MainActor.run {
            let mapView = TrackingModeRecordingMapView()
            let target = MapNavigationTarget(
                center: CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0060),
                span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05))

            MapContainerView.navigate(mapView, to: target)

            // MapKit can decline follow modes in the simulator without an authorized fix, so
            // check the mode requested before the jump rather than starting from .follow.
            XCTAssertEqual(mapView.requestedTrackingModes, [.none])
            XCTAssertEqual(mapView.userTrackingMode, .none)
        }
    }
}

private final class TrackingModeRecordingMapView: MKMapView {
    private(set) var requestedTrackingModes: [MKUserTrackingMode] = []
    override func setUserTrackingMode(_ mode: MKUserTrackingMode, animated: Bool) {
        requestedTrackingModes.append(mode)
        super.setUserTrackingMode(mode, animated: animated)
    }
}

/// MapKit can decline follow without an authorized location in the simulator. Model its
/// tracking transition and delegate callback explicitly, without relying on a GPS fix.
private final class FollowStateMapView: MKMapView {
    private var mode: MKUserTrackingMode = .none
    override var userTrackingMode: MKUserTrackingMode {
        get { mode }
        set { setUserTrackingMode(newValue, animated: false) }
    }
    override func setUserTrackingMode(_ mode: MKUserTrackingMode, animated: Bool) {
        self.mode = mode
        delegate?.mapView?(self, didChange: mode, animated: animated)
    }
}

/// A map with a known user fix and region, so recenter's zoom can be checked without GPS.
/// Tracking mode is modelled like `FollowStateMapView`.
private final class RecenterMapView: MKMapView {
    var stubRegion = MKCoordinateRegion()
    private var mode: MKUserTrackingMode = .none
    let stubUser = StubUserLocation()

    override var userLocation: MKUserLocation { stubUser }
    override var region: MKCoordinateRegion {
        get { stubRegion }
        set { stubRegion = newValue }
    }
    override func setRegion(_ region: MKCoordinateRegion, animated: Bool) { stubRegion = region }
    override var userTrackingMode: MKUserTrackingMode {
        get { mode }
        set { setUserTrackingMode(newValue, animated: false) }
    }
    override func setUserTrackingMode(_ mode: MKUserTrackingMode, animated: Bool) {
        self.mode = mode
        delegate?.mapView?(self, didChange: mode, animated: animated)
    }
}

private final class StubUserLocation: MKUserLocation {
    var fix: CLLocation? = CLLocation(latitude: 40.7, longitude: -74)
    override var location: CLLocation? { fix }
}
