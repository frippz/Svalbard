import Foundation
import Synchronization
import Testing
@testable import Svalbard

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let minute: TimeInterval = 60

struct OperationRetryTests {
    private func next(_ outcome: ResticOutcome, failedRuns: Int = 0, cancelled: Bool = false) -> ResticOperation.Next {
        ResticOperation.next(after: outcome, failedRuns: failedRuns, cancelRequested: cancelled, now: start)
    }

    @Test func endsWithoutARetry() {
        #expect(next(.finished) == .end(.finished))
        #expect(next(.someFilesUnreadable) == .end(.incomplete))
        #expect(next(.noRepository) == .end(.failed))
        #expect(next(.wrongPassword) == .end(.failed))
    }

    @Test(arguments: [
        ResticOutcome.locked, .someSnapshotsNotRemoved, .failed(.exit(1)), .failed(.signal(SIGKILL)),
        .failed(.notStarted(reason: "")),
        // restic exited 130, or the run was cancelled, but not by the user.
        .failed(.exit(130)), .cancelled,
    ])
    func isRetriedAfter5_15And60MinutesThenEnds(outcome: ResticOutcome) {
        #expect(next(outcome, failedRuns: 0) == .retry(at: start + 5 * minute))
        #expect(next(outcome, failedRuns: 1) == .retry(at: start + 15 * minute))
        #expect(next(outcome, failedRuns: 2) == .retry(at: start + 60 * minute))
        #expect(next(outcome, failedRuns: 3) == .end(.failed))
    }

    @Test(arguments: [ResticOutcome.cancelled, .finished, .failed(.exit(1))])
    func whatTheUserCancelledEndsCancelled(outcome: ResticOutcome) {
        #expect(next(outcome, cancelled: true) == .end(.cancelled))
    }

