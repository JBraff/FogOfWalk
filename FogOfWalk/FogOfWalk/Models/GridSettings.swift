import Foundation
import Observation

/// How far back the gold highlight reaches. The map's range menu chooses it.
enum HighlightRange: String, CaseIterable, Identifiable {
    case today
    case week
    case month

    var id: Self { self }

    /// Days covered, counting today. Matches the Stats screen: the month contains the week.
    var days: Int {
        switch self {
        case .today: 1
        case .week:  7
        case .month: 30
        }
    }

    var title: String {
        switch self {
        case .today: "Today"
        case .week:  "7 days"
        case .month: "30 days"
        }
    }

    /// For spoken labels: "Highlighting 12 visited, today."
    var phrase: String {
        switch self {
        case .today: "today"
        case .week:  "in the last 7 days"
        case .month: "in the last 30 days"
        }
    }

    /// Start of the first covered day.
    func cutoffDate(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let startOfToday = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(days - 1), to: startOfToday) ?? startOfToday
    }
}

/// What the gold overlay shows within the chosen `HighlightRange`. Tapping the count flips
/// between the two on cases; the range menu turns it off. The case names and raw values
/// predate the range and are persisted, so they keep "today" in them.
enum TodayHighlight: String {
    case off
    /// Cells discovered (first visited) in the range.
    case newToday
    /// Every cell visited in the range, including cells first visited on an earlier day.
    case walkedToday

    /// What tapping the count does: from off it turns on discovered, otherwise it swaps.
    var flipped: TodayHighlight {
        self == .newToday ? .walkedToday : .newToday
    }

    var basis: HighlightBasis {
        self == .walkedToday ? .lastVisited : .firstVisited
    }

    /// The map's count. Wording is travel-neutral: visits count by any means of travel. While
    /// the highlight is off the count is today's discoveries, as before.
    func countText(count: Int) -> String {
        switch self {
        case .off:         "\(count) discovered today"
        case .newToday:    "\(count) discovered"
        case .walkedToday: "\(count) visited"
        }
    }

    func accessibilityLabel(count: Int, range: HighlightRange) -> String {
        switch self {
        case .off:
            "\(count) discovered today. Tap to highlight discovered areas."
        case .newToday:
            "Highlighting \(count) discovered \(range.phrase). Tap to highlight visited areas instead."
        case .walkedToday:
            "Highlighting \(count) visited \(range.phrase). Tap to highlight discovered areas instead."
        }
    }
}

/// How the map draws the fog and the today highlight. Chosen in Settings.
enum FogStyle: String, CaseIterable, Identifiable {
    /// Grey fog with round holes and a gold tint over today's cells.
    case original
    /// Soft fog with a route line through today's cells.
    case trail
    /// Soft fog that leaves only today's cells fully clear while the highlight is on.
    case spotlight

    var id: Self { self }

    var title: String {
        switch self {
        case .original:  "Original"
        case .trail:     "Trail"
        case .spotlight: "Spotlight"
        }
    }
}

@MainActor
@Observable
final class GridSettings {
    @ObservationIgnored private let defaults: UserDefaults?

    var todayHighlight: TodayHighlight {
        didSet {
            defaults?.set(todayHighlight.rawValue, forKey: Keys.todayHighlight)
        }
    }

    var highlightRange: HighlightRange {
        didSet {
            defaults?.set(highlightRange.rawValue, forKey: Keys.highlightRange)
        }
    }

    var showLandmarks: Bool {
        didSet {
            defaults?.set(showLandmarks, forKey: Keys.showLandmarks)
        }
    }

    var fogStyle: FogStyle {
        didSet {
            defaults?.set(fogStyle.rawValue, forKey: Keys.fogStyle)
        }
    }

    /// Whether the map draws the blue location dot and its direction pointer. Hiding them
    /// changes only the display: recording and recenter keep working.
    var showLocationMarker: Bool {
        didSet {
            defaults?.set(showLocationMarker, forKey: Keys.showLocationMarker)
        }
    }

    /// Draws visited areas larger when the map is zoomed far out, so a continent-wide view
    /// still shows where you have been. On by default.
    var boostVisitedAreas: Bool {
        didSet {
            defaults?.set(boostVisitedAreas, forKey: Keys.boostVisitedAreas)
        }
    }

    /// Shows experimental and cleanup settings on this phone. Off by default; seven taps on
    /// the Version row in Settings turn it on.
    var adminMode: Bool {
        didSet {
            defaults?.set(adminMode, forKey: Keys.adminMode)
        }
    }

    private enum Keys {
        static let todayHighlight = "com.fogofwalk.todayHighlight"
        static let highlightRange = "com.fogofwalk.highlightRange"
        /// The earlier on/off setting, read once when `todayHighlight` is unset.
        static let legacyHighlightToday = "com.fogofwalk.highlightToday"
        static let showLandmarks  = "com.fogofwalk.showLandmarks"
        static let fogStyle       = "com.fogofwalk.fogStyle"
        static let showLocationMarker = "com.fogofwalk.showLocationMarker"
        // Start fresh with the enabled default for installs that used the original off-by-default key.
        static let boostVisitedAreas = "com.fogofwalk.boostVisitedAreas.v2"
        static let adminMode = "com.fogofwalk.adminMode"
    }

    /// The cutoff date for highlighting: the start of the range's first day when active, nil
    /// when off.
    var highlightCutoffDate: Date? {
        todayHighlight == .off ? nil : highlightRange.cutoffDate()
    }

    /// Passing nil keeps settings in memory, for isolated fixtures.
    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        if let raw = defaults?.string(forKey: Keys.todayHighlight),
           let saved = TodayHighlight(rawValue: raw) {
            todayHighlight = saved
        } else {
            // On by default, showing discovered squares; an explicit earlier "off" stays off.
            todayHighlight = defaults?.object(forKey: Keys.legacyHighlightToday) as? Bool == false ? .off : .newToday
        }
        highlightRange = defaults?.string(forKey: Keys.highlightRange).flatMap(HighlightRange.init(rawValue:)) ?? .today
        showLandmarks  = defaults?.bool(forKey: Keys.showLandmarks) ?? false
        fogStyle       = defaults?.string(forKey: Keys.fogStyle).flatMap(FogStyle.init(rawValue:)) ?? .original
        showLocationMarker = defaults?.object(forKey: Keys.showLocationMarker) as? Bool ?? true
        boostVisitedAreas = defaults?.object(forKey: Keys.boostVisitedAreas) as? Bool ?? true
        adminMode = defaults?.bool(forKey: Keys.adminMode) ?? false
    }
}
