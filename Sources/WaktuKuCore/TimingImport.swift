import CryptoKit
import Foundation
import SQLite3

public enum TimingImportError: Error, LocalizedError, Equatable {
    case importedOnAnotherMac
    case unexpectedFormat

    public var errorDescription: String? {
        switch self {
        case .importedOnAnotherMac:
            "Timing history was already imported on another Mac and is part of your synced history."
        case .unexpectedFormat:
            "This version of Timing stores its data in a way WaktuKu does not know. Nothing was imported."
        }
    }
}

public struct TimingImportResult: Equatable, Sendable {
    public var activities: Int
    public var seconds: TimeInterval
    /// How many projects WaktuKu did not have yet.
    public var newProjects: Int
    public var manualEntries: Int
    /// Nil if there was nothing to import.
    public var interval: DateInterval?
}

extension ActivityStore {
    /// Where the Timing app keeps its data.
    public static let timingDatabase = URL.applicationSupportDirectory
        .appending(path: "info.eurocomp.Timing2/SQLite.db")

    /// Imported time is kept apart from recorded time, so that importing again can replace it.
    static func timingDevice(_ device: String) -> String { device + "-timing" }

    public enum TimingImportState: Sendable {
        case none
        /// Made by a version that did not import everything yet, such as devices or manual time entries.
        case outdated
        case current
    }

    private static let timingImportVersion = "3"

    public func timingImportState() throws -> TimingImportState {
        switch try setting(.timingImported) {
        case nil: .none
        case Self.timingImportVersion: .current
        default: .outdated
        }
    }

    /// Copies apps, window titles, times, manual entries and projects up to the moment WaktuKu began recording on this Mac, because after
    /// that both apps recorded the same time. Timing's database is opened read-only.
    public func importTiming(from file: URL = timingDatabase) throws -> TimingImportResult {
        try importTiming(from: file, machineID: SyncEngine.hardwareID())
    }

