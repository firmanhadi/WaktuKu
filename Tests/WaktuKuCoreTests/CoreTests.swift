import Foundation
import SQLite3
import Testing
@testable import WaktuKuCore

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private let editor = Activity(bundleID: "test.editor", appName: "Editor", title: "a.txt")
private let browser = Activity(bundleID: "test.browser", appName: "Browser", title: "News")

private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
private let everything = DateInterval(start: at(-100_000), end: at(100_000))

private func makeRecorder() throws -> (ActivityStore, ActivityRecorder) {
    let store = try ActivityStore(path: ":memory:")
    return (store, ActivityRecorder(store: store, maxGap: 20))
}

private func seconds(_ store: ActivityStore) throws -> [String: TimeInterval] {
    Dictionary(uniqueKeysWithValues: try store.appTotals(in: everything).map { ($0.bundleID, $0.seconds) })
}

@Test func switchingAppsSplitsTimeBetweenThem() throws {
    let (store, recorder) = try makeRecorder()
    try recorder.record(.active(editor), at: at(0))
    try recorder.record(.active(editor), at: at(10))
    try recorder.record(.active(browser), at: at(15))
    try recorder.record(.active(browser), at: at(20))
    #expect(try seconds(store) == ["test.editor": 15, "test.browser": 5])
}

@Test func titlesAreCountedSeparately() throws {
    let (store, recorder) = try makeRecorder()
    var second = editor
    second.title = "Robert'); DROP TABLE segment;-- é"
    try recorder.record(.active(editor), at: at(0))
    try recorder.record(.active(second), at: at(10))
    try recorder.record(.active(second), at: at(15))
    let titles = try store.titleTotals(bundleID: "test.editor", in: everything)
    #expect(titles == [TitleTotal(title: "a.txt", seconds: 10), TitleTotal(title: second.title, seconds: 5)])
}

@Test func longGapIsNotCounted() throws {
    let (store, recorder) = try makeRecorder()
    try recorder.record(.active(editor), at: at(0))
    try recorder.record(.active(editor), at: at(10))
    try recorder.record(.active(editor), at: at(5000))
    try recorder.record(.active(editor), at: at(5005))
    #expect(try seconds(store) == ["test.editor": 15])
}

@Test func idleTimeIsTakenBackAcrossSegments() throws {
    let (store, recorder) = try makeRecorder()
    for second in stride(from: 0.0, through: 100, by: 10) {
        try recorder.record(.active(editor), at: at(second))
    }
    // The last input was at 60, but the window changed by itself at 110.
    try recorder.record(.active(browser), at: at(110))
    try recorder.record(.active(browser), at: at(120))
    try recorder.record(.away(since: at(60)), at: at(130))
    #expect(try seconds(store) == ["test.editor": 60])

    try recorder.record(.active(editor), at: at(140))
    try recorder.record(.active(editor), at: at(150))
    #expect(try seconds(store) == ["test.editor": 70])
}

@Test func machineTimeIsSeparateAndStartsWhenBothAwayAndBusy() throws {
    let (store, recorder) = try makeRecorder()
    for second in stride(from: 0.0, through: 100, by: 10) {
        try recorder.record(.active(editor), at: at(second))
    }
    // Last input at 40, busy since 60, noticed at 110.
    try recorder.record(.working(editor, awaySince: at(40), busySince: at(60)), at: at(110))
    try recorder.record(.working(editor, awaySince: at(40), busySince: at(60)), at: at(120))
    // The job ends, then another starts.
    try recorder.record(.away(since: at(40)), at: at(130))
    try recorder.record(.working(editor, awaySince: at(40), busySince: at(140)), at: at(140))
    try recorder.record(.working(editor, awaySince: at(40), busySince: at(140)), at: at(145))
    // The user comes back, then leaves without a job running.
    try recorder.record(.active(browser), at: at(150))
    try recorder.record(.active(browser), at: at(160))
    try recorder.record(.away(since: at(155)), at: at(165))

    let totals = try store.appTotals(in: everything)
    #expect(totals == [
        AppTotal(bundleID: "test.editor", appName: "Editor", seconds: 40, machineSeconds: 70),
        AppTotal(bundleID: "test.browser", appName: "Browser", seconds: 5),
    ])
    let report = try Report(store: store, period: .week, containing: t0)
    #expect(report.total == 45)
    #expect(report.machineTotal == 70)
    #expect(report.buckets.reduce(0) { $0 + $1.machineSeconds } == 70)
}

@Test func sleepStopsMachineTime() throws {
    let (store, recorder) = try makeRecorder()
    try recorder.record(.working(editor, awaySince: at(0), busySince: at(0)), at: at(0))
    try recorder.record(.working(editor, awaySince: at(0), busySince: at(0)), at: at(10))
    try recorder.interrupt(at: at(12))
    try recorder.record(.working(editor, awaySince: at(0), busySince: at(9000)), at: at(9000))
    try recorder.record(.working(editor, awaySince: at(0), busySince: at(9000)), at: at(9005))
    #expect(try store.appTotals(in: everything).map(\.machineSeconds) == [17])
}

@Test func busyPeriodIgnoresShortPauses() {
    var busy = BusyPeriod()
    #expect(busy.update(isBusy: false, at: at(0)) == nil)
    #expect(busy.update(isBusy: true, at: at(5)) == at(5))
    #expect(busy.update(isBusy: false, at: at(15)) == at(5))
    #expect(busy.update(isBusy: true, at: at(20)) == at(5))
    #expect(busy.update(isBusy: false, at: at(40)) == nil)
    #expect(busy.update(isBusy: true, at: at(45)) == at(45))
    #expect(busy.update(isBusy: true, at: at(5000)) == at(5000))
}

