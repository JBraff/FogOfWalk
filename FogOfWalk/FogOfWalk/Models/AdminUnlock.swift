import Foundation

/// Counts taps on the Version row in Settings. Seven taps, each within two seconds of the
/// one before, turn on admin mode. A slower tap starts the count again.
struct AdminUnlock {
    static let requiredTaps = 7
    static let maxGap: TimeInterval = 2

    private var taps = 0
    private var lastTap: Date?

    /// True on the tap that completes the sequence, after which the count starts over.
    mutating func tap(at now: Date = Date()) -> Bool {
        if let lastTap, now.timeIntervalSince(lastTap) > Self.maxGap { taps = 0 }
        lastTap = now
        taps += 1
        guard taps >= Self.requiredTaps else { return false }
        taps = 0
        lastTap = nil
        return true
    }
}
