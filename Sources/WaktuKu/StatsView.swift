import AppKit
import Charts
import SwiftUI
import UniformTypeIdentifiers
import WaktuKuCore

struct StatsView: View {
    @EnvironmentObject private var tracker: Tracker
    @ViewState private var range = StatsRange(.past7Days)
    @ViewState private var stats: Stats?
    @ViewState private var filter = StatsFilter()
    @ViewState private var searchText = ""
    @ViewState private var colors = ProjectColors()
    @ViewState private var isChoosingRange = false
    @ViewState private var isLoading = false
    @ViewState private var isExporting = false
    /// Titles are private, and exported files are often shared.
    @ViewState private var exportsTitles = false
    @ViewState private var errorMessage: String?
    @ViewState private var exportError: String?

    private struct Query: Equatable {
        var range: StatsRange
        var filter: StatsFilter
        var projects: [Project]
        var minute: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            controls
            filters
            if let errorMessage = errorMessage ?? exportError {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
            }
            if let stats {
                if stats.total == 0 && stats.machineTotal == 0 {
                    ContentUnavailableView(
                        filter == StatsFilter() ? "Nothing recorded" : "No matching activity", systemImage: "clock"
                    )
                } else {
                    ScrollView { StatsContent(stats: stats, colors: colors) }
                }
            }
            Spacer(minLength: 0)
        }
        .padding()
        // The revision changes every few seconds. Once a minute is enough here.
        .task(id: Query(
            range: range, filter: filter, projects: tracker.projects, minute: tracker.revision / 12
        )) { await load() }
        .task(id: searchText) {
            // Wait until the user stops typing.
            guard searchText != filter.search, (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            filter.search = searchText
        }
    }

    private var controls: some View {
        HStack {
            Button { range = range.shifted(by: -1) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("Previous dates")
            Button { isChoosingRange = true } label: {
                Label(range.preset?.rawValue ?? dates, systemImage: "calendar").frame(minWidth: 150)
            }
            .popover(isPresented: $isChoosingRange, arrowEdge: .bottom) {
                RangePicker(range: $range, isPresented: $isChoosingRange)
            }
            Button { range = range.shifted(by: 1) } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("Next dates")
                .disabled(range.interval.end > Date())
            if isLoading || isExporting { ProgressView().controlSize(.small) }
            Spacer()
            Text(dates).font(.headline)
        }
    }

    private var filters: some View {
        HStack {
            TextField("Search apps, window titles and projects", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 320)
            if !searchText.isEmpty {
                Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Clear search")
            }
            Menu {
                Toggle("All Devices", isOn: Binding(
                    get: { filter.devices.isEmpty }, set: { _ in filter.devices = [] }
                ))
                Divider()
                // Also lists a chosen device without time in this range, so that it can be turned off.
                ForEach(filter.devices.union(stats?.deviceNames ?? []).sorted(), id: \.self) { device in
                    Toggle(device, isOn: Binding(
                        get: { filter.devices.contains(device) },
                        set: { isOn in
                            if isOn { filter.devices.insert(device) } else { filter.devices.remove(device) }
                        }
                    ))
                }
            } label: {
                Label(
                    filter.devices.isEmpty ? "All Devices" : filter.devices.sorted().joined(separator: ", "),
                    systemImage: "laptopcomputer.and.iphone"
                )
            }
            .fixedSize()
            Spacer()
            Menu("Export") {
                Button("Excel Workbook…") { export(.excel) }
                Button("CSV File…") { export(.csv) }
                Divider()
                Toggle("Include Window Titles", isOn: $exportsTitles)
            }
            .fixedSize()
            .disabled(isExporting)
        }
    }

    private func export(_ format: Export.Format) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .data]
        let day = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
        let days = [range.interval.start, range.lastDay()].map { $0.formatted(day) }
        panel.nameFieldStringValue = "WaktuKu " + (days[0] == days[1] ? days[0] : "\(days[0]) to \(days[1])")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let (interval, filter, titles) = (range.interval, filter, exportsTitles)
        isExporting = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    let store = try ActivityStore(path: Tracker.databaseURL().path)
                    try Export(store: store, interval: interval, filter: filter, includesTitles: titles)
                        .data(as: format).write(to: url, options: .atomic)
                }
            }.value
            isExporting = false
            switch result {
            case .success:
                exportError = nil
                NSWorkspace.shared.activateFileViewerSelecting([url])
            case .failure(let error): exportError = "Export: \(error.localizedDescription)"
            }
        }
    }

    private var dates: String {
        let (first, last) = (range.interval.start, range.lastDay())
        if first == last { return first.formatted(date: .abbreviated, time: .omitted) }
        return (first..<last).formatted(date: .abbreviated, time: .omitted)
    }

    private func load() async {
        let current = range.updated()
        if current != range {
            // This starts a new load.
            range = current
            return
        }
        isLoading = true
        defer { isLoading = false }
        let (interval, filter) = (range.interval, filter)
        // Years of history take a moment, so read them outside the main thread with a separate connection.
        let result = await Task.detached(priority: .userInitiated) {
            Result {
                try Stats(store: ActivityStore(path: Tracker.databaseURL().path), interval: interval, filter: filter)
            }
        }.value
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let new):
            colors.update(for: new)
            stats = new
            errorMessage = nil
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }
}

