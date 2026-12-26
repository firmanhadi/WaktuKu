import Foundation
import SQLite3
import Testing
@testable import WaktuKuCore

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let all = DateInterval(start: start.addingTimeInterval(-864_000), duration: 1_728_000)
private let passphrase = "correct horse battery"

/// A bare git repository in a temporary folder stands in for GitHub.
private final class Cloud {
    let folder: URL
    var remote: SyncRemote { SyncRemote(path: folder.appending(path: "remote.git").path) }

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try git("init", "-q", "--bare", "-b", "main", remote.url)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    @discardableResult
    func git(_ arguments: String...) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return String(decoding: output, as: UTF8.self)
    }

    func commitCount() throws -> Int {
        try git("-C", remote.url, "rev-list", "--count", "main").split(separator: "\n").first.flatMap { Int($0) } ?? 0
    }
}

private struct Mac {
    let folder: URL
    let database: String
    let engine: SyncEngine

    init(_ name: String, _ cloud: Cloud) throws {
        folder = cloud.folder.appending(path: name)
        database = folder.appending(path: "waktuku.db").path
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        engine = SyncEngine(databasePath: database, folder: folder, remote: cloud.remote, machineID: name)
    }

    func store() throws -> ActivityStore { try ActivityStore(path: database) }

    func record(_ app: String, title: String = "Title", at offset: TimeInterval, seconds: TimeInterval) throws {
        let recorder = ActivityRecorder(store: try store(), maxGap: 100_000)
        let activity = Activity(bundleID: app, appName: app, title: title)
        try recorder.record(.active(activity), at: start.addingTimeInterval(offset))
        try recorder.record(.active(activity), at: start.addingTimeInterval(offset + seconds))
    }

    func totals() throws -> [String: TimeInterval] {
        Dictionary(uniqueKeysWithValues: try store().appTotals(in: all).map { ($0.bundleID, $0.seconds) })
    }
}

@Test func newMacRestoresEverything() throws {
    let cloud = try Cloud()
    let old = try Mac("old", cloud)
    let projects = [Project(name: "Teaching", keywords: ["kuliah"], apps: ["editor"])]
    try old.record("editor", title: "Secret title", at: 0, seconds: 60)
    try old.record("browser", at: 200_000, seconds: 30)
    try old.store().saveProjects(projects)
    #expect(try old.engine.remoteState() == .empty)
    try old.engine.setUp(passphrase: passphrase)
    #expect(try old.engine.sync() == false)

    let new = try Mac("new", cloud)
    #expect(try new.engine.remoteState() == .existing)
    try new.engine.setUp(passphrase: passphrase)
    #expect(try new.engine.sync())
    #expect(try new.totals() == ["editor": 60, "browser": 30])
    #expect(try new.store().usages(in: all) == old.store().usages(in: all))
    #expect(try new.store().projects() == projects)
}

@Test func repositoryRevealsNoContent() throws {
    let cloud = try Cloud()
    let mac = try Mac("mac", cloud)
    try mac.record("editor", title: "Secret title", at: 0, seconds: 60)
    try mac.store().saveProjects([Project(name: "Secret project")])
    try mac.engine.setUp(passphrase: passphrase)
    _ = try mac.engine.sync()

    let copy = mac.folder.appending(path: "github-sync/devices")
    let files = FileManager.default.enumerator(at: copy, includingPropertiesForKeys: [.isRegularFileKey])!
        .compactMap { $0 as? URL }.filter { !$0.hasDirectoryPath }
    #expect(files.count == 2)
    for file in files {
        let data = try Data(contentsOf: file)
        #expect(data.range(of: Data("Secret".utf8)) == nil)
        #expect(data.range(of: Data("editor".utf8)) == nil)
        #expect((try? (data as NSData).decompressed(using: .zlib)) == nil)
    }
}

@Test func wrongPassphraseIsRefused() throws {
    let cloud = try Cloud()
    try Mac("old", cloud).engine.setUp(passphrase: passphrase)
    let new = try Mac("new", cloud)
    #expect(throws: SyncError.wrongPassphrase) { try new.engine.setUp(passphrase: "something else") }
    #expect(!SyncEngine.isSetUp(in: new.folder))
    #expect(throws: SyncError.notSetUp) { try new.engine.sync() }
}

