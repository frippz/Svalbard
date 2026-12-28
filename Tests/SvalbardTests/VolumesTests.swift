import Foundation
import Synchronization
import Testing
@testable import Svalbard

/// A disk that is never mounted.
let goneDisk = "Svalbard Gone \(UUID().uuidString)"
let goneFolder = "/Volumes/\(goneDisk)/Backups"

private func volumes(_ mounted: Volumes.Volume...) -> Volumes { Volumes { mounted } }

struct VolumesTests {
    @Test(arguments: [
        ("/Volumes/Backup/folder/repository", "Backup"),
        ("/Volumes/Backup", "Backup"),
        ("/volumes/Backup/folder", "Backup"),
        ("/Users/../Volumes/Backup/folder", "Backup"),
        ("/Volumes", nil),
        ("/Users/me/Volumes/Backup", nil),
        ("s3:s3.eu-north-1.amazonaws.com/Volumes/Backup", nil),
    ])
    func theDiskIsNamedInThePath(_ path: String, _ expected: String?) {
        #expect(Volumes.diskName(in: path) == expected)
    }

    @Test func onlyALocalVolumeWithThatMountPointIsTheDisk() {
        let location = "/Volumes/Backup/folder/repository"
        #expect(volumes(.init(mountPoint: "/Volumes/Backup", isLocal: true)).disconnectedDisk(of: location) == nil)
        #expect(volumes(.init(mountPoint: "/volumes/backup", isLocal: true)).disconnectedDisk(of: location) == nil)
        #expect(volumes(.init(mountPoint: "/Volumes/Backup", isLocal: false)).disconnectedDisk(of: location) == "Backup")
        #expect(volumes(.init(mountPoint: "/", isLocal: true), .init(mountPoint: "/Volumes/Backup 1", isLocal: true)).disconnectedDisk(of: location) == "Backup")
        #expect(volumes().disconnectedDisk(of: "/Users/me/Backups/repository") == nil)
        #expect(volumes().disconnectedDisk(of: "s3:s3.eu-north-1.amazonaws.com/bucket/x") == nil)
    }

    @Test func foldersOnTheStartupDiskAreAcceptedButNotLinksToVolumes() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = folder.appending(path: "NAS")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/Volumes")
        #expect(await Volumes.system.problem(ofFolder: folder.path) == nil)
        #expect(await Volumes.system.problem(ofFolder: NSHomeDirectory()) == nil)
        #expect(await Volumes.system.problem(ofFolder: folder.path + "/none") == .missingFolder)
        #expect(await Volumes.system.problem(ofFolder: link.path) == .unsafeVolume)
        #expect(await Volumes.system.problem(ofFolder: "/Volumes") == .unsafeVolume)
        #expect(await Volumes.system.problem(ofFolder: "/System/Volumes/Data/Volumes") == .unsafeVolume)
        #expect(await Volumes.system.problem(ofFolder: goneFolder) == .diskNotConnected(name: goneDisk))
    }
}

private actor SavedPassword: EncryptionPasswordStore {
    func load() -> String? { "correct horse battery" }
    func save(_ password: String) {}
}

private actor NoKey: S3AccessKeyStore {
    func savedID() -> String? { nil }
    func load() -> S3AccessKey? { nil }
    func save(_ key: S3AccessKey) {}
    func remove() {}
}

/// A disk image of the test's own, which macOS mounts in `/Volumes` as it
/// does an external disk.
private struct DiskImage {
    let name = "SvalbardTests-\(UUID().uuidString.prefix(8))"
    let file: URL
    var mountPoint: String { "/Volumes/" + name }

    init(in folder: URL) async throws {
        file = folder.appending(path: "disk.sparseimage")
        try await run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "200m", "-type", "SPARSE", "-fs", "APFS", "-volname", name, file.path])
    }

    /// Without a folder, macOS chooses the mount point as for any disk.
    func connect(at mountPoint: String? = nil) async throws {
        try await run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse"] + (mountPoint.map { ["-mountpoint", $0] } ?? []) + [file.path])
    }
    func disconnect(from mountPoint: String? = nil) async throws {
        try await run("/usr/sbin/diskutil", ["eject", "force", mountPoint ?? self.mountPoint])
    }

    @concurrent private func run(_ program: String, _ arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(program) \(arguments)")
    }
}

/// The bundled restic, on a disk image.
struct ExternalDiskTests {
    @Test(.timeLimit(.minutes(2)))
    func aDiskIsBackedUpToAndRestoredFromAndMissedWhenDisconnected() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        let source = folder.appending(path: "source"), restored = folder.appending(path: "restored")
        for url in [source, restored] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data((0..<100_000).map { _ in UInt8.random(in: 0...255) }).write(to: source.appending(path: "file"))

