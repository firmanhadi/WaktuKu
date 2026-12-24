import Foundation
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

@Test func durationsAreReadable() {
    #expect(formatDuration(0) == "0m")
    #expect(formatDuration(30) == "<1m")
    #expect(formatDuration(59 * 60) == "59m")
    #expect(formatDuration(7200) == "2h")
    #expect(formatDuration(7500) == "2h 5m")
}