private struct RangePicker: View {
    @Binding var range: StatsRange
    @Binding var isPresented: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                presets(StatsRange.Preset.recent)
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                presets(StatsRange.Preset.current)
                Spacer().frame(height: 8)
                presets(StatsRange.Preset.previous)
            }
            Divider()
            day("From", Binding(
                get: { range.interval.start },
                set: { range = StatsRange(from: $0, through: max($0, range.lastDay())) }
            ))
            day("To", Binding(
                get: { range.lastDay() },
                set: { range = StatsRange(from: min($0, range.interval.start), through: $0) }
            ))
        }
        .padding()
        .fixedSize()
    }

    private func presets(_ presets: [StatsRange.Preset]) -> some View {
        ForEach(presets, id: \.self) { preset in
            Button {
                range = StatsRange(preset)
                isPresented = false
            } label: {
                Text(preset.rawValue)
                    .fontWeight(range.preset == preset ? .bold : .regular)
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(range.preset == preset ? .isSelected : [])
        }
    }

    private func day(_ name: String, _ date: Binding<Date>) -> some View {
        VStack(alignment: .leading) {
            Text(name).font(.callout).foregroundStyle(.secondary)
            DatePicker(name, selection: date, in: ...Date(), displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
        }
    }
}

/// Gives the largest projects a color and keeps it while they stay among the largest, also after a restart.
struct ProjectColors {
    static let palette = [
        Color(light: 0x257DE0, dark: 0x338CED), Color(light: 0xF47230, dark: 0xE76624),
        Color(light: 0x00B894, dark: 0x00A888), Color(light: 0xF2A600, dark: 0xD28E05),
        Color(light: 0xEE7FAC, dark: 0xE24D8B), Color(light: 0x008A17, dark: 0x0AAC23),
        Color(light: 0x6A4CE2, dark: 0x9887EF), Color(light: 0xEC4647, dark: 0xEB6263),
    ]
    static let other = Color(light: 0x8C8C8C, dark: 0x808080)
    static let unassigned = Color(light: 0xCFCFCF, dark: 0x4D4D4D)
    private static let key = "projectColors"

    private(set) var slots: [Project.ID: Int]

    init() {
        let saved = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: Int] ?? [:]
        slots = Dictionary(uniqueKeysWithValues: saved.compactMap { id, slot in
            guard let id = UUID(uuidString: id), Self.palette.indices.contains(slot) else { return nil }
            return (id, slot)
        })
    }

    mutating func update(for stats: Stats) {
        let largest = stats.groups.filter { $0.seconds > 0 }.compactMap(\.id).prefix(Self.palette.count)
        var new = slots
        for id in largest where new[id] == nil {
            // Smaller projects keep their color until it is needed, for example while a search hides them.
            if new.count == Self.palette.count, let unused = new.keys.first(where: { !largest.contains($0) }) {
                new[unused] = nil
            }
            new[id] = Self.palette.indices.first { !new.values.contains($0) }
        }
        guard new != slots else { return }
        slots = new
        UserDefaults.standard.set(
            Dictionary(uniqueKeysWithValues: new.map { ($0.key.uuidString, $0.value) }), forKey: Self.key
        )
    }

    func color(for project: Project.ID?) -> Color {
        guard let project else { return Self.unassigned }
        return slots[project].map { Self.palette[$0] } ?? Self.other
    }
}

