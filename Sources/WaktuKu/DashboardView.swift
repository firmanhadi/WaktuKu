import Charts
import SwiftUI
import WaktuKuCore

struct DashboardView: View {
    @EnvironmentObject private var tracker: Tracker
    @ViewState private var period = Period.day
    @ViewState private var date = Date()
    @ViewState private var followsNow = true
    @ViewState private var report: Report?
    @ViewState private var projectTotals: [ProjectTotal] = []
    @ViewState private var grouping = Grouping.apps
    @ViewState private var isEditingProjects = false
    @ViewState private var errorMessage: String?

    private enum Grouping: String, CaseIterable {
        case apps = "Apps"
        case projects = "Projects"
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
                Text(formatDuration(report.total)).font(.largeTitle.bold())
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
        .frame(minWidth: 520, minHeight: 480)
        .task(id: Query(period: period, date: date, revision: tracker.revision)) { load() }
        .sheet(isPresented: $isEditingProjects) {
            ProjectsEditor(projects: tracker.projects)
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
            Button("Edit Projects…") { isEditingProjects = true }
        }
    }

    @ViewBuilder
    private func breakdown(_ report: Report) -> some View {
        switch grouping {
        case .apps:
            List(report.apps) { app in
                AppRow(app: app, interval: report.interval, revision: tracker.revision)
            }
            .listStyle(.inset)
        case .projects where tracker.projects.isEmpty:
            ContentUnavailableView(
                "No projects yet",
                systemImage: "folder",
                description: Text("Add a project with keywords to sort your time, including time already recorded.")
            )
        case .projects:
            List(projectTotals) { ProjectRow(total: $0) }
                .listStyle(.inset)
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
    }

    private func load() {
        // Keep showing today when the window stays open past midnight.
        if followsNow, !isCurrent { date = Date() }
        do {
            let report = try tracker.report(period, containing: date)
            projectTotals = try report.map { try tracker.projectTotals(in: $0.interval) } ?? []
            self.report = report
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct AppRow: View {
    @EnvironmentObject private var tracker: Tracker
    let app: AppTotal
    let interval: DateInterval
    let revision: Int
    @ViewState private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if isExpanded {
                ForEach((try? tracker.titles(for: app, in: interval)) ?? []) { item in
                    HStack {
                        Text(item.title.isEmpty ? "(no title)" : item.title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(item.title)
                        Spacer()
                        Text(formatDuration(item.seconds)).monospacedDigit()
                    }
                    .foregroundStyle(.secondary)
                }
            }
        } label: {
            AppLabel(app: app)
        }
    }
}

private struct ProjectRow: View {
    let total: ProjectTotal
    @ViewState private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if isExpanded {
                ForEach(total.usages.prefix(50)) { usage in
                    HStack {
                        Text(usage.title.isEmpty ? "(no title)" : usage.title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(usage.title)
                        Spacer()
                        Text(usage.appName).lineLimit(1)
                        Text(formatDuration(usage.seconds))
                            .monospacedDigit()
                            .frame(minWidth: 56, alignment: .trailing)
                    }
                    .foregroundStyle(.secondary)
                }
            }
        } label: {
            HStack {
                Label(total.project?.name ?? "Unassigned", systemImage: total.project == nil ? "questionmark.folder" : "folder")
                    .lineLimit(1)
                Spacer()
                Text(formatDuration(total.seconds)).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }
}

private struct ActivityChart: View {
    let report: Report
    let period: Period
    @ViewState private var hoveredDate: Date?

    private static let barColor = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0x33 / 255, green: 0x8C / 255, blue: 0xED / 255, alpha: 1)
            : NSColor(srgbRed: 0x25 / 255, green: 0x7D / 255, blue: 0xE0 / 255, alpha: 1)
    })

    private var hovered: Report.Bucket? {
        guard let hoveredDate else { return nil }
        return report.buckets.first { $0.interval.start <= hoveredDate && hoveredDate < $0.interval.end }
    }

    /// Minutes for a day's hours, hours for a week's days.
    private var secondsPerUnit: Double { period == .day ? 60 : 3600 }

    private var top: Double {
        if period == .day { return 60 }
        let longest = report.buckets.map(\.seconds).max() ?? 0
        return max(4, (longest / 3600 / 2).rounded(.up) * 2)
    }

    var body: some View {
        Chart {
            ForEach(report.buckets) { bucket in
                BarMark(
                    x: .value("Time", bucket.interval.start, unit: period == .day ? .hour : .day),
                    y: .value("Active", bucket.seconds / secondsPerUnit),
                    width: .fixed(period == .day ? 14 : 24)
                )
                .foregroundStyle(Self.barColor)
                .opacity(hovered == nil || hovered?.id == bucket.id ? 1 : 0.45)
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
                .accessibilityLabel(label(for: bucket))
                .accessibilityValue(formatDuration(bucket.seconds))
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

    private func label(for bucket: Report.Bucket) -> String {
        period == .day
            ? (bucket.interval.start..<bucket.interval.end).formatted(date: .omitted, time: .shortened)
            : bucket.interval.start.formatted(.dateTime.weekday(.wide).day().month())
    }

    private func tooltip(_ bucket: Report.Bucket) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(formatDuration(bucket.seconds)).font(.callout.bold())
            Text(label(for: bucket)).font(.caption).foregroundStyle(.secondary)
        }
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
    }
}
