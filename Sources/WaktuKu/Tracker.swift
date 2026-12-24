import AppKit
import ServiceManagement
import WaktuKuCore

/// Samples activity every few seconds and gives the views their data.
@MainActor
final class Tracker: ObservableObject {
    static let idleChoices = [3, 5, 10, 15]
    private static let interval: TimeInterval = 5

    @Published private(set) var revision = 0
    @Published private(set) var today: Report?
    @Published private(set) var canReadTitles = ActivitySampler.canReadTitles
    @Published private(set) var errorMessage: String?
    @Published private(set) var projects: [Project] = []
    @Published private(set) var launchesAtLogin = SMAppService.mainApp.status == .enabled

    @Published var isPaused = false {
        didSet { isPaused ? interrupt() : tick() }
    }

    @Published var idleMinutes: Int {
        didSet { UserDefaults.standard.set(idleMinutes, forKey: "idleMinutes") }
    }

    private enum Suspension { case sleep, screensOff, otherUser }

    private var store: ActivityStore?
    private var recorder: ActivityRecorder?
    private var classifier = ProjectClassifier(projects: [])
    private var suspensions: Set<Suspension> = []
    private var timer: Timer?

    init() {
        let saved = UserDefaults.standard.integer(forKey: "idleMinutes")
        idleMinutes = Self.idleChoices.contains(saved) ? saved : 5

        do {
            let store = try ActivityStore(path: try Self.databaseURL().path)
            self.store = store
            recorder = ActivityRecorder(store: store)
            try loadProjects()
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        observeWorkspace()
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    func report(_ period: Period, containing date: Date) throws -> Report? {
        try store.map { try Report(store: $0, period: period, containing: date) }
    }

    func titles(for app: AppTotal, in interval: DateInterval) throws -> [TitleTotal] {
        try store?.titleTotals(bundleID: app.bundleID, in: interval) ?? []
    }

    func projectTotals(in interval: DateInterval) throws -> [ProjectTotal] {
        classifier.totals(try store?.usages(in: interval) ?? [])
    }

    func saveProjects(_ projects: [Project]) throws {
        try store?.saveProjects(projects)
        try loadProjects()
        revision += 1
    }

    private func loadProjects() throws {
        projects = try store?.projects() ?? []
        classifier = ProjectClassifier(projects: projects)
    }

    func setLaunchesAtLogin(_ enabled: Bool) {
        do {
            try enabled ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
            errorMessage = nil
        } catch {
            errorMessage = "Launch at login: \(error.localizedDescription)"
        }
        launchesAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Tracking

    private func tick() {
        canReadTitles = ActivitySampler.canReadTitles
        let now = Date()
        perform { recorder in
            guard !isPaused, suspensions.isEmpty,
                  let observation = ActivitySampler.observe(idleThreshold: TimeInterval(idleMinutes * 60), now: now)
            else { return }
            try recorder.record(observation, at: now)
        }
    }

    private func interrupt() {
        perform { try $0.interrupt(at: Date()) }
    }

    private func perform(_ work: (ActivityRecorder) throws -> Void) {
        guard let recorder else { return }
        do {
            try work(recorder)
            today = try report(.day, containing: Date())
            revision += 1
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func observeWorkspace() {
        on(NSWorkspace.didActivateApplicationNotification) { $0.tick() }
        suspend(.sleep, from: NSWorkspace.willSleepNotification, until: NSWorkspace.didWakeNotification)
        suspend(.screensOff, from: NSWorkspace.screensDidSleepNotification, until: NSWorkspace.screensDidWakeNotification)
        suspend(
            .otherUser,
            from: NSWorkspace.sessionDidResignActiveNotification,
            until: NSWorkspace.sessionDidBecomeActiveNotification
        )
    }

    private func suspend(_ reason: Suspension, from start: Notification.Name, until end: Notification.Name) {
        on(start) {
            $0.interrupt()
            $0.suspensions.insert(reason)
        }
        on(end) {
            $0.suspensions.remove(reason)
            $0.tick()
        }
    }

    private func on(_ name: Notification.Name, _ action: @escaping @MainActor (Tracker) -> Void) {
        NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { action(self) }
            }
        }
    }

    // MARK: Storage location

    /// Window titles are private, so only this user may read the folder.
    private static func databaseURL() throws -> URL {
        if let path = ProcessInfo.processInfo.environment["WAKTUKU_DB"] {
            return URL(fileURLWithPath: path)
        }
        let folder = URL.applicationSupportDirectory.appending(path: "WaktuKu", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        return folder.appending(path: "waktuku.db")
    }
}
