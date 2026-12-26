import AppKit
import ServiceManagement
import WaktuKuCore

/// Samples activity every few seconds and gives the views their data.
@MainActor
final class Tracker: ObservableObject {
    static let idleChoices = [3, 5, 10, 15]
    /// In minutes. 0 is never.
    static let questionChoices = [0, 15, 30, 60]
    private static let interval: TimeInterval = 5

    @Published private(set) var revision = 0
    @Published private(set) var today: Report?
    @Published private(set) var canReadTitles = ActivitySampler.canReadTitles
    @Published private(set) var errorMessage: String?
    @Published private(set) var projects: [Project] = []
    @Published private(set) var exclusions = Exclusions()
    @Published private(set) var launchesAtLogin = SMAppService.mainApp.status == .enabled

    @Published var isPaused = false {
        didSet {
            away = AwayPeriod()
            isPaused ? interrupt() : tick()
        }
    }

    @Published var idleMinutes: Int {
        didSet { UserDefaults.standard.set(idleMinutes, forKey: "idleMinutes") }
    }

    /// Asks what the user did after they were away for this long.
    @Published var questionMinutes: Int {
        didSet { UserDefaults.standard.set(questionMinutes, forKey: "questionMinutes") }
    }

    private enum Suspension { case sleep, otherUser }

    private var store: ActivityStore?
    private var recorder: ActivityRecorder?
    private var classifier = ProjectClassifier(projects: [])
    private var suspensions: Set<Suspension> = []
    private var screensAreOff = false
    private var timer: Timer?
    private var napPrevention: NSObjectProtocol?

    /// The app the user is in, or was in before leaving.
    private var front: (activity: Activity, pid: pid_t)?
    private let load = ProcessLoad()
    private var busyPeriod = BusyPeriod()
    private var away = AwayPeriod()

