import CommonCrypto
import CryptoKit
import Foundation

public enum SyncError: Error, LocalizedError, Equatable {
    case invalidRemote
    case wrongPassphrase
    case unreadable(String)
    case notAnEmptyRepository
    case notSetUp
    case busy
    case git(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRemote: "Enter the repository as owner/name."
        case .wrongPassphrase: "That passphrase does not match the data in this repository."
        case .unreadable(let file): "Could not decrypt or read \(file) from the repository."
        case .notAnEmptyRepository: "This repository contains other files. Use an empty one."
        case .notSetUp: "The data in the repository no longer matches this Mac. Turn sync off, then set it up again."
        case .busy: "Other Macs kept updating the repository. Try again."
        case .git(let message): message
        }
    }
}

/// Encrypts with AES-256-GCM. The key comes from the passphrase, which is never stored.
struct SyncKey {
    static let iterations = 600_000
    private let key: SymmetricKey

    init(data: Data) { key = SymmetricKey(data: data) }

    init(passphrase: String, salt: Data, iterations: Int) throws {
        // The same accented letter can be typed in different ways.
        let password = passphrase.precomposedStringWithCanonicalMapping
        var derived = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
            [UInt8](salt), salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations),
            &derived, derived.count
        )
        guard status == kCCSuccess else { throw SyncError.wrongPassphrase }
        key = SymmetricKey(data: derived)
    }

    var data: Data { key.withUnsafeBytes { Data($0) } }

    /// The path is authenticated too, so files cannot be swapped unnoticed.
    func seal(_ data: Data, path: String) throws -> Data {
        // Always present with the default nonce size.
        try AES.GCM.seal(data, using: key, authenticating: Data(path.utf8)).combined!
    }

    func open(_ data: Data, path: String) throws -> Data {
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: Data(path.utf8))
        } catch {
            throw SyncError.unreadable(path)
        }
    }
}

/// The only readable file in the repo. It lets a new Mac turn the passphrase into the key and check it.
struct SyncHeader: Codable {
    static let fileName = "waktuku.json"
    var version = 1
    var salt: Data
    var iterations: Int
    var check: Data

    static func create(passphrase: String) throws -> (SyncHeader, SyncKey) {
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let key = try SyncKey(passphrase: passphrase, salt: salt, iterations: SyncKey.iterations)
        let check = try key.seal(Data("WaktuKu".utf8), path: fileName)
        return (SyncHeader(salt: salt, iterations: SyncKey.iterations, check: check), key)
    }

    func key(for passphrase: String) throws -> SyncKey {
        guard version == 1, iterations >= SyncKey.iterations, iterations <= 10_000_000 else {
            throw SyncError.unreadable(Self.fileName)
        }
        let key = try SyncKey(passphrase: passphrase, salt: salt, iterations: iterations)
        guard accepts(key) else { throw SyncError.wrongPassphrase }
        return key
    }

    func accepts(_ key: SyncKey) -> Bool {
        (try? key.open(check, path: Self.fileName)) != nil
    }
}
