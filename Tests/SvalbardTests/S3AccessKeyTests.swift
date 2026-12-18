import Foundation
import Testing
@testable import Svalbard

private let key = S3AccessKey(id: "AKIAEXAMPLEID", secret: "example/secret+value")

struct S3AccessKeyTests {
    @Test func textNeverRevealsTheKey() {
        var dumped = ""
        dump(key, to: &dumped)
        for text in ["\(key)", String(reflecting: key), String(describing: Optional(key)), dumped] {
            #expect(!text.contains(key.id))
            #expect(!text.contains(key.secret))
        }
    }
}

/// Runs against the real login keychain, under a service name of its own
/// that each test removes.
struct KeychainS3AccessKeyStoreTests {
    private func withStore(_ body: (KeychainS3AccessKeyStore, String) async throws -> Void) async throws {
        let service = "se.frodlund.SvalbardTests.\(UUID().uuidString)"
        let store = KeychainS3AccessKeyStore(service: service)
        do { try await body(store, service) } catch {
            try? await store.remove()
            throw error
        }
        try await store.remove()
    }

    @Test func findsNothingBeforeASave() async throws {
        // Inside #expect, these calls do not compile in this closure with
        // Xcode 27.3 ("errors thrown from here are not handled").
        try await withStore { store, _ in
            let loaded = try await store.load()
            let id = try await store.savedID()
            #expect(loaded == nil)
            #expect(id == nil)
        }
    }

    @Test func aSavedKeyIsReadByAnotherStore() async throws {
        try await withStore { store, service in
            try await store.save(key)
            let other = KeychainS3AccessKeyStore(service: service)
            #expect(try await other.load() == key)
            #expect(try await other.savedID() == key.id)
        }
    }

    @Test func savingReplacesTheWholeKey() async throws {
        try await withStore { store, _ in
            try await store.save(key)
            let replacement = S3AccessKey(id: "AKIAOTHERID", secret: "other")
            try await store.save(replacement)
            #expect(try await store.load() == replacement)
            try await store.remove()
            #expect(try await store.load() == nil)
        }
    }

    @Test func removingNothingSucceeds() async throws {
        try await withStore { store, _ in try await store.remove() }
    }
}

private actor FakeStore: S3AccessKeyStore {
    var key: S3AccessKey?
    var error: (any Error)?
    var failsOnlyChanges: Bool

    init(key: S3AccessKey? = nil, error: (any Error)? = nil, failsOnlyChanges: Bool = false) {
        self.key = key
        self.error = error
        self.failsOnlyChanges = failsOnlyChanges
    }

    func savedID() throws -> String? { try load()?.id }
    func load() throws -> S3AccessKey? {
        if let error, !failsOnlyChanges { throw error }
        return key
    }
    func save(_ key: S3AccessKey) throws {
        if let error { throw error }
        self.key = key
    }
    func remove() throws {
        if let error { throw error }
        key = nil
    }
}

private struct LeakyError: Error, CustomStringConvertible {
    var description: String { "\(key.id) \(key.secret)" }
}

@MainActor
struct S3AccessKeySettingsTests {
    @Test func loadTellsASavedKeyFromNone() async {
        let empty = S3AccessKeySettings(store: FakeStore())
        await empty.load()
        #expect(empty.saved == .none)

        let full = S3AccessKeySettings(store: FakeStore(key: key))
        await full.load()
        #expect(full.saved == .key(id: key.id))
    }

    @Test func savesTheTrimmedKeyAndForgetsTheEntry() async throws {
        let store = FakeStore()
        let settings = S3AccessKeySettings(store: store)
        settings.enteredID = " \(key.id)\n"
        settings.enteredSecret = "\t\(key.secret) "
        #expect(await settings.save())
        #expect(try await store.load() == key)
        #expect(settings.saved == .key(id: key.id))
        #expect(settings.enteredID.isEmpty && settings.enteredSecret.isEmpty)
    }

    @Test(arguments: [("", "secret"), ("id", ""), (" ", "secret"), ("id", "\n")])
    func cannotSaveWithAnEmptyField(id: String, secret: String) async {
        let settings = S3AccessKeySettings(store: FakeStore())
        settings.enteredID = id
        settings.enteredSecret = secret
        #expect(!settings.canSave)
        #expect(await settings.save() == false)
    }

    @Test func removeForgetsTheKey() async {
        let settings = S3AccessKeySettings(store: FakeStore(key: key))
        await settings.load()
        await settings.remove()
        #expect(settings.saved == .none)
        #expect(settings.failure == nil)
    }

    @Test(arguments: [KeychainError(status: errSecInteractionNotAllowed), LeakyError()] as [any Error])
    func everyFailureReachesTheUserWithoutTheKey(error: any Error) async throws {
        let settings = S3AccessKeySettings(store: FakeStore(error: error))
        await settings.load()
        guard case .unreadable(let loadMessage) = settings.saved else {
            Issue.record("A failed read was shown as \(settings.saved)")
            return
        }

        settings.enteredID = key.id
        settings.enteredSecret = key.secret
        #expect(await settings.save() == false)
        let saveMessage = try #require(settings.failure)

        settings.failure = nil
        await settings.remove()
        let removeMessage = try #require(settings.failure)

        for message in [loadMessage, saveMessage, removeMessage] {
            #expect(!message.contains(key.id))
            #expect(!message.contains(key.secret))
            #expect(message.contains("Your files are not affected."))
        }
    }

    @Test func aFailedChangeShowsTheKeyThatIsStillSaved() async {
        let store = FakeStore(
            key: key, error: KeychainError(status: errSecAuthFailed), failsOnlyChanges: true)
        let settings = S3AccessKeySettings(store: store)
        settings.enteredID = "AKIAOTHERID"
        settings.enteredSecret = "other"
        #expect(await settings.save() == false)
        #expect(settings.saved == .key(id: key.id))

        let removing = S3AccessKeySettings(store: store)
        await removing.remove()
        #expect(removing.saved == .key(id: key.id))
        #expect(removing.failure != nil)
    }

    @Test func aKeySavedByAnotherBuildSaysWhereToDeleteIt() async throws {
        let store = FakeStore(error: KeychainError(status: errSecInvalidOwnerEdit))
        let settings = S3AccessKeySettings(store: store)
        await settings.remove()
        let message = try #require(settings.failure)
        #expect(message.contains("Keychain Access"))
        #expect(message.contains(KeychainS3AccessKeyStore.label))
    }
}
