import Foundation
import Testing
@testable import Svalbard

private func withFolder(isolation: isolated (any Actor)? = #isolation, _ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

struct SnapshotMessageTests {
    private func message(_ line: String, _ command: String) -> ResticMessage? {
        ResticMessage(line: Data(line.utf8), from: ResticCommand(name: command))
    }

    /// 2026-12-22 05:18:27 UTC, with as many digits as restic may write.
    @Test(arguments: ["2026-12-22T06:18:27+01:00", "2026-12-22T06:18:27.76101+01:00", "2026-12-22T05:18:27.123456789Z"])
    func snapshotsAreReadWhateverTheirTimesDigits(time: String) {
        let line = #"[{"time":"\#(time)","tree":"t","paths":["/a"],"id":"abc","short_id":"a"}]"#
        #expect(message(line, "snapshots") == .snapshots([Snapshot(id: "abc", time: Date(timeIntervalSince1970: 1_797_916_707), paths: ["/a"])]))
        #expect(message(line, "backup") == nil)
    }

    @Test func anItemIsReadWithoutASizeOrTime() throws {
        guard case .item(let file) = message(#"{"name":"a","type":"file","path":"/x/a","message_type":"node"}"#, "ls"),
              case .item(let folder) = message(#"{"name":"b","type":"dir","path":"/x/b","mtime":"2026-12-22T05:18:27Z","message_type":"node"}"#, "ls")
        else {
            Issue.record("not read as items")
            return
        }
        #expect(file.size == nil && file.modified == nil && !file.isFolder)
        #expect(folder.size == nil && folder.isFolder && folder.modified == Date(timeIntervalSince1970: 1_797_916_707))
    }

    @Test func aRestoresProgressAndErrorsAreRead() {
        #expect(message(#"{"message_type":"status","seconds_elapsed":1,"percent_done":0.5,"total_files":13,"files_restored":2,"total_bytes":200,"bytes_restored":100}"#, "restore")
            == .restoreStatus(RestoreStatus(totalFiles: 13, filesRestored: 2, totalBytes: 200, bytesRestored: 100)))
        #expect(message(#"{"message_type":"error","error":{"message":"nonce is invalid"},"during":"restore","item":"/a"}"#, "restore")
            == .error(BackupError(item: "/a", message: "nonce is invalid")))
        #expect(RestoreStatus(totalBytes: 200, bytesRestored: 100).fraction == 0.5)
        #expect(RestoreStatus().fraction == nil)
    }

    @Test(arguments: [
        (["/Users/me/Documents"], "/Users/me"),
        (["/Users/me/Documents", "/Users/me/Pictures/2024"], "/Users/me"),
        (["/Users/me/a", "/opt/b"], "/"),
        (["/"], "/"),
        ([], "/"),
    ])
    func browsingStartsWhereEverythingBackedUpIsBelow(paths: [String], start: String) {
        #expect(Snapshot(id: "a", time: .now, paths: paths).startFolder == start)
    }
}

/// The bundled restic, on repositories in a temporary folder.
struct SnapshotReaderTests {
    private let destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: "/unused"))
    private let password = "disposable"

    private func backupSet(_ repository: String) -> BackupSet {
        BackupSet(id: UUID(), planID: UUID(), destinationID: destination.id, repository: repository, repositoryID: "abc", storageClass: nil)
    }

    private func reader(password: String = "disposable") -> SnapshotReader {
        SnapshotReader(repositories: { ResticRepository(location: $0, password: password) }, options: ["--no-cache"])
    }

    private func restic(_ name: String, _ arguments: [String] = [], in repository: String) async throws {
        let result = await ResticRunner().run(
            ResticCommand(name: name, arguments: ["--no-cache"] + arguments), in: ResticRepository(location: repository, password: password))
        try #require(result.outcome == .finished, "\(result.errorText)")
    }

    @Test func listingAsksForNoLock() async throws {
        try await withFolder { folder in
            let stub = folder.appending(path: "restic")
            try Data("#!/bin/sh\nprintf '%s\\n' \"$@\" >'\(folder.path)/arguments'\necho '[]'\n".utf8).write(to: stub)
            chmod(stub.path, 0o755)
            let reader = SnapshotReader(
                restic: ResticRunner(executable: stub), repositories: { ResticRepository(location: $0, password: "disposable") })
            _ = try await reader.snapshots(of: backupSet("/r"), at: destination)
            let arguments = try String(contentsOf: folder.appending(path: "arguments"), encoding: .utf8)
            #expect(arguments == "snapshots\n--json\n--no-lock\n")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func listsSnapshotsNewestFirstAndOneFolderAtATimeAndChangesNothing() async throws {
        try await withFolder { folder in
            // /var is a link, which restic would name otherwise.
            let folder = URL(filePath: folder.path.replacing(#/^\/var/#, with: "/private/var"))
            let set = backupSet(folder.appending(path: "repository").path)
            try await restic("init", in: set.repository)
            #expect(try await reader().snapshots(of: set, at: destination).isEmpty)

            // Composed and decomposed names, whose bytes restic compares.
            let source = folder.appending(path: "files").path
            let inner = source + "/\u{e5}\u{e4}"
            for path in [source, inner, inner + "/sub"] { try #require(mkdir(path, 0o755) == 0) }
            for name in ["/\u{f6}.txt", "/o\u{308}2.txt", "/sub/deep"] {
                try #require(FileManager.default.createFile(atPath: inner + name, contents: Data("hello".utf8)))
            }
            try await restic("backup", ["--", source], in: set.repository)
            try await Task.sleep(for: .seconds(1.1))
            try await restic("backup", ["--", source], in: set.repository)

            let before = try FileManager.default.subpathsOfDirectory(atPath: set.repository).sorted()
            let snapshots = try await reader().snapshots(of: set, at: destination)
            #expect(snapshots.count == 2)
            #expect(snapshots[0].time > snapshots[1].time)
            #expect(snapshots[0].paths == [source])
            #expect(snapshots[0].startFolder == folder.path)

            let top = try await reader().items(in: folder.path, of: snapshots[0], in: set, at: destination)
            #expect(top.map(\.name) == ["files"])
            let root = try await reader().items(in: "/", of: snapshots[0], in: set, at: destination)
            #expect(root.map(\.name) == ["private"])
            let folders = try await reader().items(in: source, of: snapshots[0], in: set, at: destination)
            let path = try #require(folders.first?.path)
            let items = try await reader().items(in: path, of: snapshots[0], in: set, at: destination)
            #expect(items.count == 3)
            #expect(items.filter(\.isFolder).map(\.name) == ["sub"])
            #expect(items.filter { !$0.isFolder }.allSatisfy { $0.size == 5 && $0.modified != nil })
            #expect(try FileManager.default.subpathsOfDirectory(atPath: set.repository).sorted() == before)
        }
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func anotherFolderOrSnapshotClearsTheSelection() async throws {
        try await withFolder { folder in
            let set = backupSet(folder.appending(path: "repository").path)
            let inner = folder.appending(path: "files/inner")
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            try Data("hello".utf8).write(to: inner.appending(path: "a"))
            try await restic("init", in: set.repository)
            try await restic("backup", ["--", folder.appending(path: "files").path], in: set.repository)

            let browser = SnapshotBrowser(backupSet: set, destination: destination, reader: reader())
            await browser.loadSnapshots()
            await browser.loadItems()
            let start = try #require(browser.place)
            guard case .loaded(let items) = browser.items, let files = items.first else {
                Issue.record("nothing listed")
                return
            }
            browser.selection = [files.id]
            #expect(browser.selectedItems == [files])
            browser.open(files)
            #expect(browser.selection.isEmpty && browser.selectedItems.isEmpty)
            await browser.loadItems()
            guard case .loaded(let below) = browser.items else {
                Issue.record("nothing listed")
                return
            }
            #expect(below.map(\.name) == ["inner"])
            browser.selection = [below[0].id]
            browser.openEnclosingFolder()
            #expect(browser.place == start && browser.selection.isEmpty)
            await browser.loadItems()
            browser.selection = [files.id]
            browser.open(start.snapshot)
            #expect(browser.selection.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailedListingSaysWhatToDo() async throws {
        try await withFolder { folder in
            let set = backupSet(folder.appending(path: "repository").path)
            await #expect { try await reader().snapshots(of: set, at: destination) } throws: {
                $0.localizedDescription.contains("Check that the destination is connected")
            }
            try await restic("init", in: set.repository)
            await #expect { try await reader(password: "other").snapshots(of: set, at: destination) } throws: {
                $0.localizedDescription.contains("password")
            }
        }
    }
}
