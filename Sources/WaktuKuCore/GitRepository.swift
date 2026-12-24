import Foundation

public struct SyncRemote: Equatable, Sendable {
    public let url: String
    /// The GitHub account to sign in with.
    let owner: String?

    /// Accepts a GitHub repository as "owner/name".
    public init?(gitHub text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.wholeMatch(of: #/([A-Za-z0-9][A-Za-z0-9-]*)/([A-Za-z0-9._-]+)/#) else { return nil }
        url = "https://github.com/\(match.1)/\(match.2).git"
        owner = String(match.1)
    }

    init(path: String) {
        url = path
        owner = nil
    }
}

/// A working copy that only WaktuKu uses. It can be deleted at any time.
struct GitRepository {
    let folder: URL
    let remote: SyncRemote

    func prepare() throws {
        if !FileManager.default.fileExists(atPath: folder.appending(path: ".git").path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try git("init", "-q", "-b", "main")
            try git("remote", "add", "origin", remote.url)
        }
        try git("remote", "set-url", "origin", remote.url)
    }

    /// Makes the folder equal to the remote, dropping commits that were never pushed. Returns false if the
    /// remote is empty.
    func checkOutRemote() throws -> Bool {
        guard try git("ls-remote", "--heads", "origin", "main").contains("refs/heads/main") else { return false }
        try git("fetch", "-q", "--depth", "1", "origin", "main")
        try git("reset", "-q", "--hard", "FETCH_HEAD")
        try git("clean", "-q", "-fd")
        return true
    }

    /// Returns false if there was nothing to commit.
    func commitAll() throws -> Bool {
        try git("add", "-A")
        guard try !git("status", "--porcelain").isEmpty else { return false }
        try git("commit", "-q", "-m", "Sync")
        return true
    }

    /// Returns false if another Mac pushed first.
    func push() throws -> Bool {
        do {
            try git("push", "-q", "origin", "HEAD:refs/heads/main")
            return true
        } catch SyncError.git(let message) where message.contains("[rejected]") || message.contains("[remote rejected]") {
            return false
        }
    }

    // MARK: Running git

    @discardableResult
    private func git(_ arguments: String...) throws -> String {
        let settings = [
            "user.name=WaktuKu", "user.email=waktuku@localhost", "commit.gpgsign=false", "core.hooksPath=/dev/null",
            "core.autocrlf=false",
            // Give up on a dead connection.
            "http.lowSpeedLimit=1000", "http.lowSpeedTime=30",
            // Clean up before returning, not in a background process that keeps our pipe open.
            "gc.autoDetach=false", "maintenance.autoDetach=false",
        ] + signInSettings
        let options = settings.flatMap { ["-c", $0] }
        let (status, output) = try Self.run("/usr/bin/git", ["-C", folder.path] + options + arguments)
        guard status == 0 else {
            let message = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SyncError.git(message.isEmpty ? "git \(arguments[0]) failed (\(status))." : message)
        }
        return output
    }

    /// The gh tool can be signed in to several accounts, and git uses the active one. Ask for the owner's.
    /// Without gh, git's own settings apply.
    private var signInSettings: [String] {
        guard let owner = remote.owner,
              let gh = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].first(where: FileManager.default.isExecutableFile),
              let token = try? Self.run(gh, ["auth", "token", "--hostname", "github.com", "--user", owner]),
              token.status == 0
        else { return [] }
        let command = "\(gh) auth token --hostname github.com --user \(owner)"
        return [
            "credential.helper=",
            "credential.helper=!f() { test \"$1\" = get && echo username=\(owner) && echo \"password=$(\(command))\"; }; f",
        ]
    }

    private static func run(_ program: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        // Fail instead of waiting for a password nobody can type.
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C"], uniquingKeysWith: { $1 }
        )
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }
}
