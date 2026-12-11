import CoreLocation
import Observation
import os

// MARK: - LocationManagerProtocol

protocol LocationManagerProtocol: AnyObject {
    var delegate: CLLocationManagerDelegate? { get set }
    var desiredAccuracy: CLLocationAccuracy { get set }
    var distanceFilter: CLLocationDistance { get set }
    var pausesLocationUpdatesAutomatically: Bool { get set }
    var activityType: CLActivityType { get set }
    var allowsBackgroundLocationUpdates: Bool { get set }
    var authorizationStatus: CLAuthorizationStatus { get }
    func requestAlwaysAuthorization()
    func startUpdatingLocation()
    func stopUpdatingLocation()
    func startMonitoringSignificantLocationChanges()
    func stopMonitoringSignificantLocationChanges()
    /// Shows the blue status-bar indicator while tracking in the background (iOS only).
    func enableBackgroundLocationIndicator()
}

// Default no-op so mocks and non-iOS builds don't need to implement this.
extension LocationManagerProtocol {
    func enableBackgroundLocationIndicator() {}
}

extension CLLocationManager: LocationManagerProtocol {
    func enableBackgroundLocationIndicator() {
        #if os(iOS)
        showsBackgroundLocationIndicator = true
        #endif
    }
}

// MARK: - LocationService

@MainActor
@Observable
final class LocationService: NSObject, CLLocationManagerDelegate {
    private let manager: LocationManagerProtocol
    private let diagnostics: LocationDiagnosticRecording
    private var sessionStartedAt: Date?
    private let defaults: UserDefaults
    let isStudyApp: Bool
    private(set) var isStudyTrackingDisabled: Bool
    static let studyTrackingDisabledKey = "locationStudy.trackingDisabled"
    private var studyResumeStartedAt: Date?
    private var applyMapLocation: ((Bool) -> Void)?
    private let makeStationarySource: @MainActor () -> StationaryLocationSource
    private var stationarySource: StationaryLocationSource?
    private var lastLiveSampleAt: Date?
    private(set) var studyLocationSource: StudyLocationSource
    private(set) var studyStationary: Bool?
    private(set) var studySourceStatus = "Not started"
    /// Normal Fog's Pause When Still switch: track through the live source, which lets iOS
    /// stop locating while the phone is still. Off by default; the Study app ignores it.
    private(set) var pauseWhenStill: Bool
    static let pauseWhenStillKey = "com.fogofwalk.pauseWhenStill"
    /// The live source ended during this launch, so legacy tracking has taken over until the
    /// app next returns to the foreground.
    private var liveSourceFailed = false

    /// Normal Fog keeps the blue dot with either source: the map already drops its own
    /// location request in the background. Study's live arm turns the dot off.
    var usesMapLocation: Bool {
        !isStudyTrackingDisabled && (studyLocationSource == .legacy || !isStudyApp)
    }

    /// What the Pause When Still switch is doing, for Settings. Nil while it is off.
    var pauseWhenStillStatus: String? {
        guard !isStudyApp, pauseWhenStill else { return nil }
        guard studyLocationSource == .liveUpdates else {
            return authorizationStatus == .authorizedAlways
                ? "Unavailable right now. Tracking continuously instead."
                : "Needs Always location permission."
        }
        switch studyStationary {
        case true?:  return "Paused: your phone is still."
        case false?: return "Tracking: your phone is moving."
        case nil:    return "Starting…"
        }
    }
    // Delegate callbacks can arrive before a mode switch and execute afterward.
    // An epoch captured at receipt prevents those callbacks crossing either switch.
    nonisolated private let callbackEpoch = OSAllocatedUnfairLock(initialState: UInt64(0))

    private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    private(set) var currentLocation: CLLocation?
    private(set) var isPaused: Bool = false
    /// True when the user has denied or restricted location permission.
    /// The UI can observe this to show an actionable prompt.
    private(set) var isPermissionDenied: Bool = false
    /// True when the user granted "While Using" but not "Always".
    /// The UI can observe this to prompt the user to upgrade in Settings.
    var needsAlwaysUpgrade: Bool {
        #if os(iOS)
        return authorizationStatus == .authorizedWhenInUse
        #else
        return false
        #endif
    }

