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
    /// Nil if there was nothing to import.
    public var interval: DateInterval?
}

extension ActivityStore {
    /// Where the Timing app keeps its data.
    public static let timingDatabase = URL.applicationSupportDirectory
        .appending(path: "info.eurocomp.Timing2/SQLite.db")

    /// Imported time is kept apart from recorded time, so that importing again can replace it.
    static func timingDevice(_ device: String) -> String { device + "-timing" }

    public func hasImportedTiming() throws -> Bool {
        try setting(.timingImported) != nil
    }

    /// Copies apps, window titles, times and projects up to the moment WaktuKu began recording on this Mac, because after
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
                INSERT INTO segment (started_at, ended_at, bundle_id, app_name, title, kind, device, project)
                SELECT startDate, MIN(endDate, ?1, startDate + \(Self.maxSegmentLength)),
                    \(Self.timingBundleID),
                    COALESCE(app.title, app.bundleIdentifier, app.executable, 'Unknown'),
                    COALESCE(title.stringValue, ''), 0, ?2, COALESCE(project.uuid, '')
                FROM timing.AppActivity AS activity
                JOIN timing.Application AS app ON app.id = activity.applicationID
                LEFT JOIN timing.Title AS title ON title.id = activity.titleID
                LEFT JOIN temp.timing_project AS project ON project.id = activity.projectID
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
        let newProjects = try transaction {
            let added = try addProjects(projects, apps: appProjects)
            try set("1", for: .timingImported)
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
                interval: count == 0 ? nil : DateInterval(
                    start: Date(timeIntervalSince1970: sqlite3_column_double($0, 2)),
                    end: Date(timeIntervalSince1970: sqlite3_column_double($0, 3))
                )
            )
        }[0]
    }

    // MARK: Projects

    private struct TimingProject {
        var timingID: Int64
        var parentID: Int64
        var name: String
        /// The WaktuKu project it becomes.
        var id: Project.ID
    }

    private static let timingBundleID = "COALESCE(app.bundleIdentifier, app.executable, app.title, 'Unknown')"

    /// Projects with time of their own, and empty ones the user made. Groups such as "My Life" are left out,
    /// because WaktuKu has no nested projects.
    private func timingProjects() throws -> [TimingProject] {
        let existing = Dictionary(
            try projects().map { ($0.name.lowercased(), $0.id) }, uniquingKeysWith: { first, _ in first }
        )
        return try query(
            """
            SELECT id, COALESCE(parentID, 0), title FROM timing.Project AS candidate
            WHERE NOT isArchived AND (
                EXISTS (SELECT 1 FROM timing.AppActivity WHERE projectID = candidate.id AND NOT isDeleted)
                OR NOT isSample AND NOT EXISTS (SELECT 1 FROM timing.Project WHERE parentID = candidate.id)
            )
            ORDER BY COALESCE(parentID, 0), listPosition
            """, []
        ) {
            let id = sqlite3_column_int64($0, 0)
            let name = Self.text($0, 2).trimmingCharacters(in: .whitespacesAndNewlines)
            return TimingProject(
                timingID: id, parentID: sqlite3_column_int64($0, 1), name: name,
                id: existing[name.lowercased()] ?? Self.projectID(timingID: id)
            )
        }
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
        func dominant(_ seconds: [Int64: Double], of total: Double) -> Project.ID? {
            seconds.first { byID[$0.key] != nil && $0.value >= 0.8 * total }.flatMap { byID[$0.key]?.id }
        }
        return Dictionary(grouping: rows, by: \.app).compactMapValues { rows in
            let total = rows.reduce(0) { $0 + $1.seconds }
            // Too little to tell.
            guard total >= 600 else { return nil }
            var own: [Int64: Double] = [:]
            var combined: [Int64: Double] = [:]
            for row in rows {
                own[row.project, default: 0] += row.seconds
                let parent = byID[row.project].map(\.parentID) ?? 0
                combined[byID[parent] == nil ? row.project : parent, default: 0] += row.seconds
            }
            return dominant(own, of: total) ?? dominant(combined, of: total)
        }
    }

    /// Keeps existing projects and app assignments. Returns how many projects were new. Call inside a transaction.
    private func addProjects(_ imported: [TimingProject], apps: [String: Project.ID]) throws -> Int {
        var projects = try projects()
        let before = projects.count
        for project in imported where !projects.contains(where: { $0.id == project.id }) {
            projects.append(Project(id: project.id, name: project.name))
        }
        let assigned = Set(projects.flatMap(\.apps))
        for (app, id) in apps.sorted(by: { $0.key < $1.key }) where !assigned.contains(app) {
            projects = projects.assigning(app: app, to: id)
        }
        try replaceProjects(projects, updatedAt: Date())
        return projects.count - before
    }
}