    func importTiming(from file: URL, machineID: String, batchSize: Int64 = 20_000) throws -> TimingImportResult {
        let device = Self.timingDevice(try deviceID(machineID: machineID))
        // Timing syncs between Macs itself, so another Mac's import has most likely the same content.
        let others: [Void] = try query(
            "SELECT 1 FROM segment WHERE device LIKE '%-timing' AND device <> ? LIMIT 1", [.text(device)]
        ) { _ in () }
        guard others.isEmpty else { throw TimingImportError.importedOnAnotherMac }

        try run("ATTACH ? AS timing", [.text(file.absoluteString + "?mode=ro")])
        defer { try? execute("DETACH timing") }

        let range = try query(
            "SELECT COALESCE(MIN(startDate), 1e9), COALESCE(MAX(startDate), 1e9) FROM timing.AppActivity",
            []
        ) { (first: sqlite3_column_double($0, 0), last: sqlite3_column_double($0, 1)) }[0]
        // Seconds since 1970, between 2001 and 2100. Anything else would end up on the wrong dates.
        guard range.first >= 1e9, range.last < 4.1e9 else { throw TimingImportError.unexpectedFormat }

        let recordingBegan = try query("SELECT COALESCE(MIN(started_at), 1e12) FROM segment WHERE device = ''", []) {
            sqlite3_column_double($0, 0)
        }[0]

        let projects = try timingProjects()
        let appProjects = try timingAppProjects(projects, since: range.last - 365 * 86400)
        try execute("CREATE TEMP TABLE timing_project (id INTEGER PRIMARY KEY, uuid TEXT NOT NULL)")
        defer { try? execute("DROP TABLE timing_project") }
        for project in projects {
            try run("INSERT INTO timing_project VALUES (?, ?)", [.int(project.timingID), .text(project.id.uuidString)])
        }

        // Short transactions, so that recording can continue in between.
        while try !query("SELECT 1 FROM segment WHERE device = ? LIMIT 1", [.text(device)], row: { _ in () }).isEmpty {
            try run(
                "DELETE FROM segment WHERE id IN (SELECT id FROM segment WHERE device = ? LIMIT ?)",
                [.text(device), .int(batchSize)]
            )
        }
        // IDs are huge and far apart, so find the end of each batch by counting rows.
        var start = Int64.min
        while let end = try query(
            "SELECT MAX(id) FROM (SELECT id FROM timing.AppActivity WHERE id > ? ORDER BY id LIMIT ?)",
            [.int(start), .int(batchSize)],
            row: { sqlite3_column_type($0, 0) == SQLITE_NULL ? nil : sqlite3_column_int64($0, 0) }
        )[0] {
            try run(
                """
                INSERT INTO segment (started_at, ended_at, bundle_id, app_name, title, kind, device, project, source)
                SELECT startDate, MIN(endDate, ?1, startDate + \(Self.maxSegmentLength)),
                    \(Self.timingBundleID),
                    COALESCE(app.title, app.bundleIdentifier, app.executable, 'Unknown'),
                    COALESCE(title.stringValue, ''), 0, ?2, COALESCE(project.uuid, ''),
                    COALESCE(device.displayName, '')
                FROM timing.AppActivity AS activity
                JOIN timing.Application AS app ON app.id = activity.applicationID
                LEFT JOIN timing.Title AS title ON title.id = activity.titleID
                LEFT JOIN temp.timing_project AS project ON project.id = activity.projectID
                LEFT JOIN timing.Device AS device ON device.localID = activity.localDeviceID
                WHERE activity.id > ?3 AND activity.id <= ?4 AND NOT activity.isDeleted
                    AND endDate > startDate AND startDate < ?1
                    AND COALESCE(app.bundleIdentifier, '') NOT IN ('com.apple.loginwindow', 'com.apple.ScreenSaver.Engine')
                """,
                [
                    .date(Date(timeIntervalSince1970: recordingBegan)), .text(device), .int(start), .int(end),
                ]
            )
            start = end
        }
        let manualEntries = try importTimingEntries(
            to: device, projects: Dictionary(uniqueKeysWithValues: projects.map { ($0.timingID, $0.id) }),
            until: recordingBegan
        )
        let newProjects = try transaction {
            let added = try addProjects(projects, apps: appProjects)
            try set(Self.timingImportVersion, for: .timingImported)
            // The next sync has to send days it already considered done.
            try run("DELETE FROM setting WHERE key = ?", [.text(Setting.exportedThrough.rawValue)])
            return added
        }

        return try query(
            """
            SELECT COUNT(*), COALESCE(SUM(ended_at - started_at), 0), MIN(started_at), MAX(ended_at)
            FROM segment WHERE device = ?
            """,
            [.text(device)]
        ) {
            let count = Int(sqlite3_column_int64($0, 0))
            return TimingImportResult(
                activities: count,
                seconds: sqlite3_column_double($0, 1),
                newProjects: newProjects,
                manualEntries: manualEntries,
                interval: count == 0 ? nil : DateInterval(
                    start: Date(timeIntervalSince1970: sqlite3_column_double($0, 2)),
                    end: Date(timeIntervalSince1970: sqlite3_column_double($0, 3))
                )
            )
        }[0]
    }

    // MARK: Manual time entries

