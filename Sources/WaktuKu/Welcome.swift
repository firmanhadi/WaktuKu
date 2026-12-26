import SwiftUI

/// The app has no window of its own at launch, so new users would not know where to find it.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set before the app finishes launching.
    static var tracker: Tracker?
    private(set) static var shared: AppDelegate?
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self
        let key = "hasSeenWelcome"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        showWelcome()
    }

    /// Opening the app again while it runs. The menu bar icon can be hidden when there are many.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showWelcome() }
        return hasVisibleWindows
    }

    func showWelcome() {
        guard let tracker = Self.tracker else { return }
        if window == nil {
            let view = WelcomeView { [weak self] in self?.window?.close() }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view.environmentObject(tracker)))
            window.title = "Welcome to WaktuKu"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

struct WelcomeView: View {
    @EnvironmentObject private var tracker: Tracker
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to WaktuKu").font(.title2.bold())
                    Text("See where your time goes.").foregroundStyle(.secondary)
                }
            }

            item("clock", "Find it in the menu bar", "Click the clock at the top of the screen to see your time today, open the dashboard, or pause.")
            VStack(alignment: .leading, spacing: 8) {
                item("macwindow", "Allow window titles", "WaktuKu needs Accessibility access to record which document or page you use. App times work without it.")
                Group {
                    if tracker.canReadTitles {
                        Label("Access allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Allow Access…") { ActivitySampler.requestTitleAccess() }
                    }
                }
                .padding(.leading, 40)
            }
            item("lock", "Your data stays on this Mac", "Nothing is uploaded, unless you set up encrypted sync yourself.")

            Divider()

            HStack {
                Toggle("Launch at login", isOn: Binding(
                    get: { tracker.launchesAtLogin },
                    set: { tracker.setLaunchesAtLogin($0) }
                ))
                Spacer()
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
    }

    private func item(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