    /// The location-permission problem the UI should surface, if any.
    enum PermissionPrompt: Equatable {
        /// Location is denied or restricted: no exploration is recorded at all.
        case denied
        /// While Using only: walks are recorded only while the app is open.
        case upgradeToAlways
    }

    var permissionPrompt: PermissionPrompt? {
        if isPermissionDenied { return .denied }
        if needsAlwaysUpgrade { return .upgradeToAlways }
        return nil
    }

    /// Called on the main actor on every significant location update.
    var onLocationUpdate: ((CLLocation) -> Void)?

    init(
        manager: LocationManagerProtocol = CLLocationManager(),
        diagnostics: LocationDiagnosticRecording? = nil,
        isStudyApp: Bool? = nil,
        defaults: UserDefaults = .standard,
        makeStationarySource: @escaping @MainActor () -> StationaryLocationSource = { LiveStationaryLocationSource() }
    ) {
        self.manager = manager
        self.diagnostics = diagnostics ?? LocationStudyDiagnostics.shared
        self.defaults = defaults
        self.isStudyApp = isStudyApp ?? (Bundle.main.bundleIdentifier == LocationStudyDiagnostics.studyBundleID)
        self.isStudyTrackingDisabled = self.isStudyApp && defaults.bool(forKey: Self.studyTrackingDisabledKey)
        self.studyLocationSource = self.isStudyApp ? StudyLocationSource.selected(in: defaults) : .legacy
        self.pauseWhenStill = !self.isStudyApp && defaults.bool(forKey: Self.pauseWhenStillKey)
        self.makeStationarySource = makeStationarySource
        super.init()
        manager.delegate                           = self
        manager.desiredAccuracy                    = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter                     = 15   // metres
        // Auto-pause combined with `.fitness` lets iOS pause standard location updates
        // whenever it decides the user is stationary, and doesn't reliably resume delivery
        // while the app is backgrounded — updates only restart once the user reopens the
        // app. Disable auto-pause so tracking keeps running continuously in the background.
        manager.pausesLocationUpdatesAutomatically = false
        manager.activityType                       = .fitness
        manager.enableBackgroundLocationIndicator()
        authorizationStatus                        = manager.authorizationStatus
        isPermissionDenied = authorizationStatus == .denied || authorizationStatus == .restricted
        if isStudyTrackingDisabled { stopStudyConsumers() }
    }

    /// Internal stationary diagnostic control. It is unavailable in the normal app
    /// and cannot change arms during a capture. Stop Capture only stops logging.
    @discardableResult
    func setStudyTrackingDisabled(_ disabled: Bool) -> Bool {
        guard isStudyApp, !diagnostics.isCapturing else { return false }
        guard disabled != isStudyTrackingDisabled else { return true }
        callbackEpoch.withLock { $0 &+= 1 }
        isStudyTrackingDisabled = disabled
        defaults.set(disabled, forKey: Self.studyTrackingDisabledKey)
        sessionStartedAt = nil
        currentLocation = nil
        studyResumeStartedAt = disabled ? nil : Date()
        if disabled {
            stopStudyConsumers()
        } else {
            applyMapLocation?(usesMapLocation)
            restartIfAuthorized()
        }
        recordStudyTrackingState()
        return true
    }

    @discardableResult
    func setStudyLocationSource(_ source: StudyLocationSource) -> Bool {
        guard isStudyApp, !diagnostics.isCapturing else { return false }
        guard source != studyLocationSource else { return true }
        stopStudyConsumers()
        studyLocationSource = source
        defaults.set(source.rawValue, forKey: StudyLocationSource.defaultsKey)
        currentLocation = nil
        sessionStartedAt = nil
        studyResumeStartedAt = Date()
        applyMapLocation?(usesMapLocation)
        restartIfAuthorized()
        recordStudyTrackingState()
        return true
    }

    /// Normal Fog's switch. The live source needs Always permission; until it is granted,
    /// the choice is kept and legacy tracking continues.
    func setPauseWhenStill(_ enabled: Bool) {
        guard !isStudyApp, enabled != pauseWhenStill else { return }
        pauseWhenStill = enabled
        defaults.set(enabled, forKey: Self.pauseWhenStillKey)
        restartIfAuthorized()
    }

