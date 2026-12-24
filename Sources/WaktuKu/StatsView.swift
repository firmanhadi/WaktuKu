import Charts
import SwiftUI
import WaktuKuCore

struct StatsView: View {
    @EnvironmentObject private var tracker: Tracker
    @ViewState private var range = StatsRange(.past7Days)
    @ViewState private var stats: Stats?
    @ViewState private var colors = ProjectColors()
    @ViewState private var isChoosingRange = false
    @ViewState private var isLoading = false
    @ViewState private var errorMessage: String?

    private struct Query: Equatable {
        var range: StatsRange
        var projects: [Project]
        var minute: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            controls
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
            }
            if let stats {
                if stats.total == 0 && stats.machineTotal == 0 {
                    ContentUnavailableView("Nothing recorded", systemImage: "clock")
                } else {
                    ScrollView { StatsContent(stats: stats, colors: colors) }
                }
            }
            Spacer(minLength: 0)
        }
        .padding()
        // The revision changes every few seconds. Once a minute is enough here.
        .task(id: Query(range: range, projects: tracker.projects, minute: tracker.revision / 12)) { await load() }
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
            if isLoading { ProgressView().controlSize(.small) }
            Spacer()
            Text(dates).font(.headline)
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
        let interval = range.interval
        // Years of history take a moment, so read them outside the main thread with a separate connection.
        let result = await Task.detached(priority: .userInitiated) {
            Result { try Stats(store: ActivityStore(path: Tracker.databaseURL().path), interval: interval) }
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
        let largest = stats.projects.filter { $0.seconds > 0 }.compactMap(\.id).prefix(Self.palette.count)
        var new = slots.filter { largest.contains($0.key) }
        for id in largest where new[id] == nil {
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
                AverageChart(title: "Average by weekday", bars: weekdayBars, labelEvery: 1)
                AverageChart(title: "Average by hour", bars: hourBars, labelEvery: 6)
            }
            ProjectChart(stats: stats, colors: colors)
            HStack(alignment: .top, spacing: 32) {
                RankedList(title: "Apps", rows: stats.apps.map { app in
                    RankedList.Row(
                        id: app.bundleID, name: app.appName, seconds: app.seconds, machineSeconds: app.machineSeconds,
                        icon: AppIcons.icon(for: app.bundleID)
                    )
                }, total: stats.total)
                RankedList(title: "Projects", rows: stats.projects.map { sum in
                    RankedList.Row(
                        id: sum.id?.uuidString ?? "", name: sum.project?.name ?? "Unassigned",
                        seconds: sum.seconds, machineSeconds: sum.machineSeconds
                    )
                }, total: stats.total)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Starts with the first day of the week in the user's region.
    private var weekdayBars: [AverageChart.Bar] {
        let calendar = Calendar.current
        return (0..<7).map { offset in
            let day = (calendar.firstWeekday - 1 + offset) % 7
            return .init(
                id: "\(day)", label: calendar.shortWeekdaySymbols[day], name: calendar.weekdaySymbols[day],
                seconds: stats.weekdays[day]
            )
        }
    }

    private var hourBars: [AverageChart.Bar] {
        stats.hours.enumerated().map { hour, seconds in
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

@AxisContentBuilder
private func durationAxis(step: TimeInterval, top: TimeInterval) -> some AxisContent {
    AxisMarks(values: Array(stride(from: 0, through: top, by: step))) { value in
        AxisGridLine(stroke: StrokeStyle(lineWidth: 1))
        AxisValueLabel {
            if let seconds = value.as(Double.self) { Text(formatDuration(seconds)) }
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
                    Text(formatDuration(row.seconds)).font(.callout.bold())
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
        let longest = bars.map(\.seconds).max() ?? 0
        let step = axisStep(for: longest)
        let top = max(step, (longest / step).rounded(.up) * step)
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Chart {
                ForEach(bars) { bar in
                    BarMark(
                        x: .value("Time", bar.id), y: .value("Average", bar.seconds),
                        width: .fixed(bars.count > 7 ? 6 : 20)
                    )
                    .foregroundStyle(ProjectColors.palette[0])
                    .opacity(hoveredID == nil || hoveredID == bar.id ? 1 : 0.45)
                    .clipShape(BarPart(isTop: true, hasPartBelow: false))
                    .accessibilityLabel(bar.name)
                    .accessibilityValue(formatDuration(bar.seconds))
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
            .chartYScale(domain: 0...top)
            .chartXSelection(value: $hoveredID)
            .chartXAxis {
                // Charts ignores a shorter list of values here, so skip labels instead.
                AxisMarks { value in
                    if value.index % labelEvery == 0 {
                        AxisValueLabel { Text(bars[value.index].label) }
                    }
                }
            }
            .chartYAxis { durationAxis(step: step, top: top) }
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
        let used = stats.projects.filter { $0.seconds > 0 }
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
    }

    let title: String
    let rows: [Row]
    let total: TimeInterval
    @ViewState private var showsAll = false
    private static let shortCount = 10

    var body: some View {
        let longest = max(rows.map(\.seconds).max() ?? 0, 1)
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            ForEach(showsAll ? rows[...] : rows.prefix(Self.shortCount)) { row in
                VStack(spacing: 3) {
                    HStack {
                        if let icon = row.icon {
                            Image(nsImage: icon).resizable().frame(width: 18, height: 18).accessibilityHidden(true)
                        }
                        Text(row.name).lineLimit(1).help(row.name)
                        Spacer()
                        Durations(seconds: row.seconds, machineSeconds: row.machineSeconds)
                        Text((total > 0 ? row.seconds / total : 0).formatted(.percent.precision(.fractionLength(0))))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                    GeometryReader { space in
                        Capsule().fill(ProjectColors.palette[0])
                            .frame(width: max(2, space.size.width * row.seconds / longest))
                    }
                    .frame(height: 4)
                    .accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
            }
            if rows.count > Self.shortCount {
                Button(showsAll ? "Show Less" : "Show All \(rows.count)") { showsAll.toggle() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