    /// Most entries cover time that was also recorded automatically. That time keeps its apps and window titles, but
    /// moves to the entry's project, so nothing is counted twice. Only the gaps are added. Returns how many entries
    /// there were.
    private func importTimingEntries(to device: String, projects: [Int64: Project.ID], until limit: Double) throws -> Int {
        let entries = try query(
            """
            SELECT startDate, endDate, COALESCE(projectID, 0), COALESCE(title, ''), COALESCE(notes, '')
            FROM timing.TaskActivity
            WHERE NOT isDeleted AND NOT COALESCE(isRunning, 0) AND endDate > startDate AND startDate < ?
            ORDER BY startDate, endDate
            """,
            [.double(limit)]
        ) {
            (
                start: sqlite3_column_double($0, 0), end: min(sqlite3_column_double($0, 1), limit),
                project: projects[sqlite3_column_int64($0, 2)]?.uuidString ?? "",
                name: [Self.text($0, 3), Self.text($0, 4)].filter { !$0.isEmpty }.joined(separator: " – ")
            )
        }
        try transaction {
            var covered = -Double.infinity
            for entry in entries {
                // Where entries overlap, the first one counts.
                let start = max(entry.start, covered)
                guard start < entry.end else { continue }
                covered = entry.end
                try split(device, at: start)
                try split(device, at: entry.end)
                try run(
                    """
                    UPDATE segment SET entry = ?1, project = CASE ?2 WHEN '' THEN project ELSE ?2 END
                    WHERE device = ?3 AND started_at >= ?4 AND started_at < ?5
                    """,
                    [.text(entry.name), .text(entry.project), .text(device), .double(start), .double(entry.end)]
                )
                let recorded = try query(
                    """
                    SELECT started_at, ended_at FROM segment
                    WHERE device = ? AND started_at >= ? AND started_at < ? ORDER BY started_at
                    """,
                    [.text(device), .double(start), .double(entry.end)]
                ) { (start: sqlite3_column_double($0, 0), end: sqlite3_column_double($0, 1)) }
                var time = start
                for gapEnd in recorded + [(start: entry.end, end: entry.end)] {
                    // Shorter gaps are only the time between two samples.
                    if gapEnd.start - time >= 1 {
                        try addManualTime(entry.name, project: entry.project, device, from: time, to: gapEnd.start)
                    }
                    time = max(time, gapEnd.end)
                }
            }
        }
        return entries.count
    }

    private func addManualTime(
        _ name: String, project: String, _ device: String, from start: Double, to end: Double
    ) throws {
        var start = start
        while start < end {
            let next = min(end, start + Double(Self.maxSegmentLength))
            try run(
                """
                INSERT INTO segment (started_at, ended_at, bundle_id, app_name, title, device, project, source)
                VALUES (?, ?, 'manual-entry', 'Manual entry', ?, ?, ?, 'Manual entry')
                """,
                [.double(start), .double(next), .text(name), .text(device), .text(project)]
            )
            start = next
        }
    }

    /// Cuts segments in two, so that none crosses this moment.
    private func split(_ device: String, at time: Double) throws {
        let crossing = "device = ?1 AND started_at < ?2 AND ended_at > ?2 AND started_at >= ?2 - \(Self.maxSegmentLength)"
        try run(
            """
            INSERT INTO segment (started_at, ended_at, bundle_id, app_name, title, kind, device, project, source, entry)
            SELECT ?2, ended_at, bundle_id, app_name, title, kind, device, project, source, entry
            FROM segment WHERE \(crossing)
            """,
            [.text(device), .double(time)]
        )
        try run("UPDATE segment SET ended_at = ?2 WHERE \(crossing)", [.text(device), .double(time)])
    }

    // MARK: Projects

    private struct TimingProject {
        var timingID: Int64
        var parentID: Int64
        var name: String
        var productivity: Double
        /// The WaktuKu project it becomes.
        var id: Project.ID
    }

    private static let timingBundleID = "COALESCE(app.bundleIdentifier, app.executable, app.title, 'Unknown')"

    /// Projects with time, the ones the user made, and the groups that contain them.
    private func timingProjects() throws -> [TimingProject] {
        let existing = Dictionary(
            try projects().map { ($0.name.lowercased(), $0.id) }, uniquingKeysWith: { first, _ in first }
        )
        let all = try query(
            """
            SELECT id, COALESCE(parentID, 0), title, COALESCE(productivityScore, 0),
                NOT isSample OR EXISTS (
                    SELECT 1 FROM timing.AppActivity WHERE projectID = candidate.id AND NOT isDeleted
                ) OR EXISTS (
                    SELECT 1 FROM timing.TaskActivity WHERE projectID = candidate.id AND NOT isDeleted
                )
            FROM timing.Project AS candidate WHERE NOT isArchived
            ORDER BY COALESCE(parentID, 0), listPosition
            """, []
        ) {
            let id = sqlite3_column_int64($0, 0)
            let name = Self.text($0, 2).trimmingCharacters(in: .whitespacesAndNewlines)
            let project = TimingProject(
                timingID: id, parentID: sqlite3_column_int64($0, 1), name: name,
                // Timing's five ratings are half a point apart.
                productivity: max(-1, min(1, (sqlite3_column_double($0, 3) * 2).rounded() / 2)),
                id: existing[name.lowercased()] ?? Self.projectID(timingID: id)
            )
            return (project: project, isUsed: sqlite3_column_int64($0, 4) != 0)
        }
        let parents = Dictionary(uniqueKeysWithValues: all.map { ($0.project.timingID, $0.project.parentID) })
        var needed: Set<Int64> = []
        for (project, isUsed) in all where isUsed {
            var id = project.timingID
            while let parent = parents[id], needed.insert(id).inserted { id = parent }
        }
        return all.map(\.project).filter { needed.contains($0.timingID) }
    }

