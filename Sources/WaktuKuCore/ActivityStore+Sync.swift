import Foundation
import SQLite3
import SystemConfiguration

struct SyncSegment: Codable, Equatable {
    var start: Double
    var end: Double
    var bundleID: String
    var appName: String
    var title: String
    var kind: Int64
    var project: String?
    var source: String?
    var entry: String?

    // Short names keep the files small.
    enum CodingKeys: String, CodingKey {
        case start = "s", end = "e", bundleID = "b", appName = "a", title = "t", kind = "k", project = "p", source = "d", entry = "n"
    }
}

/// A UTC day, so that a segment stays in the same file when a Mac changes time zone.
struct SyncDay: Hashable {
    private static let length: TimeInterval = 86400
    private static let format = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()
    var number: Int

    init(number: Int) { self.number = number }

    init(containing date: Date) { number = Int((date.timeIntervalSince1970 / Self.length).rounded(.down)) }

    init?(name: String) {
        guard let date = try? Self.format.parse(name) else { return nil }
        self.init(containing: date)
    }

    var start: Date { Date(timeIntervalSince1970: Double(number) * Self.length) }
    var end: Date { start.addingTimeInterval(Self.length) }
    var name: String { start.formatted(Self.format) }
}

extension ActivityStore {
    enum Setting: String {
        case deviceID = "device_id"
        case machineID = "machine_id"
        case projectsUpdatedAt = "projects_updated_at"
        case exportedThrough = "exported_through"
        case timingImported = "timing_imported"
        case exclusions
        case exclusionsUpdatedAt = "exclusions_updated_at"
    }

    // MARK: Settings

    func setting(_ key: Setting) throws -> String? {
        try query("SELECT value FROM setting WHERE key = ?", [.text(key.rawValue)]) { Self.text($0, 0) }.first
    }

    func set(_ value: String, for key: Setting) throws {
        try run("INSERT OR REPLACE INTO setting (key, value) VALUES (?, ?)", [.text(key.rawValue), .text(value)])
    }

    func date(_ key: Setting) throws -> Date? {
        try setting(key).flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
    }

    func setDate(_ date: Date, for key: Setting) throws {
        try set(String(date.timeIntervalSince1970), for: key)
    }

    /// Call before recording. Otherwise new activity in a database copied from another Mac would count as that
    /// Mac's, and the next sync would replace it.
    public func claimForThisMac() throws {
        _ = try deviceID(machineID: SyncEngine.hardwareID())
        try setDeviceName(SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac", for: "")
    }

    /// The names of the Macs in this database. The key is empty for this Mac.
    func deviceNames() throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try query("SELECT device, name FROM device_name", []) {
            (Self.text($0, 0), Self.text($0, 1))
        })
    }

    func setDeviceName(_ name: String, for device: String) throws {
        guard try deviceNames()[device] != name else { return }
        try run("INSERT OR REPLACE INTO device_name (device, name) VALUES (?, ?)", [.text(device), .text(name)])
    }

    /// The name of this Mac's folder in the sync repo.
    ///
    /// When the database was copied to another Mac, for example by Migration Assistant, the copy gets a new
    /// name. What it contains then counts as coming from the old Mac, so nothing is counted twice.
    func deviceID(machineID: String) throws -> String {
        try transaction {
            if let id = try setting(.deviceID) {
                if try setting(.machineID) == machineID { return id }
                try run("UPDATE segment SET device = ? WHERE device = ''", [.text(id)])
                try run("UPDATE OR REPLACE device_name SET device = ? WHERE device = ''", [.text(id)])
                try run("DELETE FROM setting WHERE key = ?", [.text(Setting.exportedThrough.rawValue)])
            }
            let id = UUID().uuidString
            try set(id, for: .deviceID)
            try set(machineID, for: .machineID)
            return id
        }
    }

    /// Makes the next sync send and read everything again.
    func forgetSyncProgress() throws {
        try transaction {
            try run("DELETE FROM setting WHERE key = ?", [.text(Setting.exportedThrough.rawValue)])
            try run("DELETE FROM imported_file", [])
        }
    }

    // MARK: Activity

    /// The device is empty for time recorded on this Mac.
    func days(of device: String, from start: Date) throws -> [SyncDay] {
        try query(
            "SELECT DISTINCT CAST(started_at / 86400 AS INTEGER) FROM segment WHERE device = ? AND started_at >= ?",
            [.text(device), .date(start)]
        ) { SyncDay(number: Int(sqlite3_column_int64($0, 0))) }
    }

    func segments(of device: String, on day: SyncDay) throws -> [SyncSegment] {
        try query(
            """
            SELECT started_at, ended_at, bundle_id, app_name, title, kind, project, source, entry FROM segment
            WHERE device = ? AND started_at >= ? AND started_at < ? AND ended_at > started_at
            ORDER BY started_at, id
            """,
            [.text(device), .date(day.start), .date(day.end)]
        ) {
            SyncSegment(
                start: sqlite3_column_double($0, 0), end: sqlite3_column_double($0, 1),
                bundleID: Self.text($0, 2), appName: Self.text($0, 3), title: Self.text($0, 4),
                kind: sqlite3_column_int64($0, 5), project: Self.text($0, 6).isEmpty ? nil : Self.text($0, 6),
                source: Self.text($0, 7).isEmpty ? nil : Self.text($0, 7),
                entry: Self.text($0, 8).isEmpty ? nil : Self.text($0, 8)
            )
        }
    }

    func importedDigest(of path: String) throws -> String? {
        try query("SELECT digest FROM imported_file WHERE path = ?", [.text(path)]) { Self.text($0, 0) }.first
    }

    /// Replaces one day of another Mac.
    func replace(_ day: SyncDay, of device: String, with segments: [SyncSegment], path: String, digest: String) throws {
        try transaction {
            try run(
                "DELETE FROM segment WHERE device = ? AND started_at >= ? AND started_at < ?",
                [.text(device), .date(day.start), .date(day.end)]
            )
            for segment in segments {
                try run(
                    """
                    INSERT INTO segment (started_at, ended_at, bundle_id, app_name, title, kind, device, project, source, entry)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    [
                        .date(Date(timeIntervalSince1970: segment.start)), .date(Date(timeIntervalSince1970: segment.end)),
                        .text(segment.bundleID), .text(segment.appName), .text(segment.title), .int(segment.kind),
                        .text(device), .text(segment.project ?? ""), .text(segment.source ?? ""),
                        .text(segment.entry ?? ""),
                    ]
                )
            }
            try run("INSERT OR REPLACE INTO imported_file (path, digest) VALUES (?, ?)", [.text(path), .text(digest)])
        }
    }

    // MARK: Projects

    /// Takes over a project list from another Mac if it is newer. Returns whether it was.
    func adoptProjects(_ projects: [Project], updatedAt: Date) throws -> Bool {
        try transaction {
            if let current = try date(.projectsUpdatedAt), current >= updatedAt { return false }
            try replaceProjects(projects, updatedAt: updatedAt)
            return true
        }
    }
}
