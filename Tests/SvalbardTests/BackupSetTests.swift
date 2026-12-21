import Foundation
import Testing
@testable import Svalbard

private let password = "correct horse battery"
private let newPassword = BackupSets.NewPassword(password: password, copySaved: true)
private let key = S3AccessKey(id: "AKIAEXAMPLEID", secret: "example/secret")

private actor FakePasswords: EncryptionPasswordStore {
    var saved: String?
    var error: (any Error)?
    init(saved: String? = nil, error: (any Error)? = nil) {
        self.saved = saved
        self.error = error
    }
    func load() throws -> String? {
        if let error { throw error }
        return saved
    }
    func save(_ password: String) throws {
        if let error { throw error }
        guard saved == nil else { throw KeychainError(status: errSecDuplicateItem) }
        saved = password
    }
}

private actor FakeKeys: S3AccessKeyStore {
    let key: S3AccessKey?
    init(_ key: S3AccessKey?) { self.key = key }
    func savedID() -> String? { key?.id }
    func load() -> S3AccessKey? { key }
    func save(_ key: S3AccessKey) {}
    func remove() {}
}

/// Backup sets in a temporary folder, with the bundled restic on
/// repositories there and secrets that never reach the Keychain.
private struct Setup {
    let folder: URL
    let passwords: FakePasswords
    let sets: BackupSets

    init(folder: URL, savedPassword: String? = nil, s3Key: S3AccessKey? = nil, keychainError: (any Error)? = nil, restic: ResticRunner = ResticRunner()) {
        self.folder = folder
        passwords = FakePasswords(saved: savedPassword, error: keychainError)
        sets = BackupSets(
            store: BackupSetStore(folder: folder.appending(path: "sets")),
            passwords: passwords, s3AccessKeys: FakeKeys(s3Key), restic: restic)
    }

    var repository: String { folder.appending(path: "repository").path }
    var savedSets: [BackupSet] { sets.store.loadAll().items }
    var repositoryExists: Bool { FileManager.default.fileExists(atPath: repository) }

    /// restic itself, not Svalbard, reads the repository's ID.
    func configID(password: String = password) throws -> String {
        let process = Process()
        process.executableURL = ResticRunner.bundled
        process.arguments = ["cat", "config", "--no-lock", "--no-cache", "--json"]
        process.environment = ["RESTIC_REPOSITORY": repository, "RESTIC_PASSWORD": password, "HOME": NSHomeDirectory()]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        struct Config: Decodable { var id: String }
        return try JSONDecoder().decode(Config.self, from: data).id
    }
}

private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

struct BackupSetCreationTests {
    @Test(.timeLimit(.minutes(1)))
    func theFirstBackupSetSavesThePasswordAndTheRepositoryID() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder)
            let made = try await setup.sets.create(folders: ["/Users/me/Documents"], at: setup.repository, newPassword: newPassword)

            #expect(made.repositoryID == (try setup.configID()))
            #expect(made.folders == ["/Users/me/Documents"])
            #expect(made.repository == setup.repository)
            #expect(setup.savedSets == [made])
            #expect(await setup.passwords.saved == password)
            let file = try String(contentsOf: setup.sets.store.folder.appending(path: "\(made.id.uuidString).json"), encoding: .utf8)
            #expect(!file.contains(password))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anExistingRepositoryIsNeverOverwritten() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder)
            let first = try await setup.sets.create(folders: ["/a"], at: setup.repository, newPassword: newPassword)
            let config = URL(filePath: setup.repository).appending(path: "config")
            let before = try Data(contentsOf: config)

            await #expect {
                try await setup.sets.create(folders: ["/b"], at: setup.repository, newPassword: nil)
            } throws: { error in
                guard case BackupSetError.initFailed(let reason) = error else { return false }
                return reason.contains("config file already exists") && !reason.contains(password)
            }
            #expect(try Data(contentsOf: config) == before)
            #expect(setup.savedSets == [first])
        }
    }

    @Test(arguments: [
        (nil, BackupSetError.passwordNeeded),
        (BackupSets.NewPassword(password: "elevenchars", copySaved: true), .passwordTooShort),
        (BackupSets.NewPassword(password: password, copySaved: false), .copyNotConfirmed),
    ])
    func theFirstPasswordMustBeLongAndHaveACopy(_ new: BackupSets.NewPassword?, _ expected: BackupSetError) async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder)
            await #expect(throws: expected) {
                try await setup.sets.create(folders: ["/a"], at: setup.repository, newPassword: new)
            }
            #expect(await setup.passwords.saved == nil)
            #expect(!setup.repositoryExists)
            #expect(setup.savedSets.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func laterBackupSetsUseTheSavedPasswordAndRefuseAnother() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder, savedPassword: password)
            await #expect(throws: BackupSetError.passwordAlreadySaved) {
                try await setup.sets.create(folders: ["/a"], at: setup.repository, newPassword: .init(password: "another long password", copySaved: true))
            }
            #expect(!setup.repositoryExists)

            _ = try await setup.sets.create(folders: ["/a"], at: setup.repository, newPassword: nil)
            #expect(try setup.configID(password: password).count == 64)
            #expect(await setup.passwords.saved == password)
        }
    }

    /// restic that cannot start, so any other error shows it never ran.
    @Test(arguments: [
        ("s3:s3.eu-north-1.amazonaws.com/bucket/svalbard", BackupSetError.noS3AccessKey),
        ("relative/folder", .unsupportedLocation),
        ("sftp:nas:/backups", .unsupportedLocation),
        ("s3:", .unsupportedLocation),
        ("s3:bucket", .unsupportedLocation),
        ("s3:https:///bucket", .unsupportedLocation),
    ])
    func unusableLocationsAreRefusedBeforeResticRuns(_ location: String, _ expected: BackupSetError) async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder, savedPassword: password, restic: ResticRunner(executable: folder.appending(path: "missing")))
            await #expect(throws: expected) {
                try await setup.sets.create(folders: ["/a"], at: location, newPassword: nil)
            }
            #expect(setup.savedSets.isEmpty)
        }
    }

    @Test func aKeychainFailureStopsBeforeRestic() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder, keychainError: KeychainError(status: errSecAuthFailed))
            await #expect(throws: BackupSetError.keychain(reason: KeychainError(status: errSecAuthFailed).reason)) {
                try await setup.sets.create(folders: ["/a"], at: setup.repository, newPassword: newPassword)
            }
            #expect(!setup.repositoryExists)
            #expect(setup.savedSets.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aRepositoryThatCannotBeRecordedIsNamed() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder)
            // A file where the backup sets' folder would go.
            try Data().write(to: setup.sets.store.folder)
            await #expect {
                try await setup.sets.create(folders: ["/a"], at: setup.repository, newPassword: newPassword)
            } throws: { error in
                guard case BackupSetError.notSaved(let repository, _) = error else { return false }
                return repository == setup.repository && error.localizedDescription.contains(setup.repository)
            }
            #expect(setup.repositoryExists)
        }
    }
}

