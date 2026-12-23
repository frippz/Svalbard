import Foundation
import Testing
@testable import Svalbard

private actor NoPassword: EncryptionPasswordStore {
    func load() -> String? { nil }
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
        #expect(await !library.save(Destination(id: UUID(), name: "NAS", kind: .folder(path: "/Volumes/NAS"))))
        #expect(library.failure?.message == DestinationError.onVolume.localizedDescription)
        #expect(library.destinations.isEmpty)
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
