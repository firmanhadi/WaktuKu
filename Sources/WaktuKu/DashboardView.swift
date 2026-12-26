import Charts
import SwiftUI
import WaktuKuCore

struct DashboardView: View {
    @EnvironmentObject private var tracker: Tracker
    @Environment(\.openWindow) private var openWindow
    @ViewState private var period = Period.day
    @ViewState private var date = Date()
    @ViewState private var followsNow = true
    @ViewState private var report: Report?
    @ViewState private var projectTree: [ProjectNode] = []
    @ViewState private var entries: [TimeEntry] = []
    @ViewState private var grouping = Grouping.apps
    @ViewState private var isEditingProjects = false
    @ViewState private var isNamingProject = false
    @ViewState private var newProjectName = ""
    @ViewState private var newProjectContent: Assignment?
    /// Titles without counters and browser names, as they are assigned.
    @ViewState private var selectedTitles: Set<String> = []
    @ViewState private var pageProjects = PageProjects()
    @ViewState private var pageToRemember: PageToRemember?
    @ViewState private var errorMessage: String?

    private enum Grouping: String, CaseIterable {
        case apps = "Apps"
        case projects = "Projects"
        case entries = "Added Time"
    }

    private struct Query: Equatable {
        var period: Period
        var date: Date
        var revision: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            controls
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
            }
            if let report {
                HStack(alignment: .firstTextBaseline, spacing: 24) {
                    ChartTotal(name: "active", seconds: report.total, color: ActivityChart.activeColor)
                    ChartTotal(name: "machine", seconds: report.machineTotal, color: ActivityChart.machineColor)
                        .help(MachineTime.explanation)
                }
                ActivityChart(report: report, period: period)
                    .frame(height: 180)
                if report.apps.isEmpty {
                    ContentUnavailableView("Nothing recorded", systemImage: "clock")
                } else {
                    groupingControls
                    breakdown(report)
                }
            }
            Spacer(minLength: 0)
        }
        .padding()
        .frame(minWidth: 680, minHeight: 480)
        .task(id: Query(period: period, date: date, revision: tracker.revision)) { load() }
        .sheet(isPresented: $isEditingProjects) {
            ProjectsEditor(projects: tracker.projects)
        }
        .sheet(item: $pageToRemember) { KeywordSheet(page: $0) }
        .alert("New Project", isPresented: $isNamingProject) {
            TextField("Name", text: $newProjectName)
            Button("Create") {
                attempt { try tracker.addProject(named: newProjectName, with: newProjectContent)
                    selectedTitles = [] }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            switch newProjectContent {
            case .app(let bundleID): Text("\(AppIcons.name(for: bundleID)) will be assigned to it.")
            case .titles(let titles) where titles.count > 1: Text("\(titles.count) pages will be assigned to it.")
            case .titles(let titles): Text("“\(titles.first ?? "")” will be assigned to it.")
            case .keyword(let keyword, _): Text("Everything with “\(keyword)” will be assigned to it.")
            case nil: EmptyView()
            }
        }
    }

    private var actions: AssignActions {
        AssignActions(
            assign: assign, newProject: nameNewProject, remember: { pageToRemember = $0 }, doNotRecord: doNotRecord
        )
    }

    /// Opens the list as well, to show what happened and how to undo it.
    private func doNotRecord(_ bundleID: String) {
        attempt {
            try tracker.saveExclusions(tracker.exclusions.adding(Exclusions(apps: [bundleID])))
            openWindow(id: ExclusionsView.windowID)
        }
    }

    private func assign(_ assignment: Assignment, to project: Project.ID?) {
        attempt {
            try tracker.assign(assignment, to: project)
            if case .titles = assignment { selectedTitles = [] }
        }
    }

    private func nameNewProject(for content: Assignment?) {
        newProjectContent = content
        newProjectName = ""
        isNamingProject = true
    }

    private func attempt(_ action: () throws -> Void) {
        do {
            try action()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private var groupingControls: some View {
        HStack {
            Picker("Group by", selection: $grouping) {
                ForEach(Grouping.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer()
            if !selectedTitles.isEmpty {
                Text("\(selectedTitles.count) selected").foregroundStyle(.secondary)
                Menu("Assign") {
                    let titles = Assignment.titles(selectedTitles.sorted())
                    ProjectChoices(current: nil) { assign(titles, to: $0) }
                    Button("Remove from Project") { assign(titles, to: nil) }
                    Divider()
                    Button("New Project…") { nameNewProject(for: titles) }
                }
                .fixedSize()
                Button("Clear") { selectedTitles = [] }
            }
            Button("Edit Projects…") { isEditingProjects = true }
        }
    }

    @ViewBuilder
    private func breakdown(_ report: Report) -> some View {
        switch grouping {
        case .apps:
            HStack(spacing: 12) {
                List(report.apps) { app in
                    AppRow(
                        app: app, interval: report.interval, revision: tracker.revision, pageProjects: pageProjects,
                        selectedTitles: $selectedTitles, actions: actions
                    )
                }
                .listStyle(.inset)
                projectPanel.frame(width: 200)
            }
        case .projects where tracker.projects.isEmpty:
            ContentUnavailableView(
                "No projects yet",
                systemImage: "folder",
                description: Text("Assign apps or pages to a project, or add keywords. This also sorts time already recorded.")
            )
        case .projects:
            List(projectTree) { ProjectRow(node: $0, actions: actions) }
                .listStyle(.inset)
        case .entries where entries.isEmpty:
            ContentUnavailableView(
                "No added time",
                systemImage: "calendar.badge.plus",
                description: Text("Click Add Time to add lectures, meetings and other time away from this Mac.")
            )
        case .entries:
            List(entries) { entry in
                EntryRow(entry: entry) {
                    tracker.entryDraft = EntryDraft(entry: entry, isNew: false)
                    openWindow(id: EntryWindow.id)
                }
            }
            .listStyle(.inset)
        }
    }

    private var projectPanel: some View {
        let seconds = secondsByProject(projectTree)
        return ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text("Drag apps or pages to a project").font(.callout).foregroundStyle(.secondary)
                ForEach(tracker.projects) { project in
                    ProjectDropTarget { assign($0, to: project.id) } content: {
                        HStack {
                            Label(project.name, systemImage: "folder").lineLimit(1)
                            Spacer()
                            Text(formatDuration(seconds[project.id] ?? 0))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, CGFloat(tracker.projects.path(to: project.id).count - 1) * 12)
                }
                ProjectDropTarget { nameNewProject(for: $0) } content: {
                    Button { nameNewProject(for: nil) } label: {
                        Label("New Project…", systemImage: "plus")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func secondsByProject(_ nodes: [ProjectNode]) -> [Project.ID: TimeInterval] {
        nodes.reduce(into: [:]) { result, node in
            if let id = node.id { result[id] = node.seconds }
            result.merge(secondsByProject(node.children)) { first, _ in first }
        }
    }

    private var controls: some View {
        HStack {
            Picker("Period", selection: $period) {
                ForEach(Period.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Button { move(-1) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("Previous \(period.rawValue)")
            Button { move(1) } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("Next \(period.rawValue)")
                .disabled(isCurrent)
            Button("Today") {
                date = Date()
                followsNow = true
            }
            .disabled(isCurrent)

            Spacer()
            Text(heading).font(.headline)
            Button("Add Time…") {
                tracker.draftEntry(on: isCurrent ? Date() : date)
                openWindow(id: EntryWindow.id)
            }
        }
    }

    private var isCurrent: Bool {
        period.interval(containing: date).contains(Date())
    }

    private var heading: String {
        let interval = period.interval(containing: date)
        if period == .day {
            return interval.start.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
        }
        // The interval ends at midnight of the following week.
        return (interval.start..<interval.end.addingTimeInterval(-1)).formatted(date: .abbreviated, time: .omitted)
    }

    private func move(_ count: Int) {
        date = period.shift(date, by: count)
        followsNow = isCurrent
        selectedTitles = []
    }

    private func load() {
        // Keep showing today when the window stays open past midnight.
        if followsNow, !isCurrent { date = Date() }
        do {
            let report = try tracker.report(period, containing: date)
            projectTree = try report.map { try tracker.projectTree(in: $0.interval) } ?? []
            pageProjects = PageProjects(projectTree)
            entries = try report.map { try tracker.entries(in: $0.interval) } ?? []
            self.report = report
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct AssignActions {
    let assign: (Assignment, Project.ID?) -> Void
    let newProject: (Assignment) -> Void
    let remember: (PageToRemember) -> Void
    /// Takes a bundle ID.
    let doNotRecord: (String) -> Void
}

/// Which project the time of each page went to.
private struct PageProjects {
    private struct Page: Hashable {
        var bundleID: String
        var title: String
    }

    private var projects: [Page: (project: Project?, seconds: TimeInterval)] = [:]

    init(_ nodes: [ProjectNode] = []) { add(nodes) }

    /// The one with the most time, because imported time can be in other projects than new time.
    func project(bundleID: String, title: String) -> Project? {
        projects[Page(bundleID: bundleID, title: title)]?.project
    }

    private mutating func add(_ nodes: [ProjectNode]) {
        for node in nodes {
            for usage in node.usages {
                let page = Page(bundleID: usage.bundleID, title: usage.title)
                let seconds = usage.seconds + usage.machineSeconds
                if seconds > projects[page]?.seconds ?? -1 { projects[page] = (node.project, seconds) }
            }
            add(node.children)
        }
    }
}

/// Highlights while an app or page is dragged over it.
private struct ProjectDropTarget<Content: View>: View {
    let onDrop: (Assignment) -> Void
    @ViewBuilder let content: Content
    @ViewState private var isTargeted = false

    var body: some View {
        content
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isTargeted ? AnyShapeStyle(.tint.opacity(0.25)) : AnyShapeStyle(.quaternary.opacity(0.5)),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(Rectangle())
            .dropDestination(for: String.self) { items, _ in
                // Text dragged in from other apps is not from the list.
                guard let item = items.first, let assignment = DraggedItem.assignment(from: item) else { return false }
                onDrop(assignment)
                return true
            } isTargeted: { isTargeted = $0 }
    }
}

private enum DraggedItem {
    private static let appPrefix = "waktuku-app:"
    private static let titlesPrefix = "waktuku-titles:"

    static func text(for app: AppTotal) -> String { appPrefix + app.bundleID }
    static func text(for titles: [String]) -> String { titlesPrefix + titles.joined(separator: "\n") }

    static func assignment(from text: String) -> Assignment? {
        if text.hasPrefix(appPrefix) { return .app(String(text.dropFirst(appPrefix.count))) }
        guard text.hasPrefix(titlesPrefix) else { return nil }
        return .titles(text.dropFirst(titlesPrefix.count).split(separator: "\n").map(String.init))
    }
}

/// All projects as menu items, with a check mark at the current one. Choosing that one again passes nil.
private struct ProjectChoices: View {
    @EnvironmentObject private var tracker: Tracker
    let current: Project.ID?
    let choose: (Project.ID?) -> Void

    var body: some View {
        ForEach(tracker.projects) { choice in
            Toggle(tracker.projects.path(to: choice.id).map(\.name).joined(separator: " › "), isOn: Binding(
                get: { choice.id == current },
                set: { choose($0 ? choice.id : nil) }
            ))
        }
    }
}

private struct AppRow: View {
    @EnvironmentObject private var tracker: Tracker
    let app: AppTotal
    let interval: DateInterval
    let revision: Int
    let pageProjects: PageProjects
    @Binding var selectedTitles: Set<String>
    let actions: AssignActions
    @ViewState private var isExpanded = false

    private var project: Project? {
        tracker.projects.first { $0.apps.contains(app.bundleID) }
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if isExpanded {
                ForEach((try? tracker.titles(for: app, in: interval)) ?? []) { row($0) }
            }
        } label: {
            HStack {
                AppLabel(app: app)
                    .contentShape(Rectangle())
                    .draggable(DraggedItem.text(for: app)) {
                        Label { Text(app.appName) } icon: { Image(nsImage: AppIcons.icon(for: app.bundleID)) }
                            .padding(6)
                    }
                Menu(project?.name ?? "Assign") { appChoices }
                    .menuStyle(.borderlessButton)
                    .frame(width: 110)
                    .accessibilityLabel("Project for \(app.appName)")
            }
            .contextMenu { appChoices }
        }
    }

    @ViewBuilder
    private var appChoices: some View {
        ProjectChoices(current: project?.id) { actions.assign(.app(app.bundleID), $0) }
        if project != nil {
            Button("Remove from Project") { actions.assign(.app(app.bundleID), nil) }
        }
        Divider()
        Button("New Project…") { actions.newProject(.app(app.bundleID)) }
        if app.bundleID != ActivityStore.entryBundleID, !tracker.exclusions.apps.contains(app.bundleID) {
            Button("Do Not Record This App") { actions.doNotRecord(app.bundleID) }
        }
    }

    @ViewBuilder
    private func row(_ item: TitleTotal) -> some View {
        let title = PageTitle.normalize(item.title)
        if title.isEmpty {
            HStack {
                Text("(no title)")
                Spacer()
                Durations(seconds: item.seconds, machineSeconds: item.machineSeconds)
            }
            .foregroundStyle(.secondary)
        } else {
            // Dragging a selected page takes the others along.
            let dragged = selectedTitles.contains(title) ? selectedTitles.sorted() : [title]
            HStack {
                Toggle("Select \(title)", isOn: Binding(
                    get: { selectedTitles.contains(title) },
                    set: { if $0 { selectedTitles.insert(title) } else { selectedTitles.remove(title) } }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                HStack {
                    Text(item.title).lineLimit(1).truncationMode(.middle).help(item.title)
                    Spacer()
                    Durations(seconds: item.seconds, machineSeconds: item.machineSeconds)
                }
                .contentShape(Rectangle())
                .draggable(DraggedItem.text(for: dragged)) {
                    Text(dragged.count > 1 ? "\(dragged.count) pages" : title).lineLimit(1).padding(6)
                }
                PageMenu(
                    page: PageToRemember(title: title, bundleID: app.bundleID, appName: app.appName),
                    project: pageProjects.project(bundleID: app.bundleID, title: item.title), actions: actions
                )
            }
            .foregroundStyle(.secondary)
        }
    }
}

/// Assigns one page or window, or similar ones.
private struct PageMenu: View {
    @EnvironmentObject private var tracker: Tracker
    let page: PageToRemember
    /// Where its time is now, for whatever reason.
    let project: Project?
    let actions: AssignActions

    private var title: String { page.title }

    var body: some View {
        Menu(project?.name ?? "Assign") {
            let owner = tracker.projects.owner(ofTitle: title)
            Section("Only this page") {
                ProjectChoices(current: owner?.id) { actions.assign(.titles([title]), $0) }
                if owner != nil {
                    Button("Remove from Project") { actions.assign(.titles([title]), nil) }
                }
                Button("New Project…") { actions.newProject(.titles([title])) }
            }
            Section("Similar pages") {
                Button("Remember by Keyword…") { actions.remember(page) }
                if let site = PageTitle.site(title) {
                    let siteOwner = tracker.projects.first { $0.keywords.contains(site) }
                    Menu("Everything with “\(site)”") {
                        ProjectChoices(current: siteOwner?.id) { actions.assign(.keyword(site), $0) }
                        Divider()
                        Button("New Project…") { actions.newProject(.keyword(site)) }
                    }
                }
            }
        }
        .menuStyle(.borderlessButton)
        .frame(width: 110)
        .accessibilityLabel("Project for \(title)")
    }
}

private struct ProjectRow: View {
    let node: ProjectNode
    let actions: AssignActions
    @ViewState private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if isExpanded {
                ForEach(node.children) { ProjectRow(node: $0, actions: actions) }
                ForEach(node.usages.prefix(50)) { usage in
                    HStack {
                        Text(usage.name ?? "(no title)")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(usage.name ?? "")
                        Spacer()
                        Text(usage.appName).lineLimit(1)
                        Durations(seconds: usage.seconds, machineSeconds: usage.machineSeconds)
                        // Time covered by a manual entry stays in the project of that entry.
                        if usage.entry.isEmpty, !usage.title.isEmpty {
                            PageMenu(
                                page: PageToRemember(
                                    title: PageTitle.normalize(usage.title), bundleID: usage.bundleID,
                                    appName: usage.appName
                                ),
                                project: node.project, actions: actions
                            )
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            }
        } label: {
            HStack {
                Label(node.project?.name ?? "Unassigned", systemImage: node.project == nil ? "questionmark.folder" : "folder")
                    .lineLimit(1)
                Spacer()
                Durations(seconds: node.seconds, machineSeconds: node.machineSeconds)
            }
        }
    }
}

/// A total that is also the legend for its color in the chart.
private struct ChartTotal: View {
    let name: String
    let seconds: TimeInterval
    let color: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text(formatDuration(seconds)).font(.title.bold())
            Text(name).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

extension Color {
    init(light: Int, dark: Int) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat(hex >> 16 & 0xFF) / 255,
                green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}

/// One part of a stacked bar: rounded only at the top of the bar, with a gap to the part below.
struct BarPart: Shape {
    var isTop: Bool
    var hasPartBelow: Bool

    func path(in rect: CGRect) -> Path {
        var part = rect
        if hasPartBelow { part.size.height = max(0, rect.height - 2) }
        let radius: CGFloat = isTop ? 4 : 0
        return UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius).path(in: part)
    }
}

private struct ActivityChart: View {
    let report: Report
    let period: Period
    @ViewState private var hoveredDate: Date?

    static let activeColor = ProjectColors.palette[0]
    static let machineColor = ProjectColors.palette[1]

    private var hovered: Report.Bucket? {
        guard let hoveredDate else { return nil }
        return report.buckets.first { $0.interval.start <= hoveredDate && hoveredDate < $0.interval.end }
    }

    /// Minutes for a day's hours, hours for a week's days.
    private var secondsPerUnit: Double { period == .day ? 60 : 3600 }

    private var top: Double {
        let longest = report.buckets.map { $0.seconds + $0.machineSeconds }.max() ?? 0
        // Two Macs used in the same hour can add up to more than 60 minutes.
        if period == .day { return max(60, (longest / 60 / 30).rounded(.up) * 30) }
        return max(4, (longest / 3600 / 2).rounded(.up) * 2)
    }

    var body: some View {
        Chart {
            ForEach(report.buckets) { bucket in
                bar(bucket, "active", from: 0, seconds: bucket.seconds, color: Self.activeColor,
                    shape: BarPart(isTop: bucket.machineSeconds == 0, hasPartBelow: false))
                bar(bucket, "machine", from: bucket.seconds, seconds: bucket.machineSeconds, color: Self.machineColor,
                    shape: BarPart(isTop: true, hasPartBelow: bucket.seconds > 0))
            }
            if let hovered {
                RuleMark(x: .value("Time", hovered.interval.start, unit: period == .day ? .hour : .day))
                    .foregroundStyle(.clear)
                    .annotation(
                        position: .top,
                        overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))
                    ) { tooltip(hovered) }
            }
        }
        .chartXScale(domain: report.interval.start...report.interval.end)
        .chartYScale(domain: 0...top)
        .chartXSelection(value: $hoveredDate)
        .chartXAxis {
            if period == .day {
                AxisMarks(values: .stride(by: .hour, count: 3)) { _ in
                    AxisValueLabel(format: .dateTime.hour())
                }
            } else {
                AxisMarks(values: .stride(by: .day)) { _ in
                    AxisValueLabel(format: .dateTime.weekday(.abbreviated).day(), centered: true)
                }
            }
        }
        .chartYAxis {
            AxisMarks(values: .stride(by: period == .day ? 30 : top / 2)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 1))
                AxisValueLabel {
                    if let amount = value.as(Double.self) {
                        Text(formatDuration(amount * secondsPerUnit))
                    }
                }
            }
        }
    }

    private func bar(
        _ bucket: Report.Bucket, _ name: String, from start: TimeInterval, seconds: TimeInterval,
        color: Color, shape: BarPart
    ) -> some ChartContent {
        BarMark(
            x: .value("Time", bucket.interval.start, unit: period == .day ? .hour : .day),
            yStart: .value("Start", start / secondsPerUnit),
            yEnd: .value("End", (start + seconds) / secondsPerUnit),
            width: .fixed(period == .day ? 14 : 24)
        )
        .foregroundStyle(color)
        .opacity(hovered == nil || hovered?.id == bucket.id ? 1 : 0.45)
        .clipShape(shape)
        .accessibilityLabel(label(for: bucket))
        .accessibilityValue("\(formatDuration(seconds)) \(name)")
    }

    private func label(for bucket: Report.Bucket) -> String {
        period == .day
            ? (bucket.interval.start..<bucket.interval.end).formatted(date: .omitted, time: .shortened)
            : bucket.interval.start.formatted(.dateTime.weekday(.wide).day().month())
    }

    private func tooltip(_ bucket: Report.Bucket) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(formatDuration(bucket.seconds)) active").font(.callout.bold())
            if bucket.machineSeconds > 0 {
                Text("\(formatDuration(bucket.machineSeconds)) machine").font(.callout.bold())
            }
            Text(label(for: bucket)).font(.caption).foregroundStyle(.secondary)
        }
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
    }
}
