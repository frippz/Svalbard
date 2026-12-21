import Foundation
import Security

/// Holds the one encryption password that every repository shares:
/// docs/adr/0003-backup-sets.md. Every call throws when the store fails;
/// `nil` only ever means that no password is saved.
protocol EncryptionPasswordStore: Sendable {
    func load() async throws -> String?
    /// Fails when a password is already saved, which is never replaced:
    /// without it, every repository it opens is unreadable.
    func save(_ password: String) async throws
}

/// An actor, so Keychain calls, which can wait on a system prompt, never run
/// on the main actor.
actor KeychainEncryptionPasswordStore: EncryptionPasswordStore {
    /// The item's name in Keychain Access.
    static let label = "Svalbard encryption password"

    private let item: KeychainItem

    init(service: String = "se.frodlund.Svalbard.encryption-password") {
        item = KeychainItem(service: service)
    }

    func load() throws -> String? {
        guard let (_, data) = try item.read(withPassword: true) else { return nil }
        guard let data, let password = String(data: data, encoding: .utf8) else { throw KeychainError(status: errSecDecode) }
        return password
    }

    func save(_ password: String) throws {
        try item.add(account: "restic", password: Data(password.utf8), label: Self.label)
    }

    /// For tests: the app never removes the password.
    func remove() throws {
        try item.remove()
    }
}
