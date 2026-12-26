import Foundation

/// Finds out how long the user was away, to ask what they did.
public struct AwayPeriod: Sendable {
    /// After a shorter visit, such as checking the time, both periods count as one.
    private static let shortVisit: TimeInterval = 5 * 60

    private var left: Date?
    private var unanswered: DateInterval?

    public init() {}

    /// Only the first call counts until the user returns.
    public mutating func leave(at date: Date) { left = left ?? date }

    /// Returns the time away if it is worth asking about. That is not the case overnight.
    public mutating func comeBack(at now: Date, minimum: TimeInterval, calendar: Calendar = .current) -> DateInterval? {
        guard var start = left else { return nil }
        left = nil
        if let unanswered, start.timeIntervalSince(unanswered.end) < Self.shortVisit { start = unanswered.start }
        guard start < now, calendar.isDate(start, inSameDayAs: now) else {
            unanswered = nil
            return nil
        }
        let interval = DateInterval(start: start, end: now)
        unanswered = interval
        return interval.duration >= minimum ? interval : nil
    }

    /// The question was answered or closed, so later periods have nothing to do with this one.
    public mutating func answer() { unanswered = nil }
}
