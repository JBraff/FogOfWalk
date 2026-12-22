import XCTest
import CoreData
import CoreLocation
@testable import FogOfWalk

// Observable services/stores must be created and released in async Task context.
final class StationaryLocationSourceTests: XCTestCase {
    func testNormalIdentityIgnoresPersistedLiveSourceAndRefusesSelection() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, persistedSource: "liveUpdates")
            XCTAssertEqual(h.service.locationSource, .legacy)
            XCTAssertFalse(h.service.setStudyLocationSource(.liveUpdates))
            h.service.requestPermissionAndStart()
            XCTAssertTrue(h.manager.didCallStartUpdatingLocation)
            XCTAssertTrue(h.factory.sources.isEmpty)
            XCTAssertTrue(h.service.usesMapLocation)
        }
    }

    func testAbsentAndUnknownSelectionsKeepLegacyDefault() async {
        await MainActor.run {
            for value in [nil, "future-source"] as [String?] {
                let h = LiveTestHarness(persistedSource: value)
                XCTAssertEqual(h.service.locationSource, .legacy)
                h.service.requestPermissionAndStart()
                XCTAssertTrue(h.manager.didCallStartUpdatingLocation)
                XCTAssertTrue(h.factory.sources.isEmpty)
            }
        }
    }

    func testSelectionStopsLegacyAndMapConsumersAndPersists() async {
        await MainActor.run {
            let h = LiveTestHarness()
            h.service.requestPermissionAndStart()
            var mapEnabled = true
            h.service.installStudyMapControl { mapEnabled = $0 }
            XCTAssertTrue(h.service.setStudyLocationSource(.liveUpdates))
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertTrue(h.manager.didCallStopUpdatingLocation)
            XCTAssertTrue(h.manager.didCallStopMonitoringSignificantLocationChanges)
            XCTAssertFalse(h.manager.allowsBackgroundLocationUpdates)
            XCTAssertFalse(mapEnabled)
            XCTAssertEqual(h.defaults.string(forKey: LocationSource.defaultsKey), "liveUpdates")
            // A replacement map must not start a second location consumer.
            h.service.installStudyMapControl { mapEnabled = $0 }
            XCTAssertFalse(mapEnabled)
            XCTAssertEqual(h.factory.sources.count, 1)
        }
    }

    func testPersistedLiveStartsOnceAcrossLaunchAndForegroundRearm() async {
        await MainActor.run {
            let h = LiveTestHarness(persistedSource: "liveUpdates")
            h.service.restartIfAuthorized(reason: .foreground) // app-init background restoration path
            h.service.requestPermissionAndStart() // SwiftUI task
            h.service.restartIfAuthorized(reason: .foreground)
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertFalse(h.manager.didCallStartUpdatingLocation)
            XCTAssertFalse(h.manager.didCallStartMonitoringSignificantLocationChanges)
        }
    }

    func testPersistedOffPreventsLiveStartupUntilExplicitRestore() async {
        await MainActor.run {
            let h = LiveTestHarness(persistedSource: "liveUpdates", disabled: true)
            h.service.requestPermissionAndStart()
            h.service.restartIfAuthorized(reason: .foreground)
            XCTAssertTrue(h.factory.sources.isEmpty)
            XCTAssertTrue(h.service.setStudyTrackingDisabled(false))
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertFalse(h.service.usesMapLocation)
        }
    }

    func testStationaryStateKeepsSourceAliveAndForegroundDoesNotResetIt() async {
        await MainActor.run {
            let h = LiveTestHarness(persistedSource: "liveUpdates")
            h.service.requestPermissionAndStart()
            XCTAssertNil(h.service.liveStationary)
            h.source.emit(stationary: true)
            XCTAssertEqual(h.service.liveStationary, true)
            XCTAssertTrue(h.service.isPaused)
            XCTAssertEqual(h.source.stops, 0)
            h.service.restartIfAuthorized(reason: .foreground)
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertEqual(h.service.liveStationary, true)
            // A nonstationary event without a fix does not claim fresh delivery.
            h.source.emit(stationary: false)
            XCTAssertFalse(h.service.isPaused)
            XCTAssertNil(h.service.currentLocation)
            XCTAssertTrue(h.diagnostics.batches.isEmpty)
        }
    }

    func testResumedFreshLocationsReachRealExplorationWithoutAMap() async {
        await MainActor.run {
            let h = LiveTestHarness(persistedSource: "liveUpdates")
            let container = makeInMemoryContainer()
            let store = ExplorationStore(container: container)
            let landmarks = LandmarkStore(container: container)
            let recorder = ExplorationRecorder(store: store, landmarks: landmarks, diagnostics: h.diagnostics)
            h.service.onLocationUpdate = { recorder.record($0) }
            h.service.requestPermissionAndStart()
            let departure = sample(latitude: 40)
            h.source.emit(location: departure, stationary: true)
            XCTAssertTrue(h.service.isPaused, "The final stationary fix must not clear the framework state")
            let resumed = sample(latitude: 40.003)
            h.source.emit(location: resumed, stationary: false)
            XCTAssertFalse(h.service.isPaused)
            XCTAssertEqual(h.service.currentLocation, resumed)
            XCTAssertEqual(store.visitedCellsCache, Set([
                GridMath.cellID(for: departure.coordinate), GridMath.cellID(for: resumed.coordinate)
            ]), "Only actual sample cells should be recorded, with no interpolated route")
            XCTAssertEqual(h.diagnostics.downstream.count, 2)
            XCTAssertEqual(h.diagnostics.batches.count, 2)
        }
    }

    func testOldGenerationCannotDeliverOrEndReplacementSource() async {
        await MainActor.run {
            let h = LiveTestHarness(persistedSource: "liveUpdates")
            h.service.requestPermissionAndStart()
            let old = h.source
            h.service.setStudyTrackingDisabled(true)
            XCTAssertEqual(old.stops, 1)
            h.service.setStudyTrackingDisabled(false)
            XCTAssertEqual(h.factory.sources.count, 2)
            old.emit(location: sample(), stationary: true)
            old.handler?(.ended("old error"))
            XCTAssertNil(h.service.currentLocation)
            XCTAssertNil(h.service.liveStationary)
            XCTAssertEqual(h.source.stops, 0)
            h.source.emit(location: sample(), stationary: false)
            XCTAssertEqual(h.diagnostics.batches.count, 1)
        }
    }

    func testSwitchBackToLegacyStopsLiveAndRejectsLateEvents() async {
        await MainActor.run {
            let h = LiveTestHarness(persistedSource: "liveUpdates")
            h.service.requestPermissionAndStart()
            let old = h.source
            var enabled = false
            h.service.installStudyMapControl { enabled = $0 }
            h.service.setStudyLocationSource(.legacy)
            old.emit(location: sample(), stationary: true)
            XCTAssertEqual(old.stops, 1)
            XCTAssertNil(h.service.currentLocation)
            XCTAssertTrue(h.manager.didCallStartUpdatingLocation)
            XCTAssertTrue(h.manager.didCallStartMonitoringSignificantLocationChanges)
            XCTAssertTrue(enabled)
        }
    }

    func testQueuedLegacyCallbacksCannotAlterLiveSource() async {
        let h = await MainActor.run { () -> LiveTestHarness in
            let h = LiveTestHarness()
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample()])
            h.service.locationManagerDidPauseLocationUpdates(CLLocationManager())
            h.service.setStudyLocationSource(.liveUpdates)
            h.source.emit(stationary: false)
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertNil(h.service.currentLocation)
            XCTAssertFalse(h.service.isPaused)
            XCTAssertTrue(h.diagnostics.batches.isEmpty)
            h.source.emit(stationary: true)
            h.service.locationManagerDidResumeLocationUpdates(CLLocationManager())
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run { XCTAssertTrue(h.service.isPaused) }
    }

    func testPermissionRevocationStopsLiveAndGrantCreatesNewGeneration() async {
        let h = await MainActor.run { () -> LiveTestHarness in
            let h = LiveTestHarness(persistedSource: "liveUpdates")
            h.service.requestPermissionAndStart()
            h.manager.authorizationStatus = .denied
            h.service.locationManagerDidChangeAuthorization(CLLocationManager())
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertTrue(h.service.isPermissionDenied)
            XCTAssertEqual(h.source.stops, 1)
            h.source.emit(location: sample(), stationary: false)
            XCTAssertTrue(h.diagnostics.batches.isEmpty)
            h.manager.authorizationStatus = .authorizedAlways
            h.service.locationManagerDidChangeAuthorization(CLLocationManager())
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertFalse(h.service.isPermissionDenied)
            XCTAssertEqual(h.factory.sources.count, 2)
            h.source.emit(location: sample(), stationary: false)
            XCTAssertEqual(h.diagnostics.batches.count, 1)
        }
    }

    func testWhenInUseWaitsForAlwaysWithoutStartingAnyTracker() async {
        let h = await MainActor.run { () -> LiveTestHarness in
            let h = LiveTestHarness(persistedSource: "liveUpdates", status: .authorizedWhenInUse)
            h.service.requestPermissionAndStart()
            h.service.restartIfAuthorized(reason: .foreground)
            h.service.locationManagerDidChangeAuthorization(CLLocationManager())
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertTrue(h.factory.sources.isEmpty)
            XCTAssertTrue(h.manager.didCallRequestAlwaysAuthorization)
            XCTAssertFalse(h.manager.didCallStartUpdatingLocation)
            XCTAssertFalse(h.manager.allowsBackgroundLocationUpdates)
        }
    }

    func testManualOffCancelsLiveAndSuppressesRearmAndLateEvents() async {
        await MainActor.run {
            let h = LiveTestHarness(persistedSource: "liveUpdates")
            h.service.requestPermissionAndStart()
            let source = h.source
            h.service.setStudyTrackingDisabled(true)
            h.service.restartIfAuthorized(reason: .foreground)
            source.emit(location: sample(), stationary: false)
            XCTAssertEqual(source.stops, 1)
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertNil(h.service.currentLocation)
            XCTAssertFalse(h.service.usesMapLocation)
        }
    }

    func testSourceErrorStopsUntilExplicitForegroundRecovery() async {
        await MainActor.run {
            let h = LiveTestHarness(persistedSource: "liveUpdates")
            h.service.requestPermissionAndStart()
            let source = h.source
            source.handler?(.ended("test error"))
            XCTAssertEqual(source.stops, 1)
            XCTAssertTrue(h.service.isPaused)
            XCTAssertTrue(h.service.studySourceStatus.contains("Source ended"))
            XCTAssertFalse(h.manager.didCallStartUpdatingLocation)
            source.emit(location: sample(), stationary: false)
            XCTAssertNil(h.service.currentLocation)
            h.service.restartIfAuthorized(reason: .foreground)
            XCTAssertEqual(h.factory.sources.count, 2)
            h.source.emit(location: sample(), stationary: false)
            XCTAssertNotNil(h.service.currentLocation)
        }
    }

    func testCachedFutureInvalidAndDuplicateSamplesCannotClaimResume() async {
        await MainActor.run {
            let h = LiveTestHarness(persistedSource: "liveUpdates")
            let beforeSession = sample()
            h.service.requestPermissionAndStart()
            for location in [beforeSession, sample(time: Date().addingTimeInterval(-20)),
                             sample(time: Date().addingTimeInterval(20)), sample(accuracy: -1)] {
                h.source.emit(location: location, stationary: false)
            }
            XCTAssertTrue(h.diagnostics.batches.isEmpty)
            let fresh = sample()
            h.source.emit(location: fresh, stationary: false)
            h.source.emit(location: fresh, stationary: false)
            XCTAssertEqual(h.diagnostics.batches.count, 1)
        }
    }

    func testCaptureLocksSourceAndStopLoggingLeavesSourceRunning() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await MainActor.run {
            let h = LiveTestHarness(persistedSource: "liveUpdates")
            let diagnostics = LocationStudyDiagnostics(isStudyApp: true, directoryURL: directory, defaults: h.defaults)
            let service = LocationService(manager: h.manager, diagnostics: diagnostics, isStudyApp: true,
                                          defaults: h.defaults, makeStationarySource: { h.factory.make() })
            service.requestPermissionAndStart()
            h.source.emit(stationary: true)
            try diagnostics.startCapture()
            service.recordStudyTrackingState()
            XCTAssertFalse(service.setStudyLocationSource(.legacy))
            XCTAssertFalse(service.setStudyTrackingDisabled(true))
            h.source.emit(location: sample(), stationary: false)
            diagnostics.stopCapture()
            XCTAssertEqual(h.source.stops, 0)
            XCTAssertEqual(service.locationSource, .liveUpdates)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            let events = try Data(contentsOf: diagnostics.currentFileURL!).split(separator: 0x0A).map {
                try decoder.decode(LocationStudyDiagnostics.Event.self, from: Data($0))
            }
            XCTAssertTrue(events.contains { $0.kind == "capture_start" && $0.detail == "liveUpdates" })
            XCTAssertTrue(events.contains { $0.kind == "live_stationary_snapshot" && $0.detail == "true" })
            XCTAssertTrue(events.contains { $0.kind == "live_stationary" && $0.detail == "false" })
            XCTAssertTrue(events.contains { $0.kind == "batch" && $0.detail == "liveUpdates" })
            service.setStudyTrackingDisabled(true)
        }
    }

    // MARK: Normal Fog: Pause When Still

    func testPauseWhenStillDefaultsOffAndStudyIgnoresIt() async {
        await MainActor.run {
            let normal = LiveTestHarness(isStudyApp: false)
            XCTAssertFalse(normal.service.pauseWhenStill)
            XCTAssertNil(normal.service.pauseWhenStillStatus)
            normal.service.restartIfAuthorized(reason: .launch)
            XCTAssertTrue(normal.manager.didCallStartUpdatingLocation)
            XCTAssertTrue(normal.factory.sources.isEmpty)

            let study = LiveTestHarness(pauseWhenStill: true)
            XCTAssertFalse(study.service.pauseWhenStill)
            study.service.setPauseWhenStill(true)
            study.service.restartIfAuthorized(reason: .launch)
            XCTAssertEqual(study.service.locationSource, .legacy)
            XCTAssertTrue(study.factory.sources.isEmpty)
        }
    }

    func testPersistedPauseWhenStillStartsLiveSourceOnceAndKeepsDotAndRelaunchNet() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            var received: [CLLocation] = []
            h.service.onLocationUpdate = { received.append($0) }
            h.service.restartIfAuthorized(reason: .launch) // scene-less background relaunch
            h.service.requestPermissionAndStart()
            h.service.restartIfAuthorized(reason: .launch)
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertEqual(h.source.stops, 0)
            XCTAssertFalse(h.manager.didCallStartUpdatingLocation, "Standard updates would keep GPS on")
            XCTAssertTrue(h.manager.didCallStartMonitoringSignificantLocationChanges)
            XCTAssertTrue(h.service.usesMapLocation, "Normal Fog keeps the blue dot")
            XCTAssertFalse(h.service.isPaused)
            XCTAssertEqual(h.service.pauseWhenStillStatus, "Starting…")

            h.source.emit(stationary: true)
            XCTAssertTrue(h.service.isPaused)
            let since = h.service.pauseStartedAt?.formatted(date: .omitted, time: .shortened) ?? "?"
            XCTAssertEqual(h.service.pauseWhenStillStatus, "Paused since \(since): your phone is still.")
            let walked = sample()
            h.source.emit(location: walked, stationary: false)
            XCTAssertFalse(h.service.isPaused)
            XCTAssertEqual(received, [walked])
        }
    }

    func testSignificantChangeFixesAreNotRecordedWhilePauseWhenStillIsActive() async {
        let (h, box) = await MainActor.run { () -> (LiveTestHarness, LiveTestBox) in
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            let box = LiveTestBox()
            h.service.onLocationUpdate = { _ in box.count += 1 }
            h.service.requestPermissionAndStart()
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(accuracy: 800)])
            return (h, box)
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(box.count, 0)
            XCTAssertNil(h.service.currentLocation)
        }
    }

    func testPauseWhenStillIsOnByDefaultForNormalFogOnly() async {
        await MainActor.run {
            for isStudyApp in [false, true] {
                let defaults = UserDefaults(suiteName: "fog-pause-default-\(UUID().uuidString)")!
                let service = LocationService(manager: MockLocationManager(), isStudyApp: isStudyApp,
                                              defaults: defaults)
                XCTAssertEqual(service.pauseWhenStill, !isStudyApp)
            }
            let defaults = UserDefaults(suiteName: "fog-pause-off-\(UUID().uuidString)")!
            defaults.set(false, forKey: LocationService.pauseWhenStillKey)
            let service = LocationService(manager: MockLocationManager(), isStudyApp: false, defaults: defaults)
            XCTAssertFalse(service.pauseWhenStill, "A saved choice to turn it off is kept")
        }
    }

    func testRestoringTheDefaultTurnsPauseWhenStillBackOn() async {
        await MainActor.run {
            let defaults = UserDefaults(suiteName: "fog-pause-restore-\(UUID().uuidString)")!
            defaults.set(false, forKey: LocationService.pauseWhenStillKey)
            LocationService.restorePauseWhenStillDefault(in: defaults)
            let service = LocationService(manager: MockLocationManager(), isStudyApp: false, defaults: defaults)
            XCTAssertTrue(service.pauseWhenStill)
        }
    }

    func testPauseWhenStillSwitchChangesSourceBothWaysAndPersists() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false)
            h.service.requestPermissionAndStart()
            XCTAssertTrue(h.factory.sources.isEmpty)

            h.service.setPauseWhenStill(true)
            XCTAssertTrue(h.defaults.bool(forKey: LocationService.pauseWhenStillKey))
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertTrue(h.manager.didCallStopUpdatingLocation)
            h.source.emit(stationary: true)
            let live = h.source

            h.service.setPauseWhenStill(false)
            XCTAssertFalse(h.defaults.bool(forKey: LocationService.pauseWhenStillKey))
            XCTAssertEqual(live.stops, 1)
            XCTAssertTrue(h.manager.allowsBackgroundLocationUpdates)
            XCTAssertFalse(h.service.isPaused, "Legacy tracking never shows Paused")
            XCTAssertNil(h.service.pauseWhenStillStatus)
            live.emit(location: sample(), stationary: false)
            XCTAssertNil(h.service.currentLocation, "A stopped live source cannot deliver")
        }
    }

    func testPauseWhenStillWithoutAlwaysKeepsLegacyUntilAlwaysIsGranted() async {
        let h = await MainActor.run { () -> LiveTestHarness in
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true, status: .authorizedWhenInUse)
            h.service.locationManagerDidChangeAuthorization(CLLocationManager())
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertTrue(h.factory.sources.isEmpty)
            XCTAssertTrue(h.manager.didCallStartUpdatingLocation, "While Using still records in the foreground")
            XCTAssertEqual(h.service.pauseWhenStillStatus,
                           "Needs Always location access. Tracking only while the app is open.")
            XCTAssertTrue(h.service.pauseWhenStillNeedsAlways)
            h.manager.authorizationStatus = .authorizedAlways
            h.service.locationManagerDidChangeAuthorization(CLLocationManager())
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertEqual(h.service.locationSource, .liveUpdates)
            h.manager.authorizationStatus = .authorizedWhenInUse
            h.service.locationManagerDidChangeAuthorization(CLLocationManager())
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.source.stops, 1)
            XCTAssertEqual(h.service.locationSource, .legacy)
            XCTAssertTrue(h.service.pauseWhenStill, "Losing permission does not forget the choice")
        }
    }

    func testForegroundReplacesALiveSourceThatMayHaveStalled() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            let stalled = h.source
            stalled.emit(stationary: true)
            h.clock.uptime += LocationService.foregroundReplacementAge
            h.service.restartIfAuthorized(reason: .foreground)
            XCTAssertEqual(stalled.stops, 1)
            XCTAssertEqual(h.factory.sources.count, 2)
            XCTAssertFalse(h.service.isPaused)
            stalled.emit(location: sample(), stationary: false)
            XCTAssertNil(h.service.currentLocation, "The replaced sequence cannot deliver")
            h.source.emit(location: sample(), stationary: false)
            XCTAssertNotNil(h.service.currentLocation)
        }
    }

    func testColdLaunchKeepsTheLiveSourceThroughTheFirstForeground() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.restartIfAuthorized(reason: .launch)
            h.clock.uptime += 2
            h.service.restartIfAuthorized(reason: .foreground)
            h.service.requestPermissionAndStart()
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertEqual(h.source.stops, 0, "The launch's source must not be replaced moments later")
        }
    }

    func testTurningTheSwitchIsLoggedAsASettingChangeNotAForeground() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false)
            h.service.requestPermissionAndStart()
            h.service.setPauseWhenStill(true)
            h.service.setPauseWhenStill(false)
            XCTAssertEqual(h.diagnostics.lifecycle.filter { ["launch_rearm", "foreground_rearm", "setting_rearm"].contains($0) },
                           ["setting_rearm", "setting_rearm"])
        }
    }

    func testSettingsOffersAlwaysOnlyWhileTheSwitchIsOnUnderWhileUsing() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, status: .authorizedWhenInUse)
            XCTAssertFalse(h.service.pauseWhenStillNeedsAlways)
            h.service.setPauseWhenStill(true)
            XCTAssertTrue(h.service.pauseWhenStillNeedsAlways)
            XCTAssertTrue(h.factory.sources.isEmpty)
            h.service.setPauseWhenStill(false)
            XCTAssertFalse(h.service.pauseWhenStillNeedsAlways)

            let denied = LiveTestHarness(isStudyApp: false, pauseWhenStill: true, status: .denied)
            XCTAssertFalse(denied.service.pauseWhenStillNeedsAlways, "The map banner covers denied access")
        }
    }

    func testBlockedLiveSourceFallsBackToLegacyOnlyInNormalFog() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.source.emit(stationary: false, blocked: true)
            XCTAssertEqual(h.source.stops, 1)
            XCTAssertEqual(h.service.locationSource, .legacy)
            XCTAssertTrue(h.manager.didCallStartUpdatingLocation)

            let study = LiveTestHarness(persistedSource: "liveUpdates")
            study.service.requestPermissionAndStart()
            study.source.emit(stationary: false, blocked: true)
            XCTAssertEqual(study.source.stops, 0)
            XCTAssertEqual(study.service.locationSource, .liveUpdates)
        }
    }

    func testFarSignificantChangeFixWhileStillFallsBackAndLogsTheMissedWalk() async {
        let h = await MainActor.run { () -> LiveTestHarness in
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.source.emit(location: sample(latitude: 40), stationary: true)
            // About 300 m away: within reach of tower jitter.
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.0027, time: Date().addingTimeInterval(1), accuracy: 100)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.service.locationSource, .liveUpdates)
            XCTAssertFalse(h.manager.didCallStartUpdatingLocation)
            // About 560 m away. Its 1 km error radius no longer hides a missed walk.
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.005, time: Date().addingTimeInterval(1), accuracy: 1_000)])
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.source.stops, 1)
            XCTAssertEqual(h.service.locationSource, .legacy)
            XCTAssertTrue(h.manager.didCallStartUpdatingLocation)
            XCTAssertTrue(h.manager.allowsBackgroundLocationUpdates)
            XCTAssertTrue(h.service.missedWalks.isEmpty, "The coarse fix is not a measurement")
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.01, time: Date().addingTimeInterval(2), accuracy: 10)])
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.service.missedWalks.count, 1)
            XCTAssertEqual(h.service.missedWalks.first?.minimumDistance ?? 0, 1_112, accuracy: 5)
            let reloaded = LiveTestHarness(isStudyApp: false, defaults: h.defaults)
            XCTAssertEqual(reloaded.service.recentMissedWalks(), h.service.missedWalks)
        }
    }

    func testJitterFallbackLogsNoWalkWhenThePhoneStayedPut() async {
        let h = await MainActor.run { () -> LiveTestHarness in
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.source.emit(location: sample(latitude: 40), stationary: true)
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.006, time: Date().addingTimeInterval(1), accuracy: 1_500)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.service.locationSource, .legacy)
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.0005, time: Date().addingTimeInterval(2), accuracy: 10)])
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertTrue(h.service.missedWalks.isEmpty)
            XCTAssertNil(h.defaults.data(forKey: LocationService.restingPointKey),
                         "A recorded legacy fix ends the rest")
        }
    }

    func testRelaunchUsesTheSavedRestingPointToCatchAMissedWalk() async {
        let relaunched = await MainActor.run { () -> LiveTestHarness in
            let before = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            before.service.requestPermissionAndStart()
            before.source.emit(location: sample(latitude: 40), stationary: true)
            // iOS terminates the app while it rests, then relaunches it for a significant change.
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true, defaults: before.defaults)
            h.service.restartIfAuthorized(reason: .launch)
            h.source.emit(stationary: true) // A relaunched source can still report the old rest.
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.01, time: Date().addingTimeInterval(1), accuracy: 1_000)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(relaunched.service.locationSource, .legacy)
            XCTAssertTrue(relaunched.manager.didCallStartUpdatingLocation)
            relaunched.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.01, time: Date().addingTimeInterval(2), accuracy: 10)])
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run { XCTAssertEqual(relaunched.service.missedWalks.count, 1) }
    }

    func testLateResumeFarFromTheRestingPointIsLoggedButANormalResumeIsNot() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.source.emit(location: sample(latitude: 40), stationary: true)
            h.source.emit(location: sample(latitude: 40.0003), stationary: false)
            XCTAssertTrue(h.service.missedWalks.isEmpty)

            h.source.emit(location: sample(latitude: 40.001), stationary: true)
            // iOS resumes only once the phone is about 560 m away.
            h.source.emit(location: sample(latitude: 40.006), stationary: false)
            XCTAssertEqual(h.service.missedWalks.count, 1)
            XCTAssertEqual(h.service.missedWalks.first?.minimumDistance ?? 0, 556, accuracy: 5)
            XCTAssertEqual(h.service.locationSource, .liveUpdates)
        }
    }

    func testTurningTheSwitchOffForgetsTheRestingPoint() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.source.emit(location: sample(latitude: 40), stationary: true)
            XCTAssertNotNil(h.defaults.data(forKey: LocationService.restingPointKey))
            h.service.setPauseWhenStill(false)
            XCTAssertNil(h.defaults.data(forKey: LocationService.restingPointKey))
        }
    }

    func testOnlyMissedWalksFromThePastWeekAreShownOrKept() async throws {
        let h = try await MainActor.run { () -> LiveTestHarness in
            let old = MissedWalk(detectedAt: Date().addingTimeInterval(-8 * 24 * 60 * 60), minimumDistance: 900)
            let recent = MissedWalk(detectedAt: Date().addingTimeInterval(-24 * 60 * 60), minimumDistance: 700)
            let data = try JSONEncoder().encode([old, recent])
            let defaults = UserDefaults(suiteName: "fog-live-test-\(UUID().uuidString)")!
            defaults.set(data, forKey: LocationService.missedWalksKey)
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true, defaults: defaults)
            XCTAssertEqual(h.service.recentMissedWalks(), [recent])
            h.service.requestPermissionAndStart()
            h.source.emit(location: sample(latitude: 40), stationary: true)
            h.source.emit(location: sample(latitude: 40.01), stationary: false)
            return h
        }
        await MainActor.run {
            XCTAssertEqual(h.service.missedWalks.count, 2, "Logging a walk drops the one older than a week")
            XCTAssertEqual(h.service.recentMissedWalks().first?.minimumDistance ?? 0, 1_112, accuracy: 5)
        }
    }

    func testPausedTimeCountsOnlyItsWindowAndSurvivesARelaunch() async throws {
        await MainActor.run {
            let hour: TimeInterval = 60 * 60
            let now = Date()
            let pauses = [DateInterval(start: now.addingTimeInterval(-8 * 24 * hour), end: now.addingTimeInterval(-6 * 24 * hour)),
                          DateInterval(start: now.addingTimeInterval(-30 * hour), end: now.addingTimeInterval(-25 * hour)),
                          DateInterval(start: now.addingTimeInterval(-25 * hour), end: now.addingTimeInterval(-22 * hour)),
                          DateInterval(start: now.addingTimeInterval(-3 * hour), end: now.addingTimeInterval(-2 * hour))]
            let defaults = UserDefaults(suiteName: "fog-live-test-\(UUID().uuidString)")!
            defaults.set(try? JSONEncoder().encode(pauses), forKey: LocationService.pausesKey)
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true, defaults: defaults)
            XCTAssertEqual(h.service.pausedDuration(now: now), 3 * hour, accuracy: 1,
                           "Two hours of the straddling pause and the whole recent one")
            XCTAssertEqual(h.service.pausedDuration(inPast: LocationService.pauseRetention, now: now), 33 * hour, accuracy: 1,
                           "The week holds a day of the pause that began eight days ago and all of the others")
            XCTAssertEqual(h.service.pausedDuration(inPast: hour, now: now.addingTimeInterval(-90 * 60)), 30 * 60, accuracy: 1,
                           "An hour-long window catches only the last half hour of the recent pause")

            h.service.requestPermissionAndStart()
            h.source.emit(location: sample(latitude: 40), stationary: true)
            XCTAssertNotNil(h.service.pauseStartedAt)
            XCTAssertTrue(h.service.pauseWhenStillStatus?.hasPrefix("Paused since ") ?? false)
            XCTAssertEqual(h.service.pausedDuration(now: Date().addingTimeInterval(hour)), 3 * hour, accuracy: 1,
                           "An hour later the straddling pause adds one hour, the recent one one, and the current one one")

            // Returning to the foreground replaces the source but continues the pause.
            let started = h.service.pauseStartedAt
            h.clock.uptime += LocationService.foregroundReplacementAge
            h.service.restartIfAuthorized(reason: .foreground)
            XCTAssertEqual(h.factory.sources.count, 2)
            h.source.emit(stationary: true)
            XCTAssertEqual(h.service.pauseStartedAt, started)

            // iOS ends the app while it rests. The relaunched source continues the pause.
            let relaunched = LiveTestHarness(isStudyApp: false, pauseWhenStill: true, defaults: h.defaults)
            relaunched.service.restartIfAuthorized(reason: .launch)
            relaunched.source.emit(stationary: true)
            XCTAssertEqual(relaunched.service.pauseStartedAt, started)
            relaunched.source.emit(stationary: false)
            XCTAssertNil(relaunched.service.pauseStartedAt)
            XCTAssertNil(h.defaults.object(forKey: LocationService.pauseStartedAtKey))
            XCTAssertEqual(relaunched.service.pausedDuration(now: Date().addingTimeInterval(hour)), 2 * hour, accuracy: 1,
                           "Only the closed pauses remain, and the hour-old ones still count")
        }
    }

    @MainActor
    private func dwell(_ h: LiveTestHarness, background: Bool = true, speed: Double = 0) {
        h.service.requestPermissionAndStart()
        h.service.setBackgroundTracking(background)
        h.source.emit(location: sample(), stationary: true)
        slowUpdates(h, seconds: 36, speed: speed)
    }

    @MainActor
    private func slowUpdates(_ h: LiveTestHarness, seconds: Int, speed: Double = 0) {
        for _ in 0..<(seconds / 4) {
            h.clock.uptime += 4
            h.source.emit(location: sample(speed: speed), stationary: false)
        }
    }

    /// Ends the current stretch by its time limit, through a manager callback.
    @MainActor
    private func expireStretch(_ h: LiveTestHarness) async {
        h.clock.uptime += LocationService.lowerAccuracyStretch
        h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(accuracy: 65)])
        try? await Task.sleep(for: .milliseconds(30))
    }

    func testSlowBackgroundDwellAndDeparture() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(h)
            XCTAssertEqual(h.manager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
            XCTAssertTrue(h.manager.allowsBackgroundLocationUpdates)
            XCTAssertTrue(h.manager.didCallStartUpdatingLocation)
            XCTAssertEqual(h.source.stops, 0)
            XCTAssertEqual(h.source.suspensions, 1)
            h.source.emit(location: sample(latitude: 41), stationary: true)
            XCTAssertFalse(h.service.isPaused)
            h.clock.uptime += 12
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(accuracy: 65, speed: 1.1)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertEqual(h.source.starts, 2)
            XCTAssertEqual(h.manager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
            XCTAssertEqual(h.manager.distanceFilter, 15)
            XCTAssertEqual(h.service.trackedDuration()[.lowerAccuracy], 12)
            XCTAssertEqual(h.service.trackedDuration()[.nearRest], 32)
            XCTAssertTrue(h.manager.allowsBackgroundLocationUpdates)
            h.source.emit(location: sample(latitude: 40.003), stationary: false)
            XCTAssertFalse(h.manager.allowsBackgroundLocationUpdates)
            XCTAssertEqual(h.service.missedWalks.count, 1)
            XCTAssertEqual(h.service.currentLocation?.coordinate.latitude, 40.003)
            h.source.emit(stationary: true)
            XCTAssertTrue(h.service.isPaused)
        }
    }

    func testPreciseDriveDepartureClearsFogThroughRecorderCallback() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(h)
            h.service.onLocationUpdate = { fix in
                XCTAssertEqual(fix.coordinate.latitude, 40.001)
            }
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.001, speed: 12)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertEqual(h.source.starts, 2)
            XCTAssertEqual(h.service.currentLocation?.coordinate.latitude, 40.001)
        }
    }

    func testLowerAccuracyExcludesForegroundTravelAndStudy() async {
        await MainActor.run {
            let foreground = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(foreground, background: false)
            let drive = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(drive, speed: 10)
            let study = LiveTestHarness(persistedSource: LocationSource.liveUpdates.rawValue)
            dwell(study)
            for h in [foreground, drive, study] {
                XCTAssertEqual(h.source.stops, 0)
                XCTAssertFalse(h.manager.didCallStartUpdatingLocation)
            }
        }
    }

    func testLowerAccuracyEndsOnForegroundOrSwitchOff() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(h)
            h.service.restartIfAuthorized(reason: .foreground)
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertEqual(h.source.starts, 2)
            XCTAssertEqual(h.manager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
            dwell(h)
            XCTAssertEqual(h.manager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
            h.service.setPauseWhenStill(false)
            XCTAssertEqual(h.service.locationSource, .legacy)
            XCTAssertEqual(h.manager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
            XCTAssertTrue(h.manager.allowsBackgroundLocationUpdates)
        }
    }

    func testLowerAccuracyRechecksForPauseWithoutCallbacks() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true, accuracyDelay: .zero)
            dwell(h)
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.factory.sources.count, 1)
            XCTAssertEqual(h.source.starts, 2)
            slowUpdates(h, seconds: 84)
            XCTAssertEqual(h.source.suspensions, 1, "The check must not be pre-empted")
            h.source.emit(stationary: true)
            XCTAssertNotNil(h.service.pauseStartedAt)
        }
    }

    func testStretchesRepeatWithALongCheckEveryThirdTime() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(h)
            return h
        }
        for stretch in 1...2 {
            await expireStretch(h)
            await MainActor.run {
                XCTAssertEqual(h.source.starts, stretch + 1)
                h.clock.uptime += 46 // A slow first update must not use up the check.
                slowUpdates(h, seconds: 92)
                XCTAssertEqual(h.source.suspensions, stretch, "The live feed must get its whole check")
                slowUpdates(h, seconds: 4)
                XCTAssertEqual(h.source.suspensions, stretch + 1)
            }
        }
        await expireStretch(h)
        await MainActor.run {
            slowUpdates(h, seconds: 600)
            XCTAssertEqual(h.source.suspensions, 3, "The third check leaves time for a slow stationary report")
            XCTAssertEqual(h.service.trackedDuration()[.lowerAccuracy], 3 * LocationService.lowerAccuracyStretch)
            slowUpdates(h, seconds: 4)
            XCTAssertEqual(h.source.suspensions, 4)
        }
        for stretch in 4...5 {
            await expireStretch(h)
            await MainActor.run {
                slowUpdates(h, seconds: 96)
                XCTAssertEqual(h.source.suspensions, stretch + 1)
            }
        }
        await expireStretch(h)
        await MainActor.run {
            slowUpdates(h, seconds: 1_200)
            XCTAssertEqual(h.source.suspensions, 6, "Each long check is longer, so any stationary report can arrive")
            h.source.emit(location: sample(), stationary: true)
            XCTAssertNotNil(h.service.pauseStartedAt)
            slowUpdates(h, seconds: 36)
            XCTAssertEqual(h.source.suspensions, 7, "A pause starts the cycle over")
        }
        await expireStretch(h)
        await MainActor.run {
            slowUpdates(h, seconds: 96)
            XCTAssertEqual(h.source.suspensions, 8, "The first check after a pause is short again")
        }
    }

    func testWaitingForALocationLowersAccuracyOnlyNearRest() async {
        await MainActor.run {
            @MainActor func wait(after latitude: Double, speed: Double = -1) -> LiveTestHarness {
                let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
                h.service.requestPermissionAndStart()
                h.service.setBackgroundTracking(true)
                h.source.emit(location: sample(), stationary: true)
                h.source.emit(location: sample(latitude: latitude, speed: speed), stationary: false)
                for _ in 0..<9 {
                    h.clock.uptime += 4
                    h.source.emit(stationary: false)
                }
                return h
            }
            let indoors = wait(after: 40.0001)
            XCTAssertEqual(indoors.source.suspensions, 1)
            XCTAssertEqual(indoors.manager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
            XCTAssertEqual(wait(after: 40.002).source.suspensions, 0, "Last seen away from rest")
            XCTAssertEqual(wait(after: 40.0001, speed: 1.4).source.suspensions, 0, "Last seen walking")

            let unknown = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            unknown.service.requestPermissionAndStart()
            unknown.service.setBackgroundTracking(true)
            for _ in 0..<12 {
                unknown.clock.uptime += 4
                unknown.source.emit(stationary: false)
            }
            XCTAssertEqual(unknown.source.suspensions, 0, "No fix has placed the phone near rest")
        }
    }

    /// Live updates without a location, for longer than the short check and the dwell.
    @MainActor
    private func waitWithoutFixes(_ h: LiveTestHarness) {
        for _ in 0..<40 {
            h.clock.uptime += 4
            h.source.emit(stationary: false)
        }
    }

    func testAfterADepartureOnlyAFreshNearFixAllowsAnotherStretch() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(h)
            // About 150 m away and too coarse to record.
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.00135, accuracy: 65)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.source.starts, 2)
            waitWithoutFixes(h)
            XCTAssertEqual(h.source.suspensions, 1, "The old fix at the resting spot is out of date")
            h.source.emit(location: sample(), stationary: false)
            waitWithoutFixes(h)
            XCTAssertEqual(h.source.suspensions, 2, "A fresh fix shows the phone is back")
        }
    }

    func testADepartureSeenWhileLiveUpdatesRestartAlsoNeedsAFreshFix() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(h)
            return h
        }
        await expireStretch(h)
        await MainActor.run {
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.00072, accuracy: 40)])
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            waitWithoutFixes(h)
            XCTAssertEqual(h.source.suspensions, 1)
        }
    }

    func testCoarseFixesAreNotADeparture() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(h)
            h.clock.uptime += 35
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(accuracy: 150)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.source.starts, 2)
            waitWithoutFixes(h)
            XCTAssertEqual(h.source.suspensions, 2, "Nothing showed the phone leaving")
        }
    }

    func testBatchedFixesKeepAPreciseDepartureAndRecordItOnce() async {
        // (offset milliseconds, latitude, accuracy), the latitudes recorded, and the final source.
        let near = 40.00072, far = 40.02
        let cases: [([(Double, Double, Double)], [Double], LocationSource)] = [
            ([(-2, near, 10), (-1, near, 100)], [near], .liveUpdates),
            ([(-1, near, 100), (-2, near, 10)], [near], .liveUpdates),
            ([(-2, 40.0014, 65), (-1, 40.0015, 10)], [40.0015], .liveUpdates),
            ([(-2, far, 65), (-1, 40.0201, 10)], [40.0201], .legacy),
            ([(-2, far, 10), (-1, far, 100)], [far], .legacy)
        ]
        for (index, (fixes, expected, source)) in cases.enumerated() {
            let recorded = await MainActor.run { LiveTestLatitudes() }
            let h = await MainActor.run {
                let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
                dwell(h)
                XCTAssertEqual(h.source.suspensions, 1)
                h.service.onLocationUpdate = { recorded.values.append($0.coordinate.latitude) }
                return h
            }
            // The batch must be newer than the fix that began the stretch.
            try? await Task.sleep(for: .milliseconds(30))
            await MainActor.run {
                let now = Date()
                let batch = fixes.map { sample(latitude: $0.1, time: now.addingTimeInterval($0.0 / 1_000), accuracy: $0.2) }
                h.service.locationManager(CLLocationManager(), didUpdateLocations: batch)
                h.service.locationManager(CLLocationManager(), didUpdateLocations: batch)
            }
            try? await Task.sleep(for: .milliseconds(30))
            await MainActor.run {
                XCTAssertEqual(recorded.values, expected, "Case \(index)")
                XCTAssertEqual(h.service.locationSource, source, "Case \(index)")
                if source == .liveUpdates { XCTAssertEqual(h.source.starts, 2, "Case \(index)") }
            }
        }
    }

    func testAStretchBegunWithoutAFreshFixLogsNoMissedWalk() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.service.setBackgroundTracking(true)
            h.source.emit(location: sample(), stationary: true)
            h.source.emit(location: sample(), stationary: false)
            for _ in 0..<9 {
                h.clock.uptime += 4
                h.source.emit(stationary: false)
            }
            XCTAssertEqual(h.source.suspensions, 1)
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(latitude: 40.02)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.service.locationSource, .legacy, "It still triggers the fallback")
            XCTAssertTrue(h.service.missedWalks.isEmpty, "The phone may have left before the stretch began")
        }
    }

    func testFixesTooCoarseToShowADepartureEndTheStretch() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(h)
            return h
        }
        for (accuracy, seconds) in [(1000.0, 20.0), (65, 5), (1000, 20)] {
            await MainActor.run {
                h.clock.uptime += seconds
                h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(accuracy: accuracy)])
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        await MainActor.run {
            XCTAssertEqual(h.source.starts, 1, "A usable fix restarts the allowance")
            h.clock.uptime += 15
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(accuracy: 1000)])
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run { XCTAssertEqual(h.source.starts, 2) }
    }

    func testLowerAccuracyIgnoresCachedFixesAndUncertainDisplacement() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(h)
            for fix in [sample(latitude: 41, time: Date().addingTimeInterval(-1)),
                        sample(latitude: 41, time: Date().addingTimeInterval(-60)),
                        sample(latitude: 40.00045, accuracy: 65),
                        sample(latitude: 40.006, accuracy: 1000)] {
                h.service.locationManager(CLLocationManager(), didUpdateLocations: [fix])
            }
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.manager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
            XCTAssertEqual(h.source.starts, 1)
            XCTAssertEqual(h.service.locationSource, .liveUpdates)
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.0007, accuracy: 65)])
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run { XCTAssertEqual(h.source.starts, 2) }
    }

    func testPreciseExitAnchorsFixlessPauseAndTimeSavesAtPause() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(h)
            h.clock.uptime += LocationService.lowerAccuracyStretch
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(speed: 0)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            let key = LocationService.trackedTimeKey
            @MainActor func savedSeconds(_ data: Data?) -> Double {
                guard let data, let saved = try? JSONDecoder().decode(TrackedTime.self, from: data) else { return -1 }
                return saved.totals()[.lowerAccuracy] ?? 0
            }
            h.source.emit(stationary: true)
            XCTAssertEqual(savedSeconds(h.defaults.data(forKey: key)), LocationService.lowerAccuracyStretch)
            h.source.emit(location: sample(latitude: 40.003), stationary: false)
            XCTAssertEqual(h.service.missedWalks.count, 1)
        }
    }

    func testSignificantChangeRecoversStalledHandoffBeforeFirstLiveUpdate() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(h)
            h.service.setBackgroundTracking(false)
            XCTAssertTrue(h.manager.allowsBackgroundLocationUpdates)
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.006, accuracy: 50)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.service.locationSource, .legacy)
            XCTAssertTrue(h.manager.allowsBackgroundLocationUpdates)
            XCTAssertEqual(h.source.stops, 1)
        }
    }

    func testSignificantChangeStillTriggersFallbackDuringLowerAccuracy() async {
        let h = await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            dwell(h)
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.006, accuracy: 120)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.service.locationSource, .legacy)
            XCTAssertEqual(h.source.stops, 1)
            XCTAssertTrue(h.manager.allowsBackgroundLocationUpdates)
            XCTAssertEqual(h.manager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
        }
    }

    func testTrackedTimeSplitsUnpausedTrackingByWhatThePhoneWasDoing() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.source.emit(location: sample(latitude: 40), stationary: true)
            h.clock.uptime += 3_600
            h.source.emit(location: sample(latitude: 40.0001), stationary: false)
            XCTAssertTrue(h.service.trackedDuration().values.allSatisfy { $0 == 0 }, "The pause is not tracking time")
            h.clock.uptime += 10
            h.source.emit(location: sample(latitude: 40.0005, speed: 15), stationary: false)
            h.clock.uptime += 20
            h.source.emit(location: sample(latitude: 40.01, speed: 1.4), stationary: false)
            h.clock.uptime += 5
            h.source.emit(location: sample(latitude: 40.02, speed: 15), stationary: false)
            h.clock.uptime += 7
            h.source.emit(stationary: false)
            h.clock.uptime += 3
            h.source.emit(location: sample(latitude: 40.02, time: Date().addingTimeInterval(-60)), stationary: false)
            h.clock.uptime += LocationService.trackedGapLimit + 1
            h.source.emit(location: sample(latitude: 40.03, speed: 15), stationary: false)
            h.clock.uptime += 4
            h.source.emit(location: sample(latitude: 40.03, speed: 0), stationary: true)
            h.clock.uptime += 2
            h.source.emit(location: sample(latitude: 40.0301), stationary: false)

            let tracked = h.service.trackedDuration()
            XCTAssertEqual(tracked[.nearRest] ?? 0, 10, accuracy: 0.001, "Within 100 m of the resting spot, whatever the speed")
            XCTAssertEqual(tracked[.walkingPace] ?? 0, 20, accuracy: 0.001)
            XCTAssertEqual(tracked[.faster] ?? 0, 5, accuracy: 0.001, "The longer gap and the fix that began a pause add nothing")
            XCTAssertEqual(tracked[.noFix] ?? 0, 10, accuracy: 0.001, "A missing fix and a cached one")

            // The pause saved it, so a relaunch keeps it, along with where the phone last rested.
            let relaunched = LiveTestHarness(isStudyApp: false, pauseWhenStill: true, defaults: h.defaults)
            XCTAssertEqual(relaunched.service.trackedDuration(), tracked)
            relaunched.service.requestPermissionAndStart()
            relaunched.source.emit(location: sample(latitude: 40.0301), stationary: false)
            relaunched.clock.uptime += 10
            relaunched.source.emit(location: sample(latitude: 40.0302), stationary: false)
            relaunched.clock.uptime += 5
            relaunched.source.emit(location: sample(latitude: 40.0315, accuracy: 300), stationary: false)
            XCTAssertEqual(relaunched.service.trackedDuration()[.nearRest] ?? 0, 25, accuracy: 0.001,
                           "A coarse fix whose error radius reaches the resting spot is still near it")
            XCTAssertEqual(relaunched.service.trackedDuration()[.walkingPace] ?? 0, 20, accuracy: 0.001)

            let study = LiveTestHarness(persistedSource: "liveUpdates")
            study.service.requestPermissionAndStart()
            study.source.emit(location: sample(latitude: 40), stationary: false)
            study.clock.uptime += 10
            study.source.emit(location: sample(latitude: 40), stationary: false)
            XCTAssertTrue(study.service.trackedDuration().isEmpty, "Study keeps no tracked time")
            XCTAssertNil(study.defaults.data(forKey: LocationService.trackedTimeKey))
        }
    }

    func testTrackedTimeIsSavedOnceAMinuteWhileMoving() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            @MainActor func saved() -> TimeInterval {
                LiveTestHarness(isStudyApp: false, pauseWhenStill: true, defaults: h.defaults)
                    .service.trackedDuration()[.walkingPace] ?? 0
            }
            h.source.emit(location: sample(), stationary: false)
            for _ in 0..<3 {
                h.clock.uptime += 25
                h.source.emit(location: sample(), stationary: false)
            }
            XCTAssertEqual(saved(), 25, accuracy: 0.001, "The first count is saved, and the next two wait")
            h.clock.uptime += 25
            h.source.emit(location: sample(), stationary: false)
            XCTAssertEqual(saved(), 100, accuracy: 0.001)
        }
    }

    func testLegacyFixesCountAsTrackedTimeAndTurningTheSwitchOffForgetsTheRestingSpot() async {
        let h = await MainActor.run { () -> LiveTestHarness in
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.source.emit(location: sample(latitude: 40), stationary: true)
            h.service.setPauseWhenStill(false)
            XCTAssertEqual(h.service.locationSource, .legacy)
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(latitude: 40)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            h.clock.uptime += 12
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(latitude: 40)])
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            let tracked = h.service.trackedDuration()
            XCTAssertEqual(tracked[.walkingPace] ?? 0, 12, accuracy: 0.001)
            XCTAssertEqual(tracked[.nearRest] ?? 0, 0, accuracy: 0.001, "Nothing reports the phone still with the switch off")
        }
    }

    func testMovingOrTurningTheSwitchOffEndsThePause() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.source.emit(stationary: true)
            h.source.emit(stationary: false)
            XCTAssertNil(h.service.pauseStartedAt)
            h.source.emit(stationary: true)
            h.service.setPauseWhenStill(false)
            XCTAssertNil(h.service.pauseStartedAt)
            XCTAssertNotNil(h.defaults.data(forKey: LocationService.pausesKey))
            XCTAssertEqual(h.service.pausedDuration(now: Date().addingTimeInterval(60)), 0, accuracy: 1)

            let study = LiveTestHarness(persistedSource: "liveUpdates")
            study.service.requestPermissionAndStart()
            study.source.emit(stationary: true)
            XCTAssertNil(study.service.pauseStartedAt, "Study keeps no pause history")
        }
    }

    func testARelaunchWithoutAlwaysEndsThePauseLeftOpen() async {
        let legacy = await MainActor.run { () -> LiveTestHarness in
            let before = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            before.service.requestPermissionAndStart()
            before.source.emit(stationary: true)
            let legacy = LiveTestHarness(isStudyApp: false, pauseWhenStill: true,
                                         status: .authorizedWhenInUse, defaults: before.defaults)
            XCTAssertNotNil(legacy.service.pauseStartedAt)
            legacy.service.locationManagerDidChangeAuthorization(CLLocationManager())
            return legacy
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(legacy.service.locationSource, .legacy)
            XCTAssertNil(legacy.service.pauseStartedAt)
            XCTAssertNil(legacy.defaults.object(forKey: LocationService.pauseStartedAtKey))
        }
    }

    func testFallbackRetriesTheLiveSourceOnceThePhoneStaysPut() async {
        let h = await MainActor.run { () -> LiveTestHarness in
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true, retryDelay: .milliseconds(500))
            h.service.requestPermissionAndStart()
            h.source.emit(stationary: false, blocked: true)
            XCTAssertEqual(h.service.locationSource, .legacy)
            return h
        }
        try? await Task.sleep(for: .milliseconds(200))
        await MainActor.run {
            // Movement restarts the wait.
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(latitude: 40.01)])
        }
        try? await Task.sleep(for: .milliseconds(350))
        await MainActor.run {
            XCTAssertEqual(h.service.locationSource, .legacy)
            XCTAssertEqual(h.factory.sources.count, 1)
        }
        try? await Task.sleep(for: .milliseconds(450))
        await MainActor.run {
            XCTAssertEqual(h.factory.sources.count, 2)
            XCTAssertEqual(h.service.locationSource, .liveUpdates)
            // The retried source keeps the safety net: a far coarse fix falls back again.
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.02, time: Date().addingTimeInterval(1), accuracy: 1_000)])
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run { XCTAssertEqual(h.service.locationSource, .legacy) }
    }

    func testARetriedSourceLogsNoMissedWalkUntilItReportsThePhoneStill() async {
        let (moving, still) = await MainActor.run { () -> (LiveTestHarness, LiveTestHarness) in
            let pair = (LiveTestHarness(isStudyApp: false, pauseWhenStill: true, retryDelay: .milliseconds(100)),
                        LiveTestHarness(isStudyApp: false, pauseWhenStill: true, retryDelay: .milliseconds(100)))
            for h in [pair.0, pair.1] {
                h.service.requestPermissionAndStart()
                h.source.emit(stationary: false, blocked: true)
                // The last accurate legacy fix, then none for the retry delay, as underground.
                h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(latitude: 40)])
            }
            return pair
        }
        try? await Task.sleep(for: .milliseconds(500))
        await MainActor.run {
            XCTAssertEqual(moving.service.locationSource, .liveUpdates)
            // Stopped at a platform with no fix, then surfacing far away.
            moving.source.emit(stationary: true)
            moving.source.emit(location: sample(latitude: 40.01), stationary: false)
            XCTAssertTrue(moving.service.missedWalks.isEmpty, "The retry only assumed the phone was still")

            // Once the live source reports the phone still with a fresh fix, a later miss is logged.
            still.source.emit(location: sample(latitude: 40), stationary: true)
            still.source.emit(location: sample(latitude: 40.01), stationary: false)
            XCTAssertEqual(still.service.missedWalks.count, 1)
        }
    }

    func testARestingPointFromBeforeARestartArmsTheFallbackButLogsNoWalk() async {
        let h = await MainActor.run { () -> LiveTestHarness in
            let before = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            before.clock.uptime = 60 * 60 // The phone started an hour ago.
            before.service.requestPermissionAndStart()
            before.source.emit(location: sample(latitude: 40), stationary: true)
            // The phone restarts later, so its uptime is 0, and iOS relaunches the app.
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true, defaults: before.defaults)
            h.service.restartIfAuthorized(reason: .launch)
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.01, time: Date().addingTimeInterval(1), accuracy: 1_000)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.service.locationSource, .legacy, "The safety net stays armed")
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.01, time: Date().addingTimeInterval(2), accuracy: 10)])
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run { XCTAssertTrue(h.service.missedWalks.isEmpty, "Nothing tracked while the phone was off") }
    }

    func testLosingAlwaysStopsTheRestingPointLoggingAWalk() async {
        let h = await MainActor.run { () -> LiveTestHarness in
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.source.emit(location: sample(latitude: 40), stationary: true)
            h.manager.authorizationStatus = .authorizedWhenInUse
            h.service.locationManagerDidChangeAuthorization(CLLocationManager())
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [sample(latitude: 40.01)])
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run { XCTAssertTrue(h.service.missedWalks.isEmpty) }
    }

    func testAnOnTimeResumeAtDrivingSpeedIsNotLoggedButAMissedDriveIs() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.source.emit(location: sample(latitude: 40), stationary: true)
            // About 330 m away by the first fix of an on-time resume at the start of a drive.
            h.source.emit(location: sample(latitude: 40.003, speed: 12), stationary: false)
            XCTAssertTrue(h.service.missedWalks.isEmpty)

            // iOS resumes only partway through a drive, about 5.5 km away.
            h.source.emit(location: sample(latitude: 40.003), stationary: true)
            h.source.emit(location: sample(latitude: 40.053, speed: 25), stationary: false)
            XCTAssertEqual(h.service.missedWalks.count, 1, "A missed drive counts")

            h.source.emit(location: sample(latitude: 40.053), stationary: true)
            h.source.emit(location: sample(latitude: 40.056, speed: 1.4), stationary: false)
            XCTAssertEqual(h.service.missedWalks.count, 2, "A walking-pace fix 330 m away counts")
        }
    }

    func testAMissedDriveFoundByTheFallbackIsLoggedAtAnySpeed() async {
        let h = await MainActor.run { () -> LiveTestHarness in
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.source.emit(location: sample(latitude: 40), stationary: true)
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.01, time: Date().addingTimeInterval(1), accuracy: 1_000)])
            return h
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run {
            XCTAssertEqual(h.service.locationSource, .legacy)
            // About 2 km away at motorway speed: less than a minute of travel, but the live
            // source never resumed, so this is no on-time resume.
            h.service.locationManager(CLLocationManager(), didUpdateLocations: [
                sample(latitude: 40.018, time: Date().addingTimeInterval(2), accuracy: 10, speed: 35)])
        }
        try? await Task.sleep(for: .milliseconds(30))
        await MainActor.run { XCTAssertEqual(h.service.missedWalks.count, 1) }
    }

    func testARestReportedAfterAForegroundReplacementStillLogsAMissedWalk() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            h.source.emit(location: sample(latitude: 40), stationary: false)
            h.clock.uptime += LocationService.foregroundReplacementAge
            h.service.restartIfAuthorized(reason: .foreground)
            // The new source reports the phone still before delivering a fix of its own.
            h.source.emit(stationary: true)
            h.source.emit(location: sample(latitude: 40.01), stationary: false)
            XCTAssertEqual(h.service.missedWalks.count, 1, "The live source recorded the rest")
        }
    }

    func testEndedLiveSourceFallsBackToLegacyAndForegroundRetries() async {
        await MainActor.run {
            let h = LiveTestHarness(isStudyApp: false, pauseWhenStill: true)
            h.service.requestPermissionAndStart()
            let failed = h.source
            failed.handler?(.ended("test error"))
            XCTAssertEqual(failed.stops, 1)
            XCTAssertEqual(h.service.locationSource, .legacy)
            XCTAssertTrue(h.manager.didCallStartUpdatingLocation, "A failed source must not stop recording")
            XCTAssertTrue(h.manager.allowsBackgroundLocationUpdates)
            XCTAssertEqual(h.service.pauseWhenStillStatus, "Unavailable right now. Tracking continuously instead.")
            XCTAssertEqual(h.factory.sources.count, 1)

            h.service.restartIfAuthorized(reason: .foreground)
            XCTAssertEqual(h.factory.sources.count, 2)
            XCTAssertEqual(h.service.locationSource, .liveUpdates)
        }
    }

    private func makeInMemoryContainer() -> NSPersistentContainer {
        let container = NSPersistentContainer(name: "FogOfWalk")
        let description = NSPersistentStoreDescription()
        description.type = NSInMemoryStoreType
        container.persistentStoreDescriptions = [description]
        container.loadPersistentStores { _, error in
            if let error { XCTFail("In-memory store failed: \(error)") }
        }
        return container
    }

    private func sample(latitude: Double = 40, time: Date = Date(), accuracy: Double = 5,
                        speed: Double = -1) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: -74),
                   altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                   course: -1, speed: speed, timestamp: time)
    }
}