    /// Normal Fog only: makes the active source match the switch, stopping the other one.
    private func syncSourceWithPauseWhenStill() {
        guard !isStudyApp else { return }
        let wanted: StudyLocationSource =
            pauseWhenStill && !liveSourceFailed && manager.authorizationStatus == .authorizedAlways
            ? .liveUpdates : .legacy
        guard wanted != studyLocationSource else { return }
        // Moving to the live source, `startStationarySource` stops the legacy services.
        if wanted == .legacy {
            stopStudyConsumers()
            isPaused = false
        }
        studyLocationSource = wanted
        sessionStartedAt = nil
    }

    /// Normal Fog is never left without a tracker: legacy takes over until the next return
    /// to the foreground retries the live source.
    private func fallBackToLegacy() {
        liveSourceFailed = true
        startTracking()
    }

    /// A significant-change fix far from the last live sample, while the live source still
    /// reports the phone as still, means the walking resume was missed.
    private func showsMissedResume(_ fix: CLLocation?) -> Bool {
        guard !isStudyApp, studyLocationSource == .liveUpdates, studyStationary == true,
              let fix, let last = currentLocation, fix.timestamp > last.timestamp,
              fix.horizontalAccuracy >= 0 else { return false }
        return fix.distance(from: last) > max(250, fix.horizontalAccuracy)
    }

    /// The map consumer is changed synchronously with the manager, including
    /// maps created/recreated while the persisted control is off.
    func installStudyMapControl(_ apply: @escaping (Bool) -> Void) {
        guard isStudyApp else { return }
        applyMapLocation = apply
        apply(usesMapLocation)
    }

    func recordStudyTrackingState() {
        guard isStudyApp else { return }
        diagnostics.recordLifecycle("study_tracking_state", detail: isStudyTrackingDisabled ? "off" : "on")
        diagnostics.recordLifecycle("study_source", detail: studyLocationSource.rawValue)
        diagnostics.recordLifecycle("study_source_status", detail: studySourceStatus)
        if let studyStationary {
            diagnostics.recordLifecycle("live_stationary_snapshot", detail: "\(studyStationary)")
        }
    }

    private func stopStudyConsumers() {
        callbackEpoch.withLock { $0 &+= 1 }
        stationarySource?.stop()
        stationarySource = nil
        studyStationary = nil
        lastLiveSampleAt = nil
        manager.stopUpdatingLocation()
        manager.stopMonitoringSignificantLocationChanges()
        manager.allowsBackgroundLocationUpdates = false
        applyMapLocation?(false)
        isPaused = true
        studySourceStatus = "Stopped"
        diagnostics.recordLifecycle("study_source_stop", detail: studyLocationSource.rawValue)
    }

    func requestPermissionAndStart() {
        guard !isStudyTrackingDisabled else { return }
        switch manager.authorizationStatus {
        case .notDetermined:
            diagnostics.recordLifecycle("permission_request", detail: "always")
            manager.requestAlwaysAuthorization()
        case .authorizedAlways:
            startTracking()
        #if os(iOS)
        case .authorizedWhenInUse:
            // Request upgrade to Always. Do NOT call startTracking() here — background
            // location updates require Always permission, which isn't granted yet at this
            // point. startTracking() is called from locationManagerDidChangeAuthorization
            // once the user responds to the upgrade prompt.
            diagnostics.recordLifecycle("permission_upgrade_request", detail: "always")
            manager.requestAlwaysAuthorization()
        #endif
        default:
            isPermissionDenied = true
            diagnostics.recordLifecycle("permission_unavailable", detail: "\(manager.authorizationStatus.rawValue)")
        }
    }

    private func startTracking() {
        guard !isStudyTrackingDisabled else { return }
        syncSourceWithPauseWhenStill()
        if studyLocationSource == .liveUpdates {
            startStationarySource()
            return
        }
        if sessionStartedAt == nil { sessionStartedAt = Date() }
        diagnostics.recordLifecycle("tracking_start_or_rearm", detail: "legacy")
        manager.allowsBackgroundLocationUpdates = true
        manager.startMonitoringSignificantLocationChanges()
        manager.startUpdatingLocation()
    }

