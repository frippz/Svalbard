import Foundation
import Observation
import OSLog
import Security

/// What Settings knows about the S3 access key, and what it can do with it.
@MainActor @Observable
final class S3AccessKeySettings {
    enum Saved: Equatable {
        case loading
        case none
        case key(id: String)
        case unreadable(message: String)
    }

    private(set) var saved = Saved.loading
    private(set) var isWorking = false
    /// Why the last save or remove failed.
    var failure: String?
    var enteredID = ""
    var enteredSecret = ""

    private let store: any S3AccessKeyStore
    private let logger = Logger(subsystem: "se.frodlund.Svalbard", category: "credentials")

    init(store: any S3AccessKeyStore = KeychainS3AccessKeyStore()) {
        self.store = store
    }

    var canSave: Bool { !isWorking && !entered.id.isEmpty && !entered.secret.isEmpty }

    func load() async {
        do {
            saved = try await store.savedID().map { .key(id: $0) } ?? .none
        } catch {
            saved = .unreadable(message: report(
                "Could not read the access key from the Keychain.", error,
                advice: "Unlock your login keychain, then try again."))
        }
    }

    /// Returns whether the entered key is now saved.
    func save() async -> Bool {
        guard canSave else { return false }
        isWorking = true
        defer { isWorking = false }
        let key = entered
        do {
            try await store.save(key)
            saved = .key(id: key.id)
            clearEntry()
            return true
        } catch {
            failure = report(
                "The access key was not saved.", error,
                advice: "Any key saved before is unchanged. Unlock your login keychain, then save again.")
            return false
        }
    }

    func remove() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await store.remove()
            saved = .none
        } catch {
            failure = report(
                "The access key was not removed.", error,
                advice: "It is still in your Keychain. Unlock your login keychain, then remove it again.")
        }
    }

    /// Drops what was typed, so a secret does not outlive its form.
    func clearEntry() {
        enteredID = ""
        enteredSecret = ""
    }

    private var entered: S3AccessKey {
        S3AccessKey(
            id: enteredID.trimmingCharacters(in: .whitespacesAndNewlines),
            secret: enteredSecret.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Logs a failure and returns the message for the user. Uses only a
    /// Keychain status, since another error's text could carry the key.
    private func report(_ what: String, _ error: any Error, advice: String) -> String {
        let reason = (error as? KeychainError)?.reason ?? "Unexpected error."
        let status = (error as? KeychainError)?.status ?? 0
        // macOS lets only the code identity that created an item delete it,
        // and every ad-hoc signed build has a new one (Config/Project.xcconfig).
        let advice = status == errSecInvalidOwnerEdit
            ? "A different build of Svalbard saved it. Delete \u{201C}\(KeychainS3AccessKeyStore.label)\u{201D} in Keychain Access."
            : advice
        logger.error("\(what, privacy: .public) Status \(status, privacy: .public): \(reason, privacy: .public)")
        return "\(what) \(reason) \(advice)"
    }
}
