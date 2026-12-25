import Foundation

public struct Project: Identifiable, Equatable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var keywords: [String]
    /// Bundle IDs of the apps assigned to this project.
    public var apps: [String]
    /// Pages and other windows assigned to this project, without the parts that `PageTitle` removes.
    public var titles: [String]
    /// The project this one is inside of.
    public var parentID: UUID?
    /// From -1, unproductive, to 1, productive.
    public var productivity: Double

    public init(
        id: UUID = UUID(), name: String, keywords: [String] = [], apps: [String] = [], titles: [String] = [],
        parentID: UUID? = nil, productivity: Double = 0
    ) {
        self.id = id
        self.name = name
        self.keywords = keywords
        self.apps = apps
        self.titles = titles
        self.parentID = parentID
        self.productivity = productivity
    }

    /// Lists synced by older versions have no parents, ratings and titles.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(UUID.self, forKey: .id),
            name: try values.decode(String.self, forKey: .name),
            keywords: try values.decode([String].self, forKey: .keywords),
            apps: try values.decode([String].self, forKey: .apps),
            titles: try values.decodeIfPresent([String].self, forKey: .titles) ?? [],
            parentID: try values.decodeIfPresent(UUID.self, forKey: .parentID),
            productivity: try values.decodeIfPresent(Double.self, forKey: .productivity) ?? 0
        )
    }

    /// Without surrounding spaces and empty keywords.
    var cleaned: Project {
        var project = self
        project.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        project.keywords = keywords.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        project.titles = titles.map(PageTitle.normalize).filter { !$0.isEmpty }
        return project
    }
}

/// Something that can be put in a project. It is in one project at most.
public enum Assignment: Equatable, Sendable {
    case app(_ bundleID: String)
    /// Only the pages or windows with these titles, in any app.
    case titles([String])
    /// Everything with this word or name.
    case keyword(String)
}

extension [Project] {
    /// Moves it to a project, or out of all projects when `id` is nil.
    public func assigning(_ assignment: Assignment, to id: Project.ID?) -> [Project] {
        switch assignment {
        case .app(let bundleID):
            return assigning(app: bundleID, to: id)
        case .titles(let titles):
            return moving(titles.map(PageTitle.normalize).filter { !$0.isEmpty }, in: \.titles, to: id)
        case .keyword(let keyword):
            return moving([keyword], in: \.keywords, to: id)
        }
    }

    /// The project that a page or window with this title is assigned to, not counting keywords.
    public func owner(ofTitle title: String) -> Project? {
        let key = PageTitle.key(title)
        return first { $0.titles.contains { ProjectClassifier.fold($0) == key } }
    }

    private func moving(
        _ values: [String], in path: WritableKeyPath<Project, [String]>, to id: Project.ID?
    ) -> [Project] {
        var keys: Set<String> = []
        let values = values.filter { keys.insert(ProjectClassifier.fold($0)).inserted }
        return map { project in
            var project = project
            project[keyPath: path].removeAll { keys.contains(ProjectClassifier.fold($0)) }
            if project.id == id { project[keyPath: path] += values }
            return project
        }
    }

    /// Moves an app to a project, or out of all projects when `id` is nil. An app is in one project at most.
    public func assigning(app bundleID: String, to id: Project.ID?) -> [Project] {
        map { project in
            var project = project
            project.apps.removeAll { $0 == bundleID }
            if project.id == id { project.apps.append(bundleID) }
            return project
        }
    }

    /// Each project directly followed by the projects inside it. A parent that does not exist, or that would make
    /// a circle, is removed.
    public func inTreeOrder() -> [Project] {
        let ids = Set(map(\.id))
        let children = Dictionary(grouping: self) { project in project.parentID.flatMap { ids.contains($0) ? $0 : nil } }
        var visited: Set<Project.ID> = []
        var result: [Project] = []
        func add(_ project: Project, parent: Project.ID?) {
            guard visited.insert(project.id).inserted else { return }
            var project = project
            project.parentID = parent
            result.append(project)
            for child in children[project.id] ?? [] { add(child, parent: project.id) }
        }
        for project in children[nil] ?? [] { add(project, parent: nil) }
        // Only circles are left.
        for project in self { add(project, parent: nil) }
        return result
    }

    /// From the outermost project to the project itself.
    public func path(to id: Project.ID) -> [Project] {
        var path: [Project] = []
        var next: Project.ID? = id
        while let current = next, !path.contains(where: { $0.id == current }),
              let project = first(where: { $0.id == current }) {
            path.insert(project, at: 0)
            next = project.parentID
        }
        return path
    }

    /// The projects inside it move to where it was.
    public func removing(_ id: Project.ID) -> [Project] {
        let parent = first { $0.id == id }?.parentID
        return filter { $0.id != id }.map { project in
            var project = project
            if project.parentID == id { project.parentID = parent }
            return project
        }.inTreeOrder()
    }

