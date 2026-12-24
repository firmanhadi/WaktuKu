import Foundation

public enum Observation: Equatable, Sendable {
    case active(Activity)
    /// Nobody has been at the computer since the given time.
    case away(since: Date)
}

/// Turns regular observations into stored segments.
public final class ActivityRecorder {
    private struct Open {
        var id: Int64
        var activity: Activity
        var end: Date
    }

    private let store: ActivityStore
    private let maxGap: TimeInterval
    private var open: Open?
    private var isAway = false

    /// - Parameter maxGap: Longer silences between observations (sleep, a hung app) are not counted as work.
    public init(store: ActivityStore, maxGap: TimeInterval = 20) {
        self.store = store
        self.maxGap = maxGap
    }

    public func record(_ observation: Observation, at now: Date) throws {
        switch observation {
        case .active(let activity):
            isAway = false
            try recordActive(activity, at: now)
        case .away(let since):
            open = nil
            guard !isAway else { return }
            // Idle time is only noticed after the threshold, so take back what was counted meanwhile.
            try store.discard(from: since, to: now)
            isAway = true
        }
    }

    /// Ends the current segment, for example when tracking is paused or the Mac goes to sleep.
    public func interrupt(at now: Date) throws {
        defer { open = nil }
        if let open, isContinuous(open, now) {
            try store.extend(open.id, to: now)
        }
    }

    private func recordActive(_ activity: Activity, at now: Date) throws {
        if var current = open, isContinuous(current, now) {
            try store.extend(current.id, to: now)
            current.end = now
            open = current
            if current.activity == activity { return }
        }
        open = nil
        open = Open(id: try store.insert(activity, at: now), activity: activity, end: now)
    }

    private func isContinuous(_ segment: Open, _ now: Date) -> Bool {
        (0...maxGap).contains(now.timeIntervalSince(segment.end))
    }
}