@MainActor
private final class LiveTestHarness {
    let manager = MockLocationManager()
    let factory = LiveTestSourceFactory()
    let diagnostics = LiveTestDiagnostics()
    let defaults: UserDefaults
    let clock = LiveTestClock()
    let service: LocationService
    var source: LiveTestSource { factory.sources.last! }

    init(isStudyApp: Bool = true, persistedSource: String? = nil, disabled: Bool = false,
         pauseWhenStill: Bool = false, status: CLAuthorizationStatus = .authorizedAlways,
         defaults: UserDefaults? = nil, accuracyDelay: Duration = .seconds(300), retryDelay: Duration = .seconds(300)) {
        self.defaults = defaults ?? UserDefaults(suiteName: "fog-live-test-\(UUID().uuidString)")!
        let defaults = self.defaults
        defaults.set(persistedSource, forKey: LocationSource.defaultsKey)
        defaults.set(disabled, forKey: LocationService.studyTrackingDisabledKey)
        defaults.set(pauseWhenStill, forKey: LocationService.pauseWhenStillKey)
        manager.authorizationStatus = status
        let factory = self.factory
        let clock = self.clock
        service = LocationService(manager: manager, diagnostics: diagnostics, isStudyApp: isStudyApp,
                                  defaults: defaults, accuracyRetryDelay: accuracyDelay, fallbackRetryDelay: retryDelay,
                                  uptime: { clock.uptime }, makeStationarySource: { factory.make() })
    }
}

