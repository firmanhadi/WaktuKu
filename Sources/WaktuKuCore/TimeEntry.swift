import Foundation
import SQLite3

/// Time that the user added, for example a lecture or a meeting away from the computer.
public struct TimeEntry: Identifiable, Equatable, Codable, Sendable {
    public var id: UUID
    public var start: Date
    public var end: Date
    public var name: String
    public var projectID: Project.ID?
    /// Macs exchange all entries, and the newest version of each one wins. Deleted entries therefore stay as a marker.
    var updatedAt = Date.distantPast
    var isDeleted = false

    public init(id: UUID = UUID(), start: Date, end: Date, name: String = "", projectID: Project.ID? = nil) {
        self.id = id
        self.start = start
        self.end = end
        self.name = name
        self.projectID = projectID
    }
}

public enum TimeEntryError: Error, Equatable, LocalizedError {
    case endsBeforeStart, endsInFuture, tooLong
    case overlaps(String)

    public var errorDescription: String? {
        switch self {
        case .endsBeforeStart: "The end must be after the start."
        case .endsInFuture: "The end cannot be in the future."
        case .tooLong: "An entry can be up to 24 hours long. Add one for each day."
        case .overlaps(let name): "This overlaps with “\(name)”, which you added before."
        }
    }
}

/// Recorded active time covered by an entry keeps its app and title, and only refers to the entry, which then decides
/// about the project. What is missing is added as segments of a device of its own. Nothing of what was recorded is
/// changed, so an entry can be edited and deleted.
extension ActivityStore {
    static let entryDevice = "entry"
    public static let entryBundleID = "manual-entry"

    func createEntryTable() throws {
        // The names differ from those in the segment table, so that both can be read together.
        try execute("""
            CREATE TABLE IF NOT EXISTS time_entry (
                id TEXT PRIMARY KEY, begins REAL NOT NULL, ends REAL NOT NULL, manual_name TEXT NOT NULL,
                manual_project TEXT NOT NULL, updated_at REAL NOT NULL, is_deleted INTEGER NOT NULL
            )
            """)
        try execute("CREATE INDEX IF NOT EXISTS segment_entry_id ON segment (entry_id) WHERE entry_id <> ''")
    }

    static let withEntries = "segment LEFT JOIN time_entry AS manual ON entry_id <> '' AND manual.id = entry_id"
    /// The project and the entry's name, for queries on `withEntries`.
    static let entryColumns = """
        CASE WHEN manual_project <> '' THEN manual_project ELSE project END,
        CASE WHEN manual_name <> '' AND device <> '\(entryDevice)' THEN manual_name ELSE entry END
        """

    /// Oldest first.
    public func entries(in interval: DateInterval) throws -> [TimeEntry] {
        try readEntries("NOT is_deleted AND begins < ? AND ends > ?", [.date(interval.end), .date(interval.start)])
    }

    public func saveEntry(_ entry: TimeEntry, now: Date = Date()) throws {
        guard entry.start < entry.end else { throw TimeEntryError.endsBeforeStart }
        guard entry.end <= now else { throw TimeEntryError.endsInFuture }
        guard entry.end.timeIntervalSince(entry.start) <= Double(Self.maxSegmentLength) else { throw TimeEntryError.tooLong }
        var entry = entry
        entry.name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if entry.name.isEmpty { entry.name = "Manual entry" }
        entry.updatedAt = now
        entry.isDeleted = false
        try transaction {
            let others = try entries(in: DateInterval(start: entry.start, end: entry.end)).filter { $0.id != entry.id }
            if let other = others.first { throw TimeEntryError.overlaps(other.name) }
            try write(entry)
            try applyEntries()
        }
    }

    public func deleteEntry(_ id: TimeEntry.ID, now: Date = Date()) throws {
        let start = Date(timeIntervalSince1970: 0)
        var entry = TimeEntry(id: id, start: start, end: start)
        entry.updatedAt = now
        entry.isDeleted = true
        try transaction {
            try write(entry)
            try applyEntries()
        }
    }

    /// The parts of the interval without active time, on any device.
    public func gaps(in interval: DateInterval) throws -> [DateInterval] {
        let recorded = try query(
            "SELECT started_at, ended_at FROM segment WHERE kind = 0 AND \(Self.overlaps) ORDER BY started_at",
            [.date(interval.start), .date(interval.end)]
        ) { (start: sqlite3_column_double($0, 0), end: sqlite3_column_double($0, 1)) }
        let end = interval.end.timeIntervalSince1970
        var time = interval.start.timeIntervalSince1970
        var gaps: [DateInterval] = []
        for next in recorded + [(start: end, end: end)] {
            if next.start > time {
                gaps.append(DateInterval(
                    start: Date(timeIntervalSince1970: time), end: Date(timeIntervalSince1970: next.start)
                ))
            }
            time = max(time, next.end)
        }
        return gaps
    }

