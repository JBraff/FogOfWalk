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

// MARK: - Missed walks

/// A walk Pause When Still missed: iOS did not start locating again, and legacy tracking
/// took over. The distance is a straight line from where the phone rested to the first
/// accurate fix afterward, so the walk was at least this long.
struct MissedWalk: Codable, Equatable, Identifiable {
    let detectedAt: Date
    let minimumDistance: CLLocationDistance
    var id: Date { detectedAt }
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
    @ObservationIgnored private var inBackground = false
    /// Lower-accuracy stretches since the live source last reported the phone still.
    @ObservationIgnored private var stretchesSinceRest = 0
    /// Until this uptime the live source runs uninterrupted, so it can report the phone still.
    @ObservationIgnored private var checkEndsAt: TimeInterval?
    @ObservationIgnored private var awaitingLiveUpdate = false
    @ObservationIgnored private var nearSince: TimeInterval?
    private struct LowerAccuracyStretch {
        let uptime: TimeInterval
        let anchor: CLLocation
        /// When a fix last was accurate enough to show a departure.
        var judgedAt: TimeInterval
    }
    @ObservationIgnored private var lowerAccuracyStart: LowerAccuracyStretch?
    @ObservationIgnored private var accuracyRetry: Task<Void, Never>?
    private let accuracyRetryDelay: Duration
    /// How long the phone must seem to stay near its resting spot before accuracy is lowered.
    static let lowerAccuracyDwell: TimeInterval = 30
    nonisolated static let lowerAccuracyStretch: TimeInterval = 300
    /// Full-accuracy time after each stretch. How long iOS takes to notice a still phone is
    /// not documented, so every third check is long, and each long one adds this much again.
    static let stillnessCheck: TimeInterval = 90
    static let longStillnessCheck: TimeInterval = 600
    /// Longest wait during a stretch while fixes are too coarse to show a departure.
    static let coarseFixLimit: TimeInterval = 30
    static let slowSpeed: CLLocationSpeed = 0.8
    private var lastLiveSampleAt: Date?
    private(set) var locationSource: LocationSource
    private(set) var liveStationary: Bool?
    private(set) var studySourceStatus = "Not started"
    /// Normal Fog's Pause When Still switch: track through the live source, which lets iOS
    /// stop locating while the phone is still. On unless turned off; the Study app ignores it.
    private(set) var pauseWhenStill: Bool
    static let pauseWhenStillKey = "com.fogofwalk.pauseWhenStill"
    /// The live source failed or missed a walk, so legacy tracking has taken over until
    /// `fallbackRetry` fires or the app next returns to the foreground.
    private var liveSourceFailed = false
    /// While legacy covers for the live source, retries the live source once the phone has
    /// stayed within 100 m of `fallbackAnchor` for `fallbackRetryDelay`, judged by accurate
    /// legacy fixes only.
    private let fallbackRetryDelay: Duration
    @ObservationIgnored private var fallbackRetry: Task<Void, Never>?
    /// Seconds since boot, counting while the phone sleeps, so neither sleep nor a change to
    /// the phone's time affects the age check below.
    private let uptime: @MainActor () -> TimeInterval
    /// When the running live source started, on `uptime`. A return to the foreground replaces
    /// only a source older than `foregroundReplacementAge`, so the first activation after a
    /// launch keeps the source the launch just started.
    @ObservationIgnored private var liveSourceStartedAt: TimeInterval?
    static let foregroundReplacementAge: TimeInterval = 30
    @ObservationIgnored private var fallbackAnchor: CLLocation?
    /// The last recorded fix while the live source reports the phone as still, kept until the
    /// next accurate fix. It is saved so a relaunch from a significant-change event can still
    /// notice a missed walk.
    @ObservationIgnored private var restingPoint: CLLocation?
    static let restingPointKey = "com.fogofwalk.pauseWhenStill.restingPoint"
    /// The resting point was not reported by the running live source: it came from a fallback
    /// retry, a fix the live source did not record, or from before a restart or a loss of
    /// Always permission, when nothing was tracking. It arms the significant-change fallback
    /// but never logs a missed walk.
    @ObservationIgnored private var restingPointIsAssumed = false
    static let restingPointAssumedKey = "com.fogofwalk.pauseWhenStill.restingPointAssumed"
    static let restingPointBootKey = "com.fogofwalk.pauseWhenStill.restingPointBoot"
    /// Live tracking (including a precise handoff fix) recorded `currentLocation`. A
    /// foreground replacement keeps it; a change of source clears it, and so does a fix too
    /// coarse to record that shows the phone has left `currentLocation`.
    @ObservationIgnored private var lastFixIsLive = false
    /// How long an on-time resume may take to deliver its first fix. At driving speed that fix
    /// can already be more than 200 m away, so a faster live fix must be at least this many
    /// seconds of travel from the resting point to count as a miss.
    static let resumeAllowance: TimeInterval = 60
    /// Missed walks, oldest first. Only the past week is kept.
    private(set) var missedWalks: [MissedWalk]
    static let missedWalksKey = "com.fogofwalk.pauseWhenStill.missedWalks"
    static let missedWalkRetention: TimeInterval = 7 * 24 * 60 * 60
    /// Pauses that ended in the past week, oldest first, and the start of the current one. A
    /// pause runs from the live source's first report that the phone is still until it reports
    /// movement or legacy tracking takes over. A replaced or relaunched live source continues
    /// it, so a pause left open when iOS ended the app counts until the app runs again.
    @ObservationIgnored private var pauses: [DateInterval]
    private(set) var pauseStartedAt: Date?
    static let pausesKey = "com.fogofwalk.pauseWhenStill.pauses"
    static let pauseStartedAtKey = "com.fogofwalk.pauseWhenStill.pauseStartedAt"
    static let pauseRetention: TimeInterval = 7 * 24 * 60 * 60
    /// What the phone was doing while tracking was not paused, for Settings. Each tracking
    /// event adds the time since the previous one, unless that was more than
    /// `trackedGapLimit` ago or the live source reported the phone still. It is saved once a
    /// minute and when a pause begins, since iOS may then suspend the app.
    @ObservationIgnored private var trackedTime: TrackedTime
    @ObservationIgnored private var lastTrackedAt: TimeInterval?
    @ObservationIgnored private var trackedTimeSavedAt: TimeInterval?
    @ObservationIgnored private var trackedTimeIsUnsaved = false
    static let trackedTimeKey = "com.fogofwalk.pauseWhenStill.trackedTime"
    static let trackedGapLimit: TimeInterval = 30
    static let trackedTimeSaveInterval: TimeInterval = 60
    /// Where the live source last reported the phone still, whatever the fix's accuracy, kept
    /// after the phone moves on and saved for a relaunch. A fix within `nearRestRadius` of it,
    /// or within its own error radius if larger, counts as moving around that place.
    @ObservationIgnored private var lastRestingSpot: CLLocation?
    static let lastRestingSpotKey = "com.fogofwalk.pauseWhenStill.lastRestingSpot"
    static let nearRestRadius: CLLocationDistance = 100
    /// A fix at this speed (9 km/h) or more is faster than walking.
    static let fasterThanWalking: CLLocationSpeed = 2.5