    private func startStationarySource() {
        guard stationarySource == nil, manager.authorizationStatus == .authorizedAlways else { return }
        // The legacy manager stays the authorization delegate and stops its standard
        // updates. Study also turns MapKit's location off; normal Fog keeps the blue dot
        // while the app is open.
        stopStudyConsumers()
        // Normal Fog keeps the low-power significant-change service so iOS relaunches the
        // app if it is terminated while paused. Its coarse fixes are never recorded; one
        // far from the last live sample triggers the legacy fallback (`showsMissedResume`).
        if !isStudyApp {
            manager.startMonitoringSignificantLocationChanges()
            isPaused = false
        }
        let epoch = callbackEpoch.withLock { $0 }
        sessionStartedAt = Date()
        lastLiveSampleAt = nil
        studySourceStatus = "Waiting for framework update"
        let source = makeStationarySource()
        stationarySource = source
        diagnostics.recordLifecycle("study_source_start", detail: "liveUpdates")
        source.start { [weak self] event in
            self?.receiveLiveEvent(event, epoch: epoch)
        }
    }

    private func receiveLiveEvent(_ event: StationaryLocationEvent, epoch: UInt64) {
        guard !isStudyTrackingDisabled, studyLocationSource == .liveUpdates,
              stationarySource != nil, manager.authorizationStatus == .authorizedAlways,
              epoch == callbackEpoch.withLock({ $0 }) else { return }
        switch event {
        case .ended(let reason):
            diagnostics.recordLifecycle("live_source_ended", detail: reason)
            guard isStudyApp else { return fallBackToLegacy() }
            stopStudyConsumers()
            studySourceStatus = "Source ended — reopen to retry or select Legacy"
        case let .update(location, stationary, blocked, diagnostic):
            let receivedAt = Date()
            if diagnostics.isCapturing {
                diagnostics.recordLifecycle("live_update", detail: "stationary=\(stationary) \(diagnostic)")
            }
            if blocked, !isStudyApp { return fallBackToLegacy() }
            // The sequence delivers about once a second while moving; write observed state
            // only when it changes so views are not invalidated on every update.
            if studyStationary != stationary {
                diagnostics.recordLifecycle("live_stationary", detail: "\(stationary)")
                studyStationary = stationary
                studySourceStatus = stationary ? "Framework reports stationary" : "Framework reports nonstationary"
            }
            if isPaused != stationary { isPaused = stationary }
            guard let location else { return }
            // A cached fix cannot establish walking resume or add old exploration.
            // Do not change the legacy policy or invent locations between samples.
            let age = receivedAt.timeIntervalSince(location.timestamp)
            guard CLLocationCoordinate2DIsValid(location.coordinate),
                  location.horizontalAccuracy.isFinite, location.horizontalAccuracy >= 0,
                  (0...15).contains(age),
                  location.timestamp >= (sessionStartedAt ?? receivedAt),
                  lastLiveSampleAt.map({ location.timestamp > $0 }) ?? true else {
                diagnostics.recordLifecycle("live_sample_suppressed", detail: "invalid_cached_or_out_of_order")
                return
            }
            lastLiveSampleAt = location.timestamp
            diagnostics.recordBatch([location], receivedAt: receivedAt, sessionStartedAt: sessionStartedAt)
            currentLocation = location
            onLocationUpdate?(location)
        }
    }

    /// Why `restartIfAuthorized` ran, recorded so Study captures can tell a launch
    /// (possibly a scene-less background relaunch) from a return to the foreground.
    enum RearmReason: String {
        case launch = "launch_rearm"
        case foreground = "foreground_rearm"
    }

    /// Re-arms already-authorized tracking at launch and when the app returns to the
    /// foreground. This is a safety net for cases where location updates silently stopped
    /// while backgrounded (e.g. a transient `didFailWithError`) without an authorization
    /// change to trigger a restart. Does nothing beyond re-asserting existing "Always"
    /// tracking — never requests permission.
    func restartIfAuthorized(reason: RearmReason = .foreground) {
        guard !isStudyTrackingDisabled else { return }
        guard manager.authorizationStatus == .authorizedAlways else { return }
        diagnostics.recordLifecycle(reason.rawValue, detail: studyLocationSource.rawValue)
        liveSourceFailed = false
        // Legacy re-asserts its updates below. Give normal Fog's live source the same safety
        // net by replacing a sequence that may have stalled while backgrounded.
        if !isStudyApp, reason == .foreground {
            stationarySource?.stop()
            stationarySource = nil
        }
        startTracking()
    }