    // MARK: Sync

    /// Also the markers of deleted entries.
    func allEntries() throws -> [TimeEntry] { try readEntries("1", []) }

    /// Returns whether any was newer. Call `applyEntries` afterwards.
    func adoptEntries(_ entries: [TimeEntry]) throws -> Bool {
        try transaction {
            let known = Dictionary(uniqueKeysWithValues: try allEntries().map { ($0.id, $0.updatedAt) })
            var changed = false
            for entry in entries.sorted(by: { $0.updatedAt < $1.updatedAt })
            where known[entry.id].map({ $0 < entry.updatedAt }) ?? true {
                try write(entry)
                changed = true
            }
            return changed
        }
    }

    // MARK: Applying

    /// Call inside a transaction, after entries or recorded time of the past changed. Starts from scratch each time.
    func applyEntries() throws {
        try run("DELETE FROM segment WHERE device = ?", [.text(Self.entryDevice)])
        try execute("UPDATE segment SET entry_id = '' WHERE entry_id <> ''")
        var covered = Date.distantPast
        for entry in try readEntries("NOT is_deleted", []) {
            // Two Macs can add overlapping entries before they sync. Then the first one counts.
            let start = max(entry.start, covered)
            guard start < entry.end else { continue }
            covered = entry.end
            try split(at: start)
            try split(at: entry.end)
            try run(
                "UPDATE segment SET entry_id = ? WHERE kind = 0 AND started_at >= ? AND started_at < ?",
                [.text(entry.id.uuidString), .date(start), .date(entry.end)]
            )
            // Shorter gaps are only the time between two samples.
            for gap in try gaps(in: DateInterval(start: start, end: entry.end)) where gap.duration >= 1 {
                try run(
                    """
                    INSERT INTO segment (started_at, ended_at, bundle_id, app_name, title, device, source, entry_id)
                    VALUES (?, ?, ?, 'Manual entry', ?, ?, 'Manual entry', ?)
                    """,
                    [
                        .date(gap.start), .date(gap.end), .text(Self.entryBundleID), .text(entry.name),
                        .text(Self.entryDevice), .text(entry.id.uuidString),
                    ]
                )
            }
        }
    }

    /// Cuts active segments in two, so that none crosses this moment. The later part keeps its ID, because it can be the
    /// one that is being recorded.
    func split(at time: Date) throws {
        let crossing = "kind = 0 AND started_at < ?1 AND ended_at > ?1 AND started_at >= ?1 - \(Self.maxSegmentLength)"
        let copied = "bundle_id, app_name, title, kind, device, project, source, entry, entry_id"
        try run(
            """
            INSERT INTO segment (started_at, ended_at, \(copied))
            SELECT started_at, ?1, \(copied) FROM segment WHERE \(crossing)
            """,
            [.date(time)]
        )
        try run("UPDATE segment SET started_at = ?1 WHERE \(crossing)", [.date(time)])
    }

    private func write(_ entry: TimeEntry) throws {
        try run(
            "INSERT OR REPLACE INTO time_entry VALUES (?, ?, ?, ?, ?, ?, ?)",
            [
                .text(entry.id.uuidString), .date(entry.start), .date(entry.end), .text(entry.name),
                .text(entry.projectID?.uuidString ?? ""), .date(entry.updatedAt), .int(entry.isDeleted ? 1 : 0),
            ]
        )
    }

    private func readEntries(_ condition: String, _ values: [Value]) throws -> [TimeEntry] {
        try query(
            """
            SELECT id, begins, ends, manual_name, manual_project, updated_at, is_deleted
            FROM time_entry WHERE \(condition) ORDER BY begins, id
            """,
            values
        ) {
            var entry = TimeEntry(
                id: UUID(uuidString: Self.text($0, 0)) ?? UUID(),
                start: Date(timeIntervalSince1970: sqlite3_column_double($0, 1)),
                end: Date(timeIntervalSince1970: sqlite3_column_double($0, 2)),
                name: Self.text($0, 3), projectID: UUID(uuidString: Self.text($0, 4))
            )
            entry.updatedAt = Date(timeIntervalSince1970: sqlite3_column_double($0, 5))
            entry.isDeleted = sqlite3_column_int64($0, 6) != 0
            return entry
        }
    }
}
