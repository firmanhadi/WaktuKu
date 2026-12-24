import SwiftUI
import WaktuKuCore

@main
struct WaktuKuApp: App {
    @StateObject private var tracker = Tracker()

    var body: some Scene {
        MenuBarExtra {
            MenuView().environmentObject(tracker)
        } label: {
            Image(systemName: tracker.isPaused ? "pause.circle" : "clock")
                .accessibilityLabel(tracker.isPaused ? "WaktuKu, paused" : "WaktuKu")
        }
        .menuBarExtraStyle(.window)

        Window("WaktuKu", id: "dashboard") {
            DashboardView().environmentObject(tracker)
        }
        .defaultSize(width: 680, height: 640)
    }
}

private struct MenuView: View {
    @EnvironmentObject private var tracker: Tracker
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(formatDuration(tracker.today?.total ?? 0)).font(.title.bold())
                Text("today").foregroundStyle(.secondary)
                Spacer()
                Button(tracker.isPaused ? "Resume" : "Pause") { tracker.isPaused.toggle() }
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
            Toggle("Launch at login", isOn: Binding(
                get: { tracker.launchesAtLogin },
                set: { tracker.setLaunchesAtLogin($0) }
            ))

            HStack {
                Button("Open Dashboard") {
                    openWindow(id: "dashboard")
                    NSApp.activate()
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding()
        .frame(width: 300)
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
            Text(formatDuration(app.seconds)).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

@MainActor
private enum AppIcons {
    private static var cache: [String: NSImage] = [:]

    static func icon(for bundleID: String) -> NSImage {
        if let icon = cache[bundleID] { return icon }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        let icon = url.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .applicationBundle)
        cache[bundleID] = icon
        return icon
    }
}