@Test func twoMacsShareTimeWithoutCountingTwice() throws {
    let cloud = try Cloud()
    let (one, two) = (try Mac("one", cloud), try Mac("two", cloud))
    for mac in [one, two] { try mac.engine.setUp(passphrase: passphrase) }
    try one.record("editor", at: 0, seconds: 60)
    try two.record("editor", at: 100, seconds: 5)
    for mac in [one, two, one] { _ = try mac.engine.sync() }
    #expect(try one.totals() == ["editor": 65])
    #expect(try two.totals() == ["editor": 65])

    // The same day grows, and idle time on one Mac leaves the other's time alone.
    try one.record("browser", at: 300, seconds: 10)
    try two.store().discardActive(from: start, to: start.addingTimeInterval(1000))
    for mac in [one, two, one, two] { _ = try mac.engine.sync() }
    #expect(try one.totals() == ["editor": 60, "browser": 10])
    #expect(try two.totals() == ["editor": 60, "browser": 10])

    let commits = try cloud.commitCount()
    for mac in [one, two] { #expect(try mac.engine.sync() == false) }
    #expect(try cloud.commitCount() == commits)
}

@Test func simultaneousPushesBothArrive() async throws {
    let cloud = try Cloud()
    let macs = try ["one", "two"].map { try Mac($0, cloud) }
    for (index, mac) in macs.enumerated() {
        try mac.engine.setUp(passphrase: passphrase)
        try mac.record("app\(index)", at: 0, seconds: 10)
    }
    try await withThrowingTaskGroup(of: Void.self) { group in
        for mac in macs { group.addTask { _ = try mac.engine.sync() } }
        try await group.waitForAll()
    }
    for mac in macs {
        _ = try mac.engine.sync()
        #expect(try mac.totals() == ["app0": 10, "app1": 10])
    }
}

@Test func joiningKeepsProjectsOfBothMacsThenNewestWins() throws {
    let cloud = try Cloud()
    let (one, two) = (try Mac("one", cloud), try Mac("two", cloud))
    let (teaching, admin) = (Project(name: "Teaching"), Project(name: "Admin"))
    try one.store().saveProjects([teaching], at: start)
    try two.store().saveProjects([admin], at: start.addingTimeInterval(50))
    for (mac, offset) in [(one, 100.0), (two, 150)] {
        try mac.engine.setUp(passphrase: passphrase, now: start.addingTimeInterval(offset))
        _ = try mac.engine.sync()
    }
    #expect(try one.engine.sync())
    #expect(try one.store().projects() == [teaching, admin])

    try one.store().saveProjects([admin], at: start.addingTimeInterval(200))
    for mac in [one, two] { _ = try mac.engine.sync() }
    #expect(try two.store().projects() == [admin])
}

@Test func copiedDatabaseIsNotCountedTwice() throws {
    let cloud = try Cloud()
    let old = try Mac("old", cloud)
    try old.record("editor", at: 0, seconds: 60)
    try old.engine.setUp(passphrase: passphrase)
    _ = try old.engine.sync()

    let new = try Mac("new", cloud)
    for file in try FileManager.default.contentsOfDirectory(atPath: old.folder.path) where file != "github-sync" {
        try FileManager.default.copyItem(at: old.folder.appending(path: file), to: new.folder.appending(path: file))
    }
    // What the app does at launch.
    _ = try new.store().deviceID(machineID: "new")
    try new.record("editor", at: 500, seconds: 7)
    for mac in [new, old, new] { _ = try mac.engine.sync() }
    #expect(try old.totals() == ["editor": 67])
    #expect(try new.totals() == ["editor": 67])
}

@Test func otherRepositoriesAreRefused() throws {
    let cloud = try Cloud()
    let work = cloud.folder.appending(path: "work").path
    try cloud.git("clone", "-q", cloud.remote.url, work)
    try Data("code".utf8).write(to: URL(fileURLWithPath: work + "/main.swift"))
    try cloud.git("-C", work, "add", "-A")
    try cloud.git("-C", work, "-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "Code")
    try cloud.git("-C", work, "push", "-q", "origin", "HEAD:main")
    let mac = try Mac("mac", cloud)
    #expect(throws: SyncError.notAnEmptyRepository) { try mac.engine.setUp(passphrase: passphrase) }
}

@Test func gitHubNames() {
    #expect(SyncRemote(gitHub: " firmanhadi/WaktuKu-data ")?.url == "https://github.com/firmanhadi/WaktuKu-data.git")
    for text in ["", "name", "a/b/c", "a b/c", "$(x)/y", "https://example.com/a", "-a/b"] {
        #expect(SyncRemote(gitHub: text) == nil)
    }
}

@Test func dayNamesRoundTrip() {
    let day = SyncDay(containing: start)
    #expect(day.name == "2027-01-15")
    #expect(SyncDay(name: day.name) == day)
    #expect(SyncDay(name: "projects") == nil)
}

private func makeTimingDatabase(in folder: URL, entries: String? = nil) throws -> URL {
    let file = folder.appending(path: "Timing 50%.db")
    var db: OpaquePointer?
    #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    // The columns that matter, as in Timing 2026.8.1.
    #expect(sqlite3_exec(db, """
        CREATE TABLE Application (id INTEGER PRIMARY KEY, bundleIdentifier TEXT, executable TEXT, title TEXT);
        CREATE TABLE Title (id INTEGER PRIMARY KEY, stringValue TEXT NOT NULL);
        CREATE TABLE AppActivity (id INTEGER PRIMARY KEY, startDate REAL, endDate REAL, applicationID INTEGER,
            titleID INTEGER, isDeleted BOOLEAN NOT NULL DEFAULT 0, projectID INTEGER, localDeviceID INTEGER DEFAULT 1);
        CREATE TABLE TaskActivity (id INTEGER PRIMARY KEY, startDate REAL, endDate REAL, projectID INTEGER,
            title TEXT, notes TEXT, isDeleted BOOLEAN NOT NULL DEFAULT 0, isRunning BOOLEAN);
        CREATE TABLE Device (localID INTEGER PRIMARY KEY, displayName TEXT);
        INSERT INTO Device VALUES (1, 'Laptop'), (2, 'iPhone');
        CREATE TABLE Project (id INTEGER PRIMARY KEY, title TEXT, parentID INTEGER, listPosition INTEGER,
            isSample BOOLEAN, isArchived BOOLEAN, productivityScore REAL);
        INSERT INTO Project VALUES (10, 'My Life', NULL, 0, 1, 0, 0), (11, 'Teaching', 10, 2, 0, 0, 1),
            (12, 'Web', 10, 1, 1, 0, NULL), (13, 'Social', 12, 0, 1, 0, -1), (14, 'Unused sample', 10, 3, 1, 0, 0),
            (15, 'Bank', NULL, 1, 0, 0, 0.5);
        INSERT INTO Application VALUES (1, 'qgis', NULL, 'QGIS'), (2, NULL, '/bin/tool', NULL),
            (3, 'com.apple.loginwindow', NULL, 'loginwindow'), (4, 'zen', NULL, 'Zen');
        INSERT INTO Title VALUES (1, 'praktikum 3');
        INSERT INTO AppActivity (id, startDate, endDate, applicationID, titleID, isDeleted, projectID) VALUES
            (1, 1799900000, 1799900060, 1, 1, 0, 11),
            (2, 1799900060, 1799900070, 2, NULL, 0, NULL),
            (3, 1799900070, 1799900080, 1, 1, 1, 11),
            (4, 1799900080, 1799900090, 3, NULL, 0, NULL),
            (5, 1799910000, 1799910400, 4, NULL, 0, 12),
            (6, 1799910400, 1799910800, 4, NULL, 0, 13),
            (7, 1799999990, 1800000020, 1, NULL, 0, NULL),
            (3533134061784078848, 1800000020, 1800000030, 1, NULL, 0, NULL);
        UPDATE AppActivity SET localDeviceID = 2 WHERE id = 6;
        """, nil, nil, nil) == SQLITE_OK)
    if let entries {
        let sql = "INSERT INTO TaskActivity (startDate, endDate, projectID, title, notes, isDeleted, isRunning) VALUES "
        #expect(sqlite3_exec(db, sql + entries, nil, nil, nil) == SQLITE_OK)
    }
    return file
}

@Test func timingImportStopsWhereRecordingBeganAndCanBeRepeated() throws {
    let cloud = try Cloud()
    let mac = try Mac("mac", cloud)
    let timing = try makeTimingDatabase(in: cloud.folder)
    let before = try Data(contentsOf: timing)
    try mac.record("editor", at: 0, seconds: 5)

    #expect(try mac.store().timingImportState() == .none)
    for _ in 1...2 {
        let result = try mac.store().importTiming(from: timing, machineID: "mac", batchSize: 2)
        #expect(result.activities == 5)
        #expect(result.seconds == 880)
        #expect(result.interval == DateInterval(start: start.addingTimeInterval(-100_000), end: start))
        #expect(try mac.totals() == ["editor": 5, "zen": 800, "qgis": 70, "/bin/tool": 10])
    }
    #expect(try mac.store().timingImportState() == .current)
    for version in ["1", "2"] {
        try mac.store().set(version, for: .timingImported)
        #expect(try mac.store().timingImportState() == .outdated)
    }
    #expect(try mac.store().titleTotals(bundleID: "qgis", in: all).first == TitleTotal(title: "praktikum 3", seconds: 60))
    #expect(try Data(contentsOf: timing) == before)
}

@Test func timingProjectsAndTheirTimeAreImported() throws {
    let cloud = try Cloud()
    let (one, two) = (try Mac("one", cloud), try Mac("two", cloud))
    let timing = try makeTimingDatabase(in: cloud.folder)
    // Same name, so this project takes Timing's time.
    let teaching = Project(name: "teaching", apps: ["mail"])
    try one.store().saveProjects([teaching])
    #expect(try one.store().importTiming(from: timing, machineID: "one").newProjects == 4)
    #expect(try one.store().importTiming(from: timing, machineID: "one").newProjects == 0)

    let projects = try one.store().projects()
    #expect(projects.map(\.name) == ["My Life", "teaching", "Web", "Social", "Bank"])
    #expect(projects.map(\.productivity) == [0, 1, 0, -1, 0.5])
    #expect(projects.map { projects.path(to: $0.id).count } == [1, 2, 2, 3, 1])
    #expect(projects[1].id == teaching.id)
    // Half in Web and half in its sub-project Social.
    #expect(projects.map(\.apps) == [[], ["mail"], ["zen"], [], []])

    try one.record("zen", at: 0, seconds: 7)
    try one.store().setDeviceName("Studio", for: "")
    for mac in [one, two] {
        try mac.engine.setUp(passphrase: passphrase)
        _ = try mac.engine.sync()
        #expect(try mac.store().projects() == one.store().projects())
        #expect(try Stats(store: mac.store(), interval: all).deviceNames == ["iPhone", "Laptop", "Studio"])
        #expect(try Stats(store: mac.store(), interval: all, filter: StatsFilter(devices: ["iPhone"])).total == 400)
        #expect(try Stats(store: mac.store(), interval: all, filter: StatsFilter(devices: ["Studio"])).total == 7)
        let totals = ProjectClassifier(projects: try mac.store().projects()).totals(try mac.store().usages(in: all))
        // Past time keeps its project; new time follows the app.
        #expect(totals.map { $0.project?.name } == ["Web", "Social", "teaching", nil])
        #expect(totals.map(\.seconds) == [407, 400, 60, 50])
    }
}

@Test func manualEntriesMoveRecordedTimeAndFillGaps() throws {
    let cloud = try Cloud()
    let (one, two) = (try Mac("one", cloud), try Mac("two", cloud))
    let timing = try makeTimingDatabase(in: cloud.folder, entries: """
        (1799900030, 1799900065, 12, 'Rapat', NULL, 0, 0),
        (1799900200, 1799900300, NULL, 'Seminar', 'Room 2', 0, 0),
        (1799900250, 1799900320, 14, 'Call', NULL, 0, 0),
        (1799900400, 1799900500, 12, 'Deleted', NULL, 1, 0),
        (1799900400, 1799900500, 12, 'Running', NULL, 0, 1),
        (1799910100, 1799910200, NULL, 'No project', NULL, 0, 0),
        (1800000005, 1800009999, 12, 'After WaktuKu began', NULL, 0, 0)
        """)
    try one.record("editor", at: 0, seconds: 5)
    for _ in 1...2 {
        #expect(try one.store().importTiming(from: timing, machineID: "one", batchSize: 2).manualEntries == 4)
        // Only the gaps add time: 880 seconds were recorded.
        #expect(try one.totals() == ["editor": 5, "zen": 800, "qgis": 70, "/bin/tool": 10, "manual-entry": 120])
    }

    for mac in [one, two] {
        try mac.engine.setUp(passphrase: passphrase)
        _ = try mac.engine.sync()
        let names = Dictionary(uniqueKeysWithValues: try mac.store().projects().map { ($0.id, $0.name) })
        let found = try mac.store().usages(in: all).map { usage in
            let project = usage.importedProject.flatMap { names[$0] } ?? "-"
            return "\(usage.bundleID), \(usage.name ?? "-"), \(project), \(Int(usage.seconds))"
        }
        #expect(Set(found) == [
            "editor, Title, -, 5",
            "qgis, praktikum 3, Teaching, 30", "qgis, Rapat: praktikum 3, Web, 30", "qgis, -, -, 10",
            "/bin/tool, Rapat, Web, 5", "/bin/tool, -, -, 5",
            "zen, -, Web, 300", "zen, No project, Web, 100", "zen, -, Social, 400",
            "manual-entry, Seminar – Room 2, -, 100", "manual-entry, Call, Unused sample, 20",
        ])
        let search = try Stats(store: mac.store(), interval: all, filter: StatsFilter(search: "rapat"))
        #expect(search.total == 35)
    }
}

@Test func timingImportReachesOtherMacsOnce() throws {
    let cloud = try Cloud()
    let (one, two) = (try Mac("one", cloud), try Mac("two", cloud))
    let timing = try makeTimingDatabase(in: cloud.folder)
    try one.engine.setUp(passphrase: passphrase)
    try one.record("editor", at: 0, seconds: 5)
    // Days before the last sync must still be sent.
    _ = try one.engine.sync(now: start.addingTimeInterval(1000))
    _ = try one.store().importTiming(from: timing, machineID: "one")
    #expect(try one.engine.sync() == false)

    try two.engine.setUp(passphrase: passphrase)
    _ = try two.engine.sync()
    #expect(try two.totals() == ["editor": 5, "zen": 800, "qgis": 70, "/bin/tool": 10])
    #expect(throws: TimingImportError.importedOnAnotherMac) {
        try two.store().importTiming(from: timing, machineID: "two")
    }
    _ = try one.engine.sync()
    #expect(try one.totals() == ["editor": 5, "zen": 800, "qgis": 70, "/bin/tool": 10])
}

/// The same sample is in windows/test_recorder.py, which wrote it.
@Test func readsFilesFromTheWindowsRecorder() throws {
    let sample = """
        AtkNQxwX8rVERFwi9nEvw3TemgtTD7FE5yYLnxQ19WjCLOl8clusPjmpO1eJZxbFH134WX80RgwLT2xj2OlwXgtKlF2HpBDvJeH9\
        DvIqwFWZAxFUJMah7U4xqJ1DocjLcnUgJEcg/kzJA/v1
        """
    let key = try SyncKey(passphrase: "kopi susu é", salt: Data("0123456789abcdef".utf8), iterations: 1000)
    let json = try key.open(try #require(Data(base64Encoded: sample)), path: "devices/PC/2027-01-15") as NSData
    let segments = try JSONDecoder().decode([SyncSegment].self, from: json.decompressed(using: .zlib) as Data)
    #expect(segments == [SyncSegment(
        start: 1_800_000_000.25, end: 1_800_000_060.5, bundleID: "chrome.exe", appName: "Google Chrome",
        title: "Ujian — é", kind: 0
    )])
}

@Test func missingTimingDatabaseIsAnError() throws {
    let store = try ActivityStore(path: ":memory:")
    #expect(throws: StoreError.self) {
        try store.importTiming(from: URL(fileURLWithPath: "/nonexistent/SQLite.db"), machineID: "mac")
    }
    #expect(try store.timingImportState() == .none)
}

@Test func longSegmentsAreSplit() throws {
    let store = try ActivityStore(path: ":memory:")
    let recorder = ActivityRecorder(store: store, maxGap: 3600)
    let job = Activity(bundleID: "job", appName: "Job")
    for hour in 0...60 {
        let now = start.addingTimeInterval(Double(hour) * 3600)
        try recorder.record(.working(job, awaySince: start, busySince: start), at: now)
    }
    let last = DateInterval(start: start.addingTimeInterval(59 * 3600), duration: 3600)
    #expect(try store.totalSeconds(in: last).machine == 3600)
    #expect(try store.totalSeconds(in: DateInterval(start: start, duration: 60 * 3600)).machine == 60 * 3600)
}

@Test func exclusionsReachOtherMacs() throws {
    let cloud = try Cloud()
    let (one, two) = (try Mac("one", cloud), try Mac("two", cloud))
    try one.store().saveExclusions(Exclusions(apps: ["bank"]), at: start)
    try two.store().saveExclusions(Exclusions(keywords: ["klinik"]), at: start.addingTimeInterval(1))
    // Joining keeps what either Mac left out. Later, the newest list wins, so that something can be removed again.
    try one.engine.setUp(passphrase: passphrase, now: start.addingTimeInterval(2))
    _ = try one.engine.sync()
    try two.engine.setUp(passphrase: passphrase, now: start.addingTimeInterval(3))
    for mac in [two, one] { _ = try mac.engine.sync() }
    for mac in [one, two] {
        #expect(try mac.store().exclusions() == Exclusions(apps: ["bank"], keywords: ["klinik"]))
    }
    try one.store().saveExclusions(Exclusions(keywords: ["klinik"]), at: start.addingTimeInterval(4))
    for mac in [one, two] { _ = try mac.engine.sync() }
    #expect(try two.store().exclusions() == Exclusions(keywords: ["klinik"]))
}

@Test func removedPrivateTitlesAreReplacedOnOtherMacs() throws {
    let cloud = try Cloud()
    let (one, two) = (try Mac("one", cloud), try Mac("two", cloud))
    let store = try one.store()
    _ = try store.insert(
        Activity(bundleID: "brave", appName: "Brave", title: "Secret - Brave (Private)"), .active,
        from: start.addingTimeInterval(-500_000), to: start.addingTimeInterval(-499_990)
    )
    for mac in [one, two] { try mac.engine.setUp(passphrase: passphrase) }
    for mac in [one, two] { _ = try mac.engine.sync() }
    #expect(try two.store().privateTitles().count == 1)

    try store.removePrivateTitles()
    for mac in [one, two] { _ = try mac.engine.sync() }
    #expect(try two.store().privateTitles().isEmpty)
    #expect(try two.totals() == ["brave": 10])
}

@Test func addedTimeIsSharedBetweenMacs() throws {
    let cloud = try Cloud()
    let (one, two) = (try Mac("one", cloud), try Mac("two", cloud))
    func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
    try one.record("editor", at: 0, seconds: 60)
    try two.record("browser", at: 100, seconds: 50)
    for mac in [one, two] { try mac.engine.setUp(passphrase: passphrase) }
    // Both Macs add time before they know about each other.
    let lecture = TimeEntry(start: at(50), end: at(200), name: "Lecture")
    try one.store().saveEntry(lecture, now: at(1000))
    try two.store().saveEntry(TimeEntry(start: at(300), end: at(400), name: "Meeting"), now: at(1001))
    #expect(try one.totals() == ["editor": 60, "manual-entry": 140])
    for mac in [one, two, one] { _ = try mac.engine.sync() }
    for mac in [one, two] {
        // The time on the other Mac fills a part of the lecture.
        #expect(try mac.totals() == ["editor": 60, "browser": 50, "manual-entry": 190])
        #expect(try mac.store().entries(in: all).map(\.name) == ["Lecture", "Meeting"])
    }
    let commits = try cloud.commitCount()
    for mac in [one, two] { #expect(try mac.engine.sync() == false) }
    #expect(try cloud.commitCount() == commits)

    // More time from the other Mac takes the place of added time.
    try two.record("browser", at: 160, seconds: 20)
    // Deleting reaches the other Mac, which does not bring the entry back.
    try two.store().deleteEntry(try two.store().entries(in: all)[1].id, now: at(1002))
    for mac in [two, one, two] { _ = try mac.engine.sync() }
    for mac in [one, two] { #expect(try mac.totals() == ["editor": 60, "browser": 70, "manual-entry": 70]) }

    var renamed = lecture
    renamed.name = "Guest lecture"
    try two.store().saveEntry(renamed, now: at(1003))
    for mac in [two, one] { _ = try mac.engine.sync() }
    #expect(try one.store().entries(in: all).map(\.name) == ["Guest lecture"])
}

@Test func addedTimeSurvivesATimingImport() throws {
    let cloud = try Cloud()
    let mac = try Mac("mac", cloud)
    let timing = try makeTimingDatabase(in: cloud.folder)
    let store = try mac.store()
    try store.saveEntry(
        TimeEntry(start: start.addingTimeInterval(-89_800), end: start.addingTimeInterval(-89_000), name: "Field work"),
        now: start
    )
    #expect(try mac.totals() == ["manual-entry": 800])
    for _ in 1...2 {
        _ = try mac.store().importTiming(from: timing, machineID: "mac")
        // 600 of the 800 seconds of Zen are inside the entry.
        #expect(try mac.totals()["manual-entry"] == 200)
        #expect(try mac.totals()["zen"] == 800)
    }
}
