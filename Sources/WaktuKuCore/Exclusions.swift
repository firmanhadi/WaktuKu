import Foundation

/// What is not recorded.
public struct Exclusions: Codable, Equatable, Sendable {
    /// Bundle IDs.
    public var apps: [String]
    /// Found in app names and window titles in the same way as the keywords of a project.
    public var keywords: [String]

    public init(apps: [String] = [], keywords: [String] = []) {
        self.apps = apps
        self.keywords = keywords
    }

    /// Without empty keywords, and with everything only once.
    public func adding(_ other: Exclusions) -> Exclusions {
        var seen: Set<String> = []
        return Exclusions(
            apps: (apps + other.apps).filter { seen.insert($0).inserted },
            keywords: (keywords + other.keywords)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert("keyword:" + ProjectClassifier.fold($0)).inserted }
        )
    }
}

/// Decides what may be stored.
struct RecordingFilter {
    private let excluded: ProjectClassifier

    init(_ exclusions: Exclusions) {
        excluded = ProjectClassifier(
            projects: [Project(name: "", keywords: exclusions.keywords, apps: exclusions.apps)]
        )
    }

    /// Nil if the activity must not be recorded. Private browser windows lose their title.
    func allowed(_ activity: Activity) -> Activity? {
        guard excluded.project(
            bundleID: activity.bundleID, appName: activity.appName, title: activity.title
        ) == nil else { return nil }
        var activity = activity
        if PageTitle.isPrivate(activity.title) { activity.title = "" }
        return activity
    }
}

extension ActivityStore {
    public func exclusions() throws -> Exclusions {
        guard let text = try setting(.exclusions) else { return Exclusions() }
        return try JSONDecoder().decode(Exclusions.self, from: Data(text.utf8))
    }

    public func saveExclusions(_ exclusions: Exclusions, at now: Date = Date()) throws {
        try transaction { try replaceExclusions(exclusions, updatedAt: now) }
    }

    /// Takes over the exclusions of another Mac if they are newer. Returns whether they were.
    func adoptExclusions(_ exclusions: Exclusions, updatedAt: Date) throws -> Bool {
        try transaction {
            if let current = try date(.exclusionsUpdatedAt), current >= updatedAt { return false }
            try replaceExclusions(exclusions, updatedAt: updatedAt)
            return true
        }
    }

    private func replaceExclusions(_ exclusions: Exclusions, updatedAt: Date) throws {
        try set(String(decoding: JSONEncoder().encode(exclusions), as: UTF8.self), for: .exclusions)
        try setDate(updatedAt, for: .exclusionsUpdatedAt)
    }

    // MARK: Titles of private windows

    /// Titles that were recorded or imported from private browser windows.
    public func privateTitles() throws -> [String] {
        try query(
            "SELECT DISTINCT title FROM segment WHERE title LIKE '%private%' OR title LIKE '%incognito%'", []
        ) { Self.text($0, 0) }.filter(PageTitle.isPrivate)
    }

    /// Keeps the time, but without the titles. The next sync also replaces them in the current files on GitHub.
    public func removePrivateTitles() throws {
        let titles = String(decoding: try JSONEncoder().encode(try privateTitles()), as: UTF8.self)
        try transaction {
            try run("UPDATE segment SET title = '' WHERE title IN (SELECT value FROM json_each(?))", [.text(titles)])
            try run("DELETE FROM setting WHERE key = ?", [.text(Setting.exportedThrough.rawValue)])
        }
    }
}