struct StatsContent: View {
    let stats: Stats
    let colors: ProjectColors

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Active time").font(.headline)
                    Text(formatDuration(stats.total)).font(.largeTitle.bold())
                    Text("\(formatDuration(stats.dailyAverage)) per day").foregroundStyle(.secondary)
                    if stats.machineTotal > 0 {
                        Label("\(formatDuration(stats.machineTotal)) machine time", systemImage: MachineTime.symbol)
                            .foregroundStyle(.secondary)
                            .help(MachineTime.explanation)
                    }
                }
                .fixedSize()
                AverageChart(title: "Average by weekday", bars: weekdayBars(stats.weekdays), labelEvery: 1)
                AverageChart(title: "Average by hour", bars: hourBars(stats.hours), labelEvery: 6)
            }
            ProjectChart(stats: stats, colors: colors)
            productivity
            if !stats.matches.isEmpty {
                RankedList(title: "Matching window titles", rows: stats.matches.map { match in
                    RankedList.Row(
                        id: match.id.joined(separator: "\n"),
                        name: match.name ?? "(no title)",
                        seconds: match.seconds, machineSeconds: match.machineSeconds,
                        icon: AppIcons.icon(for: match.bundleID)
                    )
                }, total: stats.total)
            }
            HStack(alignment: .top, spacing: 32) {
                RankedList(title: "Apps", rows: stats.apps.map { app in
                    RankedList.Row(
                        id: app.bundleID, name: app.appName, seconds: app.seconds, machineSeconds: app.machineSeconds,
                        icon: AppIcons.icon(for: app.bundleID)
                    )
                }, total: stats.total)
                RankedList(title: "Projects", rows: stats.projects.map(Self.row), total: stats.total)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func row(for node: ProjectNode) -> RankedList.Row {
        RankedList.Row(
            id: node.id?.uuidString ?? "", name: node.project?.name ?? "Unassigned",
            seconds: node.seconds, machineSeconds: node.machineSeconds, children: node.children.map(row)
        )
    }

    @ViewBuilder
    private var productivity: some View {
        if let score = stats.productivity {
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Productivity").font(.headline)
                    Text(score.formatted(.percent.precision(.fractionLength(0)))).font(.largeTitle.bold())
                    Text("50% is neutral").foregroundStyle(.secondary)
                }
                .fixedSize()
                .help("The average rating of your projects, weighted by time. Unassigned time counts as neutral.")
                AverageChart(
                    title: "Productive minus unproductive, by weekday",
                    bars: weekdayBars(stats.weekdayBalance), labelEvery: 1
                )
                AverageChart(title: "Productive minus unproductive, by hour", bars: hourBars(stats.hourBalance), labelEvery: 6)
            }
        } else {
            Text("To see a productivity score, rate your projects: Activity > Projects > Edit Projects…")
                .foregroundStyle(.secondary)
        }
    }

    /// Starts with the first day of the week in the user's region.
    private func weekdayBars(_ values: [TimeInterval]) -> [AverageChart.Bar] {
        let calendar = Calendar.current
        return (0..<7).map { offset in
            let day = (calendar.firstWeekday - 1 + offset) % 7
            return .init(
                id: "\(day)", label: calendar.shortWeekdaySymbols[day], name: calendar.weekdaySymbols[day],
                seconds: values[day]
            )
        }
    }

    private func hourBars(_ values: [TimeInterval]) -> [AverageChart.Bar] {
        values.enumerated().map { hour, seconds in
            .init(
                id: "\(hour)", label: "\(hour)", name: String(format: "%02d:00–%02d:00", hour, hour + 1),
                seconds: seconds
            )
        }
    }
}

