import Foundation
import Security

/// Holds at most one S3 access key. Every call throws when the store fails;
/// `nil` only ever means that no key is saved.
protocol S3AccessKeyStore: Sendable {
    /// The saved key's ID, without reading its secret.
    func savedID() async throws -> String?
    func load() async throws -> S3AccessKey?
    /// Replaces any saved key.
    func save(_ key: S3AccessKey) async throws
    func remove() async throws
}

/// Stores the key as one generic password: the account is the key's ID and
/// the password its secret. An actor, so Keychain calls, which can wait on a
/// system prompt, never run on the main actor.
actor KeychainS3AccessKeyStore: S3AccessKeyStore {
    /// The item's name in Keychain Access.
    static let label = "Svalbard S3 access key"

    private let item: KeychainItem

    init(service: String = "se.frodlund.Svalbard.s3-access-key") {
        item = KeychainItem(service: service)
    }

    func savedID() throws -> String? {
        // Settings needs no secret, and reading attributes alone brought up
        // no prompt for another build's item on macOS 27.3 (a manual check;
        // unverified as a guarantee).
        try item.read(withPassword: false)?.account
    }

    func load() throws -> S3AccessKey? {
        guard let (id, data) = try item.read(withPassword: true) else { return nil }
        guard let data, let secret = String(data: data, encoding: .utf8) else { throw KeychainError(status: errSecDecode) }
        return S3AccessKey(id: id, secret: secret)
    }

    func save(_ key: S3AccessKey) throws {
        try item.replace(account: key.id, password: Data(key.secret.utf8), label: Self.label)
    }

    func remove() throws {
        try item.remove()
    }
}