    /// Normal Fog keeps the blue dot with either source: the map already drops its own
    /// location request in the background. Study's live arm turns the dot off.
    var usesMapLocation: Bool {
        !isStudyTrackingDisabled && (locationSource == .legacy || !isStudyApp)
    }

    /// What the Pause When Still switch is doing, for Settings. Nil while it is off.
    var pauseWhenStillStatus: String? {
        guard !isStudyApp, pauseWhenStill else { return nil }
        guard locationSource == .liveUpdates else {
            switch authorizationStatus {
            case .authorizedAlways: return "Unavailable right now. Tracking continuously instead."
            #if os(iOS)
            case .authorizedWhenInUse: return "Needs Always location access. Tracking only while the app is open."
            #endif
            default: return "Needs Always location access."
            }
        }
        switch liveStationary {
        case true?:
            guard let pauseStartedAt else { return "Paused: your phone is still." }
            let since = Calendar.current.isDateInToday(pauseStartedAt)
                ? pauseStartedAt.formatted(date: .omitted, time: .shortened)
                : pauseStartedAt.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            return "Paused since \(since): your phone is still."
        case false?: return "Tracking: your phone is moving."
        case nil:    return "Starting…"
        }
    }

    /// How long Pause When Still has paused tracking in the `window` before `now`, for Settings.
    /// Only the past week is kept.
    func pausedDuration(inPast window: TimeInterval = TrackedTime.day, now: Date = Date()) -> TimeInterval {
        let from = now.addingTimeInterval(-window)
        let current = pauseStartedAt.map { [DateInterval(start: $0, end: max($0, now))] } ?? []
        return (pauses + current).reduce(0) {
            $0 + max(0, min($1.end, now).timeIntervalSince(max($1.start, from)))
        }
    }

    /// Opens a pause when the live source reports the phone still and closes it when the
    /// phone moves or legacy tracking takes over.
    private func notePause(still: Bool) {
        guard !isStudyApp, still != (pauseStartedAt != nil) else { return }
        let now = Date()
        if still {
            pauseStartedAt = now
            defaults.set(now, forKey: Self.pauseStartedAtKey)
        } else if let start = pauseStartedAt {
            pauses = (pauses + [DateInterval(start: start, end: max(start, now))]).filter {
                now.timeIntervalSince($0.end) < Self.pauseRetention
            }
            pauseStartedAt = nil
            defaults.removeObject(forKey: Self.pauseStartedAtKey)
            defaults.set(try? JSONEncoder().encode(pauses), forKey: Self.pausesKey)
        }
    }

    /// Seconds of unpaused tracking per activity in the `window` before `now`, for Settings.
    /// Only the past week is kept.
    func trackedDuration(inPast window: TimeInterval = TrackedTime.day, now: Date = Date()) -> [TrackedActivity: TimeInterval] {
        trackedTime.totals(inPast: window, now: now)
    }