/// Axis steps that read well as a duration.
private func axisStep(for longest: TimeInterval) -> TimeInterval {
    let steps: [TimeInterval] = [60, 300, 600, 900, 1800, 3600, 7200, 14400, 28800]
    // Beyond that, a round number of tens of hours.
    return steps.first { longest / $0 <= 4 } ?? (longest / 4 / 36000).rounded(.up) * 36000
}

private func signedDuration(_ seconds: TimeInterval) -> String {
    (seconds < 0 ? "−" : "") + formatDuration(abs(seconds))
}

@AxisContentBuilder
private func durationAxis(step: TimeInterval, bottom: TimeInterval = 0, top: TimeInterval) -> some AxisContent {
    AxisMarks(values: Array(stride(from: bottom, through: top, by: step))) { value in
        AxisGridLine(stroke: StrokeStyle(lineWidth: 1))
        AxisValueLabel {
            if let seconds = value.as(Double.self) { Text(signedDuration(seconds)) }
        }
    }
}

private struct ChartTooltip: View {
    let title: String
    let rows: [(name: String, seconds: TimeInterval, color: Color?)]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            ForEach(rows, id: \.name) { row in
                HStack(spacing: 6) {
                    if let color = row.color { Circle().fill(color).frame(width: 8, height: 8) }
                    Text(signedDuration(row.seconds)).font(.callout.bold())
                    Text(row.name).font(.callout)
                }
            }
        }
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .fixedSize()
    }
}

private struct AverageChart: View {
    struct Bar: Identifiable {
        var id: String
        var label: String
        var name: String
        var seconds: TimeInterval
    }

    let title: String
    let bars: [Bar]
    let labelEvery: Int
    @ViewState private var hoveredID: String?

    var body: some View {
        let highest = max(bars.map(\.seconds).max() ?? 0, 0)
        let lowest = min(bars.map(\.seconds).min() ?? 0, 0)
        let step = axisStep(for: highest - lowest)
        let bottom = (lowest / step).rounded(.down) * step
        let top = max(bottom == 0 ? step : 0, (highest / step).rounded(.up) * step)
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Chart {
                ForEach(bars) { bar in
                    BarMark(
                        x: .value("Time", bar.id), y: .value("Average", bar.seconds),
                        width: .fixed(bars.count > 7 ? 6 : 20)
                    )
                    .foregroundStyle(ProjectColors.palette[bar.seconds < 0 ? 7 : 0])
                    .opacity(hoveredID == nil || hoveredID == bar.id ? 1 : 0.45)
                    .clipShape(bar.seconds < 0
                        ? AnyShape(UnevenRoundedRectangle(bottomLeadingRadius: 4, bottomTrailingRadius: 4))
                        : AnyShape(BarPart(isTop: true, hasPartBelow: false)))
                    .accessibilityLabel(bar.name)
                    .accessibilityValue(signedDuration(bar.seconds))
                }
                if bottom < 0 {
                    RuleMark(y: .value("Average", 0)).lineStyle(StrokeStyle(lineWidth: 1)).foregroundStyle(.secondary)
                }
                if let hovered = bars.first(where: { $0.id == hoveredID }) {
                    RuleMark(x: .value("Time", hovered.id))
                        .foregroundStyle(.clear)
                        .annotation(
                            position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))
                        ) { ChartTooltip(title: hovered.name, rows: [("on average", hovered.seconds, nil)]) }
                }
            }
            .chartXScale(domain: bars.map(\.id))
            .chartYScale(domain: bottom...top)
            .chartXSelection(value: $hoveredID)
            .chartXAxis {
                // Charts ignores a shorter list of values here, so skip labels instead.
                AxisMarks { value in
                    if value.index % labelEvery == 0 {
                        AxisValueLabel { Text(bars[value.index].label) }
                    }
                }
            }
            .chartYAxis { durationAxis(step: step, bottom: bottom, top: top) }
            .frame(height: 110)
        }
    }
}

private struct ProjectChart: View {
    let stats: Stats
    let colors: ProjectColors
    @ViewState private var hoveredID: String?

