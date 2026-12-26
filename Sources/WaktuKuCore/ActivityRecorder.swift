import Foundation

public enum Observation: Equatable, Sendable {
    case active(Activity)
    /// Nobody has been at the computer since the given time.
    case away(since: Date)
    /// Nobody is at the computer, but the app they left has been busy since the given time.
    case working(Activity, awaySince: Date, busySince: Date)
}

/// Turns regular observations into stored segments.
public final class ActivityRecorder {
    private struct Open {
        var id: Int64
        var activity: Activity
        var kind: Kind
        var start: Date
        var end: Date
    }

    private let store: ActivityStore
    private let maxGap: TimeInterval
    private var open: Open?
    private var isAway = false
    private var filter = RecordingFilter(Exclusions())

    public var exclusions = Exclusions() {
        didSet { filter = RecordingFilter(exclusions) }
    }

    /// - Parameter maxGap: Longer silences between observations (sleep, a hung app) are not counted as work.
    public init(store: ActivityStore, maxGap: TimeInterval = 20) {
        self.store = store
        self.maxGap = maxGap
    }

    public func record(_ observation: Observation, at now: Date) throws {
        switch observation {
        case .active(let activity):
            isAway = false
            guard let activity = filter.allowed(activity) else { return try interrupt(at: now) }
            try extendOrStart(activity, .active, at: now)
        case .away(let since):
            open = nil
            try leave(since: since, at: now)
        case .working(let activity, let awaySince, let busySince):
            guard let activity = filter.allowed(activity) else { return try record(.away(since: awaySince), at: now) }
            if isAway {
                try extendOrStart(activity, .machine, at: now)
            } else {
                open = nil
                try leave(since: awaySince, at: now)
                try start(activity, .machine, from: min(now, max(awaySince, busySince)), to: now)
            }
        }
    }

    /// Ends the current segment, for example when tracking is paused or the Mac goes to sleep.
    public func interrupt(at now: Date) throws {
        defer { open = nil }
        if let open, isContinuous(open, now) {
            try store.extend(open.id, to: now)
        }
    }

    /// Idle time is only noticed after the threshold, so take back the active time counted meanwhile.
    private func leave(since: Date, at now: Date) throws {
        guard !isAway else { return }
        try store.discardActive(from: since, to: now)
        isAway = true
    }

    private func extendOrStart(_ activity: Activity, _ kind: Kind, at now: Date) throws {
        if var current = open, isContinuous(current, now) {
            try store.extend(current.id, to: now)
            current.end = now
            open = current
            // Leave room for the next observation, so that no segment gets longer than the store allows.
            let isFull = now.timeIntervalSince(current.start) + maxGap > Double(ActivityStore.maxSegmentLength)
            if current.activity == activity, current.kind == kind, !isFull { return }
        }
        try start(activity, kind, from: now, to: now)
    }

    private func start(_ activity: Activity, _ kind: Kind, from start: Date, to end: Date) throws {
        open = nil
        open = Open(
            id: try store.insert(activity, kind, from: start, to: end), activity: activity, kind: kind,
            start: start, end: end
        )
    }

    private func isContinuous(_ segment: Open, _ now: Date) -> Bool {
        (0...maxGap).contains(now.timeIntervalSince(segment.end))
    }
}
