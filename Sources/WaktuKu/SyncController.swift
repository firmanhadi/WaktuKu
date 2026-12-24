import Foundation
import WaktuKuCore

/// Runs syncs and imports in the background, one at a time, and gives the views their state.
@MainActor
final class SyncController: ObservableObject {
    private static let interval: TimeInterval = 30 * 60
    private static let retryInterval: TimeInterval = 5 * 60

    @Published private(set) var isOn = false
    @Published private(set) var isWorking = false
    @Published private(set) var lastSync: Date?
    @Published private(set) var errorMessage: String?
    /// Set after the repository was checked, while the passphrase is still needed.
    @Published private(set) var remoteState: SyncEngine.RemoteState?
    @Published var repository: String

    @Published private(set) var timingImport = ActivityStore.TimingImportState.none
    @Published private(set) var timingResult: TimingImportResult?
    @Published private(set) var timingError: String?

    private let onChange: () -> Void
    private var timer: Timer?
    private var nextSync = Date()

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        let defaults = UserDefaults.standard
        repository = defaults.string(forKey: "syncRepository") ?? "firmanhadi/WaktuKu-data"
        lastSync = defaults.object(forKey: "lastSync") as? Date
        isOn = (try? SyncEngine.isSetUp(in: folder())) ?? false
        timingImport = (try? ActivityStore(path: Tracker.databaseURL().path).timingImportState()) ?? .none

        // Checking the clock every minute also catches up after sleep.
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncIfDue() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        syncIfDue()
    }

    // MARK: Setup

    func checkRepository() {
        run { try $0.remoteState() } then: { self.remoteState = $0 }
    }

    func setUp(passphrase: String) {
        run {
            try $0.setUp(passphrase: passphrase)
        } then: {
            UserDefaults.standard.set(self.repository, forKey: "syncRepository")
            self.remoteState = nil
            self.isOn = true
            // Setup can combine the projects of both Macs.
            self.onChange()
            self.sync()
        }
    }

    func cancelSetup() {
        remoteState = nil
        errorMessage = nil
    }

    func turnOff() {
        guard !isWorking else { return }
        do {
            try SyncEngine.turnOff(in: folder())
            isOn = false
            lastSync = nil
            errorMessage = nil
            UserDefaults.standard.removeObject(forKey: "lastSync")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Sync

    func sync() {
        guard isOn, !isWorking else { return }
        nextSync = Date().addingTimeInterval(Self.retryInterval)
        run { try $0.sync() } then: { changed in
            let now = Date()
            self.lastSync = now
            self.nextSync = now.addingTimeInterval(Self.interval)
            UserDefaults.standard.set(now, forKey: "lastSync")
            if changed { self.onChange() }
        }
    }

    // MARK: Import

    var canImportTiming: Bool {
        timingImport != .current && FileManager.default.fileExists(atPath: ActivityStore.timingDatabase.path)
    }

    func importTiming() {
        guard !isWorking else { return }
        timingError = nil
        let path: String
        do {
            path = try Tracker.databaseURL().path
        } catch {
            timingError = error.localizedDescription
            return
        }
        runInBackground { try ActivityStore(path: path).importTiming() } then: { result in
            switch result {
            case .success(let imported):
                self.timingResult = imported
                self.timingImport = .current
                self.onChange()
                self.sync()
            case .failure(let error):
                self.timingError = error.localizedDescription
            }
        }
    }

    // MARK: Background work

    private func syncIfDue() {
        if Date() >= nextSync { sync() }
    }

    private func run<T: Sendable>(
        _ work: @escaping @Sendable (SyncEngine) throws -> T, then finish: @escaping @MainActor (T) -> Void
    ) {
        guard !isWorking else { return }
        errorMessage = nil
        let engine: SyncEngine
        do {
            guard let remote = SyncRemote(gitHub: repository) else { throw SyncError.invalidRemote }
            engine = SyncEngine(databasePath: try Tracker.databaseURL().path, folder: try folder(), remote: remote)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        runInBackground { try work(engine) } then: { result in
            switch result {
            case .success(let value): finish(value)
            case .failure(let error): self.errorMessage = error.localizedDescription
            }
        }
    }

    private func runInBackground<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T, then finish: @escaping @MainActor (Result<T, Error>) -> Void
    ) {
        isWorking = true
        Task {
            let result = await Task.detached(priority: .utility) { Result { try work() } }.value
            isWorking = false
            finish(result)
        }
    }

    private func folder() throws -> URL {
        try Tracker.databaseURL().deletingLastPathComponent()
    }
}