struct BackupSetResticWithoutIDTests {
    /// A restic that ends well but names no repository may still have made one.
    @Test(.timeLimit(.minutes(1)))
    func anInitWithoutAnIDNamesTheRepository() async throws {
        try await withFolder { folder in
            let stub = folder.appending(path: "stub")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: stub)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
            let setup = Setup(folder: folder, savedPassword: password, restic: ResticRunner(executable: stub))
            await #expect(throws: BackupSetError.notSaved(repository: setup.repository, reason: "restic did not report the repository's ID.")) {
                try await setup.sets.create(folders: ["/a"], at: setup.repository, newPassword: nil)
            }
            #expect(setup.savedSets.isEmpty)
        }
    }
}

struct BackupSetRepositoryTests {
    @Test func aRunGetsThePasswordAndTheS3KeyOnlyForS3() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder, savedPassword: password, s3Key: key)
            let local = try await setup.sets.repository(at: "/Volumes/Backup/svalbard")
            #expect(local.location == "/Volumes/Backup/svalbard")
            #expect(local.password == password)
            #expect(local.s3AccessKey == nil)

            let s3 = try await setup.sets.repository(at: "s3:s3.eu-north-1.amazonaws.com/bucket/svalbard")
            #expect(s3.password == password)
            #expect(s3.s3AccessKey == key)
        }
    }

    @Test func aRunWithoutASavedPasswordFails() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder)
            await #expect(throws: BackupSetError.passwordNeeded) {
                try await setup.sets.repository(at: "/r")
            }
        }
    }
}

struct BackupSetStoreTests {
    @Test func savesAndLoadsAndReportsWhatItCannotRead() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BackupSetStore(folder: folder)
        let set = BackupSet(id: UUID(), folders: ["/a", "/b"], repository: "/r", repositoryID: "abc")
        try store.save(set)
        try Data("{".utf8).write(to: folder.appending(path: "broken.json"))

        let loaded = store.loadAll()
        #expect(loaded.items == [set])
        #expect(loaded.unreadable.map(\.lastPathComponent) == ["broken.json"])
    }
}

/// Runs against the real login keychain, under a service name of its own
/// that each test removes.
struct KeychainEncryptionPasswordStoreTests {
    @Test func savesOnceAndNeverReplaces() async throws {
        let store = KeychainEncryptionPasswordStore(service: "se.frodlund.SvalbardTests.\(UUID().uuidString)")
        do {
            let before = try await store.load()
            #expect(before == nil)
            try await store.save(password)
            #expect(try await store.load() == password)
            await #expect(throws: KeychainError(status: errSecDuplicateItem)) {
                try await store.save("another long password")
            }
            #expect(try await store.load() == password)
        } catch {
            try? await store.remove()
            throw error
        }
        try await store.remove()
    }
}