    private struct Series: Identifiable {
        var id: String
        var name: String
        var color: Color
        var projects: [Project.ID?]
        func seconds(in bucket: Stats.Bucket) -> TimeInterval {
            projects.reduce(0) { $0 + (bucket.projects[$1] ?? 0) }
        }
    }

    /// In the order of the colors, which keeps neighboring parts easy to tell apart.
    private var series: [Series] {
        let used = stats.groups.filter { $0.seconds > 0 }
        var result = used.filter { $0.id.flatMap { colors.slots[$0] } != nil }
            .sorted { colors.slots[$0.id!]! < colors.slots[$1.id!]! }
            .map { Series(id: $0.id!.uuidString, name: $0.project!.name, color: colors.color(for: $0.id), projects: [$0.id]) }
        let others = used.filter { $0.id != nil && colors.slots[$0.id!] == nil }.map(\.id)
        if !others.isEmpty {
            result.append(Series(id: "other", name: "Other projects", color: ProjectColors.other, projects: others))
        }
        if used.contains(where: { $0.id == nil }) {
            result.append(Series(id: "none", name: "Unassigned", color: ProjectColors.unassigned, projects: [nil]))
        }
        return result
    }

    private var title: String {
        switch stats.bucketUnit {
        case .day: "Time per project by day"
        case .week: "Time per project by week"
        case .month: "Time per project by month"
        }
    }

    var body: some View {
        let series = series
        let longest = stats.buckets.map(\.total).max() ?? 0
        let step = axisStep(for: longest)
        let top = max(step, (longest / step).rounded(.up) * step)
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            HStack(alignment: .top, spacing: 16) {
                chart(series, step: step, top: top).frame(height: 220)
                VStack(alignment: .leading, spacing: 6) {
                    // The same order as in the bars, from top to bottom.
                    ForEach(series.reversed()) { item in
                        HStack(spacing: 6) {
                            Circle().fill(item.color).frame(width: 10, height: 10)
                            Text(item.name).lineLimit(1).help(item.name)
                        }
                    }
                }
                .font(.callout)
                .frame(width: 160, alignment: .leading)
            }
        }
    }

    private func chart(_ series: [Series], step: TimeInterval, top: TimeInterval) -> some View {
        Chart {
            ForEach(Array(stats.buckets.enumerated()), id: \.element.id) { index, bucket in
                let parts = series.map { ($0, $0.seconds(in: bucket)) }.filter { $0.1 > 0 }
                ForEach(Array(parts.enumerated()), id: \.element.0.id) { position, part in
                    let start = parts[..<position].reduce(0) { $0 + $1.1 }
                    BarMark(
                        x: .value("Date", "\(index)"),
                        yStart: .value("Start", start), yEnd: .value("End", start + part.1),
                        width: .fixed(stats.buckets.count > 31 ? 6 : stats.buckets.count > 16 ? 12 : 24)
                    )
                    .foregroundStyle(part.0.color)
                    .opacity(hoveredID == nil || hoveredID == "\(index)" ? 1 : 0.45)
                    .clipShape(BarPart(isTop: position == parts.count - 1, hasPartBelow: position > 0))
                    .accessibilityLabel("\(name(of: bucket)), \(part.0.name)")
                    .accessibilityValue(formatDuration(part.1))
                }
            }
            if let hoveredID, let index = Int(hoveredID), stats.buckets.indices.contains(index) {
                let bucket = stats.buckets[index]
                RuleMark(x: .value("Date", hoveredID))
                    .foregroundStyle(.clear)
                    .annotation(
                        position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))
                    ) {
                        ChartTooltip(
                            title: name(of: bucket),
                            rows: [("in total", bucket.total, nil)] + series.reversed().compactMap { item in
                                let seconds = item.seconds(in: bucket)
                                return seconds > 0 ? (item.name, seconds, item.color) : nil
                            }
                        )
                    }
            }
        }
        .chartXScale(domain: stats.buckets.indices.map(String.init))
        .chartYScale(domain: 0...top)
        .chartXSelection(value: $hoveredID)
        .chartXAxis {
            let count = stats.buckets.count
            let labelEvery = count <= 14 ? 1 : (count + 7) / 8
            AxisMarks { value in
                if value.index % labelEvery == 0 {
                    AxisValueLabel { Text(label(for: stats.buckets[value.index])) }
                }
            }
        }
        .chartYAxis { durationAxis(step: step, top: top) }
    }

    private func label(for bucket: Stats.Bucket) -> String {
        stats.bucketUnit == .month
            ? bucket.interval.start.formatted(.dateTime.month(.abbreviated).year(.twoDigits))
            : bucket.interval.start.formatted(.dateTime.day().month(.abbreviated))
    }

    private func name(of bucket: Stats.Bucket) -> String {
        switch stats.bucketUnit {
        case .day: bucket.interval.start.formatted(.dateTime.weekday(.wide).day().month().year())
        case .week:
            (bucket.interval.start..<bucket.interval.end.addingTimeInterval(-1))
                .formatted(date: .abbreviated, time: .omitted)
        case .month: bucket.interval.start.formatted(.dateTime.month(.wide).year())
        }
    }
}