    /// Counts the time since the previous tracking event toward what `fix` shows the phone
    /// doing. `moving` is false while the live source reports the phone still. A nil `fix`
    /// is a live update without a usable location. Legacy tracking of a phone that is not
    /// moving delivers no fixes, so that time is not counted.
    private func noteTrackedTime(_ fix: CLLocation?, moving: Bool) {
        guard !isStudyApp else { return }
        let now = uptime()
        defer { lastTrackedAt = moving ? now : nil }
        guard moving else {
            // The last recorded fix is where the phone rests when this update brings none.
            setLastRestingSpot(fix ?? currentLocation ?? lastRestingSpot)
            return saveTrackedTime(at: now)
        }
        guard let last = lastTrackedAt, (0...Self.trackedGapLimit).contains(now - last) else { return }
        let activity: TrackedActivity
        if let fix {
            if let spot = lastRestingSpot,
               fix.distance(from: spot) <= max(Self.nearRestRadius, fix.horizontalAccuracy) {
                activity = .nearRest
            } else {
                activity = fix.speed >= Self.fasterThanWalking ? .faster : .walkingPace
            }
        } else {
            activity = .noFix
        }
        trackedTime.add(now - last, to: activity, at: Date())
        markTrackedTimeChanged(at: now)
    }

    private func markTrackedTimeChanged(at now: TimeInterval) {
        trackedTimeIsUnsaved = true
        if trackedTimeSavedAt.map({ now - $0 >= Self.trackedTimeSaveInterval }) ?? true {
            saveTrackedTime(at: now)
        }
    }

    func setBackgroundTracking(_ background: Bool) {
        inBackground = background
        nearSince = nil
        if !background { resumeLiveTracking() }
    }

    // Wait for a sustained dwell near the last rest. An update without a usable fix counts
    // when the last live fix was there: indoors that can go on for hours. Leave room inside
    // the 100 m boundary to catch departures before the phone is outside the resting area.
    private func considerLowerAccuracy(_ fresh: CLLocation?, stationary: Bool) {
        if stationary {
            stretchesSinceRest = 0
            checkEndsAt = nil
        }
        guard inBackground, !isStudyApp, pauseWhenStill, !stationary,
              let fix = fresh ?? (lastFixIsLive ? currentLocation : nil), let rest = lastRestingSpot,
              (0...100).contains(rest.horizontalAccuracy), (0...100).contains(fix.horizontalAccuracy),
              fix.speed < Self.slowSpeed, fix.distance(from: rest) <= 60 else {
            nearSince = nil
            return
        }
        let now = uptime()
        guard let since = nearSince, let last = lastTrackedAt, now - last <= 15 else {
            nearSince = now
            return
        }
        guard now - since >= Self.lowerAccuracyDwell, checkEndsAt.map({ now >= $0 }) ?? true else { return }
        nearSince = nil
        stretchesSinceRest += 1
        lowerAccuracyStart = LowerAccuracyStretch(uptime: now, anchor: fix, judgedAt: now)
        // Keep significant changes armed. Start standard updates before
        // cancelling liveUpdates, whose accuracy cannot be adjusted.
        callbackEpoch.withLock { $0 &+= 1 }
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = kCLDistanceFilterNone
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
        stationarySource?.suspendUpdates()
        liveStationary = nil
        // Without a fresh fix the phone may already have left, so log no missed walk from here.
        if fresh != nil {
            setRestingPoint(fix)
        } else if restingPoint == nil {
            setRestingPoint(fix, assumed: true)
        }
        accuracyRetry = Task { [weak self, accuracyRetryDelay] in
            try? await Task.sleep(for: accuracyRetryDelay)
            guard !Task.isCancelled else { return }
            self?.resumeLiveTracking()
        }
    }

    // Coarse fixes are departure signals only. A delayed background timer
    // also gets checked on the next callback.
    private func checkDeparture(_ fix: CLLocation, receivedAt: Date) {
        guard let start = lowerAccuracyStart else { return }
        let now = uptime()
        let expired = now - start.uptime >= Self.lowerAccuracyStretch
        guard CLLocationCoordinate2DIsValid(fix.coordinate),
              fix.horizontalAccuracy.isFinite, fix.horizontalAccuracy >= 0,
              (0...15).contains(receivedAt.timeIntervalSince(fix.timestamp)),
              fix.timestamp > start.anchor.timestamp,
              let rest = lastRestingSpot else {
            // Cached manager fixes say nothing about departure.
            if expired { resumeLiveTracking() }
            return
        }
        let error = fix.horizontalAccuracy
        let displacement = fix.distance(from: start.anchor)
        // Standard and significant changes share a delegate here. Require
        // evidence outside the error radius before taking the legacy fallback.
        if displacement >= 500 && displacement > error {
            if error <= 25 { recordHandoffFix(fix) }
            return fallBackToLegacy()
        }
        // Fixes too coarse to show a walk starting must not hold off full accuracy for long.
        if error <= Self.nearRestRadius { lowerAccuracyStart?.judgedAt = now }
        let blind = error > Self.nearRestRadius && now - start.judgedAt >= Self.coarseFixLimit
        let left = showsDeparture(fix, from: start.anchor, rest: rest)
        if left { lastFixIsLive = false }
        if expired || blind || left {
            if error <= 25 { recordHandoffFix(fix) }
            resumeLiveTracking()
        }
    }

