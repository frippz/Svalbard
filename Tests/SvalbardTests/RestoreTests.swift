import Foundation
import Synchronization
import Testing
@testable import Svalbard

private let destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: "/unused"))

struct RestoreCommandTests {
    @Test func namesWithPatternCharactersAreEscapedAndVerifyIsAlwaysOn() {
        let command = Restore.command(["a*b?[c]", #"d\e"#, "!f, g"], in: "/x/y", of: "abc", to: "/t", options: ["-o", "s3.region=eu-north-1"])
        #expect(command == ResticCommand(name: "restore", arguments: [
            "-o", "s3.region=eu-north-1", "--verify", "--target", "/t",
            "--include", #"/a\*b\?\[c]"#, "--include", #"/d\\e"#, "--include", "/!f, g",
            "--", "abc:/x/y",
        ]))
    }

    /// Its backup set was removed, so only the folder itself can tell.
    @Test func nothingIsRestoredIntoAKeptRepository() async throws {
        try await withSetup { setup in
            let kept = setup.folder.appending(path: "kept"), inner = kept.appending(path: "data/00")
            for name in ["data/00", "index", "keys", "locks", "snapshots"] {
                try FileManager.default.createDirectory(at: kept.appending(path: name), withIntermediateDirectories: true)
            }
            try Data().write(to: kept.appending(path: "config"))
            let item = try JSONDecoder().decode(SnapshotItem.self, from: Data(#"{"name":"a","path":"/x/a","type":"file"}"#.utf8))
            let destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: "/unused"))
            let set = BackupSet(id: UUID(), planID: UUID(), destinationID: destination.id, repository: "/r", repositoryID: "abc", storageClass: nil)
            let runner = setup.runner()
            for parent in [kept, inner] {
                await #expect(throws: Restorer.Failure.self) {
                    try await Restorer(operations: runner, sets: setup.sets).restore(
                        [item], in: "/x", of: Snapshot(id: "abc", time: .now, paths: ["/x"]), from: set, plan: "Plan", at: destination, to: parent)
                }
            }
            #expect(await runner.all().isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: inner.path).isEmpty)
        }
    }

    /// A restore writes too: docs/backup-runner.md#s3-storage-classes.
    @Test(arguments: S3StorageClass.allCases)
    func aRestoreFromS3GetsItsBackupSetsStorageClass(_ storageClass: S3StorageClass) async throws {
        try await withSetup { setup in
            let s3 = Destination(id: UUID(), name: "S3", kind: .s3(region: "eu-north-1", bucket: "bucket", path: ""))
            let set = BackupSet(id: UUID(), planID: UUID(), destinationID: s3.id, repository: "s3:x/bucket/r", repositoryID: "abc", storageClass: storageClass)
            let item = try JSONDecoder().decode(SnapshotItem.self, from: Data(#"{"name":"a","path":"/x/a","type":"file"}"#.utf8))
            // Not started, so the operation stays as it was added.
            let runner = setup.runner()
            try await Restorer(operations: runner, sets: setup.sets).restore(
                [item], in: "/x", of: Snapshot(id: "abc", time: .now, paths: ["/x"]), from: set, plan: "Plan", at: s3, to: setup.chosen, tier: .standard)
            let operation = try #require(await runner.all().first)
            #expect(operation.command.name == "restore")
            #expect(operation.command.arguments.starts(with: ["-o", "s3.region=eu-north-1", "-o", "s3.storage-class=\(storageClass.rawValue)", storageClass.needsRetrieval ? "-o" : "--verify"]))
            // Any other class ignores the tier.
            #expect(operation.command.retrieves == storageClass.needsRetrieval)
            #expect(operation.isArchiveRestore == storageClass.needsRetrieval)
        }
    }

    @Test func theFolderIsNamedAfterThePlanWithoutAPath() {
        let name = Restorer.folderName(plan: "../My: files", time: .now)
        #expect(name.hasPrefix("-My- files restored from 20"))
        #expect(!name.contains("/") && !name.contains(":"))
        #expect(Restorer.folderName(plan: "...", time: .now).hasPrefix("Files restored from"))
    }
}

/// Restores with the bundled restic, or a script in its place, in a folder of
/// its own.
private final class Setup: Sendable {
    let folder: URL
    let store: OperationStore
    let sets: BackupSetStore
    let set: BackupSet
    private let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    private let shown = Mutex<[MenuBarStatus.Problem]>([])

    init(_ folder: URL) throws {
        self.folder = folder
        store = OperationStore(folder: folder.appending(path: "operations"))
        sets = BackupSetStore(folder: folder.appending(path: "sets"))
        set = BackupSet(id: UUID(), planID: UUID(), destinationID: destination.id, repository: folder.path + "/repository", repositoryID: "abc", storageClass: nil)
        try sets.save(set)
        for url in [source, chosen] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    }

    var source: URL { folder.appending(path: "files") }
    var chosen: URL { folder.appending(path: "chosen") }
    var stub: URL { folder.appending(path: "restic") }
    var problems: [String] { shown.withLock { $0.map(\.title) } }
    func advance(minutes: Double) { clock.withLock { $0 += minutes * 60 } }

    func script(_ text: String) throws {
        try Data("#!/bin/sh\ncd '\(folder.path)'\n\(text)\n".utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
    }

    func runner(bundled: Bool = false) -> OperationRunner {
        OperationRunner(
            store: store,
            restic: bundled ? ResticRunner() : ResticRunner(executable: stub, gracePeriod: .seconds(5)),
            repositories: { ResticRepository(location: $0, password: "disposable") },
            now: { self.clock.withLock { $0 } },
            onProblems: { problems in self.shown.withLock { $0 = problems } })
    }

    func restic(_ name: String, _ arguments: [String] = []) async throws {
        let result = await ResticRunner().run(
            ResticCommand(name: name, arguments: ["--no-cache"] + arguments), in: ResticRepository(location: set.repository, password: "disposable"))
        try #require(result.outcome == .finished, "\(result.errorText)")
    }

    /// The source folder's snapshot, and the items in it.
    func backUp() async throws -> (Snapshot, String, [SnapshotItem]) {
        try await restic("init")
        try await restic("backup", ["--", source.path])
        let reader = SnapshotReader(repositories: { ResticRepository(location: $0, password: "disposable") }, options: ["--no-cache"])
        let snapshot = try #require(try await reader.snapshots(of: set, at: destination).first)
        let path = try #require(snapshot.paths.first)
        return (snapshot, path, try await reader.items(in: path, of: snapshot, in: set, at: destination))
    }

    /// Adds a restore of items that only a script in restic's place sees.
    @discardableResult
    func add(_ names: [String] = ["a"], to runner: OperationRunner) async throws -> ResticOperation.ID {
        let items = try names.map {
            try JSONDecoder().decode(SnapshotItem.self, from: Data(#"{"name":"\#($0)","path":"/x/\#($0)","type":"file"}"#.utf8))
        }
        return try await Restorer(operations: runner, sets: sets).restore(
            items, in: "/x", of: Snapshot(id: "abc", time: .now, paths: ["/x"]), from: set, plan: "Plan", at: destination, to: chosen)
    }

    func read(_ name: String) -> String { (try? String(contentsOf: folder.appending(path: name), encoding: .utf8)) ?? "" }

    func waitFor(_ name: String) async throws {
        while !FileManager.default.fileExists(atPath: folder.appending(path: name).path) {
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private func withSetup(_ body: (Setup) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(Setup(folder))
}

struct BundledResticRestoreTests {
    @Test(.timeLimit(.minutes(1)))
    func selectedItemsAreRestoredWithTheirContentsAndNothingElse() async throws {
        try await withSetup { setup in
            let odd = ["a*.txt", "q?.txt", "[x].txt", #"back\slash"#, "a,b", "!bang", " lead", "\u{e5}\u{e4}\u{f6}.txt", "o\u{308}.txt"]
            for name in odd + ["aX.txt", "qX.txt", "x.txt"] {
                try Data("contents of \(name)".utf8).write(to: setup.source.appending(path: name))
            }
            let inner = setup.source.appending(path: "\u{e5}/deep")
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            try Data("deep".utf8).write(to: inner.appending(path: "a*.txt"))
            try FileManager.default.createSymbolicLink(atPath: setup.source.path + "/link", withDestinationPath: "/nowhere-svalbard")
            let (snapshot, path, items) = try await setup.backUp()

            let runner = setup.runner(bundled: true)
            await runner.start()
            let restorer = Restorer(operations: runner, sets: setup.sets, options: ["--no-cache"])
            let left: Set = ["aX.txt", "qX.txt", "x.txt"]
            for _ in 1...2 {
                try await restorer.restore(items.filter { !left.contains($0.name) }, in: path, of: snapshot,
                                           from: setup.set, plan: "Plan", at: destination, to: setup.chosen)
            }
            await runner.idle()
            let restores = await runner.restores()
            #expect(restores.map(\.operation.state) == [.finished, .finished])
            // The second got a folder of its own.
            #expect(Set(restores.compactMap(\.operation.restore?.folder)).count == 2)
            let folder = try #require(restores.first?.operation.restore?.folder)
            let names = try FileManager.default.contentsOfDirectory(atPath: folder)
            #expect(names.count == odd.count + 2)
            #expect(left.isDisjoint(with: names))
            for name in odd {
                #expect(FileManager.default.contentsEqual(atPath: folder + "/" + name, andPath: setup.source.path + "/" + name), "\(name)")
            }
            #expect(FileManager.default.contentsEqual(atPath: folder + "/\u{e5}", andPath: setup.source.path + "/\u{e5}"))
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folder + "/link") == "/nowhere-svalbard")
            let locks = try FileManager.default.contentsOfDirectory(atPath: setup.set.repository + "/locks")
            #expect(locks.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func damagedDataFailsVisibly() async throws {
        try await withSetup { setup in
            try Data("contents".utf8).write(to: setup.source.appending(path: "a"))
            let (snapshot, path, items) = try await setup.backUp()
            let data = URL(filePath: setup.set.repository).appending(path: "data")
            for file in try FileManager.default.subpathsOfDirectory(atPath: data.path).map({ data.appending(path: $0) }) {
                guard var bytes = try? Data(contentsOf: file) else { continue }
                bytes.replaceSubrange(0..<min(20, bytes.count), with: Data(count: min(20, bytes.count)))
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                try bytes.write(to: file)
            }
            let runner = setup.runner(bundled: true)
            await runner.start()
            try await Restorer(operations: runner, sets: setup.sets, options: ["--no-cache"]).restore(
                items, in: path, of: snapshot, from: setup.set, plan: "Plan", at: destination, to: setup.chosen)
            await runner.idle()
            // Already told while it waits to be tried again.
            let waiting = try #require(await runner.restores().first?.operation)
            #expect(waiting.lastError != nil && waiting.nextRun != nil)
            for wait in [5.0, 15, 60] {
                setup.advance(minutes: wait)
                await runner.startDue()
                await runner.idle()
            }
            #expect(await runner.restores().first?.operation.state == .failed)
            #expect(setup.problems == ["Restore Failed"])
        }
    }
}

extension BundledResticRestoreTests {
    @Test(.timeLimit(.minutes(1)))
    func aLaterRunFinishesAReadOnlyFolder() async throws {
        try await withSetup { setup in
            let readOnly = setup.source.appending(path: "read-only")
            try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true)
            try Data("contents".utf8).write(to: readOnly.appending(path: "a"))
            chmod(readOnly.path, 0o555)
            defer { chmod(readOnly.path, 0o755) }
            let (snapshot, path, items) = try await setup.backUp()

            // One pack holds the file and one the folders. Without either,
            // the first run fails, and the next must finish.
            let data = URL(filePath: setup.set.repository).appending(path: "data")
            let packs = try FileManager.default.subpathsOfDirectory(atPath: data.path)
                .map { data.appending(path: $0) }.filter { !$0.hasDirectoryPath && (try? Data(contentsOf: $0)) != nil }
            #expect(packs.count == 2)
            let runner = setup.runner(bundled: true)
            await runner.start()
            for pack in packs {
                let away = setup.folder.appending(path: "away")
                try FileManager.default.moveItem(at: pack, to: away)
                let id = try await Restorer(operations: runner, sets: setup.sets, options: ["--no-cache"]).restore(
                    items, in: path, of: snapshot, from: setup.set, plan: "Plan", at: destination, to: setup.chosen)
                await runner.idle()
                try FileManager.default.moveItem(at: away, to: pack)
                #expect(await runner.restores().first { $0.id == id }?.operation.nextRun != nil)
                setup.advance(minutes: 5)
                await runner.startDue()
                await runner.idle()
                let ended = try #require(await runner.restores().first { $0.id == id }?.operation)
                #expect(ended.state == .finished, "\(ended.lastError?.summary ?? "")")
                let folder = try #require(ended.restore?.folder) + "/read-only"
                #expect(FileManager.default.contents(atPath: folder + "/a") == Data("contents".utf8))
                let permissions = try FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions] as? Int
                #expect(permissions == 0o555)
                chmod(folder, 0o755)
            }
        }
    }
}

struct RestoreOperationTests {
    @Test func aFailedRestoreNamesWhatIsMissingAndWhy() async throws {
        try await withSetup { setup in
            try setup.script(#"""
                for f in chosen/*; do touch "$f/a"; done
                for i in b c d e; do echo '{"message_type":"error","error":{"message":"disk full"},"during":"restore","item":"/'$i'"}' >&2; done
                echo broken >&2
                exit 1
                """#)
            let runner = setup.runner()
            await runner.start()
            try await setup.add(["a", "b", "c", "d", "e"], to: runner)
            await runner.idle()
            let summary = try #require(await runner.restores().first?.operation.lastError?.summary)
            #expect(summary == """
                Not restored: b, c, and 2 more items
                /b: disk full
                /c: disk full
                and 2 more items
                broken
                """)
        }
    }

    @Test func moreItemsThanACommandLineHoldsAreRefused() async throws {
        try await withSetup { setup in
            try setup.script("exit 0")
            await #expect(throws: Restorer.Failure.self) {
                try await setup.add((0..<20_000).map { "a name of about thirty chars \($0)" }, to: setup.runner())
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: setup.chosen.path).isEmpty)
            #expect(setup.store.loadAll().items.isEmpty)
        }
    }

    @Test func anOperationSavedBeforeRestoresExistedStillLoads() throws {
        let operation = ResticOperation(command: ResticCommand(name: "backup"), repository: "/r", savedAt: Date(timeIntervalSince1970: 0))
        let saved = try JSONEncoder().encode(operation)
        #expect(!String(decoding: saved, as: UTF8.self).contains("\"restore\""))
        #expect(try JSONDecoder().decode(ResticOperation.self, from: saved).restore == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRestoreWithoutEveryItemFailsAtOnce() async throws {
        try await withSetup { setup in
            try setup.script(#"echo run >>runs; for f in chosen/*; do touch "$f/a"; done"#)
            let runner = setup.runner()
            await runner.start()
            try await setup.add(["a", "b"], to: runner)
            await runner.idle()
            let ended = try #require(await runner.restores().first?.operation)
            #expect(ended.state == .failed)
            #expect(ended.lastError?.outcome == .notRestored)
            #expect(ended.problem?.detail.contains("Not restored: b") == true)
            #expect(setup.read("runs") == "run\n")
            #expect(setup.problems == ["Restore Failed"])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aRestoreGoesOnAfterARelaunchIntoTheSameFolderAndStaysListed() async throws {
        try await withSetup { setup in
            try setup.script("touch started; while :; do sleep 0.1; done")
            let first = setup.runner()
            await first.start()
            let id = try await setup.add(to: first)
            try await setup.waitFor("started")
            await first.stop()

            try setup.script(#"echo run >>runs; for f in chosen/*; do touch "$f/a"; done"#)
            for _ in 1...2 {
                let next = setup.runner()
                await next.start()
                await next.idle()
                #expect(await next.restores().map(\.operation.state) == [.finished])
                #expect(await next.restores().map(\.id) == [id])
            }
            #expect(setup.read("runs") == "run\n")
            #expect(try FileManager.default.contentsOfDirectory(atPath: setup.chosen.path).count == 1)
            #expect(!setup.store.loadAll().items.description.contains("disposable"))

            let last = setup.runner()
            await last.start()
            let folder = try #require(await last.restores().first?.operation.restore?.folder)
            try await last.removeRestore(id)
            #expect(await last.restores().isEmpty)
            #expect(setup.store.loadAll().items.isEmpty)
            #expect(FileManager.default.fileExists(atPath: folder + "/a"))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aFolderThatIsGoneIsNotMadeAgain() async throws {
        try await withSetup { setup in
            try setup.script("echo run >>runs; exit 1")
            let runner = setup.runner()
            await runner.start()
            try await setup.add(to: runner)
            await runner.idle()
            let folder = try #require(await runner.restores().first?.operation.restore?.folder)
            try FileManager.default.removeItem(atPath: folder)
            setup.advance(minutes: 5)
            await runner.startDue()
            await runner.idle()
            let ended = try #require(await runner.restores().first?.operation)
            #expect(ended.state == .failed)
            #expect(ended.lastError?.outcome == .restoreFolderMissing)
            #expect(ended.lastError?.summary == "Not restored: a\nThe folder to restore into no longer exists.")
            #expect(setup.read("runs") == "run\n")
            #expect(!FileManager.default.fileExists(atPath: folder))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelledRestoreKeepsItsFilesAndLetsTheNextOperationStart() async throws {
        try await withSetup { setup in
            try setup.script(#"[ "$1" = check ] && { touch checked; exit; }; for f in chosen/*; do touch "$f/part"; done; touch started; echo '{"message_type":"status","total_bytes":4,"bytes_restored":1}'; while :; do sleep 0.1; done"#)
            let runner = setup.runner()
            await runner.start()
            let id = try await setup.add(to: runner)
            try await setup.waitFor("started")
            while await runner.restores().first?.status?.fraction != 0.25 { try await Task.sleep(for: .milliseconds(20)) }
            #expect(await runner.restores().first?.isRunning == true)
            await #expect(throws: Never.self) { try await runner.removeRestore(id) }
            #expect(await runner.restores().count == 1)
            await runner.cancel(id)
            await runner.idle()
            let ended = try #require(await runner.restores().first)
            #expect(ended.operation.state == .cancelled && ended.status == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: ended.operation.restore?.folder ?? "") == ["part"])
            #expect(setup.problems.isEmpty)

            // Also when it is cancelled while it waits to be tried again.
            try setup.script(#"[ "$1" = check ] && { touch checked; exit; }; exit 1"#)
            let waiting = try await setup.add(to: runner)
            await runner.idle()
            setup.advance(minutes: 1)
            try await runner.add(ResticCommand(name: "check"), to: setup.set.repository)
            await runner.idle()
            #expect(!FileManager.default.fileExists(atPath: setup.folder.path + "/checked"))
            await runner.cancel(waiting)
            await runner.idle()
            #expect(FileManager.default.fileExists(atPath: setup.folder.path + "/checked"))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aPendingRestoreIsNotAPendingBackup() async throws {
        try await withSetup { setup in
            try setup.script("exit 1")
            let runner = setup.runner()
            await runner.start()
            try await setup.add(to: runner)
            await runner.idle()
            #expect(await runner.backups().isEmpty)
        }
    }

    @Test func aFolderInsideARepositoryIsRefused() async throws {
        try await withSetup { setup in
            let inside = URL(filePath: setup.set.repository).appending(path: "data")
            try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
            let link = setup.folder.appending(path: "link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: inside)
            let item = try JSONDecoder().decode(SnapshotItem.self, from: Data(#"{"name":"a","path":"/x/a","type":"file"}"#.utf8))
            for parent in [inside, link] {
                await #expect(throws: Restorer.Failure.self) {
                    try await Restorer(operations: setup.runner(), sets: setup.sets).restore(
                        [item], in: "/x", of: Snapshot(id: "abc", time: .now, paths: []), from: setup.set, plan: "Plan", at: destination, to: parent)
                }
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: inside.path).isEmpty)
        }
    }
}