    @Test func aProblemShowsTheUnreadableFilesAndTheErrorText() throws {
        var operation = ResticOperation(command: ResticCommand(name: "backup"), repository: "/r", savedAt: start)
        #expect(operation.problem == nil)
        operation.state = .incomplete
        operation.lastError = .init(ResticResult(
            outcome: .someFilesUnreadable,
            errors: (1...4).map { BackupError(item: "/\($0)", message: "permission denied") },
            errorText: "/gone does not exist"))
        let problem = try #require(operation.problem)
        #expect(problem.title == "Backup Incomplete")
        #expect(problem.detail == """
            These were not backed up:
            /1: permission denied
            /2: permission denied
            and 2 more items
            /gone does not exist
            Check that they exist and that Svalbard has Full Disk Access.
            """)
    }

    @Test func aFailureSaysWhatIsAtRiskAndWhatToDo() {
        var operation = ResticOperation(command: ResticCommand(name: "backup"), repository: "/r", savedAt: start)
        operation.state = .failed
        operation.failedRuns = 4
        operation.lastError = .init(ResticResult(outcome: .failed(.exit(1)), errorText: "1\n2\n3\n4"))
        #expect(operation.problem?.title == "Backup Failed")
        #expect(operation.problem?.detail == """
            Changes since the last complete backup are not backed up.
            1
            2
            and 2 more lines
            Svalbard tried 4 times. Check the destination, then try again.
            """)
        operation.lastError = .init(ResticResult(outcome: .wrongPassword))
        #expect(operation.problem?.detail.hasSuffix("\nCheck the encryption password.") == true)
        operation.lastError = .init(ResticResult(outcome: .failed(.notStarted(reason: ResticOperation.secretsUnreadable))))
        #expect(operation.problem?.detail == """
            Changes since the last complete backup are not backed up.
            restic could not start: \(ResticOperation.secretsUnreadable)
            Check the S3 access key in Settings and the encryption password.
            """)
        let long = "Fatal: /" + String(repeating: "x", count: 150) + ": permission denied"
        operation.lastError = .init(ResticResult(outcome: .failed(.exit(1)), errorText: long))
        let cut = long.prefix(40) + "…" + long.suffix(79)
        #expect(cut.count == 120)
        #expect(operation.problem?.detail.contains("\n\(cut)\n") == true)
        #expect(cut.hasSuffix(": permission denied"))
        operation.lastError = .init(ResticResult(outcome: .failed(.signal(SIGKILL))))
        #expect(operation.problem?.detail.contains("\nrestic was ended by signal 9.\n") == true)
    }
}

/// A folder of its own for each test, removed after it.
private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

struct OperationStoreTests {
    @Test func savesAndLoadsWithoutSecretsAndReportsWhatItCannotRead() async throws {
        try await withFolder { folder in
            let store = OperationStore(folder: folder.appending(path: "operations"))
            #expect(store.loadAll().items.isEmpty)
            #expect(store.loadAll().unreadable.isEmpty)

            var operation = ResticOperation(command: ResticCommand(name: "backup", arguments: ["/x"]), repository: "/r", savedAt: start)
            operation.currentRun = ResticProcess(id: 42, startTime: 7)
            operation.nextRun = start + minute
            try store.save(operation)
            let broken = store.folder.appending(path: "broken.json")
            try Data("{".utf8).write(to: broken)

            let loaded = store.loadAll()
            #expect(loaded.items == [operation])
            #expect(loaded.unreadable.map(\.lastPathComponent) == ["broken.json"])
            #expect(FileManager.default.fileExists(atPath: broken.path))

            try store.remove(operation.id)
            #expect(store.loadAll().items.isEmpty)
        }
    }
}

/// A clock that tests move by hand.
private final class Clock: Sendable {
    private let date = Mutex(start)
    var now: Date { date.withLock { $0 } }
    func advance(_ interval: TimeInterval) { date.withLock { $0 += interval } }
}

private final class Problems: Sendable {
    private let all = Mutex<[MenuBarStatus.Problem]>([])
    var list: [MenuBarStatus.Problem] { all.withLock { $0 } }
    func set(_ problems: [MenuBarStatus.Problem]) { all.withLock { $0 = problems } }
}

private final class Ended: Sendable {
    private let all = Mutex<[ResticOperation]>([])
    var list: [ResticOperation] { all.withLock { $0 } }
    func append(_ operation: ResticOperation) { all.withLock { $0.append(operation) } }
}

/// The runner with a shell script in restic's place, in a folder of its own.
struct OperationRunnerTests {
    private struct Setup {
        let folder: URL
        let store: OperationStore
        let stub: URL
        let clock = Clock()
        let problems = Problems()
        let ended = Ended()

        func script(_ text: String) throws {
            try Data("#!/bin/sh\ncd '\(folder.path)'\n\(text)\n".utf8).write(to: stub)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        }

        func runner() -> OperationRunner {
            let clock = clock, problems = problems, ended = ended
            return OperationRunner(
                store: store,
                restic: ResticRunner(executable: stub, gracePeriod: .seconds(5)),
                repositories: { ResticRepository(location: $0, password: "the password") },
                now: { clock.now },
                onProblems: problems.set,
                onEnded: ended.append)
        }

        func read(_ name: String) -> String {
            (try? String(contentsOf: folder.appending(path: name), encoding: .utf8)) ?? ""
        }

        func waitFor(_ name: String) async throws {
            while !FileManager.default.fileExists(atPath: folder.appending(path: name).path) {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    private func withSetup(_ body: (Setup) async throws -> Void) async throws {
        try await withFolder { folder in
            try await body(Setup(
                folder: folder, store: OperationStore(folder: folder.appending(path: "operations")),
                stub: folder.appending(path: "restic")))
        }
    }

    private let backup = ResticCommand(name: "backup")

    @Test(.timeLimit(.minutes(1)))
    func theOperationIsSavedWithoutSecretsBeforeResticStarts() async throws {
        try await withSetup { setup in
            try setup.script("cat operations/*.json >seen")
            let runner = setup.runner()
            await runner.start()
            let id = try await runner.add(backup, to: "/r")
            await runner.idle()
            let seen = setup.read("seen")
            #expect(seen.contains(id.uuidString))
            #expect(!seen.contains("the password"))
            // Finished, so nothing is left.
            #expect(await runner.all().isEmpty)
            #expect(setup.store.loadAll().items.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aQuitLeavesTheOperationForTheNextLaunchWithoutAFailure() async throws {
        try await withSetup { setup in
            try setup.script("touch started; while :; do sleep 0.1; done")
            let first = setup.runner()
            await first.start()
            let id = try await first.add(backup, to: "/r")
            try await setup.waitFor("started")
            // The process is saved as soon as it has started.
            while setup.store.loadAll().items.first?.currentRun == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            await first.stop()
            let saved = try #require(setup.store.loadAll().items.first)
            #expect(saved.id == id)
            #expect(saved.state == .pending)
            #expect(saved.failedRuns == 0)
            #expect(saved.currentRun == nil)

            try setup.script("echo run >>runs")
            let second = setup.runner()
            await second.start()
            await second.idle()
            #expect(setup.read("runs") == "run\n")
            #expect(setup.store.loadAll().items.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func failedRunsAreRetriedAcrossARelaunchUntilTheThirdRetryFails() async throws {
        try await withSetup { setup in
            try setup.script("echo run >>runs; echo 'it broke' >&2; exit 1")
            let first = setup.runner()
            await first.start()
            try await first.add(backup, to: "/r")
            await first.idle()
            #expect(setup.read("runs") == "run\n")
            #expect(await first.all().first?.nextRun == start + 5 * minute)
            await first.stop()

            // Before the retry is due, a relaunch starts nothing.
            let runner = setup.runner()
            await runner.start()
            await runner.idle()
            #expect(setup.read("runs") == "run\n")
            #expect(setup.problems.list.isEmpty)

            for wait in [5, 15, 60] as [TimeInterval] {
                setup.clock.advance(wait * minute)
                await runner.startDue()
                await runner.idle()
            }
            #expect(setup.read("runs") == String(repeating: "run\n", count: 4))
            let ended = try #require(setup.store.loadAll().items.first)
            #expect(ended.state == .failed)
            #expect(ended.failedRuns == 4)
            #expect(ended.nextRun == nil)
            #expect(setup.problems.list.map(\.title) == ["Backup Failed"])
            #expect(setup.problems.list.first?.detail.contains("\nit broke\n") == true)

            // Still shown after a relaunch.
            setup.problems.set([])
            await runner.stop()
            await setup.runner().start()
            #expect(setup.problems.list.map(\.title) == ["Backup Failed"])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anIncompleteBackupIsShownAndNotRetried() async throws {
        try await withSetup { setup in
            try setup.script(#"""
                echo run >>runs
                echo '{"message_type":"error","error":{"message":"permission denied"},"item":"/a"}' >&2
                echo '/gone does not exist' >&2
                exit 3
                """#)
            let runner = setup.runner()
            await runner.start()
            try await runner.add(backup, to: "/r")
            await runner.idle()
            setup.clock.advance(120 * minute)
            await runner.startDue()
            await runner.idle()
            #expect(setup.read("runs") == "run\n")
            #expect(setup.problems.list.first?.title == "Backup Incomplete")
            #expect(setup.problems.list.first?.detail.contains("/a: permission denied\n/gone does not exist") == true)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aFinishedBackupClearsTheProblemsOfItsSetsEarlierBackups() async throws {
        try await withSetup { setup in
            let set = UUID(), other = UUID()
            let runner = setup.runner()
            await runner.start()
            func add(_ name: String, _ backupSet: UUID?, exits code: Int) async throws -> ResticOperation.ID {
                try setup.script("exit \(code)")
                let id = try await runner.add(ResticCommand(name: name), to: "/r", backupSet: backupSet)
                await runner.idle()
                return id
            }
            let earlier = try await [add("backup", set, exits: 3), add("backup", set, exits: 12)]
            #expect(Set(await runner.all().map(\.state)) == [.incomplete, .failed])
            // Without a backup set, as saved before backups were scheduled.
            let kept = try await [add("backup", other, exits: 3), add("backup", nil, exits: 3), add("check", set, exits: 12)]

            // A set-less backup that finishes says nothing about any set.
            _ = try await add("backup", nil, exits: 0)
            #expect(Set(setup.store.loadAll().items.map(\.id)) == Set(earlier + kept))

            _ = try await add("backup", set, exits: 0)
            #expect(Set(await runner.all().map(\.id)) == Set(kept))
            // Nor after a relaunch.
            #expect(Set(setup.store.loadAll().items.map(\.id)) == Set(kept))
            #expect(setup.problems.list.count == kept.count)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func whatTheUserCancelsIsNeverRetried() async throws {
        try await withSetup { setup in
            try setup.script("echo run >>runs; touch started; while :; do sleep 0.1; done")
            let runner = setup.runner()
            await runner.start()
            let id = try await runner.add(backup, to: "/r")
            try await setup.waitFor("started")
            await runner.cancel(id)
            await runner.idle()
            setup.clock.advance(120 * minute)
            await runner.startDue()
            await runner.idle()
            #expect(setup.read("runs") == "run\n")
            #expect(await runner.all().isEmpty)
            #expect(setup.store.loadAll().items.isEmpty)
            #expect(setup.problems.list.isEmpty)
        }
    }

    /// Polls, since restic's messages arrive on their own.
    private func wait(_ runner: OperationRunner, for activity: BackupActivity?, of set: UUID) async throws {
        while await runner.backups()[set] != activity { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test(.timeLimit(.minutes(1)))
    func aRunningBackupsProgressIsKeptUntilItsRunEnds() async throws {
        try await withSetup { setup in
            try setup.script(#"""
                [ -e second ] && { touch started2; while [ ! -e go2 ]; do sleep 0.05; done; exit 0; }
                touch second
                echo '{"message_type":"status","percent_done":0.25,"total_files":2,"total_bytes":200,"bytes_done":50,"seconds_remaining":90}'
                touch started
                while [ ! -e go ]; do sleep 0.05; done
                exit 1
                """#)
            func go(_ name: String) { FileManager.default.createFile(atPath: setup.folder.appending(path: name).path, contents: nil) }
            let set = UUID()
            let runner = setup.runner()
            await runner.start()
            try await runner.add(backup, to: "/r", backupSet: set)
            #expect(await runner.backups()[set] == .calculatingSize)
            try await setup.waitFor("started")
            // Until the message has been read, the clock may move too early.
            try await Task.sleep(for: .milliseconds(200))
            setup.clock.advance(3)
            try await wait(runner, for: .backingUp(.init(bytesDone: 50, bytesTotal: 200, secondsLeft: 90)), of: set)

            go("go")
            await runner.idle()
            #expect(await runner.backups()[set] == .retrying(at: setup.clock.now + 5 * minute))

            // The next run starts without the earlier one's progress.
            setup.clock.advance(5 * minute)
            await runner.startDue()
            try await setup.waitFor("started2")
            #expect(await runner.backups()[set] == .calculatingSize)
            go("go2")
            await runner.idle()
            #expect(await runner.backups().isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aBackupIsCancelledWhileItRunsWaitsOrIsToBeTriedAgain() async throws {
        try await withSetup { setup in
            // Stops only once "go" is there, as restic can take a while.
            try setup.script(#"""
                echo run >>runs
                [ -e fail ] && exit 1
                trap 'while [ ! -e go ]; do sleep 0.05; done; exit 130' INT
                touch started
                while :; do sleep 0.05; done
                """#)
            let running = UUID(), waiting = UUID(), retrying = UUID()
            let runner = setup.runner()
            await runner.start()
            FileManager.default.createFile(atPath: setup.folder.appending(path: "fail").path, contents: nil)
            try await runner.add(backup, to: "/other", backupSet: retrying)
            await runner.idle()
            try FileManager.default.removeItem(at: setup.folder.appending(path: "fail"))
            try await runner.add(backup, to: "/r", backupSet: running)
            try await setup.waitFor("started")
            setup.clock.advance(1)
            try await runner.add(backup, to: "/r", backupSet: waiting)
            #expect(await runner.backups() == [
                running: .calculatingSize, waiting: .waiting, retrying: .retrying(at: start + 5 * minute),
            ])

            await runner.cancelBackup(of: waiting)
            await runner.cancelBackup(of: retrying)
            #expect(await runner.backups() == [running: .calculatingSize])
            await runner.cancelBackup(of: running)
            #expect(await runner.backups() == [running: .cancelling])
            FileManager.default.createFile(atPath: setup.folder.appending(path: "go").path, contents: nil)
            await runner.idle()

            setup.clock.advance(120 * minute)
            await runner.startDue()
            await runner.idle()
            #expect(setup.read("runs") == "run\nrun\n")
            #expect(await runner.all().isEmpty)
            #expect(setup.ended.list.map(\.state) == [.cancelled, .cancelled, .cancelled])
            #expect(setup.problems.list.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func oneRepositoryRunsOneOperationAtATime() async throws {
        try await withSetup { setup in
            try setup.script("echo start >>log; sleep 0.3; echo end >>log")
            let runner = setup.runner()
            await runner.start()
            try await runner.add(backup, to: "/r")
            try await runner.add(ResticCommand(name: "check"), to: "/r")
            await runner.idle()
            #expect(setup.read("log") == "start\nend\nstart\nend\n")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aLaterOperationWaitsWhileAnEarlierOneWaitsForItsRetry() async throws {
        try await withSetup { setup in
            try setup.script(#"echo "$1" >>log; [ "$1" = check ]"#)
            let runner = setup.runner()
            await runner.start()
            // Each saved a second after the one before, since the order of
            // operations saved at the same time is not defined.
            for (command, repository) in [(backup, "/r"), (ResticCommand(name: "check"), "/r"), (ResticCommand(name: "check"), "/other")] {
                try await runner.add(command, to: repository)
                setup.clock.advance(1)
            }
            await runner.idle()
            // The backup failed and waits 5 minutes; the other repository's
            // operation did not wait for it.
            #expect(setup.read("log").split(separator: "\n").sorted() == ["backup", "check"])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aSecondStartDoesNothing() async throws {
        try await withSetup { setup in
            try setup.script("echo run >>runs; touch started; while :; do sleep 0.1; done")
            let runner = setup.runner()
            await runner.start()
            try await runner.add(backup, to: "/r")
            try await setup.waitFor("started")
            while setup.store.loadAll().items.first?.currentRun == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            await runner.start()
            try await Task.sleep(for: .milliseconds(300))
            let saved = setup.store.loadAll().items.first
            #expect(saved?.failedRuns == 0)
            #expect(saved?.currentRun != nil)
            await runner.stop()
            #expect(setup.read("runs") == "run\n")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anUnreadableOperationIsShownAndKept() async throws {
        try await withSetup { setup in
            try FileManager.default.createDirectory(at: setup.store.folder, withIntermediateDirectories: true)
            let broken = setup.store.folder.appending(path: "broken.json")
            try Data("{".utf8).write(to: broken)
            await setup.runner().start()
            #expect(setup.problems.list.count == 1)
            #expect(setup.problems.list.first?.detail.contains("broken.json") == true)
            #expect(FileManager.default.fileExists(atPath: broken.path))
        }
    }
}

/// `/bin/sleep` stands in for a restic that a crashed Svalbard left running.
struct LeftoverResticTests {
    private func sleeping() throws -> (Process, ResticProcess) {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        let identity = try #require(ResticProcess.running(process.processIdentifier))
        #expect(identity.executable == "/bin/sleep")
        return (process, identity.process)
    }

    private let restic = ResticRunner(executable: URL(filePath: "/bin/sleep"), gracePeriod: .seconds(5))

    @Test(.timeLimit(.minutes(1)))
    func isStoppedWhenItIsTheSameProcess() async throws {
        let (process, saved) = try sleeping()
        await OperationRunner.stopLeftover(saved, of: restic)
        process.waitUntilExit()
        #expect(process.terminationReason == .uncaughtSignal)
        #expect(process.terminationStatus == SIGINT)
    }

    @Test(.timeLimit(.minutes(1)))
    func anotherProcessWithTheSameIDGetsNoSignal() async throws {
        let (process, saved) = try sleeping()
        defer { process.terminate() }
        var later = saved
        later.startTime += 1
        await OperationRunner.stopLeftover(later, of: restic)
        let otherProgram = ResticRunner(executable: URL(filePath: "/bin/cat"))
        await OperationRunner.stopLeftover(saved, of: otherProgram)
        try await Task.sleep(for: .milliseconds(200))
        #expect(process.isRunning)
    }
}
