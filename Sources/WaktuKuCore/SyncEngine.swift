import CryptoKit
import Foundation
import IOKit

/// Syncs the database with a git repository. All methods block, so call them off the main thread and one at a time.
///
/// Each Mac writes only in its own folder, `devices/<id>`: one encrypted file per day, one with the project list,
/// one with what is not recorded and one with manual time entries. Macs therefore never change the same file, and a rejected push is solved by starting again from the
/// remote.
public struct SyncEngine: Sendable {
    public enum RemoteState: Sendable { case empty, existing }

    private struct ProjectList: Codable, Equatable {
        var updatedAt: Date
        var projects: [Project]
    }

    private struct ExclusionList: Codable, Equatable {
        var updatedAt: Date
        var exclusions: Exclusions
    }

    private struct DeviceInfo: Codable, Equatable {
        var name: String
    }

    private static let projectsFile = "projects"
    private static let entriesFile = "entries"
    private static let exclusionsFile = "exclusions"
    private static let infoFile = "info"
    private let databasePath: String
    private let folder: URL
    private let remote: SyncRemote
    private let machineID: String

    public init(databasePath: String, folder: URL, remote: SyncRemote) {
        self.init(databasePath: databasePath, folder: folder, remote: remote, machineID: Self.hardwareID())
    }

    init(databasePath: String, folder: URL, remote: SyncRemote, machineID: String) {
        self.databasePath = databasePath
        self.folder = folder
        self.remote = remote
        self.machineID = machineID
    }

    private var repository: GitRepository {
        GitRepository(folder: folder.appending(path: "github-sync"), remote: remote)
    }

    /// Kept next to the unencrypted database, so it reveals nothing that is not already readable there.
    private static func keyFile(in folder: URL) -> URL { folder.appending(path: "sync.key") }

    // MARK: Setup

