import Foundation
import SQLite3

public struct StatsFilter: Equatable, Sendable {
    /// Every word has to be in the app name, window title, project name or name of a manual time entry. Case and accents don't matter.
    public var search = ""
    /// Device names. Empty for all devices.
    public var devices: Set<String> = []

    public init(search: String = "", devices: Set<String> = []) {
        self.search = search
        self.devices = devices
    }

    var words: [Substring] { ProjectClassifier.fold(search).split(whereSeparator: \.isWhitespace) }

    static func matches(_ words: [Substring], _ usage: Usage, project: String?) -> Bool {
        if words.isEmpty { return true }
        let text = ProjectClassifier.fold("\(usage.appName)\n\(usage.title)\n\(project ?? "")\n\(usage.entry)")
        return words.allSatisfy { text.contains($0) }
    }
}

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
        /// By the projects in `groups`. The key is nil for unassigned time.
        public var projects: [Project.ID?: TimeInterval]
        public var id: Date { interval.start }
        public var total: TimeInterval { projects.values.reduce(0, +) }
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
    public var projects: [ProjectNode] = []
    /// The same time without deeper nesting: outermost projects, and the projects directly inside them.
    public var groups: [ProjectTotal] = []
    /// From 0 to 1, where 0.5 is neutral. Nil when no project has a rating. Unassigned time is neutral.
    public var productivity: Double?
    /// The average of productive minus unproductive time for each weekday, Sunday first.
    public var weekdayBalance = [TimeInterval](repeating: 0, count: 7)
    /// The same for the average day, by hour.
    public var hourBalance = [TimeInterval](repeating: 0, count: 24)
    /// The longest matching window titles, only when searching.
    public var matches: [Usage] = []
    /// All devices with time in the range, also those that are filtered out.
    public var deviceNames: [String] = []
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

    private struct Owner {
        var app: Int
        var project: Int
        var match: Int?
    }

    private struct Key: Hashable {
        var bundleID: String
        var appName: String
        var title: String
        var project: String
        var entry: String
    }

    public init(
        store: ActivityStore, interval: DateInterval, filter: StatsFilter = StatsFilter(),
        now: Date = Date(), calendar: Calendar = .current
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
        let ratings = projects.map(\.productivity) + [0]
        let words = filter.words
        let macNames = try store.deviceNames()
        var devices: Set<String> = []
        // Nil when the search does not match.
        var owners: [Key: Owner?] = [:]
        var appIndexes: [String: Int] = [:]
        var apps: [AppTotal] = []
        var projectSeconds = [TimeInterval](repeating: 0, count: projects.count + 1)
        var projectMachineSeconds = projectSeconds
        var bucketSeconds = [[TimeInterval]](repeating: projectSeconds, count: bucketIntervals.count)
        var firstSlot = 0

        // Oldest first, so the search for the first hour never has to go back.
        try store.forEachSegment(in: interval) { row in
            let device = row.deviceName(macNames)
            devices.insert(device)
            guard filter.devices.isEmpty || filter.devices.contains(device) else { return }

            let start = max(row.start, interval.start.timeIntervalSince1970)
            let end = min(row.end, interval.end.timeIntervalSince1970)
            let key = Key(bundleID: row.bundleID, appName: row.appName, title: row.title, project: row.project, entry: row.entry)
            let owner: Owner
            if let known = owners[key] {
                guard let known else { return }
                owner = known
            } else {
                var usage = row.usage
                let project = classifier.position(of: usage)
                if !words.isEmpty {
                    guard StatsFilter.matches(words, usage, project: project.map { projects[$0].name }) else {
                        owners.updateValue(nil, forKey: key)
                        return
                    }
                    usage.importedProject = project.map { projects[$0].id }
                    matches.append(usage)
                }
                let app = appIndexes[key.bundleID] ?? apps.count
                if app == apps.count {
                    appIndexes[key.bundleID] = app
                    apps.append(AppTotal(bundleID: key.bundleID, appName: key.appName, seconds: 0))
                }
                owner = Owner(app: app, project: project ?? unassigned, match: words.isEmpty ? nil : matches.count - 1)
                owners[key] = owner
            }

            if row.kind == Kind.machine.rawValue {
                machineTotal += end - start
                apps[owner.app].machineSeconds += end - start
                projectMachineSeconds[owner.project] += end - start
                if let match = owner.match { matches[match].machineSeconds += end - start }
                return
            }
            total += end - start
            apps[owner.app].seconds += end - start
            projectSeconds[owner.project] += end - start
            if let match = owner.match { matches[match].seconds += end - start }
            let rating = ratings[owner.project]

            while slots[firstSlot].end <= start { firstSlot += 1 }
            var index = firstSlot
            while index < slots.count, slots[index].start < end {
                let slot = slots[index]
                let seconds = min(end, slot.end) - max(start, slot.start)
                hours[slot.hour] += seconds
                weekdays[slot.weekday] += seconds
                hourBalance[slot.hour] += seconds * rating
                weekdayBalance[slot.weekday] += seconds * rating
                bucketSeconds[slot.bucket][owner.project] += seconds
                index += 1
            }
        }

        let dayCount = Double(max(1, daysBegun))
        dailyAverage = total / dayCount
        hours = hours.map { $0 / dayCount }
        weekdays = zip(weekdays, weekdaysBegun).map { $0 / Double(max(1, $1)) }
        if total > 0, ratings.contains(where: { $0 != 0 }) {
            productivity = (hourBalance.reduce(0, +) / total + 1) / 2
        }
        hourBalance = hourBalance.map { $0 / dayCount }
        weekdayBalance = zip(weekdayBalance, weekdaysBegun).map { $0 / Double(max(1, $1)) }
        deviceNames = devices.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        matches = Array(
            matches.sorted { ($1.seconds, $1.machineSeconds, $0.title) < ($0.seconds, $0.machineSeconds, $1.title) }
                .prefix(100)
        )
        self.apps = apps.sorted {
            ($1.seconds, $1.machineSeconds, $0.appName) < ($0.seconds, $0.machineSeconds, $1.appName)
        }

        func sum(_ index: Int) -> ProjectTotal {
            ProjectTotal(
                project: index == unassigned ? nil : projects[index],
                seconds: projectSeconds[index], machineSeconds: projectMachineSeconds[index], usages: []
            )
        }
        let used = (0...projects.count).filter { projectSeconds[$0] > 0 || projectMachineSeconds[$0] > 0 }
        self.projects = ProjectNode.tree(used.map(sum), projects: projects)

        // The outermost project itself, or the one directly inside it.
        let groupOf = projects.map { projects.path(to: $0.id).prefix(2).last?.id } + [nil]
        groups = Dictionary(grouping: used) { groupOf[$0] }.map { id, members in
            ProjectTotal(
                project: projects.first { $0.id == id },
                seconds: members.reduce(0) { $0 + projectSeconds[$1] },
                machineSeconds: members.reduce(0) { $0 + projectMachineSeconds[$1] }, usages: []
            )
        }.sorted { a, b in
            if (a.project == nil) != (b.project == nil) { return b.project == nil }
            return (b.seconds, b.machineSeconds) < (a.seconds, a.machineSeconds)
        }
        buckets = zip(bucketIntervals, bucketSeconds).map { interval, seconds in
            var byGroup: [Project.ID?: TimeInterval] = [:]
            for (index, seconds) in seconds.enumerated() where seconds > 0 {
                byGroup[groupOf[index], default: 0] += seconds
            }
            return Bucket(interval: interval, projects: byGroup)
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
        var device: String
        var source: String
        var entry: String

        func deviceName(_ macNames: [String: String]) -> String {
            if !source.isEmpty { return source }
            return macNames[device]
                ?? (device.hasSuffix("-timing") ? "Timing" : device.isEmpty ? "This Mac" : "Another Mac")
        }

        /// Without its time.
        var usage: Usage {
            Usage(
                bundleID: bundleID, appName: appName, title: title, seconds: 0,
                importedProject: UUID(uuidString: project), entry: entry
            )
        }
    }

    /// Oldest first, without keeping all of them in memory.
    func forEachSegment(in interval: DateInterval, _ body: (SegmentRow) -> Void) throws {
        _ = try query(
            """
            SELECT started_at, ended_at, bundle_id, app_name, title, kind, device, source, \(Self.entryColumns)
            FROM \(Self.withEntries) WHERE \(Self.overlaps) AND ended_at > started_at ORDER BY started_at
            """,
            [.date(interval.start), .date(interval.end)]
        ) {
            body(SegmentRow(
                start: sqlite3_column_double($0, 0), end: sqlite3_column_double($0, 1),
                bundleID: Self.text($0, 2), appName: Self.text($0, 3), title: Self.text($0, 4),
                kind: sqlite3_column_int64($0, 5), project: Self.text($0, 8),
                device: Self.text($0, 6), source: Self.text($0, 7), entry: Self.text($0, 9)
            ))
        }
    }
}