    init() {
        let saved = UserDefaults.standard.integer(forKey: "idleMinutes")
        idleMinutes = Self.idleChoices.contains(saved) ? saved : 5
        questionMinutes = UserDefaults.standard.integer(forKey: "questionMinutes")

        do {
            let store = try ActivityStore(path: try Self.databaseURL().path)
            try store.claimForThisMac()
            self.store = store
            recorder = ActivityRecorder(store: store)
            try loadProjects()
            try loadExclusions()
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        observeWorkspace()
        // Without this, macOS may slow the timer down while no window is visible. The Mac can still sleep.
        napPrevention = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Recording activity every few seconds"
        )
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

    func projectTree(in interval: DateInterval) throws -> [ProjectNode] {
        ProjectNode.tree(classifier.totals(try store?.usages(in: interval) ?? []), projects: projects)
    }

    func saveProjects(_ projects: [Project]) throws {
        try store?.saveProjects(projects)
        try loadProjects()
        revision += 1
    }

    func assign(_ assignment: Assignment, to project: Project.ID?) throws {
        try saveProjects(projects.assigning(assignment, to: project))
    }

    /// Ignores blank names.
    func addProject(named name: String, with assignment: Assignment?) throws {
        guard !name.allSatisfy(\.isWhitespace) else { return }
        let project = Project(name: name)
        var projects = projects + [project]
        if let assignment { projects = projects.assigning(assignment, to: project.id) }
        try saveProjects(projects)
    }

    func saveExclusions(_ exclusions: Exclusions) throws {
        try store?.saveExclusions(exclusions)
        try loadExclusions()
        tick()
    }

    func entries(in interval: DateInterval) throws -> [TimeEntry] { try store?.entries(in: interval) ?? [] }

    func saveEntry(_ entry: TimeEntry) throws {
        // Store the latest seconds first, so that they count as recorded.
        interrupt()
        defer { tick() }
        try store?.saveEntry(entry)
    }

    func deleteEntry(_ id: TimeEntry.ID) throws {
        try store?.deleteEntry(id)
        tick()
    }

    /// The longer parts of a day without recorded or added time. Today also counts until now, but the time before the
    /// first and, on other days, after the last activity does not.
    func gaps(on date: Date) throws -> [DateInterval] {
        let day = Period.day.interval(containing: date)
        let isToday = day.contains(Date())
        guard day.start < Date(), let gaps = try store?.gaps(
            in: DateInterval(start: day.start, end: isToday ? Date() : day.end)
        ) else { return [] }
        return gaps.filter { $0.start > day.start && (isToday || $0.end < day.end) && $0.duration >= 600 }.map { gap in
            let end = Self.wholeMinute(gap.end.addingTimeInterval(59))
            return DateInterval(start: Self.wholeMinute(gap.start), end: end > Date() ? Self.wholeMinute(Date()) : end)
        }
    }

    /// The entry window shows no seconds, and hidden ones would make two adjacent entries overlap.
    private static func wholeMinute(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.down) * 60)
    }

    /// A new entry for the last gap of that day, if there is one.
    func newEntry(on date: Date) -> TimeEntry {
        let day = Period.day.interval(containing: date)
        let morning = DateInterval(start: day.start.addingTimeInterval(9 * 3600), duration: 3600)
        let lastHour = DateInterval(start: Self.wholeMinute(Date()).addingTimeInterval(-3600), duration: 3600)
        let interval = (try? gaps(on: date))?.last ?? (day.contains(Date()) ? lastHour : morning)
        return TimeEntry(start: interval.start, end: interval.end)
    }

    private func comeBack(at now: Date) {
        let minimum = TimeInterval(questionMinutes * 60)
        guard let interval = away.comeBack(at: now, minimum: minimum), questionMinutes > 0 else { return }
        let entry = TimeEntry(start: Self.wholeMinute(interval.start), end: Self.wholeMinute(interval.end))
        // After the current observation is stored.
        Task { EntryWindow.show(entry, for: .question, tracker: self) }
    }

    func answerQuestion() { away.answer() }

    func privateTitleCount() throws -> Int { try store?.privateTitles().count ?? 0 }

    func removePrivateTitles() throws {
        try store?.removePrivateTitles()
        revision += 1
    }

    /// Shows what a sync added to the database.
    func reload() {
        do {
            try loadProjects()
            try loadExclusions()
            today = try report(.day, containing: Date())
            revision += 1
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadProjects() throws {
        projects = try store?.projects() ?? []
        classifier = ProjectClassifier(projects: projects)
    }

    private func loadExclusions() throws {
        let saved = try store?.exclusions() ?? Exclusions()
        exclusions = saved
        recorder?.exclusions = saved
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
            guard !isPaused, suspensions.isEmpty, let observation = observe(at: now) else { return }
            try recorder.record(observation, at: now)
        }
    }

    private func observe(at now: Date) -> Observation? {
        guard let presence = ActivitySampler.presence(
            idleThreshold: TimeInterval(idleMinutes * 60), screensAreOff: screensAreOff, now: now
        ) else { return nil }

        if case .present(let activity, let pid) = presence {
            if pid != front?.pid { busyPeriod = BusyPeriod() }
            front = (activity, pid)
        }
        // Also measured while the user is present, to know since when the app has been busy once they leave.
        let busySince = front.flatMap { busyPeriod.update(isBusy: load.isBusy($0.pid), at: now) }

        switch presence {
        case .present(let activity, _):
            comeBack(at: now)
            return .active(activity)
        case .away(let since):
            away.leave(at: since)
            guard let front, let busySince else { return .away(since: since) }
            return .working(front.activity, awaySince: since, busySince: busySince)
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
        on(NSWorkspace.screensDidSleepNotification) {
            $0.screensAreOff = true
            $0.tick()
        }
        on(NSWorkspace.screensDidWakeNotification) {
            $0.screensAreOff = false
            $0.tick()
        }
        suspend(
            .otherUser,
            from: NSWorkspace.sessionDidResignActiveNotification,
            until: NSWorkspace.sessionDidBecomeActiveNotification
        )
    }

    private func suspend(_ reason: Suspension, from start: Notification.Name, until end: Notification.Name) {
        on(start) {
            $0.interrupt()
            if !$0.isPaused { $0.away.leave(at: Date()) }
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
    nonisolated static func databaseURL() throws -> URL {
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