        let disk = try await DiskImage(in: folder)
        try await disk.connect()
        do {
            try await backUpDisconnectAndRestore(disk, folder: folder, source: source, restored: restored)
        } catch {
            try? await disk.disconnect()
            throw error
        }
        try await disk.disconnect()
    }

    /// The user owns such a mount point, so restic could go on writing into it.
    @Test(.timeLimit(.minutes(1)))
    func aDiskMountedOutsideVolumesIsRefused() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        let mountPoint = folder.appending(path: "mount")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = try await DiskImage(in: folder)
        #expect(await Volumes.system.problem(ofFolder: mountPoint.path) == nil)
        try await disk.connect(at: mountPoint.path)
        #expect(await Volumes.system.problem(ofFolder: mountPoint.path) == .unsafeVolume)
        try await disk.disconnect(from: mountPoint.path)
    }

    private func backUpDisconnectAndRestore(_ disk: DiskImage, folder: URL, source: URL, restored: URL) async throws {
        let backups = disk.mountPoint + "/Backups"
        try FileManager.default.createDirectory(atPath: backups, withIntermediateDirectories: false)
        #expect(await Volumes.system.problem(ofFolder: backups) == nil)
        // The same folder, as if a share were mounted there, or inside the disk.
        let mountPoint = disk.mountPoint
        #expect(await volumes(.init(mountPoint: mountPoint, isLocal: false)).problem(ofFolder: backups) == .unsafeVolume)
        #expect(await volumes(.init(mountPoint: mountPoint, isLocal: true), .init(mountPoint: backups, isLocal: false)).problem(ofFolder: backups) == .unsafeVolume)
        let link = folder.appending(path: "link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: backups)
        #expect(await Volumes.system.problem(ofFolder: link.path) == .unsafeVolume)
        let sets = BackupSets(store: BackupSetStore(folder: folder.appending(path: "sets")), passwords: SavedPassword(), s3AccessKeys: NoKey())
        let plan = BackupPlan(id: UUID(), name: "Source", folders: [source.path])
        let destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: backups))
        let set = try await sets.create(plan: plan, destination: destination, storageClass: nil, newPassword: nil)

        let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000)), ended = Mutex<[ResticOperation.State]>([])
        let runner = OperationRunner(
            store: OperationStore(folder: folder.appending(path: "operations")),
            repositories: { try await sets.repository(at: $0) },
            now: { clock.withLock { $0 } }, onEnded: { operation in ended.withLock { $0.append(operation.state) } })
        await runner.start()
        func backUp() async throws {
            var command = BackupScheduler.backupCommand(plan: plan, destination: destination, storageClass: nil)
            // Keeps restic out of the user's own cache.
            command.arguments.insert("--no-cache", at: 0)
            try await runner.add(command, to: set.repository, backupSet: set.id, confirmation: BackupConfirmation(repositoryID: set.repositoryID, resticOptions: []))
            await runner.idle()
        }
        try await backUp()
        #expect(ended.withLock { $0 } == [.finished])

        try await disk.disconnect()
        try await backUp()
        #expect(await runner.all().first?.lastError?.outcome == .diskNotConnected(name: disk.name))
        #expect(!FileManager.default.fileExists(atPath: disk.mountPoint))
        let reader = SnapshotReader(repositories: { try await sets.repository(at: $0) }, options: ["--no-cache"])
        let browsing = await #expect(throws: SnapshotReader.Failure.self) { try await reader.snapshots(of: set, at: destination) }
        #expect(browsing?.localizedDescription == "The disk “\(disk.name)” is not connected. No backup was changed. Connect it, then try again.")

        try await disk.connect()
        clock.withLock { $0 += 5 * 60 }
        await runner.startDue()
        await runner.idle()
        #expect(ended.withLock { $0 } == [.finished, .finished])

        let snapshots = try await reader.snapshots(of: set, at: destination)
        #expect(snapshots.count == 2)
        let snapshot = try #require(snapshots.first), path = try #require(snapshot.paths.first)
        let items = try await reader.items(in: path, of: snapshot, in: set, at: destination)
        try await Restorer(operations: runner, sets: sets.store, options: ["--no-cache"]).restore(
            items, in: path, of: snapshot, from: set, plan: "Source", at: destination, to: restored)
        await runner.idle()
        let target = try #require(await runner.restores().first?.operation.restore?.folder)
        #expect(FileManager.default.contentsEqual(atPath: target, andPath: source.path))
    }
}
