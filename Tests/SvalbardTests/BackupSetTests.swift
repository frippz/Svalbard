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
    let plan = BackupPlan(id: UUID(), name: "Documents", folders: ["/Users/me/Documents"])
    let destination: Destination

    init(folder: URL, savedPassword: String? = nil, s3Key: S3AccessKey? = nil, keychainError: (any Error)? = nil, restic: ResticRunner = ResticRunner()) {
        self.folder = folder
        passwords = FakePasswords(saved: savedPassword, error: keychainError)
        sets = BackupSets(
            store: BackupSetStore(folder: folder.appending(path: "sets")),
            passwords: passwords, s3AccessKeys: FakeKeys(s3Key), restic: restic)
        let disk = folder.appending(path: "destination")
        try? FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: disk.path))
    }

    var destinationFolder: URL { folder.appending(path: "destination") }
    var savedSets: [BackupSet] { sets.store.loadAll().items }
    var destinationIsEmpty: Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: destinationFolder.path).isEmpty) ?? true
    }

    func create(_ plan: BackupPlan? = nil, at destination: Destination? = nil, storageClass: S3StorageClass? = nil, newPassword: BackupSets.NewPassword?, id: UUID = UUID()) async throws -> BackupSet {
        try await sets.create(plan: plan ?? self.plan, destination: destination ?? self.destination, storageClass: storageClass, newPassword: newPassword, id: id)
    }

    /// restic itself, not Svalbard, reads the repository's ID.
    func configID(of repository: String, password: String = password) throws -> String {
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
            let id = UUID()
            let made = try await setup.create(newPassword: newPassword, id: id)

            let expected = setup.destinationFolder.appending(path: "Documents-\(id.uuidString.prefix(8).lowercased())").path
            #expect(made.repository == expected)
            #expect(made.repositoryID == (try setup.configID(of: expected)))
            #expect(made.planID == setup.plan.id)
            #expect(made.destinationID == setup.destination.id)
            #expect(setup.savedSets == [made])
            #expect(await setup.passwords.saved == password)
            let file = try String(contentsOf: setup.sets.store.folder.appending(path: "\(made.id.uuidString).json"), encoding: .utf8)
            #expect(!file.contains(password))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func eachPlanGetsItsOwnRepositoryAndOnlyOneSetPerDestination() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder, savedPassword: password)
            let first = try await setup.create(newPassword: nil)
            let other = BackupPlan(id: UUID(), name: "Documents", folders: ["/Users/me/Pictures"])
            let second = try await setup.create(other, newPassword: nil)
            #expect(first.repository != second.repository)
            #expect(try FileManager.default.contentsOfDirectory(atPath: setup.destinationFolder.path).count == 2)

            // Refused before restic: it would otherwise make a third folder.
            await #expect(throws: BackupSetError.alreadyExists) {
                try await setup.create(newPassword: nil)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: setup.destinationFolder.path).count == 2)
            #expect(Set(setup.savedSets.map(\.id)) == [first.id, second.id])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anExistingRepositoryIsNeverOverwritten() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder)
            let id = UUID()
            let first = try await setup.create(newPassword: newPassword, id: id)
            let config = URL(filePath: first.repository).appending(path: "config")
            let before = try Data(contentsOf: config)

            // Another plan of the same name, given the same ID, reaches the
            // same folder.
            let twin = BackupPlan(id: UUID(), name: "Documents", folders: ["/b"])
            await #expect {
                try await setup.create(twin, newPassword: nil, id: id)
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
                try await setup.create(newPassword: new)
            }
            #expect(await setup.passwords.saved == nil)
            #expect(setup.destinationIsEmpty)
            #expect(setup.savedSets.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func laterBackupSetsUseTheSavedPasswordAndRefuseAnother() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder, savedPassword: password)
            await #expect(throws: BackupSetError.passwordAlreadySaved) {
                try await setup.create(newPassword: .init(password: "another long password", copySaved: true))
            }
            #expect(setup.destinationIsEmpty)

            let made = try await setup.create(newPassword: nil)
            #expect(try setup.configID(of: made.repository, password: password).count == 64)
            #expect(await setup.passwords.saved == password)
        }
    }

    /// The region is given, so a missing bucket is made there.
    @Test(.timeLimit(.minutes(1)), arguments: [
        (S3StorageClass.standard, "STANDARD"), (.standardIA, "STANDARD_IA"),
        (.oneZoneIA, "ONEZONE_IA"), (.glacierInstantRetrieval, "GLACIER_IR"),
        (.glacierDeepArchive, "DEEP_ARCHIVE"),
    ])
    func initGivesAnS3DestinationsRegionAndTheClassThatIsSaved(_ storageClass: S3StorageClass, _ name: String) async throws {
        try await withFolder { folder in
            let stub = folder.appending(path: "stub")
            try Data(#"""
                #!/bin/sh
                printf '%s\n' "$@" >'\#(folder.path)/arguments'
                echo '{"message_type":"initialized","id":"abc","repository":"r"}'
                """#.utf8).write(to: stub)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
            let setup = Setup(folder: folder, savedPassword: password, s3Key: key, restic: ResticRunner(executable: stub))
            let s3 = Destination(id: UUID(), name: "S3", kind: .s3(region: "eu-north-1", bucket: "bucket", path: ""))

            let made = try await setup.create(at: s3, storageClass: storageClass, newPassword: nil)
            #expect(made.storageClass == storageClass)
            #expect(setup.savedSets == [made])
            let arguments = try String(contentsOf: folder.appending(path: "arguments"), encoding: .utf8).split(separator: "\n").map(String.init)
            #expect(arguments.contains("init"))
            #expect(arguments.contains(["-o", "s3.region=eu-north-1", "-o", "s3.storage-class=\(name)"]))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aFolderHasNoStorageClass() async throws {
        let folder = Destination(id: UUID(), name: "Disk", kind: .folder(path: "/Users/me/Backups"))
        #expect(BackupSets.initCommand(at: folder, storageClass: nil) == ResticCommand(name: "init", arguments: ["--no-cache"]))
        try await withFolder { folder in
            let setup = Setup(folder: folder, savedPassword: password)
            let made = try await setup.create(storageClass: .standardIA, newPassword: nil)
            #expect(made.storageClass == nil)
        }
    }

    @Test(arguments: [
        ("Fatal: create repository at s3:x failed: client.MakeBucket: Access Denied.", true),
        ("Fatal: unable to save config: The specified bucket does not exist.", true),
        ("Save(<config/0000000000>) returned error: NoSuchBucket", true),
        ("Fatal: config file already exists", false),
    ])
    func aMissingOrRefusedBucketGetsAHint(_ reason: String, _ hinted: Bool) {
        let s3 = Destination(id: UUID(), name: "S3", kind: .s3(region: "eu-north-1", bucket: "bucket", path: ""))
        #expect(BackupSets.initFailure(reason: reason, at: s3) == (hinted ? .bucketUnavailable(reason: reason) : .initFailed(reason: reason)))
        let folder = Destination(id: UUID(), name: "Disk", kind: .folder(path: "/Users/me/Backups"))
        #expect(BackupSets.initFailure(reason: reason, at: folder) == .initFailed(reason: reason))
    }

    /// restic that cannot start, so any other error shows it never ran.
    @Test(arguments: [
        (Destination.Kind.s3(region: "eu-north-1", bucket: "bucket", path: "svalbard"), BackupSetError.noS3AccessKey),
        (.folder(path: "relative/folder"), .destination(.notAbsolute)),
        (.folder(path: goneFolder), .destination(.diskNotConnected(name: goneDisk))),
        (.folder(path: "/does/not/exist"), .destination(.missingFolder)),
        (.s3(region: "", bucket: "bucket", path: ""), .destination(.noRegion)),
        (.s3(region: "eu-north-1", bucket: "", path: ""), .destination(.noBucket)),
    ])
    func unusableDestinationsAreRefusedBeforeResticRuns(_ kind: Destination.Kind, _ expected: BackupSetError) async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder, savedPassword: password, restic: ResticRunner(executable: folder.appending(path: "missing")))
            await #expect(throws: expected) {
                try await setup.create(at: Destination(id: UUID(), name: "Somewhere", kind: kind), newPassword: nil)
            }
            #expect(setup.savedSets.isEmpty)
        }
    }

    @Test func aLinkToVolumesIsRefusedBeforeResticRuns() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder, savedPassword: password, restic: ResticRunner(executable: folder.appending(path: "missing")))
            let link = folder.appending(path: "NAS")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/Volumes")
            await #expect(throws: BackupSetError.destination(.unsafeVolume)) {
                try await setup.create(at: Destination(id: UUID(), name: "NAS", kind: .folder(path: link.path)), newPassword: nil)
            }
            #expect(setup.savedSets.isEmpty)
        }
    }

    @Test func aPlanWithoutFoldersIsRefusedBeforeResticRuns() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder, savedPassword: password, restic: ResticRunner(executable: folder.appending(path: "missing")))
            await #expect(throws: BackupSetError.noFolders) {
                try await setup.create(BackupPlan(id: UUID(), name: "Empty", folders: []), newPassword: nil)
            }
            #expect(setup.destinationIsEmpty)
        }
    }

    @Test func aKeychainFailureStopsBeforeRestic() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder, keychainError: KeychainError(status: errSecAuthFailed))
            await #expect(throws: BackupSetError.keychain(reason: KeychainError(status: errSecAuthFailed).reason)) {
                try await setup.create(newPassword: newPassword)
            }
            #expect(setup.destinationIsEmpty)
            #expect(setup.savedSets.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aRepositoryThatCannotBeRecordedIsNamed() async throws {
        try await withFolder { folder in
            let setup = Setup(folder: folder)
            // A file where the backup sets' folder would go.
            try Data().write(to: setup.sets.store.folder)
            let id = UUID()
            let expected = setup.destinationFolder.appending(path: "Documents-\(id.uuidString.prefix(8).lowercased())").path
            await #expect {
                try await setup.create(newPassword: newPassword, id: id)
            } throws: { error in
                guard case BackupSetError.notSaved(let repository, _) = error else { return false }
                return repository == expected && error.localizedDescription.contains(expected)
            }
            #expect(FileManager.default.fileExists(atPath: expected))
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
            let id = UUID()
            let expected = setup.destinationFolder.appending(path: "Documents-\(id.uuidString.prefix(8).lowercased())").path
            await #expect(throws: BackupSetError.notSaved(repository: expected, reason: "restic did not report the repository's ID.")) {
                try await setup.create(newPassword: nil, id: id)
            }
            #expect(setup.savedSets.isEmpty)
        }
    }
}

struct RepositoryNameTests {
    @Test(arguments: [
        ("Documents", "Documents-"),
        ("My Photos/2024: raw", "My-Photos-2024-raw-"),
        (".hidden", "hidden-"),
        ("../..", "backup-"),
        ("Bilder från Åre", "Bilder-från-Åre-"),
    ])
    func isSafeForAFolderAndEndsWithTheSetsID(_ planName: String, _ start: String) {
        let id = UUID()
        let name = BackupSets.repositoryName(plan: BackupPlan(id: UUID(), name: planName, folders: []), backupSet: id)
        #expect(name == start + id.uuidString.prefix(8).lowercased())
    }

    @Test func aLongNameIsShortened() {
        let name = BackupSets.repositoryName(plan: BackupPlan(id: UUID(), name: String(repeating: "a", count: 39) + " b", folders: []), backupSet: UUID())
        #expect(name.hasPrefix(String(repeating: "a", count: 39) + "-"))
        #expect(!name.contains("--"))
        #expect(name.count == 39 + 1 + 8)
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

struct SavedStorageClassTests {
    private func load(_ storageClass: String) throws -> BackupSet {
        let json = """
            {"destinationID":"\(UUID())","id":"\(UUID())","planID":"\(UUID())","repository":"/r","repositoryID":"abc"\(storageClass)}
            """
        return try JSONDecoder().decode(BackupSet.self, from: Data(json.utf8))
    }

    @Test func aBackupSetWithoutAClassIsStandardOnS3AndHasNoneInAFolder() throws {
        let set = try load("")
        let s3 = Destination(id: UUID(), name: "S3", kind: .s3(region: "eu-north-1", bucket: "bucket", path: ""))
        #expect(s3.storageClass(set.storageClass) == .standard)
        #expect(s3.resticOptions(set.storageClass) == ["-o", "s3.region=eu-north-1", "-o", "s3.storage-class=STANDARD"])
        let folder = Destination(id: UUID(), name: "Disk", kind: .folder(path: "/Users/me/Backups"))
        #expect(folder.storageClass(set.storageClass) == nil)
        #expect(folder.resticOptions(set.storageClass).isEmpty)
    }

    @Test func aSavedClassLoadsBackAndAnUnknownOneIsNeverTakenForAnother() throws {
        let set = try load(#","storageClass":"GLACIER_IR""#)
        #expect(set.storageClass == .glacierInstantRetrieval)
        #expect(throws: DecodingError.self) { try load(#","storageClass":"FUTURE""#) }
    }
}

struct BackupSetStoreTests {
    @Test func savesAndLoadsAndReportsWhatItCannotRead() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BackupSetStore(folder: folder)
        let set = BackupSet(id: UUID(), planID: UUID(), destinationID: UUID(), repository: "/r", repositoryID: "abc", storageClass: nil)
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