@MainActor
private final class LiveTestClock {
    var uptime: TimeInterval = 0
}

@MainActor
private final class LiveTestLatitudes {
    var values: [Double] = []
}

@MainActor
private final class LiveTestBox {
    var count = 0
}

@MainActor
private final class LiveTestSourceFactory {
    var sources: [LiveTestSource] = []
    func make() -> LiveTestSource {
        let source = LiveTestSource()
        sources.append(source)
        return source
    }
}

@MainActor
private final class LiveTestSource: StationaryLocationSource {
    var handler: (@MainActor (StationaryLocationEvent) -> Void)?
    var stops = 0
    var starts = 0
    var suspensions = 0
    func suspendUpdates() { suspensions += 1 }
    func start(_ receive: @escaping @MainActor (StationaryLocationEvent) -> Void) {
        starts += 1
        handler = receive
    }
    func stop() { stops += 1 } // Retain callback to model late native deliveries.
    func emit(location: CLLocation? = nil, stationary: Bool, blocked: Bool = false) {
        handler?(.update(location: location, stationary: stationary, blocked: blocked, diagnostic: "test"))
    }
}

@MainActor
private final class LiveTestDiagnostics: LocationDiagnosticRecording {
    var isCapturing = false
    var batches: [[CLLocation]] = []
    var downstream: [CellID] = []
    var lifecycle: [String] = []
    func recordLifecycle(_ name: String, detail: String?) { lifecycle.append(name) }
    func recordBatch(_ locations: [CLLocation], receivedAt: Date, sessionStartedAt: Date?) { batches.append(locations) }
    func recordDownstream(cell: CellID, isNew: Bool, discoveries: Int, dayRollover: Bool) { downstream.append(cell) }
}
