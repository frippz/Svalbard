import Foundation
import Synchronization
import Testing
@testable import Svalbard

private let backup = ResticCommand(name: "backup")
private let repository = ResticRepository(location: "/nowhere", password: "the password")

/// Collects the messages of a run, which arrive from two tasks.
private final class Messages: Sendable {
    private let all = Mutex<[ResticMessage]>([])
    var list: [ResticMessage] { all.withLock { $0 } }
    func add(_ message: ResticMessage) { all.withLock { $0.append(message) } }
}

/// A folder of its own for each test, removed after it.
private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    do { try await body(folder) } catch {
        try? FileManager.default.removeItem(at: folder)
        throw error
    }
    try FileManager.default.removeItem(at: folder)
}

/// A shell script in restic's place.
struct ResticRunnerStubTests {
    private func withStub(_ script: String, _ body: (ResticRunner, URL) async throws -> Void) async throws {
        try await withFolder { folder in
            let stub = folder.appending(path: "stub")
            try Data("#!/bin/sh\ncd '\(folder.path)'\n\(script)\n".utf8).write(to: stub)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
            try await body(ResticRunner(executable: stub, gracePeriod: .milliseconds(300)), folder)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func resticHasAProcessGroupOfItsOwn() async throws {
        try await withStub(#"[ "$(ps -o pgid= -p $$ | tr -d ' ')" = $$ ] && echo own >group"#) { runner, folder in
            _ = await runner.run(backup, in: repository)
            #expect(FileManager.default.fileExists(atPath: folder.path + "/group"))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func resticGetsOnlyTheListedEnvironmentAndNoSecretInItsArguments() async throws {
        setenv("AWS_PROFILE", "stray", 1)
        setenv("RESTIC_PASSWORD_COMMAND", "stray", 1)
        defer {
            unsetenv("AWS_PROFILE")
            unsetenv("RESTIC_PASSWORD_COMMAND")
        }
        // The shell itself adds PWD, SHLVL and _.
        try await withStub(#"env | grep -vE '^(PWD|OLDPWD|SHLVL|_)=' | sort >env; printf '%s\n' "$@" >arguments"#) { runner, folder in
            func read(_ name: String) throws -> String { try String(contentsOf: folder.appending(path: name), encoding: .utf8) }
            let command = ResticCommand(name: "backup", arguments: ["--tag", "a b"])
            var target = repository

            #expect(await runner.run(command, in: target).outcome == .finished)
            let arguments = try read("arguments"), environment = try read("env")
            #expect(arguments == "backup\n--json\n--tag\na b\n")
            #expect(environment == """
                HOME=\(NSHomeDirectory())
                PATH=/usr/bin:/bin:/usr/sbin:/sbin
                RESTIC_PASSWORD=the password
                RESTIC_REPOSITORY=/nowhere

                """)

            target.s3AccessKey = S3AccessKey(id: "AKIAEXAMPLEID", secret: "example/secret")
            _ = await runner.run(command, in: target)
            let withKey = try read("env")
            #expect(withKey.hasPrefix("AWS_ACCESS_KEY_ID=AKIAEXAMPLEID\nAWS_SECRET_ACCESS_KEY=example/secret\nHOME="))
        }
    }

    /// restic finds a file by its name's bytes, so å must arrive as it was
    /// given.
    @Test(.timeLimit(.minutes(1)))
    func argumentsAndThePasswordKeepTheirBytes() async throws {
        try await withStub(#"printf %s "$3" | xxd -p >argument; printf %s "$RESTIC_PASSWORD" | xxd -p >password"#) { runner, folder in
            func read(_ name: String) throws -> String { try String(contentsOf: folder.appending(path: name), encoding: .utf8) }
            var target = repository
            target.password = "\u{e5}"
            _ = await runner.run(ResticCommand(name: "ls", arguments: ["\u{e5}"]), in: target)
            let argument = try read("argument"), password = try read("password")
            #expect(argument == "c3a5\n")
            #expect(password == "c3a5\n")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func muchOutputOnBothStreamsDoesNotStallIt() async throws {
        // 200 kB on each, stderr first, then stdout.
        let script = #"""
            awk 'BEGIN { for (i = 0; i < 2000; i++) printf "%0100d\n", i }' >&2
            awk 'BEGIN { for (i = 0; i < 2000; i++) printf "{\"message_type\":\"status\",\"files_done\":%d,\"new\":\"%060d\"}\n", i, i }'
            """#
        try await withStub(script) { runner, _ in
            let messages = Messages()
            let result = await runner.run(backup, in: repository, onMessage: messages.add)
            #expect(result.outcome == .finished)
            #expect(result.errorText.count == 2000 * 101 - 1)
            #expect(messages.list.count == 2000)
            #expect(messages.list.last == .status(BackupStatus(filesDone: 1999)))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func unknownLinesDoNotFailARunAndStderrIsKept() async throws {
        let script = #"""
            echo 'not JSON'
            echo '{"message_type":"brand_new"}'
            echo '{"message_type":"summary","snapshot_id":"abc","brand_new":1}'
            echo 'plain text' >&2
            echo '{"message_type":"brand_new"}' >&2
            echo '{"message_type":"error","error":{"message":"one"},"item":"/a"}' >&2
            echo '{"message_type":"error","error":{"message":"two"},"item":"/a"}' >&2
            echo '{"message_type":"error","error":{"message":"one"},"item":"/a"}' >&2
            printf '{"message_type":"exit_error","code":1,"message":"no newline after this"}' >&2
            """#
        try await withStub(script) { runner, _ in
            let messages = Messages()
            let result = await runner.run(backup, in: repository, onMessage: messages.add)
            #expect(result.outcome == .finished)
            #expect(result.summary == BackupSummary(snapshotId: "abc"))
            #expect(result.errorText == "plain text\n{\"message_type\":\"brand_new\"}\nno newline after this")
            #expect(result.errors == [BackupError(item: "/a", message: "one"), BackupError(item: "/a", message: "two")])
            #expect(messages.list.count == 5)
            #expect(messages.list.contains(.exitError(code: 1, message: "no newline after this")))
        }
    }

    /// `check` prints messages of the same type as a backup's, with other
    /// fields.
    @Test(.timeLimit(.minutes(1)))
    func anotherCommandsMessagesAreNotReadAsABackups() async throws {
        let script = #"""
            echo '{"message_type":"summary","num_errors":1}'
            echo '{"message_type":"error","message":"pack is damaged"}' >&2
            """#
        try await withStub(script) { runner, _ in
            let result = await runner.run(ResticCommand(name: "check"), in: repository)
            #expect(result.summary == nil)
            #expect(result.errorText.contains("pack is damaged"))
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        ("backup", 3, ResticOutcome.someFilesUnreadable),
        ("forget", 3, .someSnapshotsNotRemoved),
        ("check", 3, .failed(.exit(3))),
        ("check", 11, .locked),
        ("backup", 1, .failed(.exit(1))),
        ("backup", 99, .failed(.exit(99))),
        // Nobody here cancelled it.
        ("backup", 130, .failed(.exit(130))),
    ])
    func exitCodeMeans(command: String, code: Int, outcome: ResticOutcome) async throws {
        try await withStub("exit \(code)") { runner, _ in
            #expect(await runner.run(ResticCommand(name: command), in: repository).outcome == outcome)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func endingByASignalIsAFailure() async throws {
        try await withStub("kill -TERM $$") { runner, _ in
            #expect(await runner.run(backup, in: repository).outcome == .failed(.signal(SIGTERM)))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aProgramThatIsMissingIsAFailure() async throws {
        let runner = ResticRunner(executable: URL(filePath: "/nowhere/restic"))
        guard case .failed(.notStarted) = await runner.run(backup, in: repository).outcome else {
            Issue.record("it did not fail to start")
            return
        }
    }

    /// `sleep` outlives the killed script and holds its pipes open.
    @Test(.timeLimit(.minutes(1)))
    func cancellingKillsAProgramThatIgnoresSIGINT() async throws {
        try await withStub(#"trap '' INT; echo '{"message_type":"status"}'; while :; do sleep 20; done"#) { runner, _ in
            let (started, start) = AsyncStream<Void>.makeStream()
            let run = Task { await runner.run(backup, in: repository) { _ in start.finish() } }
            for await _ in started {}
            run.cancel()
            #expect(await run.value.outcome == .cancelled)
        }
    }

    @Test func longLogTextIsCutBetweenUnicodeScalars() {
        let line = String(repeating: "a", count: 799) + "å slut"
        let pieces = ResticRunner.logPieces(of: "first\n" + line)
        #expect(pieces == ["first", String(repeating: "a", count: 799), "å slut"])

        // One character of 1,201 bytes: a letter with 600 combining accents.
        let accented = "a" + String(repeating: "\u{301}", count: 600)
        let sizes = ResticRunner.logPieces(of: accented).map(\.utf8.count)
        #expect(sizes == [799, 402])
    }

    @Test func aPrintedRepositoryHidesItsPassword() {
        var dumped = ""
        dump(repository, to: &dumped)
        for text in ["\(repository)", String(reflecting: repository), dumped] {
            #expect(!text.contains(repository.password))
        }
    }
}

/// The bundled restic, on repositories in a temporary folder. `--no-cache`
/// keeps it out of the user's own restic cache.
struct BundledResticTests {
    /// A backup must be recoverable without Svalbard.
    @Test(.timeLimit(.minutes(1)))
    func aPasswordWithAccentedLettersOpensTheRepositoryInAShell() async throws {
        try await withFolder { folder in
            let repository = ResticRepository(location: folder.path + "/repository", password: "disposable-\u{e5}\u{e4}\u{f6}")
            let made = await ResticRunner().run(ResticCommand(name: "init", arguments: ["--no-cache"]), in: repository)
            try #require(made.outcome == .finished, "\(made.errorText)")
            // The bytes a keyboard types, spelled out for Process, which
            // would change them.
            let shell = Process()
            shell.executableURL = URL(filePath: "/bin/sh")
            shell.arguments = ["-c", #"RESTIC_PASSWORD="$(printf 'disposable-\303\245\303\244\303\266')" exec "$0" -r "$1" --no-cache cat config >/dev/null 2>&1"#, ResticRunner.bundled.path, repository.location]
            try shell.run()
            shell.waitUntilExit()
            #expect(shell.terminationStatus == 0)
        }
    }

    private let runner = ResticRunner()

    private func withRepository(_ body: (ResticRepository, URL) async throws -> Void) async throws {
        try await withFolder { folder in
            let repository = ResticRepository(location: folder.appending(path: "repository").path, password: "disposable")
            let files = folder.appending(path: "files")
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
            try Data("hello".utf8).write(to: files.appending(path: "readable"))
            let made = await runner.run(ResticCommand(name: "init", arguments: ["--no-cache"]), in: repository)
            try #require(made.outcome == .finished, "\(made.errorText)")
            try await body(repository, files)
        }
    }

    private func backup(_ files: URL) -> ResticCommand {
        ResticCommand(name: "backup", arguments: ["--no-cache", "--", files.path])
    }

    @Test func isThePinnedVersion() throws {
        let process = Process()
        process.executableURL = ResticRunner.bundled
        process.arguments = ["version"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        #expect(text.hasPrefix("restic 0.20.0 "))
    }

    @Test(.timeLimit(.minutes(1)))
    func aBackupFinishesWithItsSummary() async throws {
        try await withRepository { repository, files in
            let result = await runner.run(backup(files), in: repository)
            #expect(result.outcome == .finished)
            #expect(result.summary?.snapshotId?.count == 64)
            #expect(result.summary?.totalFilesProcessed == 1)
            #expect(result.summary?.totalBytesProcessed == 5)
            #expect(result.errors.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anUnreadableFileIsNamed() async throws {
        try await withRepository { repository, files in
            let secret = files.appending(path: "unreadable")
            try Data("no".utf8).write(to: secret)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: secret.path)
            let result = await runner.run(backup(files), in: repository)
            #expect(result.outcome == .someFilesUnreadable)
            #expect(result.errors.map(\.item) == [secret.path])
            #expect(result.summary?.snapshotId != nil)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anUnreadableFolderIsNamedOnce() async throws {
        try await withRepository { repository, files in
            let closed = files.appending(path: "closed")
            try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
            // Or the test's folder could not be removed.
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.path) }
            let result = await runner.run(backup(files), in: repository)
            #expect(result.outcome == .someFilesUnreadable)
            #expect(result.errors.map(\.item) == [closed.path])
        }
    }

    /// As at the top of a disk, where macOS refuses to let restic read them.
    @Test(.timeLimit(.minutes(1)))
    func theSearchIndexAndTrashAtTheTopAreLeftOut() async throws {
        try await withRepository { repository, files in
            let odd = files.appending(path: #"[a]*?\"#)
            let plan = BackupPlan(id: UUID(), name: "Plan", folders: [odd.path])
            let deeper = BackupScheduler.leftOut.map { odd.appending(path: "copied disk/\($0)") }
            let top = BackupScheduler.leftOut.map { odd.appending(path: $0) }
            for folder in deeper + top {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("x".utf8).write(to: folder.appending(path: "in \(folder.lastPathComponent)"))
            }
            for folder in top { chmod(folder.path, 0) }
            // Or the test's folder could not be removed.
            defer { for folder in top { chmod(folder.path, 0o700) } }
            var command = BackupScheduler.backupCommand(plan: plan, destination: Destination(id: UUID(), name: "Disk", kind: .folder(path: "/unused")))
            command.arguments.insert("--no-cache", at: 0)

            let result = await runner.run(command, in: repository)
            #expect(result.outcome == .finished, "\(result.errors)")
            // The two deeper down.
            #expect(result.summary?.totalFilesProcessed == 2)

            chmod(deeper[0].path, 0)
            defer { chmod(deeper[0].path, 0o700) }
            #expect(await runner.run(command, in: repository).errors.map(\.item) == [deeper[0].path])
        }
    }

    @Test func eachFolderOfThePlanLeavesOutItsOwn() {
        let plan = BackupPlan(id: UUID(), name: "Plan", folders: ["/", "/a*b"])
        let command = BackupScheduler.backupCommand(plan: plan, destination: Destination(id: UUID(), name: "Disk", kind: .folder(path: "/unused")))
        #expect(command.arguments == [
            "--exclude", "/.Spotlight-V100", "--exclude", "/.Trashes",
            "--exclude", #"/a\*b/.Spotlight-V100"#, "--exclude", #"/a\*b/.Trashes"#,
            "--", "/", "/a*b",
        ])
    }

    @Test(.timeLimit(.minutes(1)))
    func aMissingSourceIsNamedInTheErrorText() async throws {
        try await withRepository { repository, files in
            var command = backup(files)
            command.arguments.append(files.path + "-gone")
            let result = await runner.run(command, in: repository)
            #expect(result.outcome == .someFilesUnreadable)
            #expect(result.errorText.contains(files.path + "-gone"))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aMissingRepositoryIsNotCreated() async throws {
        try await withFolder { folder in
            let repository = ResticRepository(location: folder.appending(path: "none").path, password: "disposable")
            #expect(await runner.run(backup(folder), in: repository).outcome == .noRepository)
            #expect(!FileManager.default.fileExists(atPath: repository.location))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aWrongPasswordIsReported() async throws {
        try await withRepository { repository, files in
            var other = repository
            other.password = "wrong"
            #expect(await runner.run(backup(files), in: other).outcome == .wrongPassword)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelledBackupLeavesNoSnapshot() async throws {
        try await withRepository { repository, _ in
            // Backs up what `sleep` prints, so it cannot finish by itself
            // before it is cancelled.
            let command = ResticCommand(name: "backup", arguments: ["--no-cache", "--stdin-from-command", "--", "sleep", "20"])
            let (started, start) = AsyncStream<Void>.makeStream()
            let run = Task { await runner.run(command, in: repository) { _ in start.finish() } }
            for await _ in started {}
            run.cancel()
            let result = await run.value
            #expect(result.outcome == .cancelled)
            #expect(result.summary == nil)
            #expect(result.errorText.contains("context canceled"))
            let snapshots = URL(filePath: repository.location).appending(path: "snapshots")
            let saved = try FileManager.default.contentsOfDirectory(atPath: snapshots.path)
            #expect(saved.isEmpty)
        }
    }
}
