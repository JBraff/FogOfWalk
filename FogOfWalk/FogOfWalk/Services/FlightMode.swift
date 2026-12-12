import CoreLocation
import Observation

/// Decides whether location samples come from a plane, so `ExplorationRecorder` can skip them.
///
/// Flight mode starts at the second sample in a row moving at least `entrySpeed`, faster than
/// any car or high-speed train, once the phone has moved that fast across both, and lasts
/// until a sample slower than `exitSpeed`. The takeoff
/// run and early climb are slower than `entrySpeed`, so entering flight mode also reports the
/// cells first visited at `takeoffSpeed` or more in the preceding `takeoffWindow` for removal.
@MainActor
@Observable
final class FlightMode {
    /// 360 km/h.
    static let entrySpeed: CLLocationSpeed = 100
    /// 108 km/h: slower than a landing roll, so recording resumes while taxiing.
    static let exitSpeed: CLLocationSpeed = 30
    /// 144 km/h: a takeoff run passes it well before liftoff.
    static let takeoffSpeed: CLLocationSpeed = 40
    static let takeoffWindow: TimeInterval = 600
    /// Shortest gap over which a speed is derived from two positions. Over a second or two,
    /// position error would dominate.
    static let minimumDerivedInterval: TimeInterval = 10

    /// Longer than any flight. Flight mode left on this long was never ended, for instance
    /// because the app was not running at landing.
    static let maximumFlight: TimeInterval = 24 * 3600

    static let sinceKey = "com.fogofwalk.flightMode.since"

    /// When flight mode started, or nil when it is off. Saved so a relaunch during a flight
    /// keeps skipping the slower descent.
    private(set) var since: Date? {
        didSet { defaults?.set(since, forKey: Self.sinceKey) }
    }
    var isInFlight: Bool { since != nil }

    @ObservationIgnored private let defaults: UserDefaults?
    /// The sample a speed is derived from when a later one reports none.
    @ObservationIgnored private var anchor: CLLocation?
    /// Where the phone was before the samples at `entrySpeed` now waiting to be confirmed.
    /// One such sample may be a position error, as may two when the second is the return
    /// from it, so flight mode starts only once the phone has also moved that fast from here.
    @ObservationIgnored private var entryOrigin: CLLocation?
    /// The latest known speed of an accepted sample, kept for `minimumDerivedInterval` so
    /// samples without a speed between two that have one count as moving at that speed.
    @ObservationIgnored private var lastSpeed: (value: CLLocationSpeed, at: Date)?
    /// When `shouldRecord` last accepted a sample.
    @ObservationIgnored private var lastAccepted: Date?
    /// Cells first visited at `takeoffSpeed` or more, oldest first.
    @ObservationIgnored private var fastCells: [(cell: CellID, at: Date)] = []

    /// - Parameter defaults: nil keeps the state in memory only.
    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        since = defaults?.object(forKey: Self.sinceKey) as? Date
    }

    /// Whether to record `location`. `takeoff` holds the cells to remove when this sample
    /// started flight mode.
    func shouldRecord(_ location: CLLocation) -> (record: Bool, takeoff: Set<CellID>) {
        if let since, location.timestamp.timeIntervalSince(since) > Self.maximumFlight {
            self.since = nil
        }
        let previous = anchor
        guard let speed = speed(of: location) else {
            // Unknown speed changes nothing: keep skipping in flight, keep recording otherwise.
            if !isInFlight { accept(location, speed: nil) }
            return (!isInFlight, [])
        }
        // The slowest the sample can have been moving decides that it is flying, and the
        // fastest that it has landed.
        if speed.lowerBound >= Self.entrySpeed {
            guard !isInFlight else { return (false, []) }
            guard let origin = entryOrigin else {
                entryOrigin = previous ?? location
                return (false, [])
            }
            guard let net = Self.speed(from: origin, to: location),
                  net.lowerBound >= Self.entrySpeed else { return (false, []) }
            entryOrigin = nil
            since = location.timestamp
            // Measured back from the last recorded sample: fixes may have stopped mid-climb.
            let cutoff = (lastAccepted ?? location.timestamp).addingTimeInterval(-Self.takeoffWindow)
            let takeoff = Set(fastCells.lazy.filter { $0.at >= cutoff }.map(\.cell))
            fastCells = []
            return (false, takeoff)
        }
        entryOrigin = nil
        if isInFlight {
            guard speed.upperBound < Self.exitSpeed else { return (false, []) }
            since = nil
        }
        accept(location, speed: speed.lowerBound)
        return (true, [])
    }

    /// Call when the sample `shouldRecord` just accepted became a new cell.
    func noteNewCell(_ cell: CellID) {
        guard let lastSpeed, lastSpeed.value >= Self.takeoffSpeed, let lastAccepted else { return }
        fastCells.removeAll { lastAccepted.timeIntervalSince($0.at) > Self.takeoffWindow }
        fastCells.append((cell, lastAccepted))
    }

    private func accept(_ location: CLLocation, speed: CLLocationSpeed?) {
        lastAccepted = location.timestamp
        if let speed {
            lastSpeed = (speed, location.timestamp)
        } else if let lastSpeed,
                  location.timestamp.timeIntervalSince(lastSpeed.at) > Self.minimumDerivedInterval {
            self.lastSpeed = nil
        }
    }

    /// The reported speed, or the range one can be derived to lie in from the distance to an
    /// earlier sample when the sample reports none, as fixes from cell towers and Wi-Fi do.
    /// Nil when neither is known.
    private func speed(of location: CLLocation) -> ClosedRange<CLLocationSpeed>? {
        if location.speed.isFinite, location.speed >= 0 {
            anchor = location
            return location.speed...location.speed
        }
        guard let anchor else {
            self.anchor = location
            return nil
        }
        let interval = location.timestamp.timeIntervalSince(anchor.timestamp)
        if interval < 0 { self.anchor = location }
        guard interval >= Self.minimumDerivedInterval else { return nil }
        self.anchor = location
        return Self.speed(from: anchor, to: location)
    }

    /// The range the average speed between two samples lies in, or nil unless `to` is later.
    /// Either fix may be off by its error radius, so a coarse one proves neither movement
    /// nor rest.
    private static func speed(from: CLLocation, to: CLLocation) -> ClosedRange<CLLocationSpeed>? {
        let interval = to.timestamp.timeIntervalSince(from.timestamp)
        guard interval > 0 else { return nil }
        let distance = to.distance(from: from)
        let error = max(to.horizontalAccuracy, 0) + max(from.horizontalAccuracy, 0)
        return max(distance - error, 0) / interval...(distance + error) / interval
    }
}