    /// Moves a project up or down among the projects with the same parent. Nil if it is already first or last.
    public func moving(_ id: Project.ID, by offset: Int) -> [Project]? {
        guard let index = firstIndex(where: { $0.id == id }) else { return nil }
        let siblings = indices.filter { self[$0].parentID == self[index].parentID }
        let target = siblings.firstIndex(of: index)! + offset
        guard siblings.indices.contains(target) else { return nil }
        var projects = self
        projects.swapAt(index, siblings[target])
        return projects.inTreeOrder()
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
    /// The name of the imported manual time entry that covers it.
    public var entry = ""
    public var id: [String] { [bundleID, appName, title, importedProject?.uuidString ?? "", entry] }

    /// Nil if neither the window nor the time entry has a name.
    public var name: String? {
        let parts = [entry, title].filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: ": ")
    }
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

/// A project with the time of all projects inside it.
public struct ProjectNode: Identifiable, Equatable, Sendable {
    /// Nil for time that matches no project.
    public var project: Project?
    public var seconds: TimeInterval
    public var machineSeconds: TimeInterval
    /// Only what belongs to the project itself.
    public var usages: [Usage]
    public var children: [ProjectNode]
    public var id: UUID? { project?.id }

    /// Longest first, with unassigned time last. Projects without time are left out.
    public static func tree(_ totals: [ProjectTotal], projects: [Project]) -> [ProjectNode] {
        let totals = Dictionary(totals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let children = Dictionary(grouping: projects.inTreeOrder(), by: \.parentID)
        func nodes(in parent: Project.ID?) -> [ProjectNode] {
            (children[parent] ?? []).compactMap { project in
                let own = totals[project.id]
                let inside = nodes(in: project.id)
                let node = ProjectNode(
                    project: project,
                    seconds: inside.reduce(own?.seconds ?? 0) { $0 + $1.seconds },
                    machineSeconds: inside.reduce(own?.machineSeconds ?? 0) { $0 + $1.machineSeconds },
                    usages: own?.usages ?? [], children: inside
                )
                return node.seconds > 0 || node.machineSeconds > 0 ? node : nil
            }.sorted { ($1.seconds, $1.machineSeconds) < ($0.seconds, $0.machineSeconds) }
        }
        let unassigned = totals[nil].map {
            ProjectNode(
                project: nil, seconds: $0.seconds, machineSeconds: $0.machineSeconds, usages: $0.usages, children: []
            )
        }
        return nodes(in: nil) + (unassigned.map { [$0] } ?? [])
    }
}

/// Finds the project for an app and window title. The first project in the list with a matching keyword wins, unless
/// a project inside it matches too.
/// Without a matching keyword, it is the project the app is assigned to. Imported time keeps the project it came
/// with, as long as that project exists.
///
/// A page or window that is assigned to a project itself goes there in any case, except for the time covered by an
/// imported manual entry.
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
    private let titleOwners: [String: Int]
    private let positions: [Project.ID: Int]
    private let children: [Project.ID: [Int]]
    // The same titles come back every few seconds while the dashboard is open.
    private var cache: [Key: Int?] = [:]

    public init(projects: [Project]) {
        self.projects = projects
        keywords = projects.map { $0.cleaned.keywords.map(Self.fold) }
        positions = Dictionary(
            projects.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first }
        )
        children = Dictionary(grouping: projects.indices.filter { projects[$0].parentID != nil }) {
            projects[$0].parentID!
        }
        appOwners = Dictionary(
            projects.enumerated().flatMap { index, project in project.apps.map { ($0, index) } },
            uniquingKeysWith: { first, _ in first }
        )
        titleOwners = Dictionary(
            projects.enumerated().flatMap { index, project in project.titles.map { (Self.fold($0), index) } },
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
        let imported = usage.importedProject.flatMap { positions[$0] }
        if imported != nil, usage.entry.isEmpty, let owner = titleOwner(usage.title) { return owner }
        return imported
            ?? index(Key(bundleID: usage.bundleID, appName: usage.appName, title: usage.title))
    }

    private func titleOwner(_ title: String) -> Int? {
        titleOwners.isEmpty || title.isEmpty ? nil : titleOwners[PageTitle.key(title)]
    }

    private func index(_ key: Key) -> Int? {
        if let known = cache[key] { return known }
        if let owner = titleOwner(key.title) {
            cache.updateValue(owner, forKey: key)
            return owner
        }
        let text = Self.fold(key.appName + "\n" + key.title)
        func matches(_ index: Int) -> Bool { keywords[index].contains { Self.matches($0, in: text) } }
        var index = projects.indices.first(where: matches)
        // The list has no circles, but stop anyway if a caller passes one.
        for _ in projects.indices {
            guard let inside = index.flatMap({ children[projects[$0].id]?.first(where: matches) }) else { break }
            index = inside
        }
        index = index ?? appOwners[key.bundleID]
        cache.updateValue(index, forKey: key)
        return index
    }

    static func fold(_ text: String) -> String {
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