    private func showsDeparture(_ fix: CLLocation, from anchor: CLLocation, rest: CLLocation) -> Bool {
        fix.speed >= Self.slowSpeed
            || fix.distance(from: anchor) >= max(40, fix.horizontalAccuracy)
            || fix.distance(from: rest) >= max(Self.nearRestRadius, fix.horizontalAccuracy)
    }

    /// Standard updates can arrive in batches, and a precise departure may not be the last fix.
    /// A fix that ends the stretch changes the source for the ones after it.
    private func receiveStretchFixes(_ fixes: [CLLocation], receivedAt: Date) {
        var endedAt: Date?
        for fix in fixes.sorted(by: { $0.timestamp < $1.timestamp }) {
            if let stretch = lowerAccuracyStart {
                checkDeparture(fix, receivedAt: receivedAt)
                // A cached fix can end an expired stretch; nothing before the anchor is new.
                if lowerAccuracyStart == nil { endedAt = max(fix.timestamp, stretch.anchor.timestamp) }
            } else if awaitingLiveUpdate {
                handleHandoffFix(fix, receivedAt: receivedAt, after: endedAt)
                if !awaitingLiveUpdate { endedAt = fix.timestamp }
            } else if locationSource == .legacy, let endedAt, fix.timestamp > endedAt,
                      (0...25).contains(fix.horizontalAccuracy),
                      CLLocationCoordinate2DIsValid(fix.coordinate),
                      (0...15).contains(receivedAt.timeIntervalSince(fix.timestamp)) {
                recordLegacyFix(fix)
            }
        }
    }

    /// `endedAt` is the fix in the same batch that ended the stretch. Later ones are new even
    /// though they are older than the live session it started.
    private func handleHandoffFix(_ fix: CLLocation, receivedAt: Date, after endedAt: Date?) {
        guard let start = sessionStartedAt,
              endedAt.map({ fix.timestamp > $0 }) ?? (fix.timestamp >= start),
              (0...15).contains(receivedAt.timeIntervalSince(fix.timestamp)),
              CLLocationCoordinate2DIsValid(fix.coordinate), fix.horizontalAccuracy.isFinite,
              fix.horizontalAccuracy >= 0, lastLiveSampleAt.map({ fix.timestamp > $0 }) ?? true else { return }
        // If live updates stall, keep the significant-change safety net even
        // for samples too coarse to record. A precise exit may have cleared rest.
        if let currentLocation, let rest = lastRestingSpot,
           showsDeparture(fix, from: currentLocation, rest: rest) { lastFixIsLive = false }
        let distance = (restingPoint ?? currentLocation).map { fix.distance(from: $0) } ?? 0
        if fix.horizontalAccuracy <= 25 {
            lastLiveSampleAt = fix.timestamp
            recordHandoffFix(fix)
            noteTrackedTime(fix, moving: true)
        }
        if distance >= 500 && distance > fix.horizontalAccuracy { fallBackToLegacy() }
    }

    private func recordHandoffFix(_ fix: CLLocation) {
        currentLocation = fix
        // This precise sample can anchor a following pause without a new fix.
        noteRecordedFix(fix, live: true, still: false)
        onLocationUpdate?(fix)
    }

    private func resumeLiveTracking() {
        guard lowerAccuracyStart != nil else { return }
        if manager.authorizationStatus == .authorizedAlways {
            startStationarySource()
        } else {
            syncSourceWithPauseWhenStill()
        }
    }

    private func endLowerAccuracy() {
        nearSince = nil
        guard let start = lowerAccuracyStart else { return }
        lowerAccuracyStart = nil
        accuracyRetry?.cancel()
        accuracyRetry = nil
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = 15
        let now = uptime()
        trackedTime.addLowerAccuracy(seconds: now - start.uptime, endingAt: Date())
        markTrackedTimeChanged(at: now)
        lastTrackedAt = nil
    }

    private func saveTrackedTime(at now: TimeInterval) {
        guard trackedTimeIsUnsaved else { return }
        trackedTimeIsUnsaved = false
        trackedTimeSavedAt = now
        defaults.set(try? JSONEncoder().encode(trackedTime), forKey: Self.trackedTimeKey)
    }

    private func setLastRestingSpot(_ spot: CLLocation?) {
        guard spot != lastRestingSpot else { return }
        lastRestingSpot = spot
        if let spot, let data = try? NSKeyedArchiver.archivedData(withRootObject: spot, requiringSecureCoding: true) {
            defaults.set(data, forKey: Self.lastRestingSpotKey)
        } else {
            defaults.removeObject(forKey: Self.lastRestingSpotKey)
        }
    }

