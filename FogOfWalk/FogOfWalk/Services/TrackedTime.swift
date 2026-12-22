import Foundation

/// What the phone was doing while tracking ran unpaused, for the Settings breakdown.
enum TrackedActivity: String, CaseIterable {
    /// Within `LocationService.nearRestRadius` of where the phone last rested.
    case nearRest
    case walkingPace
    case faster
    /// The live source reported movement without a usable fix.
    case noFix
    case lowerAccuracy

    var settingsLabel: String {
        switch self {
        case .nearRest:    "Near where it last rested"
        case .walkingPace: "At walking pace"
        case .faster:      "Faster"
        case .lowerAccuracy: "Lower accuracy near rest"
        case .noFix:       "Waiting for a location"
        }
    }
}

/// Seconds of unpaused tracking per activity, kept in hour buckets for the past week.
struct TrackedTime: Codable, Equatable {
    static let day: TimeInterval = 24 * 60 * 60
    static let retention: TimeInterval = 7 * day
    private static let hour: TimeInterval = 60 * 60

    /// Hours since the reference date, each holding seconds by `TrackedActivity.rawValue`.
    private var hours: [Int: [String: TimeInterval]] = [:]

    mutating func add(_ seconds: TimeInterval, to activity: TrackedActivity, at date: Date) {
        let hour = Int((date.timeIntervalSinceReferenceDate / Self.hour).rounded(.down))
        if hours[hour] == nil {
            let oldest = hour - Int(Self.retention / Self.hour)
            hours = hours.filter { $0.key >= oldest }
        }
        hours[hour, default: [:]][activity.rawValue, default: 0] += seconds
    }

    /// A suspended process can wake hours after the scheduled return to live tracking.
    mutating func addLowerAccuracy(seconds: TimeInterval, endingAt end: Date) {
        var cursor = end.timeIntervalSinceReferenceDate - min(seconds, Self.retention)
        while cursor < end.timeIntervalSinceReferenceDate {
            let boundary = ((cursor / Self.hour).rounded(.down) + 1) * Self.hour
            let next = min(boundary, end.timeIntervalSinceReferenceDate)
            add(next - cursor, to: .lowerAccuracy, at: Date(timeIntervalSinceReferenceDate: cursor))
            cursor = next
        }
    }

    /// Seconds per activity in the `window` before `now`, at most a week. The hour the window
    /// starts in counts in proportion to its overlap.
    func totals(inPast window: TimeInterval = day, now: Date = Date()) -> [TrackedActivity: TimeInterval] {
        let from = now.timeIntervalSinceReferenceDate - min(window, Self.retention)
        var totals: [TrackedActivity: TimeInterval] = [:]
        for (hour, seconds) in hours {
            let end = TimeInterval(hour + 1) * Self.hour
            let share = min(1, max(0, (end - from) / Self.hour))
            guard share > 0, TimeInterval(hour) * Self.hour <= now.timeIntervalSinceReferenceDate else { continue }
            for activity in TrackedActivity.allCases {
                totals[activity, default: 0] += (seconds[activity.rawValue] ?? 0) * share
            }
        }
        return totals
    }
}
