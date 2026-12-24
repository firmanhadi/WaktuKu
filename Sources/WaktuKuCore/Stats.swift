import Foundation
import SQLite3

/// Where time went in a longer range. Everything except the machine totals is active time.
public struct Stats: Equatable, Sendable {
    public enum BucketUnit: Sendable {
        case day, week, month

        var component: Calendar.Component {
            switch self {
            case .day: .day
            case .week: .weekOfYear
            case .month: .month
            }
        }
    }

    public struct Bucket: Identifiable, Equatable, Sendable {
        public var interval: DateInterval
        /// The key is nil for unassigned time.
        public var projects: [Project.ID?: TimeInterval]
        public var id: Date { interval.start }
        public var total: TimeInterval { projects.values.reduce(0, +) }
    }

    public struct ProjectSum: Identifiable, Equatable, Sendable {
        /// Nil for time that matches no project.
        public var project: Project?
        public var seconds: TimeInterval
        public var machineSeconds: TimeInterval
        public var id: UUID? { project?.id }
    }

    public var interval: DateInterval
    public var total: TimeInterval = 0
    public var machineTotal: TimeInterval = 0
    /// Averages count every day that has begun, also days without activity.
    public var dailyAverage: TimeInterval = 0
    /// The average for each weekday, Sunday first.
    public var weekdays = [TimeInterval](repeating: 0, count: 7)
    /// The average day, by hour.
    public var hours = [TimeInterval](repeating: 0, count: 24)
    /// Longest first.
    public var apps: [AppTotal] = []
    /// Longest first, with unassigned time last.
    public var projects: [ProjectSum] = []
    public var bucketUnit: BucketUnit
    public var buckets: [Bucket] = []

    /// One hour of the range.
    private struct Slot {
        var start: Double
        var end: Double
        var hour: Int
        var weekday: Int
        var bucket: Int
    }

    private struct Key: Hashable {
        var bundleID: String
        var appName: String
        var title: String
        var project: String
    }

