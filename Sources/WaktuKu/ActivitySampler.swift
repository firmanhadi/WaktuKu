import AppKit
import ApplicationServices
import WaktuKuCore

/// Asks macOS what the user is doing right now.
enum ActivitySampler {
    enum Presence {
        case present(Activity, pid_t)
        case away(since: Date)
    }

    /// These are frontmost while the screen is locked.
    private static let lockScreenApps: Set<String> = ["com.apple.loginwindow", "com.apple.ScreenSaver.Engine"]

    static var canReadTitles: Bool { AXIsProcessTrusted() }

    /// Shows the macOS dialog that leads to the Accessibility settings.
    static func requestTitleAccess() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    @MainActor
    static func presence(idleThreshold: TimeInterval, screensAreOff: Bool, now: Date) -> Presence? {
        let idle = secondsSinceLastInput()
        let away = Presence.away(since: now.addingTimeInterval(-idle))
        if idle >= idleThreshold || screensAreOff { return away }
        // Briefly nil while switching apps.
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let name = app.localizedName ?? app.bundleIdentifier ?? "Unknown"
        let bundleID = app.bundleIdentifier ?? name
        if lockScreenApps.contains(bundleID) {
            return away
        }
        let pid = app.processIdentifier
        return .present(Activity(bundleID: bundleID, appName: name, title: windowTitle(of: pid)), pid)
    }

    private static func secondsSinceLastInput() -> TimeInterval {
        // ~0 is kCGAnyInputEventType, which Swift does not import.
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    private static func windowTitle(of pid: pid_t) -> String {
        // Asking our own process would wait on the thread we are on.
        if pid == ProcessInfo.processInfo.processIdentifier { return "" }
        guard canReadTitles else { return "" }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25) // A hung app must not hang us.
        guard let window = attribute(kAXFocusedWindowAttribute, of: app),
              CFGetTypeID(window) == AXUIElementGetTypeID()
        else { return "" }
        let element = window as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)
        return attribute(kAXTitleAttribute, of: element) as? String ?? ""
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
