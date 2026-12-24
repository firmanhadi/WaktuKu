import Foundation

public enum Period: String, CaseIterable, Identifiable, Sendable {
    case day = "Day"
    case week = "Week"

    public var id: String { rawValue }

    var unit: Calendar.Component { self == .day ? .day : .weekOfYear }
    var bucketUnit: Calendar.Component { self == .day ? .hour : .day }

    public func interval(containing date: Date, calendar: Calendar = .current) -> DateInterval {
        calendar.dateInterval(of: unit, for: date)!
    }

    public func shift(_ date: Date, by count: Int, calendar: Calendar = .current) -> Date {
        calendar.date(byAdding: unit, value: count, to: date)!
    }
}

/// Totals for one day (by hour) or one week (by day).
public struct Report: Equatable, Sendable {
    public struct Bucket: Identifiable, Equatable, Sendable {
        public var interval: DateInterval
        public var seconds: TimeInterval
        public var machineSeconds: TimeInterval
        public var id: Date { interval.start }
    }

    public var interval: DateInterval
    public var total: TimeInterval
    public var machineTotal: TimeInterval
    public var apps: [AppTotal]
    public var buckets: [Bucket]

    public init(store: ActivityStore, period: Period, containing date: Date, calendar: Calendar = .current) throws {
        interval = period.interval(containing: date, calendar: calendar)
        apps = try store.appTotals(in: interval)
        total = apps.reduce(0) { $0 + $1.seconds }
        machineTotal = apps.reduce(0) { $0 + $1.machineSeconds }

        // Ask the calendar for each step: a day is not always 24 hours.
        buckets = []
        var start = interval.start
        while start < interval.end {
            let next = min(calendar.date(byAdding: period.bucketUnit, value: 1, to: start)!, interval.end)
            let bucket = DateInterval(start: start, end: next)
            let seconds = try store.totalSeconds(in: bucket)
            buckets.append(Bucket(interval: bucket, seconds: seconds.active, machineSeconds: seconds.machine))
            start = next
        }
    }
}

public func formatDuration(_ seconds: TimeInterval) -> String {
    let minutes = Int(seconds) / 60
    if minutes == 0 { return seconds >= 1 ? "<1m" : "0m" }
    let (hours, rest) = minutes.quotientAndRemainder(dividingBy: 60)
    if hours == 0 { return "\(rest)m" }
    return rest == 0 ? "\(hours)h" : "\(hours)h \(rest)m"
}
