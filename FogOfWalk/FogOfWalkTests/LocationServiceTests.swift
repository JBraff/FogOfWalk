import XCTest
import CoreLocation
@testable import FogOfWalk

// MARK: - MockLocationManager

final class MockLocationManager: LocationManagerProtocol, @unchecked Sendable {
    var delegate: CLLocationManagerDelegate?
    var desiredAccuracy: CLLocationAccuracy = kCLLocationAccuracyBest
    var distanceFilter: CLLocationDistance = kCLDistanceFilterNone
    var pausesLocationUpdatesAutomatically: Bool = true
    var activityType: CLActivityType = .other
    var allowsBackgroundLocationUpdates: Bool = false
    var authorizationStatus: CLAuthorizationStatus = .notDetermined

    private(set) var didCallRequestAlwaysAuthorization = false
    private(set) var didCallStartUpdatingLocation = false
    private(set) var didCallStopUpdatingLocation = false
    private(set) var didCallStartMonitoringSignificantLocationChanges = false
    private(set) var didCallStopMonitoringSignificantLocationChanges = false
    private(set) var didCallEnableBackgroundLocationIndicator = false

    func requestAlwaysAuthorization() { didCallRequestAlwaysAuthorization = true }
    func startUpdatingLocation()      { didCallStartUpdatingLocation = true }
    func stopUpdatingLocation()       { didCallStopUpdatingLocation = true }
    func startMonitoringSignificantLocationChanges() { didCallStartMonitoringSignificantLocationChanges = true }
    func stopMonitoringSignificantLocationChanges()  { didCallStopMonitoringSignificantLocationChanges = true }
    func enableBackgroundLocationIndicator()         { didCallEnableBackgroundLocationIndicator = true }
}

/// Fresh defaults with Pause When Still off, so these tests exercise legacy tracking.
private func legacyDefaults() -> UserDefaults {
    let defaults = UserDefaults(suiteName: "fog-legacy-\(UUID().uuidString)")!
    defaults.set(false, forKey: LocationService.pauseWhenStillKey)
    return defaults
}

// MARK: - Tests

final class LocationServiceTests: XCTestCase {

    // MARK: Initialization

    func testInitConfiguresAutoPauseDisabled() async {
        await MainActor.run {
            let mock = MockLocationManager()
            _ = LocationService(manager: mock, defaults: legacyDefaults())
            XCTAssertFalse(mock.pausesLocationUpdatesAutomatically,
                           "Auto-pause must stay disabled — combined with .fitness, iOS pauses standard " +
                           "updates while stationary and doesn't reliably resume them in the background")
        }
    }

    func testInitEnablesBackgroundLocationIndicator() async {
        await MainActor.run {
            let mock = MockLocationManager()
            _ = LocationService(manager: mock, defaults: legacyDefaults())
            XCTAssertTrue(mock.didCallEnableBackgroundLocationIndicator,
                          "Background indicator keeps iOS from aggressively suspending the location session")
        }
    }

