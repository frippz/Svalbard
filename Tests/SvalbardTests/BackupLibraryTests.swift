import Foundation
import Testing
@testable import Svalbard

private actor NoPassword: EncryptionPasswordStore {
    func load() -> String? { nil }
    func save(_ password: String) {}
}

private actor SavedPassword: EncryptionPasswordStore {
    func load() -> String? { "the password" }
    func save(_ password: String) {}
}

private actor NoKey: S3AccessKeyStore {
    func savedID() -> String? { nil }
    func load() -> S3AccessKey? { nil }
    func save(_ key: S3AccessKey) {}
    func remove() {}
}

@MainActor
struct BackupLibraryTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")

    private func library() -> BackupLibrary {
        BackupLibrary(
            plans: BackupPlanStore(folder: folder.appending(path: "plans")),
            destinations: DestinationStore(folder: folder.appending(path: "destinations")),
            sets: BackupSets(
                store: BackupSetStore(folder: folder.appending(path: "sets")),
                passwords: NoPassword(), s3AccessKeys: NoKey(),
                restic: ResticRunner(executable: folder.appending(path: "missing"))),
            scheduler: nil)
    }

    @Test func savedPlansAndDestinationsLoadBackAndAPlanCanBeRenamed() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = library()
        var plan = BackupPlan(id: UUID(), name: " Photos ", folders: [])
        #expect(await first.save(plan))
        plan.name = "Pictures"
        plan.folders = ["/Users/me/Pictures"]
        #expect(await first.save(plan))
        #expect(await first.save(Destination(id: UUID(), name: "Disk", kind: .folder(path: "/Users/me/Backups"))))

        let again = library()
        await again.load()
        #expect(again.plans == [plan])
        #expect(again.destinations.map(\.name) == ["Disk"])
        #expect(again.hasS3AccessKey == false)
    }

    @Test func aPlanNeedsAName() async {
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = library()
        #expect(await !library.save(BackupPlan(id: UUID(), name: "  ", folders: [])))
        #expect(library.failure != nil)
        #expect(library.plans.isEmpty)
    }

    @Test func anUnusableDestinationIsNotSaved() async {
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = library()
        #expect(await !library.save(Destination(id: UUID(), name: "NAS", kind: .folder(path: "/Volumes"))))
        #expect(library.failure?.message == DestinationError.unsafeVolume.localizedDescription)
        #expect(await !library.save(Destination(id: UUID(), name: "Gone", kind: .folder(path: goneFolder))))
        #expect(library.failure?.message == "The disk “\(goneDisk)” is not connected. Connect it, then try again.")
        #expect(library.destinations.isEmpty)
    }

    @Test func aDestinationCanBeRenamedWhileItsDiskIsDisconnected() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: goneFolder))
        try DestinationStore(folder: folder.appending(path: "destinations")).save(destination)
        let library = library()
        await library.load()
        destination.name = "Backup Disk"
        #expect(await library.save(destination))
        #expect(library.destinations == [destination])
    }

    @Test func aUsedDestinationCanBeRenamedButNotMoved() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = library()
        var destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: "/Users/me/Backups"))
        #expect(await library.save(destination))
        try BackupSetStore(folder: folder.appending(path: "sets")).save(
            BackupSet(id: UUID(), planID: UUID(), destinationID: destination.id, repository: "/Users/me/Backups/x", repositoryID: "abc", storageClass: nil))
        await library.load()

        destination.name = "Backup Disk"
        #expect(await library.save(destination))
        destination.kind = .folder(path: "/Users/me/Elsewhere")
        #expect(await !library.save(destination))
        #expect(library.destinations.map(\.kind) == [.folder(path: "/Users/me/Backups")])
        #expect(library.destinations.map(\.name) == ["Backup Disk"])
    }

    private func saveBackupSet(of plan: UUID, at destination: Destination) throws {
        try BackupSetStore(folder: folder.appending(path: "sets")).save(
            BackupSet(id: UUID(), planID: plan, destinationID: destination.id, repository: "/Users/me/Backups/x", repositoryID: "abc", storageClass: nil))
    }

    @Test func anUnusedDestinationIsRemovedAndNothingStoredThere() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let stored = folder.appending(path: "stored"), file = stored.appending(path: "config")
        try FileManager.default.createDirectory(at: stored, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: file)
        let library = library()
        let destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: stored.path))
        #expect(await library.save(destination))
        #expect(library.usage(of: destination) == "Not used by any backup plan")
        #expect(library.removalProblem(of: destination) == nil)

        await library.remove(destination)
        #expect(library.failure == nil)
        #expect(library.destinations.isEmpty)
        let again = self.library()
        await again.load()
        #expect(again.destinations.isEmpty)
        #expect(try Data(contentsOf: file) == Data("kept".utf8))
    }

    @Test func aUsedDestinationIsNotRemovedAndSaysWhichPlansUseIt() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = library()
        let destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: "/Users/me/Backups"))
        let plan = BackupPlan(id: UUID(), name: "Photos", folders: [])
        #expect(await library.save(destination))
        #expect(await library.save(plan))
        // Saved after the library last read the files, which still decide.
        try saveBackupSet(of: plan.id, at: destination)
        await library.remove(destination)
        #expect(library.failure == library.removalProblem(of: destination))
        #expect(library.failure?.message.contains("Photos") == true)
        #expect(library.destinations == [destination])
        #expect(library.usage(of: destination) == "Used by Photos")

        try saveBackupSet(of: UUID(), at: destination)
        await library.load()
        #expect(library.planNames(using: destination) == ["an unknown backup plan", "Photos"])
    }

    @Test func noDestinationIsRemovedWhileABackupSetCannotBeRead() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let sets = folder.appending(path: "sets")
        try FileManager.default.createDirectory(at: sets, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: sets.appending(path: "broken.json"))
        let library = library()
        let destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: "/Users/me/Backups"))
        #expect(await library.save(destination))
        #expect(library.usage(of: destination) != "Not used by any backup plan")
        await library.remove(destination)
        #expect(library.failure?.message.contains("broken.json") == true)
        #expect(library.destinations == [destination])
    }

    @Test func aDestinationThatCannotBeRemovedIsKeptAndSaysSo() async throws {
        let destinations = folder.appending(path: "destinations")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destinations.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let library = library()
        let destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: "/Users/me/Backups"))
        #expect(await library.save(destination))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: destinations.path)
        await library.remove(destination)
        #expect(library.failure?.message.hasPrefix("The destination “Disk” was not removed.") == true)
        #expect(library.destinations == [destination])
    }

    @Test(.timeLimit(.minutes(1)))
    func aDestinationIsKeptWhileABackupSetIsCreatedThereAndRemovedAfterStopping() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let stored = folder.appending(path: "stored"), stub = folder.appending(path: "restic")
        try FileManager.default.createDirectory(at: stored, withIntermediateDirectories: true)
        try Data("""
            #!/bin/sh
            touch '\(folder.path)/running'
            while [ ! -e '\(folder.path)/go' ]; do sleep 0.05; done
            echo '{"message_type":"initialized","id":"abc","repository":"/r"}'
            """.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let plans = BackupPlanStore(folder: folder.appending(path: "plans"))
        let destinations = DestinationStore(folder: folder.appending(path: "destinations"))
        let sets = BackupSets(
            store: BackupSetStore(folder: folder.appending(path: "sets")),
            passwords: SavedPassword(), s3AccessKeys: NoKey(), restic: ResticRunner(executable: stub))
        let scheduler = BackupScheduler(
            operations: OperationRunner(store: OperationStore(folder: folder.appending(path: "operations")), repositories: sets.repository(at:)),
            sets: sets.store, plans: plans, destinations: destinations, lastBackups: LastBackupStore(folder: folder.appending(path: "last")))
        await scheduler.start()
        let library = BackupLibrary(plans: plans, destinations: destinations, sets: sets, scheduler: scheduler)
        let plan = BackupPlan(id: UUID(), name: "Photos", folders: ["/Users/me/Pictures"])
        let destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: stored.path))
        #expect(await library.save(plan))
        #expect(await library.save(destination))

        let creating = Task { await library.createBackupSet(plan: plan, destination: destination, storageClass: nil, newPassword: nil) }
        while !FileManager.default.fileExists(atPath: folder.appending(path: "running").path) { try await Task.sleep(for: .milliseconds(20)) }
        await library.remove(destination)
        #expect(library.failure?.title == "“Disk” Can’t Be Removed")
        #expect(library.destinations == [destination])
        library.failure = nil
        try Data().write(to: folder.appending(path: "go"))
        await creating.value
        #expect(library.failure == nil)

        let set = try #require(library.backupSets.first)
        await library.stopBackingUp(set)
        #expect(library.failure == nil)
        #expect(library.backupSets.isEmpty)
        #expect(library.removalProblem(of: destination) == nil)
        await library.remove(destination)
        #expect(library.destinations.isEmpty)

        // As when the Keychain asked before the destination was removed.
        await library.createBackupSet(plan: plan, destination: destination, storageClass: nil, newPassword: nil)
        #expect(library.failure?.message.contains("was removed") == true)
        #expect(library.backupSets.isEmpty)
    }

    @Test func unreadableFilesAreReported() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let plans = folder.appending(path: "plans")
        try FileManager.default.createDirectory(at: plans, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: plans.appending(path: "broken.json"))
        let library = library()
        await library.load()
        #expect(library.unreadablePlans.map(\.lastPathComponent) == ["broken.json"])
    }

    @Test func aFailedCreateIsShownAndSavesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = library()
        let plan = BackupPlan(id: UUID(), name: "Photos", folders: ["/Users/me/Pictures"])
        let destination = Destination(id: UUID(), name: "S3", kind: .s3(region: "eu-north-1", bucket: "bucket", path: ""))
        #expect(await library.save(destination))
        await library.createBackupSet(plan: plan, destination: destination, storageClass: .standard, newPassword: nil)
        #expect(library.failure == .init(message: BackupSetError.noS3AccessKey.localizedDescription, opensSettings: true))
        #expect(library.backupSets.isEmpty)
        #expect(!library.isCreating)
    }
}