@Test(arguments: [
    // The shell only waits; its child does the work.
    ("/usr/bin/yes > /dev/null & wait", true),
    ("/usr/bin/caffeinate -i /bin/sleep 20 & wait", true),
    ("/usr/bin/caffeinate -d /bin/sleep 20 & wait", false),
    ("/bin/sleep 20 & wait", false),
])
func detectsRealWork(command: String, expected: Bool) async throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "trap 'kill $!' TERM; " + command]
    try process.run()
    defer { process.terminate() }

    let load = ProcessLoad()
    _ = load.isBusy(process.processIdentifier)
    try await Task.sleep(for: .seconds(2))
    #expect(load.isBusy(process.processIdentifier) == expected)
}

@Test func oldDatabaseKeepsItsTimeAsActive() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db").path
    defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
    var db: OpaquePointer?
    #expect(sqlite3_open(path, &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, """
        CREATE TABLE segment (id INTEGER PRIMARY KEY, started_at REAL NOT NULL, ended_at REAL NOT NULL,
            bundle_id TEXT NOT NULL, app_name TEXT NOT NULL, title TEXT NOT NULL DEFAULT '');
        INSERT INTO segment VALUES (1, 1800000000, 1800000010, 'test.editor', 'Editor', 'a.txt');
        CREATE TABLE project (id TEXT PRIMARY KEY, position INTEGER NOT NULL, name TEXT NOT NULL, keywords TEXT NOT NULL);
        INSERT INTO project VALUES ('6F9619FF-8B86-D011-B42D-00C04FC964FF', 0, 'Teaching', 'kuliah');
        PRAGMA user_version = 2;
        """, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)

    for _ in 1...2 {
        let store = try ActivityStore(path: path)
        #expect(try store.appTotals(in: everything)
            == [AppTotal(bundleID: "test.editor", appName: "Editor", seconds: 10)])
        #expect(try store.projects().map(\.name) == ["Teaching"])
        #expect(try store.projects().map(\.keywords) == [["kuliah"]])
    }
}

@Test func interruptEndsTheSegment() throws {
    let (store, recorder) = try makeRecorder()
    try recorder.record(.active(editor), at: at(0))
    try recorder.interrupt(at: at(5))
    try recorder.record(.active(editor), at: at(10))
    try recorder.record(.active(editor), at: at(12))
    #expect(try seconds(store) == ["test.editor": 7])
}

@Test func clockMovingBackwardsNeverGivesNegativeTime() throws {
    let (store, recorder) = try makeRecorder()
    try recorder.record(.active(editor), at: at(0))
    try recorder.record(.active(editor), at: at(10))
    try recorder.record(.active(editor), at: at(-3600))
    try recorder.record(.active(editor), at: at(-3595))
    #expect(try seconds(store) == ["test.editor": 15])
}

@Test func reportSplitsTimeAtMidnight() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Jakarta")!
    let midnight = calendar.startOfDay(for: t0)
    let (store, recorder) = try makeRecorder()
    try recorder.record(.active(editor), at: midnight.addingTimeInterval(-10))
    try recorder.record(.active(editor), at: midnight.addingTimeInterval(5))

    let today = try Report(store: store, period: .day, containing: midnight, calendar: calendar)
    let yesterday = try Report(store: store, period: .day, containing: midnight.addingTimeInterval(-1), calendar: calendar)
    #expect(today.total == 5)
    #expect(yesterday.total == 10)
    #expect(today.buckets.count == 24)
    #expect(today.buckets.first?.seconds == 5)
    #expect(yesterday.buckets.last?.seconds == 10)
}

@Test func weekHasSevenDaysAcrossDaylightSaving() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
    let changeDay = calendar.date(from: DateComponents(year: 2026, month: 3, day: 29, hour: 12))!
    let store = try ActivityStore(path: ":memory:")
    #expect(try Report(store: store, period: .week, containing: changeDay, calendar: calendar).buckets.count == 7)
    #expect(try Report(store: store, period: .day, containing: changeDay, calendar: calendar).buckets.count == 23)
}

@Test func dataSurvivesReopening() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appendingPathComponent("test.db").path
    do {
        let recorder = ActivityRecorder(store: try ActivityStore(path: path))
        try recorder.record(.active(editor), at: at(0))
        try recorder.record(.active(editor), at: at(10))
    }
    #expect(try seconds(try ActivityStore(path: path)) == ["test.editor": 10])
}

private func project(for title: String, app: String = "Safari", _ projects: [Project]) -> String? {
    ProjectClassifier(projects: projects).project(bundleID: "test.\(app)", appName: app, title: title)?.name
}

@Test(arguments: [
    ("paper", "Papers - Library", true),
    ("paper", "draft_paper2.docx", true),
    ("paper", "newspaper", false),
    ("TA", "Bimbingan TA - Budi", true),
    ("TA", "table of data", false),
    ("skripsi", "SKRIPSI bab 1", true),
    ("resume", "Résumé.pdf", true),
    ("undip.ac.id", "https://sso.undip.ac.id/login", true),
    (".ipynb", "analysis.ipynb", true),
    ("remote sensing", "Intro to Remote Sensing", true),
    ("  padded  ", "a padded title", true),
    ("", "anything", false),
    ("   ", "anything", false),
])
func keywordMatching(keyword: String, title: String, expected: Bool) {
    #expect((project(for: title, [Project(name: "P", keywords: [keyword])]) != nil) == expected)
}

@Test func firstMatchingProjectWins() {
    let teaching = Project(name: "Teaching", keywords: ["kuliah"])
    let research = Project(name: "Research", keywords: ["GIS", "QGIS"])
    #expect(project(for: "Kuliah GIS", [teaching, research]) == "Teaching")
    #expect(project(for: "Kuliah GIS", [research, teaching]) == "Research")
    #expect(project(for: "", app: "QGIS", [teaching, research]) == "Research")
    #expect(project(for: "News", [teaching, research]) == nil)
}

@Test func keywordsWinOverTheAppsProject() {
    let research = Project(name: "Research", apps: ["test.Zen"])
    let teaching = Project(name: "Teaching", keywords: ["kuliah"])
    #expect(project(for: "Kuliah 3", app: "Zen", [research, teaching]) == "Teaching")
    #expect(project(for: "News", app: "Zen", [research, teaching]) == "Research")
    #expect(project(for: "Zen", app: "Mail", [research, teaching]) == nil)
}

@Test(arguments: [
    ("(3) Home / X", "Home / X", "X"),
    ("(99+) Intro to GIS - YouTube - Brave (Private)", "Intro to GIS - YouTube", "YouTube"),
    ("Kuliah | SSO - Google Chrome - Work profile", "Kuliah | SSO", "SSO"),
    ("Berita — Zen Browser", "Berita", nil),
    ("(draft) plan.docx", "(draft) plan.docx", nil),
    ("(2024) - review", "- review", nil),
    ("(3)", "(3)", nil),
    ("Brave", "Brave", nil),
    ("Page 1 - 2", "Page 1 - 2", nil),
    ("a\nb", "a b", nil),
    ("", "", nil),
])
func pageTitles(title: String, page: String, site: String?) {
    #expect(PageTitle.normalize(title) == page)
    #expect(PageTitle.normalize(page) == page)
    #expect(PageTitle.site(title) == site)
}

@Test func assignedPagesWinOverKeywordsAndApps() throws {
    var projects = [
        Project(name: "Social", keywords: ["X"], apps: ["test.Zen"]), Project(name: "Research"), Project(name: "Old"),
    ]
    projects = projects.assigning(.titles(["(3) GIS thread / X", "Peta - Brave"]), to: projects[1].id)
    #expect(projects[1].titles == ["GIS thread / X", "Peta"])
    #expect(project(for: "(12) gis thread / X", app: "Zen", projects) == "Research")
    #expect(project(for: "Peta", app: "Brave", projects) == "Research")
    #expect(project(for: "Home / X", app: "Zen", projects) == "Social")
    #expect(projects.owner(ofTitle: "(1) Peta")?.name == "Research")

    // Also over the project of imported time, but not over a manual entry.
    let classifier = ProjectClassifier(projects: projects)
    var usage = Usage(bundleID: "b", appName: "Zen", title: "Peta", seconds: 1, importedProject: projects[2].id)
    #expect(classifier.position(of: usage) == 1)
    usage.entry = "Rapat"
    #expect(classifier.position(of: usage) == 2)

    let store = try ActivityStore(path: ":memory:")
    try store.saveProjects(projects)
    #expect(try store.projects() == projects)
    let synced = try JSONDecoder().decode([Project].self, from: JSONEncoder().encode(projects))
    #expect(synced == projects)

    projects = projects.assigning(.titles(["peta"]), to: projects[2].id)
    #expect(projects.map(\.titles) == [[], ["GIS thread / X"], ["peta"]])
    projects = projects.assigning(.keyword("x"), to: projects[1].id).assigning(.titles(["Peta"]), to: nil)
    #expect(projects.map(\.keywords) == [[], ["x"], []])
    #expect(projects[2].titles.isEmpty)
}

@Test func keywordsForOneAppAreTriedFirst() throws {
    var projects = [
        Project(name: "Research", keywords: ["GIS"]), Project(name: "Teaching"), Project(name: "Other", apps: ["test.Dia"]),
    ]
    projects = projects.assigning(.keyword("gis", app: "test.Dia"), to: projects[1].id)
    #expect(project(for: "Kuliah GIS", app: "Dia", projects) == "Teaching")
    #expect(project(for: "Kuliah GIS", app: "Zen", projects) == "Research")
    #expect(project(for: "News", app: "Dia", projects) == "Other")
    #expect(projects[0].keywords == ["GIS"])
    // The name of the app itself does not count.
    let named = projects.assigning(.keyword("Dia", app: "test.Dia"), to: projects[1].id)
    #expect(project(for: "News", app: "Dia", named) == "Other")
    // One page is still more specific.
    let page = projects.assigning(.titles(["Peta GIS"]), to: projects[0].id)
    #expect(project(for: "Peta GIS", app: "Dia", page) == "Research")

    let store = try ActivityStore(path: ":memory:")
    try store.saveProjects(projects)
    #expect(try store.projects() == projects)
    #expect(try JSONDecoder().decode([Project].self, from: JSONEncoder().encode(projects)) == projects)

    let moved = projects.assigning(.keyword("GIS", app: "test.Dia"), to: projects[2].id)
    #expect(moved.map(\.appKeywords) == [[], [], [AppKeyword(bundleID: "test.Dia", keyword: "GIS")]])
    let removed = moved.assigning(.keyword("GIS", app: "test.Dia"), to: nil)
    #expect(removed.map(\.appKeywords) == [[], [], []])
}

@Test func assigningMovesAnApp() throws {
    let first = Project(name: "First", apps: ["a", "b"])
    let second = Project(name: "Second", keywords: ["x"])
    let moved = [first, second].assigning(app: "a", to: second.id)
    #expect(moved.map(\.apps) == [["b"], ["a"]])
    #expect(moved.assigning(app: "a", to: second.id) == moved)
    #expect(moved.assigning(app: "a", to: nil).map(\.apps) == [["b"], []])

    let store = try ActivityStore(path: ":memory:")
    try store.saveProjects(moved)
    #expect(try store.projects() == moved)
}

@Test func projectTotalsAddUpToAllTime() throws {
    let (store, recorder) = try makeRecorder()
    let mail = Activity(bundleID: "test.mail", appName: "Mail", title: "Inbox")
    for (second, activity) in [(0.0, editor), (5, browser), (15, mail), (30, mail)] {
        try recorder.record(.active(activity), at: at(second))
    }
    let work = Project(name: "Work", keywords: ["a.txt"])
    let reading = Project(name: "Reading", keywords: ["news"])
    let totals = ProjectClassifier(projects: [work, reading]).totals(try store.usages(in: everything))
    #expect(totals.map { $0.project?.name } == ["Reading", "Work", nil])
    #expect(totals.map(\.seconds) == [10, 5, 15])
    #expect(totals.last?.usages.map(\.title) == ["Inbox"])
}

@Test func projectsKeepOrderAndActivity() throws {
    let (store, recorder) = try makeRecorder()
    try recorder.record(.active(editor), at: at(0))
    try recorder.record(.active(editor), at: at(10))
    let first = Project(name: " Teaching ", keywords: [" kuliah ", "", "ujian"])
    let second = Project(name: "Admin")
    try store.saveProjects([first, second])
    try store.saveProjects([second, first])
    #expect(try store.projects() == [
        Project(id: second.id, name: "Admin"),
        Project(id: first.id, name: "Teaching", keywords: ["kuliah", "ujian"]),
    ])
    try store.saveProjects([])
    #expect(try store.projects().isEmpty)
    #expect(try seconds(store) == ["test.editor": 10])
}

private var utc: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    calendar.firstWeekday = 2
    return calendar
}

private func day(_ text: String) -> Date { try! Date(text + "T00:00:00Z", strategy: .iso8601) }

@Test(arguments: [
    (StatsRange.Preset.past7Days, "2026-12-18", "2026-12-25", "2026-12-11"),
    (.today, "2026-12-24", "2026-12-25", "2026-12-23"),
    (.yesterday, "2026-12-23", "2026-12-24", "2026-12-22"),
    (.thisWeek, "2026-12-21", "2026-12-28", "2026-12-14"),
    (.lastWeek, "2026-12-14", "2026-12-21", "2026-12-07"),
    (.thisMonth, "2026-12-01", "2027-01-01", "2026-11-01"),
    (.lastMonth, "2026-11-01", "2026-12-01", "2026-10-01"),
    (.thisQuarter, "2026-10-01", "2027-01-01", "2026-07-01"),
    (.thisYear, "2026-01-01", "2027-01-01", "2025-01-01"),
])
func statsRanges(preset: StatsRange.Preset, start: String, end: String, previousStart: String) {
    let range = StatsRange(preset, now: day("2026-12-24").addingTimeInterval(80_000), calendar: utc)
    #expect(range.interval == DateInterval(start: day(start), end: day(end)))
    let previous = range.shifted(by: -1, calendar: utc)
    #expect(previous.interval == DateInterval(start: day(previousStart), end: day(start)))
    #expect(previous.preset == nil)
    #expect(previous.shifted(by: 1, calendar: utc).interval == range.interval)
}

@Test func pickedDatesIncludeBothDays() {
    let range = StatsRange(from: day("2026-03-03"), through: day("2026-03-01"), calendar: utc)
    #expect(range.interval == DateInterval(start: day("2026-03-01"), end: day("2026-03-04")))
    #expect(range.lastDay(calendar: utc) == day("2026-03-03"))
    #expect(range.shifted(by: 1, calendar: utc).interval.start == day("2026-03-04"))
}

@Test func statsSplitTimeByHourDayAndProject() throws {
    let store = try ActivityStore(path: ":memory:")
    let work = Project(name: "Work", keywords: ["a.txt"])
    try store.saveProjects([work])
    let monday = day("2026-12-21")
    // Starts before the range, crosses midnight into Tuesday.
    _ = try store.insert(browser, .active, from: monday.addingTimeInterval(-600), to: monday.addingTimeInterval(600))
    _ = try store.insert(editor, .active, from: monday.addingTimeInterval(82_800), to: monday.addingTimeInterval(88_200))
    _ = try store.insert(editor, .machine, from: monday.addingTimeInterval(90_000), to: monday.addingTimeInterval(90_100))

    // Wednesday has begun, so three of the seven days count for the averages.
    let week = DateInterval(start: monday, end: day("2026-12-28"))
    let stats = try Stats(store: store, interval: week, now: day("2026-12-23").addingTimeInterval(60), calendar: utc)
    #expect(stats.total == 6000)
    #expect(stats.machineTotal == 100)
    #expect(stats.dailyAverage == 2000)
    #expect(stats.weekdays == [0, 4200, 1800, 0, 0, 0, 0])
    #expect(stats.hours[0] == 800)
    #expect(stats.hours[23] == 1200)
    #expect(stats.hours.reduce(0, +) == 2000)
    #expect(stats.apps.map(\.seconds) == [5400, 600])
    #expect(stats.projects.map { $0.project?.name } == ["Work", nil])
    #expect(stats.projects.map(\.machineSeconds) == [100, 0])
    #expect(stats.buckets.count == 7)
    #expect(stats.buckets[0].projects == [work.id: 3600, nil: 600])
    #expect(stats.buckets[1].projects == [work.id: 1800])
}

@Test func statsAgreeWithReportsAcrossDaylightSaving() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Amsterdam")!
    let store = try ActivityStore(path: ":memory:")
    let start = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
    for index in 0..<2000 {
        let begin = start.addingTimeInterval(Double(index) * 1700)
        _ = try store.insert(index % 3 == 0 ? editor : browser, .active, from: begin, to: begin.addingTimeInterval(1000))
    }
    let april = calendar.date(from: DateComponents(year: 2026, month: 4, day: 1))!
    let stats = try Stats(store: store, interval: DateInterval(start: start, end: april), now: april, calendar: calendar)
    #expect(stats.buckets.count == 31)
    for bucket in stats.buckets {
        #expect(abs(bucket.total - (try store.totalSeconds(in: bucket.interval).active)) < 0.001)
    }
    #expect(abs(stats.hours.reduce(0, +) * 31 - stats.total) < 0.001)

    let year = StatsRange(.thisYear, now: april, calendar: calendar).interval
    let yearly = try Stats(store: store, interval: year, now: april, calendar: calendar)
    #expect(yearly.buckets.count == 12)
    #expect(abs(yearly.total - (try store.totalSeconds(in: year).active)) < 0.001)
}

@Test func projectsInsideProjects() throws {
    let life = Project(name: "Life")
    let web = Project(name: "Web", keywords: ["news"], parentID: life.id, productivity: -0.5)
    let social = Project(name: "Social", keywords: ["feed"], parentID: web.id, productivity: -1)
    let bank = Project(name: "Bank")
    let store = try ActivityStore(path: ":memory:")
    try store.saveProjects([social, bank, life, web])
    // Each project comes right before the ones inside it.
    #expect(try store.projects() == [bank, life, web, social])

    let all = [bank, life, web, social]
    #expect(all.path(to: social.id).map(\.name) == ["Life", "Web", "Social"])
    #expect(all.moving(life.id, by: -1)?.map(\.name) == ["Life", "Web", "Social", "Bank"])
    #expect(all.moving(web.id, by: -1) == nil)
    let without = all.removing(web.id)
    #expect(without.map(\.name) == ["Bank", "Life", "Social"])
    #expect(without[2].parentID == life.id)

    // The most deeply nested match wins, also when the outer project matches.
    #expect(project(for: "News feed", all) == "Social")
    #expect(project(for: "News", all) == "Web")
}

@Test func circularProjectsAreUntangled() {
    var (a, b) = (Project(name: "A", keywords: ["x"]), Project(name: "B", keywords: ["x"]))
    a.parentID = b.id
    b.parentID = a.id
    let fixed = [a, b].inTreeOrder()
    #expect(fixed.map(\.name) == ["A", "B"])
    #expect(fixed.map(\.parentID) == [nil, a.id])
    #expect(project(for: "x", [a, b]) != nil)
}

@Test func projectListsFromOlderVersionsCanBeRead() throws {
    let json = #"{"id":"79A9BC7D-ECCB-4F5A-AF32-B4E1B8A677B7","name":"Old","keywords":["a"],"apps":["b"]}"#
    let project = try JSONDecoder().decode(Project.self, from: Data(json.utf8))
    #expect(project.name == "Old" && project.keywords == ["a"] && project.apps == ["b"])
    #expect(project.parentID == nil && project.productivity == 0)
}

@Test func statsForNestedRatedProjectsWithFilters() throws {
    let store = try ActivityStore(path: ":memory:")
    let life = Project(name: "Life")
    let web = Project(name: "Web", keywords: ["news"], parentID: life.id, productivity: -0.5)
    let social = Project(name: "Social", keywords: ["feed"], parentID: web.id, productivity: -1)
    let work = Project(name: "Work", keywords: ["a.txt"], parentID: life.id, productivity: 1)
    try store.saveProjects([life, web, social, work])
    let monday = day("2026-12-21")
    func add(_ title: String, _ hour: Double, _ seconds: Double, _ device: String = "", _ source: String = "") throws {
        let id = try store.insert(
            Activity(bundleID: "app", appName: "Café", title: title), .active,
            from: monday.addingTimeInterval(hour * 3600), to: monday.addingTimeInterval(hour * 3600 + seconds)
        )
        try store.run("UPDATE segment SET device = ?, source = ? WHERE id = ?", [.text(device), .text(source), .int(id)])
    }
    try store.setDeviceName("Laptop", for: "")
    try add("a.txt", 9, 1000)
    try add("News", 10, 400)
    try add("My feed", 10.5, 200, "x-timing", "iPhone")
    try add("Else", 11, 400, "x-timing", "Laptop")
    let interval = DateInterval(start: monday, duration: 86400)
    func stats(_ filter: StatsFilter = StatsFilter()) throws -> Stats {
        try Stats(store: store, interval: interval, filter: filter, now: monday, calendar: utc)
    }

    let everything = try stats()
    #expect(everything.total == 2000)
    #expect(everything.projects.map { $0.project?.name } == ["Life", nil])
    #expect(everything.projects[0].seconds == 1600)
    #expect(everything.projects[0].children.map { $0.project?.name } == ["Work", "Web"])
    #expect(everything.projects[0].children[1].seconds == 600)
    // Social counts for Web in the chart.
    #expect(everything.groups.map { $0.project?.name } == ["Work", "Web", nil])
    #expect(everything.buckets[0].projects == [work.id: 1000, web.id: 600, nil: 400])
    // 1000 - 0.5 * 400 - 200 = 600 of 2000 seconds.
    #expect(abs(everything.productivity! - 0.65) < 1e-9)
    #expect(everything.hourBalance[9] == 1000 && everything.hourBalance[10] == -400)
    #expect(everything.weekdayBalance[1] == 600)
    #expect(everything.deviceNames == ["iPhone", "Laptop"])
    #expect(everything.matches.isEmpty)

    let phone = try stats(StatsFilter(devices: ["iPhone"]))
    #expect(phone.total == 200)
    #expect(phone.deviceNames == ["iPhone", "Laptop"])
    #expect(try stats(StatsFilter(devices: ["Laptop"])).total == 1800)

    let search = try stats(StatsFilter(search: "cafe FEED"))
    #expect(search.total == 200)
    #expect(search.matches.map(\.title) == ["My feed"])
    #expect(search.matches[0].seconds == 200)
    #expect(try stats(StatsFilter(search: "work")).matches.map(\.title) == ["a.txt"])
    #expect(try stats(StatsFilter(search: "nothing like this")).total == 0)

    try store.saveProjects([Project(name: "Unrated")])
    #expect(try stats().productivity == nil)
}

@Test func durationsAreReadable() {
    #expect(formatDuration(0) == "0m")
    #expect(formatDuration(30) == "<1m")
    #expect(formatDuration(59 * 60) == "59m")
    #expect(formatDuration(7200) == "2h")
    #expect(formatDuration(7500) == "2h 5m")
}

@Test func excludedActivityIsNotRecorded() throws {
    let (store, recorder) = try makeRecorder()
    recorder.exclusions = Exclusions(apps: ["test.bank"], keywords: ["internet banking"])
    let bank = Activity(bundleID: "test.bank", appName: "Bank", title: "Balance")
    var page = browser
    page.title = "Internet Banking - Login"

    try recorder.record(.active(editor), at: at(0))
    try recorder.record(.active(bank), at: at(10))
    try recorder.record(.active(bank), at: at(20))
    try recorder.record(.active(page), at: at(30))
    try recorder.record(.active(browser), at: at(40))
    try recorder.record(.active(browser), at: at(45))
    #expect(try seconds(store) == ["test.editor": 10, "test.browser": 5])

    // An excluded app that keeps working while nobody is there gives no machine time either.
    try recorder.record(.active(bank), at: at(50))
    try recorder.record(.working(bank, awaySince: at(47), busySince: at(47)), at: at(60))
    try recorder.record(.working(bank, awaySince: at(47), busySince: at(47)), at: at(70))
    #expect(try store.totalSeconds(in: everything).machine == 0)
    #expect(try seconds(store) == ["test.editor": 10, "test.browser": 7])

    recorder.exclusions = Exclusions()
    try recorder.record(.active(bank), at: at(80))
    try recorder.record(.active(bank), at: at(90))
    #expect(try seconds(store)["test.bank"] == 10)
}

@Test(arguments: [
    ("News - Brave (Private)", true), ("New Tab - Google Chrome (Incognito)", true),
    ("News — Private Browsing", true), ("News — Mozilla Firefox (Private Browsing)", true),
    ("News – Firefox – Private Browsing", true), ("Mozilla Firefox Private Browsing", true),
    ("News - Google Chrome - Work (Incognito)", true), ("News - Microsoft Edge (InPrivate)", true),
    ("Brave (Private)", true), ("News - Brave", false), ("Private browsing explained - Brave", false),
    ("Notes (Private)", false), ("Private - Project plan", false), ("News - Brave - Private", false), ("", false),
])
func privateWindowsAreRecognized(title: String, isPrivate: Bool) {
    #expect(PageTitle.isPrivate(title) == isPrivate)
}

@Test func privateWindowsAreRecordedWithoutTitle() throws {
    let (store, recorder) = try makeRecorder()
    var page = browser
    page.title = "Secret - Brave (Private)"
    try recorder.record(.active(page), at: at(0))
    try recorder.record(.active(page), at: at(10))
    // Keywords still see the title.
    recorder.exclusions = Exclusions(keywords: ["secret"])
    try recorder.record(.active(page), at: at(20))
    try recorder.record(.active(page), at: at(30))
    #expect(try store.titleTotals(bundleID: "test.browser", in: everything) == [TitleTotal(title: "", seconds: 20)])
}

@Test func oldPrivateTitlesCanBeRemoved() throws {
    let store = try ActivityStore(path: ":memory:")
    for (index, title) in ["It's \"secret\" - Brave (Private)", "Private school - Brave", "News"].enumerated() {
        let start = at(Double(index) * 10)
        _ = try store.insert(
            Activity(bundleID: "test.browser", appName: "Browser", title: title), .active,
            from: start, to: start.addingTimeInterval(Double(index + 1))
        )
    }
    #expect(try store.privateTitles() == ["It's \"secret\" - Brave (Private)"])
    try store.removePrivateTitles()
    #expect(try store.privateTitles() == [])
    #expect(try store.titleTotals(bundleID: "test.browser", in: everything) == [
        TitleTotal(title: "News", seconds: 3), TitleTotal(title: "Private school - Brave", seconds: 2),
        TitleTotal(title: "", seconds: 1),
    ])
}

@Test func exclusionsAreAddedOnce() {
    let exclusions = Exclusions(apps: ["a"], keywords: ["Bank"])
    #expect(
        exclusions.adding(Exclusions(apps: ["a", "b"], keywords: [" bank ", " ", "Klinik"]))
            == Exclusions(apps: ["a", "b"], keywords: ["Bank", "Klinik"])
    )
}

/// What the reports show: app, window or entry, project and seconds.
private func shown(_ store: ActivityStore) throws -> Set<String> {
    let classifier = ProjectClassifier(projects: try store.projects())
    return Set(classifier.totals(try store.usages(in: everything)).flatMap { total in
        total.usages.map { usage in
            let machine = usage.machineSeconds > 0 ? " + \(Int(usage.machineSeconds)) machine" : ""
            return "\(usage.appName), \(usage.name ?? "-"), \(total.project?.name ?? "-"), \(Int(usage.seconds))\(machine)"
        }
    })
}

@Test func addedTimeCoversRecordedTimeAndCanBeRemoved() throws {
    let (store, recorder) = try makeRecorder()
    let teaching = Project(name: "Teaching")
    try store.saveProjects([teaching, Project(name: "Research", keywords: ["workshop"], apps: ["test.editor"])])
    for second in stride(from: 0.0, through: 60, by: 10) { try recorder.record(.active(editor), at: at(second)) }
    // Nobody is there from 60 to 200, and the computer works for a part of that.
    try recorder.record(.working(editor, awaySince: at(60), busySince: at(60)), at: at(70))
    try recorder.record(.working(editor, awaySince: at(60), busySince: at(60)), at: at(80))
    try recorder.record(.active(browser), at: at(200))
    try recorder.record(.active(browser), at: at(220))
    let before = try shown(store)
    #expect(before == ["Editor, a.txt, Research, 60 + 20 machine", "Browser, News, -, 20"])
    #expect(try store.gaps(in: DateInterval(start: at(0), end: at(230))) == [
        DateInterval(start: at(60), end: at(200)), DateInterval(start: at(220), end: at(230)),
    ])

    var entry = TimeEntry(start: at(40), end: at(210), name: " Lecture ", projectID: teaching.id)
    try store.saveEntry(entry, now: at(230))
    #expect(try shown(store) == [
        "Editor, a.txt, Research, 40 + 20 machine", "Editor, Lecture: a.txt, Teaching, 20",
        "Manual entry, Lecture, Teaching, 140", "Browser, Lecture: News, Teaching, 10", "Browser, News, -, 10",
    ])
    #expect(try store.totalSeconds(in: everything) == (220, 20))
    let stats = try Stats(store: store, interval: everything, filter: StatsFilter(search: "lecture"))
    #expect(stats.total == 170)
    #expect(stats.deviceNames == ["Manual entry", "This Mac"])

    // Without a project, recorded time keeps its own and keywords sort the rest.
    entry = try store.entries(in: everything)[0]
    #expect(entry.name == "Lecture")
    entry.projectID = nil
    entry.name = "Workshop"
    entry.start = at(100)
    entry.end = at(150)
    try store.saveEntry(entry, now: at(230))
    #expect(try shown(store) == before.union(["Manual entry, Workshop, Research, 50"]))

    try store.deleteEntry(entry.id)
    #expect(try shown(store) == before)
    #expect(try store.entries(in: everything) == [])
}

@Test func impossibleEntriesAreRefused() throws {
    let store = try ActivityStore(path: ":memory:")
    let first = TimeEntry(start: at(0), end: at(100), name: "Seminar")
    try store.saveEntry(first, now: at(1000))
    for (start, end, error) in [
        (50.0, 150.0, TimeEntryError.overlaps("Seminar")), (300, 300, .endsBeforeStart), (300, 200, .endsBeforeStart),
        (900, 1001, .endsInFuture), (-90_000, -100, .tooLong),
    ] {
        #expect(throws: error) { try store.saveEntry(TimeEntry(start: at(start), end: at(end)), now: at(1000)) }
    }
    try store.saveEntry(TimeEntry(start: at(100), end: at(200)), now: at(1000))
    // An entry does not overlap with itself.
    try store.saveEntry(first, now: at(1001))
    #expect(try store.entries(in: everything).map(\.name) == ["Seminar", "Manual entry"])
    #expect(try seconds(store) == ["manual-entry": 200])
}

@Test func addingTimeDoesNotDisturbRecording() throws {
    let (store, recorder) = try makeRecorder()
    for second in stride(from: 0.0, through: 100, by: 10) { try recorder.record(.active(editor), at: at(second)) }
    // Part of the segment that is still being recorded.
    try store.saveEntry(TimeEntry(start: at(20), end: at(50), name: "Call"), now: at(105))
    try recorder.record(.active(editor), at: at(110))
    try recorder.record(.active(editor), at: at(120))
    #expect(try shown(store) == ["Editor, a.txt, -, 90", "Editor, Call: a.txt, -, 30"])
    try recorder.record(.away(since: at(115)), at: at(130))
    #expect(try seconds(store) == ["test.editor": 115])
}

@Test func asksOnlyAboutLongerTimeAway() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Jakarta")!
    let noon = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 12))!
    func time(_ minutes: Double) -> Date { noon.addingTimeInterval(minutes * 60) }
    func period(_ from: Double, _ to: Double) -> DateInterval { DateInterval(start: time(from), end: time(to)) }
    var away = AwayPeriod()
    func comeBack(_ minutes: Double) -> DateInterval? {
        away.comeBack(at: time(minutes), minimum: 1800, calendar: calendar)
    }

    #expect(comeBack(0) == nil)
    // Locking the screen, then sleep.
    away.leave(at: time(1))
    away.leave(at: time(10))
    #expect(comeBack(60) == period(1, 60))
    #expect(comeBack(61) == nil)
    // A short visit without an answer.
    away.leave(at: time(63))
    #expect(comeBack(70) == period(1, 70))
    // The next period stands on its own after an answer, or after a longer time at the computer.
    away.answer()
    away.leave(at: time(71))
    #expect(comeBack(90) == nil)
    away.leave(at: time(100))
    #expect(comeBack(140) == period(100, 140))
    // Several short periods add up.
    away.leave(at: time(200))
    #expect(comeBack(220) == nil)
    away.leave(at: time(221))
    #expect(comeBack(240) == period(200, 240))
    // Overnight.
    away.leave(at: time(600))
    #expect(comeBack(1200) == nil)
    away.leave(at: time(1201))
    #expect(comeBack(1240) == period(1201, 1240))
}

@Test func exportHasTheSameTimeAsStats() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Jakarta")!
    let midnight = calendar.date(from: DateComponents(year: 2026, month: 12, day: 2))!
    let range = StatsRange(from: midnight.addingTimeInterval(-3600), through: midnight, calendar: calendar).interval
    let store = try ActivityStore(path: ":memory:")
    let life = Project(name: "My \"Life\"")
    try store.saveProjects([life, Project(name: "R&D", keywords: ["sum"], parentID: life.id)])
    func add(_ title: String, _ start: Double, _ end: Double, _ kind: Kind = .active) throws {
        _ = try store.insert(
            Activity(bundleID: "editor", appName: "Editor", title: title), kind,
            from: midnight.addingTimeInterval(start), to: midnight.addingTimeInterval(end)
        )
    }
    // Across midnight, a title that looks like a formula, and one with characters that need care.
    try add("=SUM(A1)", -1800, 5400)
    try add("<é, \"x\"\u{1}>\n", 5400, 7200)
    try add("=SUM(A1)", 7200, 9000, .machine)
    try add("Outside", 86400, 90000)
    try store.saveEntry(
        TimeEntry(start: midnight.addingTimeInterval(36000), end: midnight.addingTimeInterval(39600), name: "Lecture"),
        now: midnight.addingTimeInterval(100_000)
    )

    func csv(_ filter: StatsFilter = StatsFilter(), titles: Bool) throws -> [String] {
        let export = try Export(store: store, interval: range, filter: filter, includesTitles: titles, calendar: calendar)
        return String(decoding: try export.data(as: .csv), as: UTF8.self).components(separatedBy: "\r\n")
    }
    let rows = try csv(titles: true)
    #expect(rows.first == #"\#u{FEFF}"Date","Project","App","Activity","Active hours","Machine hours""#)
    #expect(rows.dropFirst().dropLast() == [
        #"2026-12-01,"My ""Life"" › R&D","Editor","'=SUM(A1)",0.5000,0.0000"#,
        #"2026-12-02,"My ""Life"" › R&D","Editor","'=SUM(A1)",1.5000,0.5000"#,
        #"2026-12-02,"Unassigned","Manual entry","Lecture",1.0000,0.0000"#,
        "2026-12-02,\"Unassigned\",\"Editor\",\"<é, \"\"x\"\"\u{1}>\n\",0.5000,0.0000",
    ])
    let withoutTitles = try csv(titles: false).joined()
    #expect(withoutTitles.contains("Lecture") && !withoutTitles.contains("SUM"))
    // With the header and the end of the last line.
    #expect(try csv(StatsFilter(search: "r&d"), titles: false).count == 4)
    #expect(try csv(StatsFilter(devices: ["Manual entry"]), titles: false).count == 3)
    #expect(try Stats(store: store, interval: range, calendar: calendar).total == 3.5 * 3600)

    // macOS's own unzip checks the archive, and Foundation the XML in it.
    let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).xlsx")
    defer { try? FileManager.default.removeItem(at: file) }
    try Export(store: store, interval: range, includesTitles: true, calendar: calendar).data(as: .excel).write(to: file)
    func unzip(_ arguments: String...) throws -> (status: Int32, output: Data) {
        let (process, pipe) = (Process(), Pipe())
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }
    #expect(try unzip("-tq", file.path).status == 0)
    for part in [#"\[Content_Types].xml"#, "_rels/.rels", "xl/workbook.xml", "xl/_rels/workbook.xml.rels", "xl/styles.xml"] {
        #expect(XMLParser(data: try unzip("-p", file.path, part).output).parse())
    }
    let sheets = try (1...3).map { try unzip("-p", file.path, "xl/worksheets/sheet\($0).xml").output }
    for sheet in sheets { #expect(XMLParser(data: sheet).parse()) }
    let totals = String(decoding: sheets[0], as: UTF8.self)
    #expect(totals.contains(#"Total</t></is></c><c s="3"><v>3.5</v></c><c s="3"><v>0.5</v></c>"#))
    // 2 December 2026.
    #expect(String(decoding: sheets[1], as: UTF8.self).contains("<v>46358</v>"))
}
