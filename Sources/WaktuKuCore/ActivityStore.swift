import Foundation
import SQLite3

/// What the user is doing at one moment.
public struct Activity: Equatable, Sendable {
    public var bundleID: String
    public var appName: String
    public var title: String

    public init(bundleID: String, appName: String, title: String = "") {
        self.bundleID = bundleID
        self.appName = appName
        self.title = title
    }
}

/// Stored in the database; do not renumber.
public enum Kind: Int64, Sendable {
    /// Someone was using the computer.
    case active = 0
    /// The computer was working while nobody used it.
    case machine = 1
}

// In all totals, `seconds` is active time and does not include `machineSeconds`.

public struct AppTotal: Identifiable, Equatable, Sendable {
    public var bundleID: String
    public var appName: String
    public var seconds: TimeInterval
    public var machineSeconds: TimeInterval = 0
    public var id: String { bundleID }
}

public struct TitleTotal: Identifiable, Equatable, Sendable {
    public var title: String
    public var seconds: TimeInterval
    public var machineSeconds: TimeInterval = 0
    public var id: String { title }
}

public struct StoreError: Error, LocalizedError {
    public var message: String
    public var errorDescription: String? { message }
}

/// SQLite storage for activity segments. Use from one thread at a time.
public final class ActivityStore {
    /// No segment may be longer, in seconds.
    static let maxSegmentLength = 86400

    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Pass ":memory:" for a temporary database.
    public init(path: String) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            let error = lastError("open \(path)")
            sqlite3_close_v2(db)
            db = nil
            throw error
        }
        sqlite3_busy_timeout(db, 2000)
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA synchronous = NORMAL")
        try execute("""
            CREATE TABLE IF NOT EXISTS segment (
                id INTEGER PRIMARY KEY,
                started_at REAL NOT NULL,
                ended_at REAL NOT NULL,
                bundle_id TEXT NOT NULL,
                app_name TEXT NOT NULL,
                title TEXT NOT NULL DEFAULT ''
            )
            """)
        // Added in version 3. Everything recorded before is active time.
        try addColumn("kind", "INTEGER NOT NULL DEFAULT 0", to: "segment")
        try execute("""
            CREATE TABLE IF NOT EXISTS project (
                id TEXT PRIMARY KEY,
                position INTEGER NOT NULL,
                name TEXT NOT NULL,
                keywords TEXT NOT NULL
            )
            """)
        // Added in version 4.
        try addColumn("apps", "TEXT NOT NULL DEFAULT ''", to: "project")
        // Added in version 5. The device is empty for time recorded on this Mac.
        try addColumn("device", "TEXT NOT NULL DEFAULT ''", to: "segment")
        // The project that imported time was assigned to. Empty for recorded time, which rules sort.
        try addColumn("project", "TEXT NOT NULL DEFAULT ''", to: "segment")
        try execute("CREATE INDEX IF NOT EXISTS segment_device_started_at ON segment (device, started_at)")
        try execute("CREATE INDEX IF NOT EXISTS segment_started_at ON segment (started_at)")
        try execute("DROP INDEX IF EXISTS segment_ended_at")
        try execute("CREATE TABLE IF NOT EXISTS setting (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        try execute("CREATE TABLE IF NOT EXISTS imported_file (path TEXT PRIMARY KEY, digest TEXT NOT NULL)")
        // Added in version 6. The source is the device name that came with imported time.
        try addColumn("source", "TEXT NOT NULL DEFAULT ''", to: "segment")
        try addColumn("parent", "TEXT NOT NULL DEFAULT ''", to: "project")
        try addColumn("productivity", "REAL NOT NULL DEFAULT 0", to: "project")
        try execute("CREATE TABLE IF NOT EXISTS device_name (device TEXT PRIMARY KEY, name TEXT NOT NULL)")
        // Added in version 7. The name of the manual time entry that covers imported time.
        try addColumn("entry", "TEXT NOT NULL DEFAULT ''", to: "segment")
        try addColumn("titles", "TEXT NOT NULL DEFAULT ''", to: "project")
        // One per line, with a tab between the bundle ID and the keyword.
        try addColumn("app_keywords", "TEXT NOT NULL DEFAULT ''", to: "project")
        // Added in version 10. The entry of the user that covers this time.
        try addColumn("entry_id", "TEXT NOT NULL DEFAULT ''", to: "segment")
        try createEntryTable()
        try execute("PRAGMA user_version = 10")
    }

    private func addColumn(_ column: String, _ definition: String, to table: String) throws {
        let existing = try query("SELECT name FROM pragma_table_info(?)", [.text(table)]) { Self.text($0, 0) }
        if !existing.contains(column) {
            try execute("ALTER TABLE \(table) ADD COLUMN \(column) \(definition)")
        }
    }

    deinit { sqlite3_close_v2(db) }

    // MARK: Writing

    func insert(_ activity: Activity, _ kind: Kind, from start: Date, to end: Date) throws -> Int64 {
        try run(
            "INSERT INTO segment (started_at, ended_at, bundle_id, app_name, title, kind) VALUES (?, ?, ?, ?, ?, ?)",
            [
                .date(start), .date(end), .text(activity.bundleID), .text(activity.appName), .text(activity.title),
                .int(kind.rawValue),
            ]
        )
        return sqlite3_last_insert_rowid(db)
    }

    func extend(_ id: Int64, to date: Date) throws {
        try run("UPDATE segment SET ended_at = ? WHERE id = ?", [.date(date), .int(id)])
    }

    /// Removes active time recorded between `start` and `end`, used when that time turns out to be idle.
    func discardActive(from start: Date, to end: Date) throws {
        guard start < end else { return }
        try transaction {
            try run(
                "DELETE FROM segment WHERE device = '' AND kind = 0 AND started_at >= ? AND ended_at <= ?",
                [.date(start), .date(end)]
            )
            try run(
                """
                UPDATE segment SET ended_at = ?
                WHERE device = '' AND kind = 0 AND started_at < ? AND ended_at > ? AND ended_at <= ?
                """,
                [.date(start), .date(start), .date(start), .date(end)]
            )
        }
    }

    /// Replaces the whole project list. Recorded activity is not touched.
    public func saveProjects(_ projects: [Project], at now: Date = Date()) throws {
        try transaction { try replaceProjects(projects, updatedAt: now) }
    }

    /// Call inside a transaction.
    func replaceProjects(_ projects: [Project], updatedAt: Date) throws {
        try run("DELETE FROM project", [])
        for (position, project) in projects.map(\.cleaned).inTreeOrder().enumerated() {
            try run(
                """
                INSERT INTO project (id, position, name, keywords, apps, parent, productivity, titles, app_keywords)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    .text(project.id.uuidString), .int(Int64(position)), .text(project.name),
                    .text(project.keywords.joined(separator: "\n")), .text(project.apps.joined(separator: "\n")),
                    .text(project.parentID?.uuidString ?? ""), .double(project.productivity),
                    .text(project.titles.joined(separator: "\n")),
                    .text(project.appKeywords.map { "\($0.bundleID)\t\($0.keyword)" }.joined(separator: "\n")),
                ]
            )
        }
        try setDate(updatedAt, for: .projectsUpdatedAt)
    }

    // MARK: Reading

    // Segments that cross the edge of the interval only count for the part inside it.
    private static func clippedSeconds(_ kind: Kind) -> String {
        "SUM(CASE kind WHEN \(kind.rawValue) THEN MIN(ended_at, ?2) - MAX(started_at, ?1) ELSE 0 END)"
    }
    private static let columns = "\(clippedSeconds(.active)) AS seconds, \(clippedSeconds(.machine)) AS machine"
    private static let notEmpty = "HAVING seconds > 0 OR machine > 0"
    private static let longestFirst = "ORDER BY seconds DESC, machine DESC"
    // The lower limit for the start changes no result, but lets SQLite skip everything older.
    static let overlaps = "started_at < ?2 AND ended_at > ?1 AND started_at >= ?1 - \(maxSegmentLength)"

    public func totalSeconds(in interval: DateInterval) throws -> (active: TimeInterval, machine: TimeInterval) {
        // Without matching rows the sums are NULL, which reads as 0.
        try query(
            "SELECT \(Self.columns) FROM segment WHERE \(Self.overlaps)",
            [.date(interval.start), .date(interval.end)]
        ) { (sqlite3_column_double($0, 0), sqlite3_column_double($0, 1)) }.first ?? (0, 0)
    }

    public func appTotals(in interval: DateInterval) throws -> [AppTotal] {
        try query(
            """
            SELECT bundle_id, MAX(app_name), \(Self.columns)
            FROM segment WHERE \(Self.overlaps)
            GROUP BY bundle_id \(Self.notEmpty) \(Self.longestFirst), bundle_id
            """,
            [.date(interval.start), .date(interval.end)]
        ) {
            AppTotal(
                bundleID: Self.text($0, 0), appName: Self.text($0, 1),
                seconds: sqlite3_column_double($0, 2), machineSeconds: sqlite3_column_double($0, 3)
            )
        }
    }

    public func titleTotals(bundleID: String, in interval: DateInterval, limit: Int = 50) throws -> [TitleTotal] {
        try query(
            """
            SELECT title, \(Self.columns)
            FROM segment WHERE \(Self.overlaps) AND bundle_id = ?3
            GROUP BY title \(Self.notEmpty) \(Self.longestFirst), title LIMIT ?4
            """,
            [.date(interval.start), .date(interval.end), .text(bundleID), .int(Int64(limit))]
        ) {
            TitleTotal(
                title: Self.text($0, 0),
                seconds: sqlite3_column_double($0, 1), machineSeconds: sqlite3_column_double($0, 2)
            )
        }
    }

    public func usages(in interval: DateInterval) throws -> [Usage] {
        try query(
            """
            SELECT bundle_id, app_name, title, \(Self.columns), \(Self.entryColumns)
            FROM \(Self.withEntries) WHERE \(Self.overlaps)
            GROUP BY bundle_id, app_name, title, 6, 7 \(Self.notEmpty)
            """,
            [.date(interval.start), .date(interval.end)]
        ) {
            Usage(
                bundleID: Self.text($0, 0), appName: Self.text($0, 1), title: Self.text($0, 2),
                seconds: sqlite3_column_double($0, 3), machineSeconds: sqlite3_column_double($0, 4),
                importedProject: UUID(uuidString: Self.text($0, 5)), entry: Self.text($0, 6)
            )
        }
    }

    public func projects() throws -> [Project] {
        try query(
            "SELECT id, name, keywords, apps, parent, productivity, titles, app_keywords FROM project ORDER BY position", []
        ) {
            Project(
                id: UUID(uuidString: Self.text($0, 0)) ?? UUID(),
                name: Self.text($0, 1),
                keywords: Self.text($0, 2).split(separator: "\n").map(String.init),
                apps: Self.text($0, 3).split(separator: "\n").map(String.init),
                titles: Self.text($0, 6).split(separator: "\n").map(String.init),
                appKeywords: Self.text($0, 7).split(separator: "\n").compactMap { line in
                    let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                    return parts.count == 2 ? AppKeyword(bundleID: parts[0], keyword: parts[1]) : nil
                },
                parentID: UUID(uuidString: Self.text($0, 4)), productivity: sqlite3_column_double($0, 5)
            )
        }
    }

    // MARK: SQLite plumbing

    enum Value {
        case date(Date), text(String), int(Int64), double(Double)
    }

    @discardableResult
    func transaction<T>(_ work: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try work()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw lastError(sql) }
    }

    func run(_ sql: String, _ values: [Value]) throws {
        _ = try query(sql, values) { _ in () }
    }

    func query<T>(_ sql: String, _ values: [Value], row: (OpaquePointer) -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw lastError(sql)
        }
        defer { sqlite3_finalize(statement) }

        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32
            switch value {
            case .date(let date): status = sqlite3_bind_double(statement, index, date.timeIntervalSince1970)
            case .text(let text): status = sqlite3_bind_text(statement, index, text, -1, Self.transient)
            case .int(let int): status = sqlite3_bind_int64(statement, index, int)
            case .double(let double): status = sqlite3_bind_double(statement, index, double)
            }
            guard status == SQLITE_OK else { throw lastError(sql) }
        }

        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(row(statement))
            case SQLITE_DONE: return rows
            default: throw lastError(sql)
            }
        }
    }

    static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    private func lastError(_ context: String) -> StoreError {
        StoreError(message: "SQLite: \(String(cString: sqlite3_errmsg(db))) (\(context))")
    }
}
