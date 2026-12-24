import Foundation

public struct Project: Identifiable, Equatable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var keywords: [String]
    /// Bundle IDs of the apps assigned to this project.
    public var apps: [String]

    public init(id: UUID = UUID(), name: String, keywords: [String] = [], apps: [String] = []) {
        self.id = id
        self.name = name
        self.keywords = keywords
        self.apps = apps
    }

    /// Without surrounding spaces and empty keywords.
    var cleaned: Project {
        Project(
            id: id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            keywords: keywords.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            apps: apps
        )
    }
}

extension [Project] {
    /// Moves an app to a project, or out of all projects when `id` is nil. An app is in one project at most.
    public func assigning(app bundleID: String, to id: Project.ID?) -> [Project] {
        map { project in
            var project = project
            project.apps.removeAll { $0 == bundleID }
            if project.id == id { project.apps.append(bundleID) }
            return project
        }
    }
}

/// Time spent in one window title of one app.
public struct Usage: Identifiable, Equatable, Sendable {
    public var bundleID: String
    public var appName: String
    public var title: String
    public var seconds: TimeInterval
    public var machineSeconds: TimeInterval = 0
    /// The project this time had where it was imported from.
    public var importedProject: Project.ID?
    public var id: [String] { [bundleID, appName, title, importedProject?.uuidString ?? ""] }
}

public struct ProjectTotal: Identifiable, Equatable, Sendable {
    /// Nil for time that matches no project.
    public var project: Project?
    public var seconds: TimeInterval
    public var machineSeconds: TimeInterval
    /// Longest first.
    public var usages: [Usage]
    public var id: UUID? { project?.id }
}

/// Finds the project for an app and window title. The first project in the list with a matching keyword wins.
/// Without a matching keyword, it is the project the app is assigned to. Imported time keeps the project it came
/// with, as long as that project exists.
///
/// Matching ignores case and accents. A keyword matches words that start with it, so "paper" finds
/// "Papers" and "paper2". Keywords of up to 3 characters must match a whole word: "TA" does not find "table".
public final class ProjectClassifier {
    private struct Key: Hashable {
        var bundleID: String
        var appName: String
        var title: String
    }

    private let projects: [Project]
    private let keywords: [[String]]
    private let appOwners: [String: Int]
    private let positions: [Project.ID: Int]
    // The same titles come back every few seconds while the dashboard is open.
    private var cache: [Key: Int?] = [:]

    public init(projects: [Project]) {
        self.projects = projects
        keywords = projects.map { $0.cleaned.keywords.map(Self.fold) }
        positions = Dictionary(
            projects.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first }
        )
        appOwners = Dictionary(
            projects.enumerated().flatMap { index, project in project.apps.map { ($0, index) } },
            uniquingKeysWith: { first, _ in first }
        )
    }

    public func project(bundleID: String, appName: String, title: String) -> Project? {
        index(Key(bundleID: bundleID, appName: appName, title: title)).map { projects[$0] }
    }

    /// Longest first, with unassigned time last.
    public func totals(_ usages: [Usage]) -> [ProjectTotal] {
        Dictionary(grouping: usages, by: position)
            .map { index, usages in
                ProjectTotal(
                    project: index.map { projects[$0] },
                    seconds: usages.reduce(0) { $0 + $1.seconds },
                    machineSeconds: usages.reduce(0) { $0 + $1.machineSeconds },
                    usages: usages.sorted {
                        ($1.seconds, $1.machineSeconds, $0.title) < ($0.seconds, $0.machineSeconds, $1.title)
                    }
                )
            }
            .sorted { a, b in
                if (a.project == nil) != (b.project == nil) { return b.project == nil }
                return (b.seconds, b.machineSeconds, a.project?.name ?? "")
                    < (a.seconds, a.machineSeconds, b.project?.name ?? "")
            }
    }

    /// The project's place in the list, or nil for unassigned time.
    func position(of usage: Usage) -> Int? {
        usage.importedProject.flatMap { positions[$0] }
            ?? index(Key(bundleID: usage.bundleID, appName: usage.appName, title: usage.title))
    }

    private func index(_ key: Key) -> Int? {
        if let known = cache[key] { return known }
        let text = Self.fold(key.appName + "\n" + key.title)
        let index = keywords.firstIndex { $0.contains { Self.matches($0, in: text) } } ?? appOwners[key.bundleID]
        cache.updateValue(index, forKey: key)
        return index
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    private static func matches(_ keyword: String, in text: String) -> Bool {
        guard let first = keyword.first, let last = keyword.last else { return false }
        var searchStart = text.startIndex
        while let range = text.range(of: keyword, options: .literal, range: searchStart..<text.endIndex) {
            let startsWord = !isWordCharacter(first)
                || range.lowerBound == text.startIndex
                || !isWordCharacter(text[text.index(before: range.lowerBound)])
            let endsWord = keyword.count > 3
                || !isWordCharacter(last)
                || range.upperBound == text.endIndex
                || !isWordCharacter(text[range.upperBound])
            if startsWord && endsWord { return true }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }
}