    /// Missed walks from the past week, newest first, for Settings.
    func recentMissedWalks(now: Date = Date()) -> [MissedWalk] {
        missedWalks.filter { now.timeIntervalSince($0.detectedAt) < Self.missedWalkRetention }.reversed()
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
        accuracyRetryDelay: Duration = .seconds(LocationService.lowerAccuracyStretch),
        fallbackRetryDelay: Duration = .seconds(300),
        uptime: @escaping @MainActor () -> TimeInterval = {
            TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
        },
        makeStationarySource: @escaping @MainActor () -> StationaryLocationSource = { LiveStationaryLocationSource() }
    ) {
        self.manager = manager
        self.diagnostics = diagnostics ?? LocationStudyDiagnostics.shared
        self.defaults = defaults
        self.isStudyApp = isStudyApp ?? (Bundle.main.bundleIdentifier == LocationStudyDiagnostics.studyBundleID)
        self.isStudyTrackingDisabled = self.isStudyApp && defaults.bool(forKey: Self.studyTrackingDisabledKey)
        self.locationSource = self.isStudyApp ? LocationSource.selected(in: defaults) : .legacy
        self.pauseWhenStill = !self.isStudyApp && (defaults.object(forKey: Self.pauseWhenStillKey) as? Bool ?? true)
        self.accuracyRetryDelay = accuracyRetryDelay
        self.fallbackRetryDelay = fallbackRetryDelay
        self.uptime = uptime
        let savedBoot = defaults.object(forKey: Self.restingPointBootKey) as? TimeInterval
        let sameBoot = savedBoot.map { abs($0 - Self.bootTime(uptime: uptime)) < 60 } ?? false
        self.restingPoint = self.isStudyApp ? nil : defaults.data(forKey: Self.restingPointKey)
            .flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CLLocation.self, from: $0) }
        self.restingPointIsAssumed = self.restingPoint != nil
            && (!sameBoot || defaults.bool(forKey: Self.restingPointAssumedKey))
        self.missedWalks = self.isStudyApp ? [] : defaults.data(forKey: Self.missedWalksKey)
            .flatMap { try? JSONDecoder().decode([MissedWalk].self, from: $0) } ?? []
        self.pauses = self.isStudyApp ? [] : defaults.data(forKey: Self.pausesKey)
            .flatMap { try? JSONDecoder().decode([DateInterval].self, from: $0) } ?? []
        self.pauseStartedAt = self.isStudyApp ? nil : defaults.object(forKey: Self.pauseStartedAtKey) as? Date
        self.trackedTime = self.isStudyApp ? TrackedTime() : defaults.data(forKey: Self.trackedTimeKey)
            .flatMap { try? JSONDecoder().decode(TrackedTime.self, from: $0) } ?? TrackedTime()
        self.lastRestingSpot = self.isStudyApp ? nil : defaults.data(forKey: Self.lastRestingSpotKey)
            .flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CLLocation.self, from: $0) }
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
        if isStudyTrackingDisabled { stopLocationConsumers() }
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
            stopLocationConsumers()
        } else {
            applyMapLocation?(usesMapLocation)
            restartIfAuthorized(reason: .setting)
        }
        recordStudyTrackingState()
        return true
    }

    @discardableResult
    func setStudyLocationSource(_ source: LocationSource) -> Bool {
        guard isStudyApp, !diagnostics.isCapturing else { return false }
        guard source != locationSource else { return true }
        stopLocationConsumers()
        locationSource = source
        defaults.set(source.rawValue, forKey: LocationSource.defaultsKey)
        currentLocation = nil
        sessionStartedAt = nil
        studyResumeStartedAt = Date()
        applyMapLocation?(usesMapLocation)
        restartIfAuthorized(reason: .setting)
        recordStudyTrackingState()
        return true
    }

    /// Settings shows the switch only in admin mode, so without it the default (on) applies.
    /// Call before creating the service.
    static func restorePauseWhenStillDefault(in defaults: UserDefaults) {
        defaults.removeObject(forKey: pauseWhenStillKey)
    }

    /// Normal Fog's switch. The live source needs Always permission; until it is granted,
    /// the choice is kept and legacy tracking continues.
    func setPauseWhenStill(_ enabled: Bool) {
        guard !isStudyApp, enabled != pauseWhenStill else { return }
        pauseWhenStill = enabled
        defaults.set(enabled, forKey: Self.pauseWhenStillKey)
        if !enabled {
            setRestingPoint(nil)
            setLastRestingSpot(nil)
        }
        restartIfAuthorized(reason: .setting)
    }

    /// Pause When Still is on under While Using. iOS shows the Always prompt only once, and
    /// the app already asks at launch, so Settings links to the app's location settings.
    var pauseWhenStillNeedsAlways: Bool {
        !isStudyApp && pauseWhenStill && needsAlwaysUpgrade
    }

    /// Normal Fog only: makes the active source match the switch, stopping the other one.
    private func syncSourceWithPauseWhenStill() {
        guard !isStudyApp else { return }
        let wanted: LocationSource =
            pauseWhenStill && !liveSourceFailed && manager.authorizationStatus == .authorizedAlways
            ? .liveUpdates : .legacy
        if wanted == .legacy { notePause(still: false) }
        guard wanted != locationSource else { return }
        // Moving to the live source, `startStationarySource` stops the legacy services.
        if wanted == .legacy {
            stopLocationConsumers()
            isPaused = false
        }
        locationSource = wanted
        sessionStartedAt = nil
        lastFixIsLive = false
    }

    /// Normal Fog is never left without a tracker: legacy takes over, and the live source is
    /// retried once the phone has stayed put for `fallbackRetryDelay`, or on the next return
    /// to the foreground.
    private func fallBackToLegacy() {
        liveSourceFailed = true
        fallbackAnchor = nil
        scheduleFallbackRetry()
        startTracking()
    }

    private func scheduleFallbackRetry() {
        fallbackRetry?.cancel()
        let delay = fallbackRetryDelay
        fallbackRetry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.fallbackRetry = nil
            guard self.liveSourceFailed, self.manager.authorizationStatus == .authorizedAlways else { return }
            self.diagnostics.recordLifecycle("live_source_retry", detail: nil)
            // No accurate legacy fix has moved 100 m, so the last one is assumed to be the
            // resting point. Without one, a missed walk could not trigger the fallback again.
            // The phone may instead have been underground, so it logs no missed walk.
            if let rest = self.fallbackAnchor { self.setRestingPoint(rest, assumed: true) }
            self.liveSourceFailed = false
            self.startTracking()
        }
    }

    private func cancelFallbackRetry() {
        fallbackRetry?.cancel()
        fallbackRetry = nil
    }

    /// A significant-change fix at least 500 m from the resting point, while the live source
    /// has not reported movement, means iOS missed the start of a walk. The fix's own error
    /// radius is ignored, since it is often 1-2 km; a false alarm costs only a few minutes of
    /// legacy tracking, and the first accurate fix decides whether a walk is logged.
    private func showsMissedWalk(_ fix: CLLocation?) -> Bool {
        guard !isStudyApp, locationSource == .liveUpdates, liveStationary != false,
              let fix, let rest = restingPoint,
              fix.timestamp > rest.timestamp, fix.horizontalAccuracy >= 0 else { return false }
        return fix.distance(from: rest) >= 500
    }

    private func setRestingPoint(_ fix: CLLocation?, assumed: Bool = false) {
        let assumed = fix != nil && assumed
        guard !isStudyApp, fix != restingPoint || assumed != restingPointIsAssumed else { return }
        restingPoint = fix
        restingPointIsAssumed = assumed
        if let fix, let data = try? NSKeyedArchiver.archivedData(withRootObject: fix, requiringSecureCoding: true) {
            defaults.set(data, forKey: Self.restingPointKey)
            defaults.set(assumed, forKey: Self.restingPointAssumedKey)
            defaults.set(Self.bootTime(uptime: uptime), forKey: Self.restingPointBootKey)
        } else {
            defaults.removeObject(forKey: Self.restingPointKey)
            defaults.removeObject(forKey: Self.restingPointAssumedKey)
            defaults.removeObject(forKey: Self.restingPointBootKey)
        }
    }

    /// When the phone last started, on the wall clock. A saved resting point from another
    /// boot is only assumed.
    private static func bootTime(uptime: @MainActor () -> TimeInterval) -> TimeInterval {
        Date().timeIntervalSinceReferenceDate - uptime()
    }

    /// Normal Fog's bookkeeping for each recorded fix. `live` is whether the live source
    /// delivered it or it was a precise handoff sample. Legacy fixes pass false for both.
    private func noteRecordedFix(_ fix: CLLocation, live: Bool, still: Bool) {
        lastFixIsLive = live
        guard !isStudyApp, (0...100).contains(fix.horizontalAccuracy) else { return }
        if liveSourceFailed, fallbackRetry != nil,
           fallbackAnchor.map({ fix.distance(from: $0) > 100 }) ?? true {
            fallbackAnchor = fix
            scheduleFallbackRetry()
        }
        // No route is filled in between samples, so the first accurate fix more than 200 m
        // from where the live source reported the phone still shows iOS missed the start of
        // the walk or drive that led here, whether a significant-change fix or a late resume
        // ended the pause. A faster live fix must also be farther than `resumeAllowance` of
        // travel, since it may be an on-time resume. A legacy fix here follows a fallback, so
        // the start was already missed and it gets no allowance.
        let speed = live && fix.speed.isFinite ? max(fix.speed, 0) : 0
        if let rest = restingPoint, !restingPointIsAssumed, fix.timestamp > rest.timestamp,
           fix.distance(from: rest) > max(200, speed * Self.resumeAllowance) {
            recordMissedWalk(MissedWalk(detectedAt: fix.timestamp, minimumDistance: fix.distance(from: rest)))
        }
        setRestingPoint(still ? fix : nil)
    }

    private func recordMissedWalk(_ walk: MissedWalk) {
        missedWalks = (missedWalks + [walk]).filter {
            walk.detectedAt.timeIntervalSince($0.detectedAt) < Self.missedWalkRetention
        }
        defaults.set(try? JSONEncoder().encode(missedWalks), forKey: Self.missedWalksKey)
        diagnostics.recordLifecycle("missed_walk", detail: "\(Int(walk.minimumDistance))")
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
        diagnostics.recordLifecycle("study_source", detail: locationSource.rawValue)
        diagnostics.recordLifecycle("study_source_status", detail: studySourceStatus)
        if let liveStationary {
            diagnostics.recordLifecycle("live_stationary_snapshot", detail: "\(liveStationary)")
        }
    }

    private func stopLocationConsumers() {
        callbackEpoch.withLock { $0 &+= 1 }
        stationarySource?.stop()
        stationarySource = nil
        liveSourceStartedAt = nil
        liveStationary = nil
        lastLiveSampleAt = nil
        manager.stopUpdatingLocation()
        awaitingLiveUpdate = false
        endLowerAccuracy()
        stretchesSinceRest = 0
        checkEndsAt = nil
        manager.stopMonitoringSignificantLocationChanges()
        manager.allowsBackgroundLocationUpdates = false
        applyMapLocation?(false)
        isPaused = true
        studySourceStatus = "Stopped"
        diagnostics.recordLifecycle("study_source_stop", detail: locationSource.rawValue)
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
        if locationSource == .liveUpdates {
            if lowerAccuracyStart == nil { startStationarySource() }
            return
        }
        if sessionStartedAt == nil { sessionStartedAt = Date() }
        diagnostics.recordLifecycle("tracking_start_or_rearm", detail: "legacy")
        manager.allowsBackgroundLocationUpdates = true
        manager.startMonitoringSignificantLocationChanges()
        manager.startUpdatingLocation()
    }

    private func startStationarySource() {
        guard stationarySource == nil || lowerAccuracyStart != nil,
              manager.authorizationStatus == .authorizedAlways else { return }
        // The legacy manager stays the authorization delegate and stops its standard
        // updates. Study also turns MapKit's location off; normal Fog keeps the blue dot
        // while the app is open.
        if lowerAccuracyStart != nil {
            // Significant changes stay armed across both handoffs.
            callbackEpoch.withLock { $0 &+= 1 }
            // Keep standard updates running at normal accuracy until the
            // asynchronous sequence actually delivers its first update.
            awaitingLiveUpdate = true
            endLowerAccuracy()
        } else {
            stopLocationConsumers()
        }
        // Normal Fog keeps the low-power significant-change service so iOS relaunches the
        // app if it is terminated while paused. Its coarse fixes are never recorded; one
        // far from the resting point triggers the legacy fallback (`showsMissedWalk`).
        if !isStudyApp {
            manager.startMonitoringSignificantLocationChanges()
            isPaused = false
        }
        let epoch = callbackEpoch.withLock { $0 }
        sessionStartedAt = Date()
        liveSourceStartedAt = uptime()
        lastLiveSampleAt = nil
        studySourceStatus = "Waiting for framework update"
        let source = stationarySource ?? makeStationarySource()
        stationarySource = source
        diagnostics.recordLifecycle("study_source_start", detail: "liveUpdates")
        source.start { [weak self] event in
            self?.receiveLiveEvent(event, epoch: epoch)
        }
    }

    private func receiveLiveEvent(_ event: StationaryLocationEvent, epoch: UInt64) {
        guard !isStudyTrackingDisabled, locationSource == .liveUpdates,
              stationarySource != nil, manager.authorizationStatus == .authorizedAlways,
              epoch == callbackEpoch.withLock({ $0 }) else { return }
        switch event {
        case .ended(let reason):
            diagnostics.recordLifecycle("live_source_ended", detail: reason)
            guard isStudyApp else { return fallBackToLegacy() }
            stopLocationConsumers()
            studySourceStatus = "Source ended — reopen to retry or select Legacy"
        case let .update(location, stationary, blocked, diagnostic):
            let receivedAt = Date()
            if diagnostics.isCapturing {
                diagnostics.recordLifecycle("live_update", detail: "stationary=\(stationary) \(diagnostic)")
            }
            if blocked, !isStudyApp { return fallBackToLegacy() }
            if awaitingLiveUpdate {
                awaitingLiveUpdate = false
                let (thirds, rest) = stretchesSinceRest.quotientAndRemainder(dividingBy: 3)
                checkEndsAt = uptime() + (rest == 0 ? Self.longStillnessCheck * Double(thirds) : Self.stillnessCheck)
                manager.stopUpdatingLocation()
                manager.allowsBackgroundLocationUpdates = false
            }
            // The sequence delivers about once a second while moving; write observed state
            // only when it changes so views are not invalidated on every update.
            if liveStationary != stationary {
                diagnostics.recordLifecycle("live_stationary", detail: "\(stationary)")
                liveStationary = stationary
                notePause(still: stationary)
                studySourceStatus = stationary ? "Framework reports stationary" : "Framework reports nonstationary"
                // The last recorded fix is where the phone rests; a fresh fix below replaces it.
                // A relaunched app has none yet and keeps the saved resting point. A fix the
                // live source did not record, such as a retry's last legacy fix before the
                // phone went underground, is only assumed and never replaces a resting point.
                if stationary, let currentLocation, (0...100).contains(currentLocation.horizontalAccuracy) {
                    if lastFixIsLive {
                        setRestingPoint(currentLocation)
                    } else if restingPoint == nil {
                        setRestingPoint(currentLocation, assumed: true)
                    }
                }
            }
            if isPaused != stationary { isPaused = stationary }
            // Counted however this update ends: a missing or cached fix is still tracking time.
            var fresh: CLLocation?
            defer {
                considerLowerAccuracy(fresh, stationary: stationary)
                noteTrackedTime(fresh, moving: !stationary)
            }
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
            noteRecordedFix(location, live: true, still: stationary)
            fresh = location
            onLocationUpdate?(location)
        }
    }

    /// Why `restartIfAuthorized` ran, recorded so Study captures can tell a launch
    /// (possibly a scene-less background relaunch) from a return to the foreground or a
    /// changed setting.
    enum RearmReason: String {
        case launch = "launch_rearm"
        case foreground = "foreground_rearm"
        case setting = "setting_rearm"
    }

    /// Re-arms already-authorized tracking at launch and when the app returns to the
    /// foreground. This is a safety net for cases where location updates silently stopped
    /// while backgrounded (e.g. a transient `didFailWithError`) without an authorization
    /// change to trigger a restart. Does nothing beyond re-asserting existing "Always"
    /// tracking — never requests permission.
    func restartIfAuthorized(reason: RearmReason) {
        guard !isStudyTrackingDisabled else { return }
        if reason == .foreground { setBackgroundTracking(false) }
        guard manager.authorizationStatus == .authorizedAlways else { return }
        diagnostics.recordLifecycle(reason.rawValue, detail: locationSource.rawValue)
        liveSourceFailed = false
        cancelFallbackRetry()
        // Legacy re-asserts its updates below. Give normal Fog's live source the same safety
        // net by replacing a sequence that may have stalled while backgrounded. A source
        // started moments ago, as at a cold launch, has not had time to stall.
        if !isStudyApp, reason == .foreground,
           liveSourceStartedAt.map({ uptime() - $0 >= Self.foregroundReplacementAge }) ?? true {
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
                self.stopLocationConsumers()
                return
            }
            // Losing Always returns normal Fog to legacy tracking before the cases below.
            // Nothing tracks in the background meanwhile, so the rest can no longer show a miss.
            if status != .authorizedAlways, let rest = self.restingPoint {
                self.setRestingPoint(rest, assumed: true)
            }
            self.syncSourceWithPauseWhenStill()
            switch status {
            case .authorizedAlways:
                self.isPermissionDenied = false
                self.startTracking()
            #if os(iOS)
            case .authorizedWhenInUse:
                if self.locationSource == .liveUpdates {
                    self.stopLocationConsumers()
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
                if self.isStudyApp { self.stopLocationConsumers() }
                self.isPermissionDenied = true
                self.sessionStartedAt = nil
            default:
                if self.locationSource == .liveUpdates { self.stopLocationConsumers() }
                break
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let receivedAt = Date()
        let epoch = callbackEpoch.withLock { $0 }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if epoch == self.callbackEpoch.withLock({ $0 }) {
                if self.lowerAccuracyStart != nil || self.awaitingLiveUpdate {
                    return self.receiveStretchFixes(locations, receivedAt: receivedAt)
                }
            }
            if epoch == self.callbackEpoch.withLock({ $0 }), self.showsMissedWalk(locations.last) {
                self.diagnostics.recordLifecycle("missed_walk_suspected", detail: nil)
                return self.fallBackToLegacy()
            }
            guard !self.isStudyTrackingDisabled,
                  self.locationSource == .legacy,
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
            self.recordLegacyFix(location)
        }
    }

    private func recordLegacyFix(_ location: CLLocation) {
        currentLocation = location
        isPaused = false
        noteRecordedFix(location, live: false, still: false)
        noteTrackedTime(location, moving: true)
        onLocationUpdate?(location)
    }

    nonisolated func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        let epoch = callbackEpoch.withLock { $0 }
        Task { @MainActor [weak self] in
            guard let self, !self.isStudyTrackingDisabled, self.locationSource == .legacy,
                  epoch == self.callbackEpoch.withLock({ $0 }) else { return }
            self.isPaused = true
            self.diagnostics.recordLifecycle("location_paused", detail: nil)
        }
    }

    nonisolated func locationManagerDidResumeLocationUpdates(_ manager: CLLocationManager) {
        let epoch = callbackEpoch.withLock { $0 }
        Task { @MainActor [weak self] in
            guard let self, !self.isStudyTrackingDisabled, self.locationSource == .legacy,
                  epoch == self.callbackEpoch.withLock({ $0 }) else { return }
            self.isPaused = false
            self.diagnostics.recordLifecycle("location_resumed", detail: nil)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let epoch = callbackEpoch.withLock { $0 }
        print("LocationService: \(error.localizedDescription)")
        Task { @MainActor [weak self] in
            guard let self, epoch == self.callbackEpoch.withLock({ $0 }) else { return }
            if self.lowerAccuracyStart != nil { return self.resumeLiveTracking() }
            if self.awaitingLiveUpdate { return self.fallBackToLegacy() }
            guard self.locationSource == .legacy else { return }
            let nsError = error as NSError
            self.diagnostics.recordLifecycle(
                "location_error", detail: "\(nsError.domain):\(nsError.code)"
            )
        }
    }
}
