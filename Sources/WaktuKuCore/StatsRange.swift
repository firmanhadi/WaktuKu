import Foundation

/// The dates that statistics are shown for: whole days, up to but not including `interval.end`.
public struct StatsRange: Equatable, Sendable {
    public enum Preset: String, CaseIterable, Sendable {
        case past7Days = "Past 7 Days"
        case past15Days = "Past 15 Days"
        case past30Days = "Past 30 Days"
        case past90Days = "Past 90 Days"
        case past365Days = "Past 365 Days"
        case today = "Today"
        case thisWeek = "This Week"
        case thisMonth = "This Month"
        case thisQuarter = "This Quarter"
        case thisYear = "This Year"
        case yesterday = "Yesterday"
        case lastWeek = "Last Week"
        case lastMonth = "Last Month"

        /// Ranges that end today.
        public static let recent: [Preset] = [.past7Days, .past15Days, .past30Days, .past90Days, .past365Days]
        public static let current: [Preset] = [.today, .thisWeek, .thisMonth, .thisQuarter, .thisYear]
        public static let previous: [Preset] = [.yesterday, .lastWeek, .lastMonth]
    }

    /// How far the previous and next range are.
    private enum Step: Equatable {
        case days(Int), weeks, months(Int)

        func add(_ count: Int, to date: Date, _ calendar: Calendar) -> Date {
            switch self {
            case .days(let days): calendar.date(byAdding: .day, value: days * count, to: date)!
            case .weeks: calendar.date(byAdding: .weekOfYear, value: count, to: date)!
            case .months(let months): calendar.date(byAdding: .month, value: months * count, to: date)!
            }
        }
    }

    public private(set) var interval: DateInterval
    /// Nil for dates the user picked or moved to.
    public private(set) var preset: Preset?
    private var step: Step

    public init(_ preset: Preset, now: Date = Date(), calendar: Calendar = .current) {
        self.preset = preset
        let today = calendar.startOfDay(for: now)
        func first(_ unit: Calendar.Component) -> Date { calendar.dateInterval(of: unit, for: now)!.start }

        let start: Date
        switch preset {
        case .past7Days: (start, step) = Self.past(7, today, calendar)
        case .past15Days: (start, step) = Self.past(15, today, calendar)
        case .past30Days: (start, step) = Self.past(30, today, calendar)
        case .past90Days: (start, step) = Self.past(90, today, calendar)
        case .past365Days: (start, step) = Self.past(365, today, calendar)
        case .today: (start, step) = (today, .days(1))
        case .yesterday: (start, step) = (Step.days(1).add(-1, to: today, calendar), .days(1))
        case .thisWeek: (start, step) = (first(.weekOfYear), .weeks)
        case .lastWeek: (start, step) = (Step.weeks.add(-1, to: first(.weekOfYear), calendar), .weeks)
        case .thisMonth: (start, step) = (first(.month), .months(1))
        case .lastMonth: (start, step) = (Step.months(1).add(-1, to: first(.month), calendar), .months(1))
        case .thisQuarter:
            let monthsIntoQuarter = (calendar.component(.month, from: now) - 1) % 3
            (start, step) = (Step.months(1).add(-monthsIntoQuarter, to: first(.month), calendar), .months(3))
        case .thisYear: (start, step) = (first(.year), .months(12))
        }
        interval = DateInterval(start: start, end: step.add(1, to: start, calendar))
    }

    private static func past(_ days: Int, _ today: Date, _ calendar: Calendar) -> (Date, Step) {
        (Step.days(1).add(1 - days, to: today, calendar), .days(days))
    }

    /// Both days are included, in either order.
    public init(from first: Date, through last: Date, calendar: Calendar = .current) {
        let start = calendar.startOfDay(for: min(first, last))
        let lastStart = calendar.startOfDay(for: max(first, last))
        let days = calendar.dateComponents([.day], from: start, to: lastStart).day! + 1
        step = .days(days)
        interval = DateInterval(start: start, end: step.add(1, to: start, calendar))
    }

    public func shifted(by count: Int, calendar: Calendar = .current) -> StatsRange {
        var range = self
        range.preset = nil
        let start = step.add(count, to: interval.start, calendar)
        range.interval = DateInterval(start: start, end: step.add(1, to: start, calendar))
        return range
    }

    /// The last day in the range.
    public func lastDay(calendar: Calendar = .current) -> Date {
        calendar.date(byAdding: .day, value: -1, to: interval.end)!
    }

    /// Moves presets such as "Today" along when a new day starts.
    public func updated(now: Date = Date(), calendar: Calendar = .current) -> StatsRange {
        preset.map { StatsRange($0, now: now, calendar: calendar) } ?? self
    }
}