    public init(
        store: ActivityStore, interval: DateInterval, now: Date = Date(), calendar: Calendar = .current
    ) throws {
        self.interval = interval
        let days = calendar.dateComponents([.day], from: interval.start, to: interval.end).day!
        bucketUnit = days <= 31 ? .day : days <= 183 ? .week : .month

        var bucketIntervals: [DateInterval] = []
        var start = interval.start
        while start < interval.end {
            let end = min(calendar.dateInterval(of: bucketUnit.component, for: start)!.end, interval.end)
            bucketIntervals.append(DateInterval(start: start, end: end))
            start = end
        }

        var slots: [Slot] = []
        var daysBegun = 0
        var weekdaysBegun = [Int](repeating: 0, count: 7)
        var bucket = 0
        var day = interval.start
        while day < interval.end {
            let nextDay = calendar.date(byAdding: .day, value: 1, to: day)!
            let weekday = calendar.component(.weekday, from: day) - 1
            if day <= now {
                daysBegun += 1
                weekdaysBegun[weekday] += 1
            }
            while bucketIntervals[bucket].end <= day { bucket += 1 }
            // Ask the calendar for each hour: a day is not always 24 hours.
            var hour = day
            while hour < nextDay {
                let end = min(calendar.date(byAdding: .hour, value: 1, to: hour)!, nextDay)
                slots.append(Slot(
                    start: hour.timeIntervalSince1970, end: end.timeIntervalSince1970,
                    hour: calendar.component(.hour, from: hour), weekday: weekday, bucket: bucket
                ))
                hour = end
            }
            day = nextDay
        }

        let projects = try store.projects()
        let classifier = ProjectClassifier(projects: projects)
        let unassigned = projects.count
        var owners: [Key: (app: Int, project: Int)] = [:]
        var appIndexes: [String: Int] = [:]
        var apps: [AppTotal] = []
        var projectSeconds = [TimeInterval](repeating: 0, count: projects.count + 1)
        var projectMachineSeconds = projectSeconds
        var bucketSeconds = [[TimeInterval]](repeating: projectSeconds, count: bucketIntervals.count)
        var firstSlot = 0

        // Oldest first, so the search for the first hour never has to go back.
        try store.forEachSegment(in: interval) { row in
            let start = max(row.start, interval.start.timeIntervalSince1970)
            let end = min(row.end, interval.end.timeIntervalSince1970)
            let key = Key(bundleID: row.bundleID, appName: row.appName, title: row.title, project: row.project)
            let owner: (app: Int, project: Int)
            if let known = owners[key] {
                owner = known
            } else {
                let app = appIndexes[key.bundleID] ?? apps.count
                if app == apps.count {
                    appIndexes[key.bundleID] = app
                    apps.append(AppTotal(bundleID: key.bundleID, appName: key.appName, seconds: 0))
                }
                let project = classifier.position(of: Usage(
                    bundleID: key.bundleID, appName: key.appName, title: key.title, seconds: 0,
                    importedProject: UUID(uuidString: key.project)
                ))
                owner = (app, project ?? unassigned)
                owners[key] = owner
            }

            if row.kind == Kind.machine.rawValue {
                machineTotal += end - start
                apps[owner.app].machineSeconds += end - start
                projectMachineSeconds[owner.project] += end - start
                return
            }
            total += end - start
            apps[owner.app].seconds += end - start
            projectSeconds[owner.project] += end - start

            while slots[firstSlot].end <= start { firstSlot += 1 }
            var index = firstSlot
            while index < slots.count, slots[index].start < end {
                let slot = slots[index]
                let seconds = min(end, slot.end) - max(start, slot.start)
                hours[slot.hour] += seconds
                weekdays[slot.weekday] += seconds
                bucketSeconds[slot.bucket][owner.project] += seconds
                index += 1
            }
        }

        dailyAverage = total / Double(max(1, daysBegun))
        hours = hours.map { $0 / Double(max(1, daysBegun)) }
        weekdays = zip(weekdays, weekdaysBegun).map { $0 / Double(max(1, $1)) }
        self.apps = apps.sorted {
            ($1.seconds, $1.machineSeconds, $0.appName) < ($0.seconds, $0.machineSeconds, $1.appName)
        }
        self.projects = (0...projects.count).compactMap { index in
            guard projectSeconds[index] > 0 || projectMachineSeconds[index] > 0 else { return nil }
            return ProjectSum(
                project: index == unassigned ? nil : projects[index],
                seconds: projectSeconds[index], machineSeconds: projectMachineSeconds[index]
            )
        }.sorted { a, b in
            if (a.project == nil) != (b.project == nil) { return b.project == nil }
            return (b.seconds, b.machineSeconds) < (a.seconds, a.machineSeconds)
        }
        buckets = zip(bucketIntervals, bucketSeconds).map { interval, seconds in
            var byProject: [Project.ID?: TimeInterval] = [:]
            for (index, seconds) in seconds.enumerated() where seconds > 0 {
                byProject[index == unassigned ? nil : projects[index].id] = seconds
            }
            return Bucket(interval: interval, projects: byProject)
        }
    }
}

extension ActivityStore {
    struct SegmentRow {
        var start: Double
        var end: Double
        var bundleID: String
        var appName: String
        var title: String
        var kind: Int64
        var project: String
    }

    /// Oldest first, without keeping all of them in memory.
    func forEachSegment(in interval: DateInterval, _ body: (SegmentRow) -> Void) throws {
        _ = try query(
            """
            SELECT started_at, ended_at, bundle_id, app_name, title, kind, project
            FROM segment WHERE \(Self.overlaps) AND ended_at > started_at ORDER BY started_at
            """,
            [.date(interval.start), .date(interval.end)]
        ) {
            body(SegmentRow(
                start: sqlite3_column_double($0, 0), end: sqlite3_column_double($0, 1),
                bundleID: Self.text($0, 2), appName: Self.text($0, 3), title: Self.text($0, 4),
                kind: sqlite3_column_int64($0, 5), project: Self.text($0, 6)
            ))
        }
    }
}