    func testInitSetsDistanceFilterAndAccuracy() async {
        await MainActor.run {
            let mock = MockLocationManager()
            _ = LocationService(manager: mock, defaults: legacyDefaults())
            XCTAssertEqual(mock.distanceFilter, 15)
            XCTAssertEqual(mock.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
        }
    }

    func testInitSetsFitnessActivityType() async {
        await MainActor.run {
            let mock = MockLocationManager()
            _ = LocationService(manager: mock, defaults: legacyDefaults())
            XCTAssertEqual(mock.activityType, .fitness)
        }
    }

    // MARK: requestPermissionAndStart — .notDetermined

    func testRequestPermissionRequestsAlwaysAuthWhenNotDetermined() async {
        await MainActor.run {
            let mock = MockLocationManager()
            mock.authorizationStatus = .notDetermined
            let service = LocationService(manager: mock, defaults: legacyDefaults())
            service.requestPermissionAndStart()
            XCTAssertTrue(mock.didCallRequestAlwaysAuthorization)
            XCTAssertFalse(mock.didCallStartUpdatingLocation,
                           "Should not start updates until authorization is granted")
        }
    }

    // MARK: requestPermissionAndStart — .authorizedAlways

    func testRequestPermissionStartsTrackingWhenAlwaysAuthorized() async {
        await MainActor.run {
            let mock = MockLocationManager()
            mock.authorizationStatus = .authorizedAlways
            let service = LocationService(manager: mock, defaults: legacyDefaults())
            service.requestPermissionAndStart()
            XCTAssertTrue(mock.allowsBackgroundLocationUpdates)
            XCTAssertTrue(mock.didCallStartMonitoringSignificantLocationChanges)
            XCTAssertTrue(mock.didCallStartUpdatingLocation)
        }
    }

    func testStartTrackingRegistersSignificantLocationChanges() async {
        await MainActor.run {
            let mock = MockLocationManager()
            mock.authorizationStatus = .authorizedAlways
            let service = LocationService(manager: mock, defaults: legacyDefaults())
            service.requestPermissionAndStart()
            XCTAssertTrue(mock.didCallStartMonitoringSignificantLocationChanges,
                          "Significant location monitoring allows iOS to relaunch the app after termination")
        }
    }

    // MARK: requestPermissionAndStart — .authorizedWhenInUse

    func testRequestPermissionWhenInUseOnlyRequestsUpgrade() async {
        await MainActor.run {
            let mock = MockLocationManager()
            mock.authorizationStatus = .authorizedWhenInUse
            let service = LocationService(manager: mock, defaults: legacyDefaults())
            service.requestPermissionAndStart()
            // Must request Always upgrade, but NOT call startUpdatingLocation — background
            // location updates crash if enabled before Always auth is granted.
            XCTAssertTrue(mock.didCallRequestAlwaysAuthorization,
                          "Should request Always upgrade from WhenInUse")
            XCTAssertFalse(mock.didCallStartUpdatingLocation,
                           "Must not start background updates before Always auth is granted")
            XCTAssertFalse(mock.allowsBackgroundLocationUpdates,
                           "allowsBackgroundLocationUpdates must not be set with WhenInUse auth")
        }
    }

    // MARK: locationManagerDidChangeAuthorization — .authorizedWhenInUse upgrade

    func testDelegateWhenInUseRequestsAlwaysUpgrade() async {
        let expectation = XCTestExpectation(description: "requestAlwaysAuthorization called on WhenInUse delegate change")
        var capturedMock: MockLocationManager?
        var service: LocationService?

        await MainActor.run {
            let mock = MockLocationManager()
            mock.authorizationStatus = .notDetermined
            capturedMock = mock
            service = LocationService(manager: mock, defaults: legacyDefaults())
            // Simulate user picking "Allow While Using App"
            mock.authorizationStatus = .authorizedWhenInUse
            service?.locationManagerDidChangeAuthorization(CLLocationManager())
        }

        try? await Task.sleep(for: .milliseconds(100))

        await MainActor.run {
            XCTAssertTrue(capturedMock?.didCallRequestAlwaysAuthorization ?? false,
                          "Should request Always upgrade when WhenInUse is granted so iOS shows 'Change to Always Allow?' prompt")
            XCTAssertFalse(service?.isPermissionDenied ?? true,
                           "WhenInUse should not set isPermissionDenied")
            expectation.fulfill()
        }

        await fulfillment(of: [expectation], timeout: 2)
    }

    // MARK: permissionPrompt

    /// Regression: denied permission had no UI at all — the fog silently never lifted.
    /// The prompt must be correct from init, before any delegate callback arrives.
    func testPermissionPromptReflectsAuthorizationAtInit() async {
        await MainActor.run {
            let cases: [(CLAuthorizationStatus, LocationService.PermissionPrompt?)] = [
                (.denied, .denied),
                (.restricted, .denied),
                (.authorizedWhenInUse, .upgradeToAlways),
                (.authorizedAlways, nil),
                (.notDetermined, nil),
            ]
            for (status, expected) in cases {
                let mock = MockLocationManager()
                mock.authorizationStatus = status
                let service = LocationService(manager: mock, isStudyApp: false, defaults: legacyDefaults())
                XCTAssertEqual(service.permissionPrompt, expected, "status \(status.rawValue)")
            }
        }
    }

    func testPermissionPromptClearsWhenAlwaysIsGranted() async {
        var service: LocationService?
        let mock = MockLocationManager()
        await MainActor.run {
            mock.authorizationStatus = .denied
            service = LocationService(manager: mock, isStudyApp: false, defaults: legacyDefaults())
            XCTAssertEqual(service?.permissionPrompt, .denied)
            mock.authorizationStatus = .authorizedAlways
            service?.locationManagerDidChangeAuthorization(CLLocationManager())
        }
        try? await Task.sleep(for: .milliseconds(100))
        await MainActor.run {
            XCTAssertNil(service?.permissionPrompt)
            service = nil
        }
    }

    // MARK: requestPermissionAndStart — .denied / .restricted

    func testPermissionDeniedSetsIsPermissionDenied() async {
        await MainActor.run {
            let mock = MockLocationManager()
            mock.authorizationStatus = .denied
            let service = LocationService(manager: mock, defaults: legacyDefaults())
            service.requestPermissionAndStart()
            XCTAssertTrue(service.isPermissionDenied,
                          "isPermissionDenied should be true when authorization is denied")
        }
    }

    func testPermissionGrantedClearsIsPermissionDenied() async {
        let expectation = XCTestExpectation(description: "isPermissionDenied cleared on grant")
        var service: LocationService?

        await MainActor.run {
            let mock = MockLocationManager()
            mock.authorizationStatus = .denied
            service = LocationService(manager: mock, defaults: legacyDefaults())
            service?.requestPermissionAndStart()
            XCTAssertTrue(service?.isPermissionDenied ?? false)
            // Simulate the user granting Always auth via the prompt.
            mock.authorizationStatus = .authorizedAlways
            service?.locationManagerDidChangeAuthorization(CLLocationManager())
        }

        try? await Task.sleep(for: .milliseconds(100))

        await MainActor.run {
            XCTAssertFalse(service?.isPermissionDenied ?? true,
                           "isPermissionDenied should clear when Always auth is granted")
            expectation.fulfill()
        }

        await fulfillment(of: [expectation], timeout: 2)
    }

    // MARK: Delegate — isPaused

    func testIsPausedBecomesTrue() async {
        let expectation = XCTestExpectation(description: "isPaused becomes true")
        var service: LocationService?

        await MainActor.run {
            let mock = MockLocationManager()
            service = LocationService(manager: mock, defaults: legacyDefaults())
            service?.locationManagerDidPauseLocationUpdates(CLLocationManager())
        }

        try? await Task.sleep(for: .milliseconds(100))

        await MainActor.run {
            XCTAssertTrue(service?.isPaused == true)
            expectation.fulfill()
        }

        await fulfillment(of: [expectation], timeout: 2)
    }

    func testIsPausedClearsOnResume() async {
        let expectation = XCTestExpectation(description: "isPaused becomes false after resume")
        var service: LocationService?

        await MainActor.run {
            let mock = MockLocationManager()
            service = LocationService(manager: mock, defaults: legacyDefaults())
            service?.locationManagerDidPauseLocationUpdates(CLLocationManager())
        }

        try? await Task.sleep(for: .milliseconds(100))

        await MainActor.run {
            service?.locationManagerDidResumeLocationUpdates(CLLocationManager())
        }

        try? await Task.sleep(for: .milliseconds(100))

        await MainActor.run {
            XCTAssertFalse(service?.isPaused == true)
            expectation.fulfill()
        }

        await fulfillment(of: [expectation], timeout: 2)
    }

    // MARK: restartIfAuthorized — foreground re-arm safety net

    func testRestartIfAuthorizedRestartsTrackingWhenAlwaysAuthorized() async {
        await MainActor.run {
            let mock = MockLocationManager()
            mock.authorizationStatus = .authorizedAlways
            let service = LocationService(manager: mock, defaults: legacyDefaults())
            service.restartIfAuthorized(reason: .foreground)
            XCTAssertTrue(mock.allowsBackgroundLocationUpdates)
            XCTAssertTrue(mock.didCallStartMonitoringSignificantLocationChanges)
            XCTAssertTrue(mock.didCallStartUpdatingLocation)
        }
    }

    /// Regression: the launch re-arm (which also runs for scene-less background relaunches)
    /// was logged as `foreground_rearm`, misleading Study lifecycle evidence.
    func testRestartIfAuthorizedRecordsWhyItRan() async {
        await MainActor.run {
            let mock = MockLocationManager()
            mock.authorizationStatus = .authorizedAlways
            let diagnostics = RearmRecordingDiagnostics()
            let service = LocationService(manager: mock, diagnostics: diagnostics, isStudyApp: true,
                                          defaults: UserDefaults(suiteName: "fog-rearm-\(UUID().uuidString)")!)
            service.restartIfAuthorized(reason: .launch)
            service.restartIfAuthorized(reason: .foreground)
            XCTAssertEqual(diagnostics.lifecycle.filter { ["launch_rearm", "foreground_rearm"].contains($0) },
                           ["launch_rearm", "foreground_rearm"])
        }
    }

    func testRestartIfAuthorizedDoesNothingWhenNotAlwaysAuthorized() async {
        await MainActor.run {
            let mock = MockLocationManager()
            mock.authorizationStatus = .authorizedWhenInUse
            let service = LocationService(manager: mock, defaults: legacyDefaults())
            service.restartIfAuthorized(reason: .foreground)
            XCTAssertFalse(mock.didCallStartUpdatingLocation,
                           "Must not start updates or request permission outside of Always authorization")
            XCTAssertFalse(mock.didCallRequestAlwaysAuthorization,
                           "restartIfAuthorized must never prompt for permission")
        }
    }

    // MARK: Delegate — onLocationUpdate

    func testLocationUpdateCallsCallback() async {
        let expectation = XCTestExpectation(description: "onLocationUpdate fires")

        await MainActor.run {
            let mock = MockLocationManager()
            let service = LocationService(manager: mock, defaults: legacyDefaults())
            let target = CLLocation(latitude: 37.7749, longitude: -122.4194)
            service.onLocationUpdate = { location in
                XCTAssertEqual(location.coordinate.latitude,  target.coordinate.latitude,  accuracy: 0.0001)
                XCTAssertEqual(location.coordinate.longitude, target.coordinate.longitude, accuracy: 0.0001)
                expectation.fulfill()
            }
            service.locationManager(CLLocationManager(), didUpdateLocations: [target])
        }

        await fulfillment(of: [expectation], timeout: 2)
    }

    func testLocationBatchStillForwardsOnlyLastSample() async {
        let expectation = XCTestExpectation(description: "last sample forwarded")
        await MainActor.run {
            let service = LocationService(manager: MockLocationManager(), defaults: legacyDefaults())
            let first = CLLocation(latitude: 40, longitude: -74)
            let last = CLLocation(latitude: 41, longitude: -75)
            service.onLocationUpdate = { location in
                XCTAssertEqual(location.coordinate.latitude, last.coordinate.latitude)
                expectation.fulfill()
            }
            service.locationManager(CLLocationManager(), didUpdateLocations: [first, last])
        }
        await fulfillment(of: [expectation], timeout: 2)
    }
}

private final class RearmRecordingDiagnostics: LocationDiagnosticRecording {
    private(set) var lifecycle: [String] = []
    func recordLifecycle(_ name: String, detail: String?) { lifecycle.append(name) }
    func recordBatch(_ locations: [CLLocation], receivedAt: Date, sessionStartedAt: Date?) {}
    func recordDownstream(cell: CellID, isNew: Bool, discoveries: Int, dayRollover: Bool) {}
}
