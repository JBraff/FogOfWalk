import CoreLocation

/// The tracking source `LocationService` is running. Normal Fog chooses it with Pause When
/// Still; `defaultsKey` and `selected(in:)` hold the Study app's persisted choice and are
/// meaningful only in that identity.
enum LocationSource: String, CaseIterable {
    case legacy
    case liveUpdates

    static let defaultsKey = "locationStudy.source"

    static func selected(in defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.string(forKey: defaultsKey) ?? "") ?? .legacy
    }
}

enum StationaryLocationEvent {
    /// `blocked` means the sequence cannot deliver until permission or its session changes.
    case update(location: CLLocation?, stationary: Bool, blocked: Bool, diagnostic: String)
    case ended(String)
}

@MainActor
protocol StationaryLocationSource: AnyObject {
    func start(_ receive: @escaping @MainActor (StationaryLocationEvent) -> Void)
    func suspendUpdates()
    func stop()
}

/// Used by normal Fog's Pause When Still and the Study app's live arm. Retained by
/// LocationService, never by the map. Keep the sequence open during stationary
/// suspension: breaking its loop would disable automatic resume.
@MainActor
final class LiveStationaryLocationSource: StationaryLocationSource {
    private var task: Task<Void, Never>?
    private var backgroundSession: CLBackgroundActivitySession?
    private var serviceSession: CLServiceSession?

    func start(_ receive: @escaping @MainActor (StationaryLocationEvent) -> Void) {
        guard task == nil else { return }
        if serviceSession == nil { serviceSession = CLServiceSession(authorization: .always) }
        if backgroundSession == nil { backgroundSession = CLBackgroundActivitySession() }
        task = Task { @MainActor in
            do {
                for try await update in CLLocationUpdate.liveUpdates(.fitness) {
                    guard !Task.isCancelled else { return }
                    let flags = "denied=\(update.authorizationDenied) globalDenied=\(update.authorizationDeniedGlobally) restricted=\(update.authorizationRestricted) insufficientlyInUse=\(update.insufficientlyInUse) unavailable=\(update.locationUnavailable) accuracyLimited=\(update.accuracyLimited) serviceRequired=\(update.serviceSessionRequired) requesting=\(update.authorizationRequestInProgress)"
                    let blocked = update.authorizationDenied || update.authorizationDeniedGlobally
                        || update.authorizationRestricted || update.insufficientlyInUse
                        || update.serviceSessionRequired
                    receive(.update(location: update.location, stationary: update.stationary,
                                    blocked: blocked, diagnostic: flags))
                }
                if !Task.isCancelled { receive(.ended("sequence_finished")) }
            } catch {
                guard !Task.isCancelled else { return }
                let error = error as NSError
                receive(.ended("\(error.domain):\(error.code)"))
            }
        }
    }

    // Keep both sessions across a temporary accuracy change while locked.
    func suspendUpdates() {
        task?.cancel()
        task = nil
    }

    func stop() {
        suspendUpdates()
        backgroundSession?.invalidate()
        backgroundSession = nil
        serviceSession?.invalidate()
        serviceSession = nil
    }

    deinit {
        task?.cancel()
        backgroundSession?.invalidate()
        serviceSession?.invalidate()
    }
}