    // MARK: - CLLocationManagerDelegate
    // Delegate methods are called by the system from any thread, so they must be
    // `nonisolated`. They dispatch back to the main actor to mutate state.

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Read from self.manager (which may be a mock in tests) so the status
            // reflects the injected manager, not the CLLocationManager delegate argument.
            let status = self.manager.authorizationStatus
            self.authorizationStatus = status
            self.diagnostics.recordLifecycle("authorization_change", detail: "\(status.rawValue)")
            guard !self.isStudyTrackingDisabled else {
                self.isPermissionDenied = status == .denied || status == .restricted
                self.stopStudyConsumers()
                return
            }
            // Losing Always returns normal Fog to legacy tracking before the cases below.
            self.syncSourceWithPauseWhenStill()
            switch status {
            case .authorizedAlways:
                self.isPermissionDenied = false
                self.startTracking()
            #if os(iOS)
            case .authorizedWhenInUse:
                if self.studyLocationSource == .liveUpdates {
                    self.stopStudyConsumers()
                    self.isPermissionDenied = false
                    self.manager.requestAlwaysAuthorization()
                    return
                }
                // Foreground-only permission: start updates for now, but do not set
                // allowsBackgroundLocationUpdates (requires Always auth).
                self.isPermissionDenied = false
                if self.sessionStartedAt == nil { self.sessionStartedAt = Date() }
                self.manager.startUpdatingLocation()
                self.manager.startMonitoringSignificantLocationChanges()
                // Request upgrade to Always so iOS shows the "Change to Always Allow?" prompt.
                self.manager.requestAlwaysAuthorization()
            #endif
            case .denied, .restricted:
                if self.isStudyApp { self.stopStudyConsumers() }
                self.isPermissionDenied = true
                self.sessionStartedAt = nil
            default:
                if self.studyLocationSource == .liveUpdates { self.stopStudyConsumers() }
                break
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let receivedAt = Date()
        let epoch = callbackEpoch.withLock { $0 }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if epoch == self.callbackEpoch.withLock({ $0 }), self.showsMissedResume(locations.last) {
                return self.fallBackToLegacy()
            }
            guard !self.isStudyTrackingDisabled,
                  self.studyLocationSource == .legacy,
                  epoch == self.callbackEpoch.withLock({ $0 }) else {
                self.diagnostics.recordLifecycle("study_callback_suppressed", detail: "off_or_previous_arm")
                return
            }
            if let start = self.studyResumeStartedAt,
               let last = locations.last, last.timestamp < start {
                self.diagnostics.recordLifecycle("study_callback_suppressed", detail: "before_resume")
                return
            }
            self.diagnostics.recordBatch(locations, receivedAt: receivedAt,
                                         sessionStartedAt: self.sessionStartedAt)
            guard let location = locations.last else { return }
            self.currentLocation = location
            self.isPaused = false
            self.onLocationUpdate?(location)
        }
    }

    nonisolated func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        let epoch = callbackEpoch.withLock { $0 }
        Task { @MainActor [weak self] in
            guard let self, !self.isStudyTrackingDisabled, self.studyLocationSource == .legacy,
                  epoch == self.callbackEpoch.withLock({ $0 }) else { return }
            self.isPaused = true
            self.diagnostics.recordLifecycle("location_paused", detail: nil)
        }
    }

    nonisolated func locationManagerDidResumeLocationUpdates(_ manager: CLLocationManager) {
        let epoch = callbackEpoch.withLock { $0 }
        Task { @MainActor [weak self] in
            guard let self, !self.isStudyTrackingDisabled, self.studyLocationSource == .legacy,
                  epoch == self.callbackEpoch.withLock({ $0 }) else { return }
            self.isPaused = false
            self.diagnostics.recordLifecycle("location_resumed", detail: nil)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        print("LocationService: \(error.localizedDescription)")
        Task { @MainActor [weak self] in
            guard self?.studyLocationSource == .legacy else { return }
            let nsError = error as NSError
            self?.diagnostics.recordLifecycle(
                "location_error", detail: "\(nsError.domain):\(nsError.code)"
            )
        }
    }
}