    public static func isSetUp(in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: keyFile(in: folder).path)
    }

    /// Forgets the key and the working copy. The database and the remote stay as they are.
    public static func turnOff(in folder: URL) throws {
        for url in [keyFile(in: folder), folder.appending(path: "github-sync")]
        where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public func remoteState() throws -> RemoteState {
        try Self.turnOff(in: folder)
        try repository.prepare()
        guard try repository.checkOutRemote() else { return .empty }
        if try header() != nil { return .existing }
        let files = try FileManager.default.contentsOfDirectory(atPath: repository.folder.path)
        guard Set(files).isSubset(of: [".git", "README.md"]) else { throw SyncError.notAnEmptyRepository }
        return .empty
    }

    /// Starts encrypted storage in an empty repository, or joins an existing one with its passphrase.
    public func setUp(passphrase: String, now: Date = Date()) throws {
        let key: SyncKey
        switch try remoteState() {
        case .empty:
            let (header, newKey) = try SyncHeader.create(passphrase: passphrase)
            try JSONEncoder().encode(header).write(to: repository.folder.appending(path: SyncHeader.fileName))
            _ = try repository.commitAll()
            guard try repository.push() else { throw SyncError.busy }
            key = newKey
        case .existing:
            guard let header = try header() else { throw SyncError.notSetUp }
            key = try header.key(for: passphrase)
        }

        let store = try ActivityStore(path: databasePath)
        try store.forgetSyncProgress()
        try combineProjects(store, key, now)
        try combineExclusions(store, key, now)

        let file = Self.keyFile(in: folder)
        guard FileManager.default.createFile(
            atPath: file.path, contents: key.data, attributes: [.posixPermissions: 0o600]
        ) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Later, the newest list wins. The first time, that could drop projects made on either Mac, so keep both.
    private func combineProjects(_ store: ActivityStore, _ key: SyncKey, _ now: Date) throws {
        let local = try store.projects()
        guard !local.isEmpty else { return }
        let shared = try lists(ProjectList.self, Self.projectsFile, key).max { $0.updatedAt < $1.updatedAt }?.projects ?? []
        let sharedIDs = Set(shared.map(\.id))
        let onlyHere = local.filter { !sharedIDs.contains($0.id) }
        if !onlyHere.isEmpty { try store.saveProjects(shared + onlyHere, at: now) }
    }

    private func combineExclusions(_ store: ActivityStore, _ key: SyncKey, _ now: Date) throws {
        let local = try store.exclusions()
        guard local != Exclusions() else { return }
        let shared = try lists(ExclusionList.self, Self.exclusionsFile, key).max { $0.updatedAt < $1.updatedAt }
        try store.saveExclusions((shared?.exclusions ?? Exclusions()).adding(local), at: now)
    }

    // MARK: Sync

    /// Returns whether anything from other Macs was added to the database.
    public func sync(now: Date = Date()) throws -> Bool {
        guard let keyData = try? Data(contentsOf: Self.keyFile(in: folder)) else { throw SyncError.notSetUp }
        let key = SyncKey(data: keyData)
        let store = try ActivityStore(path: databasePath)
        let device = try store.deviceID(machineID: machineID)
        try repository.prepare()

        var changed = false
        var attempts = 3
        while true {
            guard try repository.checkOutRemote(), let header = try header(), header.accepts(key) else {
                throw SyncError.notSetUp
            }
            if let newest = try lists(ProjectList.self, Self.projectsFile, key).max(by: { $0.updatedAt < $1.updatedAt }),
               try store.adoptProjects(newest.projects, updatedAt: newest.updatedAt) {
                changed = true
            }
            if let newest = try lists(ExclusionList.self, Self.exclusionsFile, key)
                .max(by: { $0.updatedAt < $1.updatedAt }),
               try store.adoptExclusions(newest.exclusions, updatedAt: newest.updatedAt) {
                changed = true
            }
            if try store.adoptEntries(lists([TimeEntry].self, Self.entriesFile, key).flatMap { $0 }) { changed = true }
            try export(store, device, key)
            guard try repository.commitAll() else { break }
            if try repository.push() { break }
            attempts -= 1
            if attempts == 0 { throw SyncError.busy }
        }
        try store.setDate(now, for: .exportedThrough)

        if try importOthers(store, device, key) { changed = true }
        if changed { try store.transaction { try store.applyEntries() } }
        return changed
    }

    private func export(_ store: ActivityStore, _ device: String, _ key: SyncKey) throws {
        if let updatedAt = try store.date(.projectsUpdatedAt) {
            try write(
                ProjectList(updatedAt: updatedAt, projects: try store.projects()),
                to: "devices/\(device)/\(Self.projectsFile)", key
            )
        }
        if let updatedAt = try store.date(.exclusionsUpdatedAt) {
            try write(
                ExclusionList(updatedAt: updatedAt, exclusions: try store.exclusions()),
                to: "devices/\(device)/\(Self.exclusionsFile)", key
            )
        }
        let entries = try store.allEntries()
        if !entries.isEmpty { try write(entries, to: "devices/\(device)/\(Self.entriesFile)", key) }
        if let name = try store.deviceNames()[""] {
            try write(DeviceInfo(name: name), to: "devices/\(device)/\(Self.infoFile)", key)
        }
        // Only the segment that is being recorded can still change. Two days leave room for a long one.
        let start = try store.date(.exportedThrough)?.addingTimeInterval(-2 * 86400) ?? .distantPast
        let firstDay = SyncDay(containing: max(start, Date(timeIntervalSince1970: 0)))
        let timing = ActivityStore.timingDevice(device)
        for (label, folder) in [("", device), (timing, timing)] {
            let written = files(of: folder).compactMap(SyncDay.init(name:)).filter { $0.number >= firstDay.number }
            for day in Set(try store.days(of: label, from: firstDay.start)).union(written) {
                try write(try store.segments(of: label, on: day), to: "devices/\(folder)/\(day.name)", key)
            }
        }
    }

    private func importOthers(_ store: ActivityStore, _ ownDevice: String, _ key: SyncKey) throws -> Bool {
        var changed = false
        for device in devices() where device != ownDevice && device != ActivityStore.timingDevice(ownDevice) {
            let info = "devices/\(device)/\(Self.infoFile)"
            if let data = try? Data(contentsOf: url(info)) {
                try store.setDeviceName(try decode(DeviceInfo.self, from: data, info, key).name, for: device)
            }
            for file in files(of: device) {
                guard let day = SyncDay(name: file) else { continue }
                let path = "devices/\(device)/\(file)"
                let data = try Data(contentsOf: url(path))
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                if try store.importedDigest(of: path) == digest { continue }
                let segments = try decode([SyncSegment].self, from: data, path, key)
                try store.replace(day, of: device, with: segments, path: path, digest: digest)
                changed = true
            }
        }
        return changed
    }

    // MARK: Files

    private func header() throws -> SyncHeader? {
        let url = url(SyncHeader.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try JSONDecoder().decode(SyncHeader.self, from: Data(contentsOf: url))
        } catch {
            throw SyncError.unreadable(SyncHeader.fileName)
        }
    }

    /// The same file of every Mac.
    private func lists<T: Decodable>(_ type: T.Type, _ file: String, _ key: SyncKey) throws -> [T] {
        try devices().compactMap { device in
            let path = "devices/\(device)/\(file)"
            guard let data = try? Data(contentsOf: url(path)) else { return nil }
            return try decode(type, from: data, path, key)
        }
    }

    private func devices() -> [String] { visibleContents("devices") }

    private func files(of device: String) -> [String] { visibleContents("devices/\(device)") }

    private func visibleContents(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url(path).path)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .sorted()
    }

    private func url(_ path: String) -> URL { repository.folder.appending(path: path) }

    /// Leaves the file alone if its content is the same. Encrypting again would change every byte of it.
    private func write<T: Codable & Equatable>(_ value: T, to path: String, _ key: SyncKey) throws {
        let url = url(path)
        if let data = try? Data(contentsOf: url), try decode(T.self, from: data, path, key) == value { return }
        let json = try JSONEncoder().encode(value) as NSData
        let sealed = try key.seal(json.compressed(using: .zlib) as Data, path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try sealed.write(to: url, options: .atomic)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data, _ path: String, _ key: SyncKey) throws -> T {
        let compressed = try key.open(data, path: path) as NSData
        do {
            return try JSONDecoder().decode(type, from: compressed.decompressed(using: .zlib) as Data)
        } catch {
            throw SyncError.unreadable(path)
        }
    }

    static func hardwareID() -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(service) }
        let id = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)
        return id?.takeRetainedValue() as? String ?? "unknown"
    }
}