@MainActor
struct PasswordEntryTests {
    @Test func theSameLettersInOtherBytesAreNotTheSamePassword() {
        let entry = PasswordEntry()
        entry.copySaved = true
        entry.password = "long enough \u{e5}"
        entry.confirmation = "long enough a\u{30a}"
        #expect(entry.newPassword == nil)
        entry.confirmation = entry.password
        #expect(entry.newPassword != nil)
    }

    @Test(arguments: [
        ("correct horse battery", "correct horse battery", true, true),
        ("correct horse battery", "correct horse battery!", true, false),
        ("elevenchars", "elevenchars", true, false),
        ("correct horse battery", "correct horse battery", false, false),
    ])
    func canCreateOnlyWhenAllHold(_ password: String, _ confirmation: String, _ copySaved: Bool, _ canCreate: Bool) {
        let entry = PasswordEntry()
        entry.password = password
        entry.confirmation = confirmation
        entry.copySaved = copySaved
        #expect((entry.newPassword != nil) == canCreate)
        #expect((entry.problem == nil) == canCreate)
        entry.clear()
        #expect(entry.password.isEmpty && entry.confirmation.isEmpty && !entry.copySaved)
    }

    @Test func aShortPasswordSaysHowManyCharactersAreMissing() {
        let entry = PasswordEntry()
        entry.password = "ninechars"
        #expect(entry.problem == "Use at least 12 characters: 3 more.")
    }
}
