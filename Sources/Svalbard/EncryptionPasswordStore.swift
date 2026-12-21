import Foundation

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

    /// With `--data-folder`, a password of its own, so a test value never
    /// becomes the developer's password, which the app never replaces.
    static let appService = AppData.testFolder == nil
        ? "se.frodlund.Svalbard.encryption-password"
        : "se.frodlund.Svalbard.encryption-password.test"

    init(service: String = appService) {
        item = KeychainItem(service: service)
    }

    func load() throws -> String? {
        try item.readText()?.text
    }

    func save(_ password: String) throws {
        try item.add(account: "restic", password: Data(password.utf8), label: Self.label)
    }

    /// For tests: the app never removes the password.
    func remove() throws {
        try item.remove()
    }
}
