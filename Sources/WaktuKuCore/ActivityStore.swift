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

public struct AppTotal: Identifiable, Equatable, Sendable {
    public var bundleID: String
    public var appName: String
    public var seconds: TimeInterval
    public var id: String { bundleID }
}

public struct TitleTotal: Identifiable, Equatable, Sendable {
    public var title: String
    public var seconds: TimeInterval
    public var id: String { title }
}

public struct StoreError: Error, LocalizedError {
    public var message: String
    public var errorDescription: String? { message }
}

/// SQLite storage for activity segments. Use from one thread at a time.
public final class ActivityStore {
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Pass ":memory:" for a temporary database.
    public init(path: String) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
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
        try execute("CREATE INDEX IF NOT EXISTS segment_ended_at ON segment (ended_at)")
        try execute("""
            CREATE TABLE IF NOT EXISTS project (
                id TEXT PRIMARY KEY,
                position INTEGER NOT NULL,
                name TEXT NOT NULL,
                keywords TEXT NOT NULL
            )
            """)
        try execute("PRAGMA user_version = 2")
    }

    deinit { sqlite3_close_v2(db) }

    // MARK: Writing

    func insert(_ activity: Activity, at date: Date) throws -> Int64 {
        try run(
            "INSERT INTO segment (started_at, ended_at, bundle_id, app_name, title) VALUES (?, ?, ?, ?, ?)",
            [.date(date), .date(date), .text(activity.bundleID), .text(activity.appName), .text(activity.title)]
        )
        return sqlite3_last_insert_rowid(db)
    }

    func extend(_ id: Int64, to date: Date) throws {
        try run("UPDATE segment SET ended_at = ? WHERE id = ?", [.date(date), .int(id)])
    }

    /// Removes time recorded between `start` and `end`, used when that time turns out to be idle.
    func discard(from start: Date, to end: Date) throws {
        guard start < end else { return }
        try transaction {
            try run("DELETE FROM segment WHERE started_at >= ? AND ended_at <= ?", [.date(start), .date(end)])
            try run(
                "UPDATE segment SET ended_at = ? WHERE started_at < ? AND ended_at > ? AND ended_at <= ?",
                [.date(start), .date(start), .date(start), .date(end)]
            )
        }
    }

    /// Replaces the whole project list. Recorded activity is not touched.
    public func saveProjects(_ projects: [Project]) throws {
        try transaction {
            try run("DELETE FROM project", [])
            for (position, project) in projects.map(\.cleaned).enumerated() {
                try run(
                    "INSERT INTO project (id, position, name, keywords) VALUES (?, ?, ?, ?)",
                    [
                        .text(project.id.uuidString), .int(Int64(position)), .text(project.name),
                        .text(project.keywords.joined(separator: "\n")),
                    ]
                )
            }
        }
    }

    // MARK: Reading

    // Segments that cross the edge of the interval only count for the part inside it.
    private static let clippedSeconds = "SUM(MIN(ended_at, ?2) - MAX(started_at, ?1))"
    private static let overlaps = "ended_at > ?1 AND started_at < ?2"

    public func totalSeconds(in interval: DateInterval) throws -> TimeInterval {
        try query(
            "SELECT COALESCE(\(Self.clippedSeconds), 0) FROM segment WHERE \(Self.overlaps)",
            [.date(interval.start), .date(interval.end)]
        ) { sqlite3_column_double($0, 0) }.first ?? 0
    }

    public func appTotals(in interval: DateInterval) throws -> [AppTotal] {
        try query(
            """
            SELECT bundle_id, MAX(app_name), \(Self.clippedSeconds) AS seconds
            FROM segment WHERE \(Self.overlaps)
            GROUP BY bundle_id HAVING seconds > 0 ORDER BY seconds DESC, bundle_id
            """,
            [.date(interval.start), .date(interval.end)]
        ) { AppTotal(bundleID: Self.text($0, 0), appName: Self.text($0, 1), seconds: sqlite3_column_double($0, 2)) }
    }

    public func titleTotals(bundleID: String, in interval: DateInterval, limit: Int = 50) throws -> [TitleTotal] {
        try query(
            """
            SELECT title, \(Self.clippedSeconds) AS seconds
            FROM segment WHERE \(Self.overlaps) AND bundle_id = ?3
            GROUP BY title HAVING seconds > 0 ORDER BY seconds DESC, title LIMIT ?4
            """,
            [.date(interval.start), .date(interval.end), .text(bundleID), .int(Int64(limit))]
        ) { TitleTotal(title: Self.text($0, 0), seconds: sqlite3_column_double($0, 1)) }
    }

    public func usages(in interval: DateInterval) throws -> [Usage] {
        try query(
            """
            SELECT bundle_id, app_name, title, \(Self.clippedSeconds) AS seconds
            FROM segment WHERE \(Self.overlaps)
            GROUP BY bundle_id, app_name, title HAVING seconds > 0
            """,
            [.date(interval.start), .date(interval.end)]
        ) {
            Usage(
                bundleID: Self.text($0, 0), appName: Self.text($0, 1), title: Self.text($0, 2),
                seconds: sqlite3_column_double($0, 3)
            )
        }
    }

    public func projects() throws -> [Project] {
        try query("SELECT id, name, keywords FROM project ORDER BY position", []) {
            Project(
                id: UUID(uuidString: Self.text($0, 0)) ?? UUID(),
                name: Self.text($0, 1),
                keywords: Self.text($0, 2).split(separator: "\n").map(String.init)
            )
        }
    }

    // MARK: SQLite plumbing

    private enum Value {
        case date(Date), text(String), int(Int64)
    }

    private func transaction(_ work: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try work()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw lastError(sql) }
    }

    private func run(_ sql: String, _ values: [Value]) throws {
        _ = try query(sql, values) { _ in () }
    }

    private func query<T>(_ sql: String, _ values: [Value], row: (OpaquePointer) -> T) throws -> [T] {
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

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    private func lastError(_ context: String) -> StoreError {
        StoreError(message: "SQLite: \(String(cString: sqlite3_errmsg(db))) (\(context))")
    }
}