    /// Always the same for the same Timing project, so importing again does not add it twice.
    private static func projectID(timingID: Int64) -> Project.ID {
        let bytes = Array(SHA256.hash(data: Data("timing-project-\(timingID)".utf8)))
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    /// Apps that spent at least 80% of their recent time in one project, so that new time is sorted alike. For
    /// apps spread over sub-projects, such as browsers, the project above them counts.
    private func timingAppProjects(_ projects: [TimingProject], since start: Double) throws -> [String: Project.ID] {
        let rows = try query(
            """
            SELECT \(Self.timingBundleID), COALESCE(activity.projectID, 0), SUM(endDate - startDate)
            FROM timing.AppActivity AS activity JOIN timing.Application AS app ON app.id = activity.applicationID
            WHERE NOT activity.isDeleted AND startDate >= ? AND endDate > startDate
            GROUP BY 1, 2
            """,
            [.date(Date(timeIntervalSince1970: start))]
        ) { (app: Self.text($0, 0), project: sqlite3_column_int64($0, 1), seconds: sqlite3_column_double($0, 2)) }

        let byID = Dictionary(uniqueKeysWithValues: projects.map { ($0.timingID, $0) })
        func path(to id: Int64) -> [Int64] {
            var path: [Int64] = []
            var next = id
            while let project = byID[next], !path.contains(next) {
                path.append(next)
                next = project.parentID
            }
            return path
        }
        // Groups without time of their own, such as "My Life", say nothing about an app.
        let used = Set(rows.map(\.project))
        return Dictionary(grouping: rows, by: \.app).compactMapValues { rows in
            let total = rows.reduce(0) { $0 + $1.seconds }
            // Too little to tell.
            guard total >= 600 else { return nil }
            var seconds: [Int64: Double] = [:]
            for row in rows {
                for id in path(to: row.project) { seconds[id, default: 0] += row.seconds }
            }
            // At 80%, all candidates are on one path, so the longest path is the most specific.
            return seconds.filter { used.contains($0.key) && $0.value >= 0.8 * total }
                .max { path(to: $0.key).count < path(to: $1.key).count }
                .flatMap { byID[$0.key]?.id }
        }
    }

    /// Keeps existing projects and app assignments, and only fills in groups and ratings that are not set. Returns how many projects were new. Call inside a transaction.
    private func addProjects(_ imported: [TimingProject], apps: [String: Project.ID]) throws -> Int {
        var projects = try projects()
        let before = projects.count
        let byTimingID = Dictionary(uniqueKeysWithValues: imported.map { ($0.timingID, $0.id) })
        for project in imported {
            let parentID = byTimingID[project.parentID]
            if let index = projects.firstIndex(where: { $0.id == project.id }) {
                if projects[index].parentID == nil, parentID != project.id { projects[index].parentID = parentID }
                if projects[index].productivity == 0 { projects[index].productivity = project.productivity }
            } else {
                projects.append(Project(
                    id: project.id, name: project.name, parentID: parentID, productivity: project.productivity
                ))
            }
        }
        let assigned = Set(projects.flatMap(\.apps))
        for (app, id) in apps.sorted(by: { $0.key < $1.key }) where !assigned.contains(app) {
            projects = projects.assigning(app: app, to: id)
        }
        try replaceProjects(projects, updatedAt: Date())
        return projects.count - before
    }
}
