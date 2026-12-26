import SwiftUI
import WaktuKuCore

@main
struct WaktuKuApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var tracker: Tracker
    @StateObject private var sync: SyncController

    init() {
        let tracker = Tracker()
        AppDelegate.tracker = tracker
        _tracker = StateObject(wrappedValue: tracker)
        _sync = StateObject(wrappedValue: SyncController(onChange: { [weak tracker] in tracker?.reload() }))
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView().environmentObject(tracker).environmentObject(sync)
        } label: {
            Image(systemName: tracker.isPaused ? "pause.circle" : "clock")
                .accessibilityLabel(tracker.isPaused ? "WaktuKu, paused" : "WaktuKu")
        }
        .menuBarExtraStyle(.window)

        Window("WaktuKu", id: "dashboard") {
            TabView {
                DashboardView().tabItem { Text("Activity") }
                StatsView().tabItem { Text("Stats") }
            }
            .environmentObject(tracker)
        }
        .defaultSize(width: 900, height: 760)

        Window("Do Not Record", id: ExclusionsView.windowID) {
            ExclusionsView().environmentObject(tracker)
        }
        .windowResizability(.contentSize)

        Window("GitHub Sync", id: "sync") {
            SyncView().environmentObject(sync)
        }
        .windowResizability(.contentSize)

        Window("Import from Timing", id: "timing") {
            TimingImportView().environmentObject(sync)
        }
        .windowResizability(.contentSize)
    }
}

private struct MenuView: View {
    @EnvironmentObject private var tracker: Tracker
    @EnvironmentObject private var sync: SyncController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(formatDuration(tracker.today?.total ?? 0)).font(.title.bold())
                Text("today").foregroundStyle(.secondary)
                Spacer()
                Button(tracker.isPaused ? "Resume" : "Pause") { tracker.isPaused.toggle() }
            }
            if let machine = tracker.today?.machineTotal, machine > 0 {
                Label("\(formatDuration(machine)) machine time", systemImage: MachineTime.symbol)
                    .foregroundStyle(.secondary)
                    .help(MachineTime.explanation)
            }

            if let apps = tracker.today?.apps, !apps.isEmpty {
                VStack(spacing: 6) {
                    ForEach(apps.prefix(5)) { AppLabel(app: $0) }
                }
            }

            if !tracker.canReadTitles {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Allow Accessibility access to record window titles. App times work without it.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Allow Access…") { ActivitySampler.requestTitleAccess() }
                }
            }
            if let message = tracker.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Picker("Idle after", selection: $tracker.idleMinutes) {
                ForEach(Tracker.idleChoices, id: \.self) { Text("\($0) minutes").tag($0) }
            }
            Picker("Ask what I did", selection: $tracker.questionMinutes) {
                ForEach(Tracker.questionChoices, id: \.self) {
                    Text($0 == 0 ? "Never" : "After \($0) minutes away").tag($0)
                }
            }
            Toggle("Launch at login", isOn: Binding(
                get: { tracker.launchesAtLogin },
                set: { tracker.setLaunchesAtLogin($0) }
            ))

            HStack {
                Button("Add Time…") {
                    EntryWindow.show(tracker.newEntry(on: Date()), for: .add, tracker: tracker)
                }
                Button("Do Not Record…") {
                    openWindow(id: ExclusionsView.windowID)
                    NSApp.activate()
                }
            }
            if sync.canImportTiming {
                Button(sync.timingImport == .outdated ? "Update Timing Import…" : "Import from Timing…") {
                    openWindow(id: "timing")
                    NSApp.activate()
                }
            }
            HStack {
                SyncStatus()
                Spacer()
                Button(sync.isOn ? "GitHub Sync…" : "Set Up GitHub Sync…") {
                    openWindow(id: "sync")
                    NSApp.activate()
                }
            }
            HStack {
                Button("Open Dashboard") {
                    openWindow(id: "dashboard")
                    NSApp.activate()
                }
                Spacer()
                HelpMenu()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding()
        .frame(width: 320)
    }
}

private struct HelpMenu: View {
    private static let page = URL(string: "https://github.com/firmanhadi/WaktuKu")!

    var body: some View {
        Menu("Help") {
            Button("WaktuKu Help") { NSWorkspace.shared.open(URL(string: "https://firmanhadi.github.io/WaktuKu/")!) }
            Button("Show Welcome Window") { AppDelegate.shared?.showWelcome() }
            Button("Look for a New Version") { NSWorkspace.shared.open(Self.page.appending(path: "releases/latest")) }
            Divider()
            Button("About WaktuKu") { showAbout() }
        }
        .fixedSize()
    }

    private func showAbout() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let font: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ]
        let credits = NSMutableAttributedString(
            string: "A small, private time tracker. Free and open source, under the MIT License.\n\n", attributes: font
        )
        credits.append(NSAttributedString(
            string: "github.com/firmanhadi/WaktuKu", attributes: font.merging([.link: Self.page]) { $1 }
        ))
        credits.append(NSAttributedString(
            string: "\n\nWaktuKu is an independent project and is not affiliated with Timing or its makers.",
            attributes: font
        ))
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
}

struct AppLabel: View {
    let app: AppTotal

    var body: some View {
        HStack {
            Image(nsImage: AppIcons.icon(for: app.bundleID))
                .resizable()
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)
            Text(app.appName).lineLimit(1)
            Spacer()
            Durations(seconds: app.seconds, machineSeconds: app.machineSeconds)
        }
    }
}

enum MachineTime {
    static let symbol = "gearshape"
    static let explanation = "Machine time: the app was working while you were away"
}

/// Active time at the trailing edge, with machine time before it when there is any.
struct Durations: View {
    let seconds: TimeInterval
    let machineSeconds: TimeInterval

    var body: some View {
        HStack {
            if machineSeconds > 0 {
                Label(formatDuration(machineSeconds), systemImage: MachineTime.symbol)
                    .help(MachineTime.explanation)
                    .accessibilityLabel("\(formatDuration(machineSeconds)) machine time")
            }
            Text(formatDuration(seconds)).frame(minWidth: 56, alignment: .trailing)
        }
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        .foregroundStyle(.secondary)
    }
}

@MainActor
enum AppIcons {
    private static var cache: [String: NSImage] = [:]

    static func name(for bundleID: String) -> String {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { $0.deletingPathExtension().lastPathComponent } ?? bundleID
    }

    static func icon(for bundleID: String) -> NSImage {
        if let icon = cache[bundleID] { return icon }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        let icon = url.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .applicationBundle)
        cache[bundleID] = icon
        return icon
    }
}