private struct RankedList: View {
    struct Row: Identifiable {
        var id: String
        var name: String
        var seconds: TimeInterval
        var machineSeconds: TimeInterval
        var icon: NSImage?
        var children: [Row] = []
    }

    let title: String
    let rows: [Row]
    let total: TimeInterval
    @ViewState private var showsAll = false
    /// Outermost rows are open unless closed; deeper ones are closed unless opened.
    @ViewState private var toggled: Set<String> = []
    private static let shortCount = 10

    private struct VisibleRow: Identifiable {
        var row: Row
        var depth: Int
        var isOpen: Bool
        var id: String { row.id }
    }

    private func visible(_ rows: [Row], depth: Int = 0) -> [VisibleRow] {
        rows.flatMap { row in
            let isOpen = !row.children.isEmpty && (depth == 0) != toggled.contains(row.id)
            return [VisibleRow(row: row, depth: depth, isOpen: isOpen)]
                + (isOpen ? visible(row.children, depth: depth + 1) : [])
        }
    }

    var body: some View {
        let longest = max(rows.map(\.seconds).max() ?? 0, 1)
        let all = visible(rows)
        let isNested = rows.contains { !$0.children.isEmpty }
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            ForEach(showsAll ? all[...] : all.prefix(Self.shortCount)) { item in
                VStack(spacing: 3) {
                    HStack {
                        if isNested { disclosure(item) }
                        if let icon = item.row.icon {
                            Image(nsImage: icon).resizable().frame(width: 18, height: 18).accessibilityHidden(true)
                        }
                        Text(item.row.name).lineLimit(1).truncationMode(.middle).help(item.row.name)
                        Spacer()
                        Durations(seconds: item.row.seconds, machineSeconds: item.row.machineSeconds)
                        Text((total > 0 ? item.row.seconds / total : 0)
                            .formatted(.percent.precision(.fractionLength(0))))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                    GeometryReader { space in
                        Capsule().fill(ProjectColors.palette[0])
                            .frame(width: max(2, space.size.width * item.row.seconds / longest))
                    }
                    .frame(height: 4)
                    .accessibilityHidden(true)
                }
                .accessibilityElement(children: .contain)
            }
            if all.count > Self.shortCount {
                Button(showsAll ? "Show Less" : "Show All \(all.count)") { showsAll.toggle() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func disclosure(_ item: VisibleRow) -> some View {
        Button {
            if toggled.remove(item.id) == nil { toggled.insert(item.id) }
        } label: {
            Image(systemName: "chevron.right")
                .font(.caption)
                .rotationEffect(.degrees(item.isOpen ? 90 : 0))
                .frame(width: 12, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(item.row.children.isEmpty ? 0 : 1)
        .disabled(item.row.children.isEmpty)
        .accessibilityHidden(item.row.children.isEmpty)
        .accessibilityLabel(item.isOpen ? "Close \(item.row.name)" : "Open \(item.row.name)")
        .padding(.leading, CGFloat(item.depth) * 16)
    }
}
