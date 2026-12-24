import Foundation
import Synchronization
import Testing
@testable import Svalbard

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let minute: TimeInterval = 60
private let hour: TimeInterval = 3600
private let archive = Destination(id: UUID(), name: "S3", kind: .s3(region: "us-east-1", bucket: "bucket", path: ""))

struct RetrievalPricesTests {
    /// 100 GB from us-east-1, by AWS's prices: 5961 packs of 16 MiB;
    /// Standard 100 x 0.02 + 5.961 x 0.10 + 100 x 0.09, and
    /// Bulk 100 x 0.0025 + 5.961 x 0.025 + 100 x 0.09.
    @Test(arguments: [(RetrievalTier.standard, 11.5961), (.bulk, 9.399025)])
    func theEstimateMatchesAWorkedExample(_ tier: RetrievalTier, _ dollars: Double) throws {
        let estimate = try #require(RetrievalPrices.estimate(bytes: 100_000_000_000, tier: tier, region: "us-east-1"))
        #expect(abs(estimate - dollars) < 0.000001)
    }

    @Test func everyRegionSvalbardOffersHasPricesAndAnyOtherHasNoEstimate() {
        for region in S3Region.areas.flatMap(\.regions) {
            let prices = RetrievalPrices.byRegion[region.id]
            #expect(prices != nil, "\(region.id)")
            if let prices {
                #expect(prices.standard.perGB > prices.bulk.perGB && prices.bulk.perGB > 0, "\(region.id)")
                #expect(prices.standard.per1000Requests > prices.bulk.per1000Requests && prices.bulk.per1000Requests > 0, "\(region.id)")
                #expect(prices.downloadPerGB > 0, "\(region.id)")
            }
        }
        #expect(RetrievalPrices.estimate(bytes: 1, tier: .standard, region: "moon-1") == nil)
    }
}

struct ArchiveRestoreMessageTests {
    private let command = ResticCommand(name: "restore", arguments: RetrievalTier.bulk.resticOptions)
    private func message(_ line: String) -> ResticMessage? { ResticMessage(line: Data(line.utf8), from: command) }

    @Test func readsTheTextOfAnArchiveRestore() {
        #expect(message("Info: warming up 6 packs from cold storage, this may take a while...") == .retrieving(packs: 6))
        #expect(message("[1:01] 97.74%  2 files/dirs 83.894 MiB, total 4 files/dirs 85.831 MiB, skipped 0 files/dirs 0 B") == .restoreStatus(RestoreStatus(percentDone: 97.74 / 100)))
        #expect(message("[25:00:01] 100.00%  4 files/dirs 85.831 MiB") == .restoreStatus(RestoreStatus(percentDone: 1)))
        #expect(message("verifying files in /folder") == .restoreStatus(RestoreStatus(percentDone: 1)))
        #expect(message("Summary: Restored 4 files/dirs (85.831 MiB) in 1:01") == nil)
    }

    @Test func itWaitsUntilTheFirstDataComes() {
        var reading = RestoreReading()
        reading.add(.restoreStatus(RestoreStatus(percentDone: 0.2)))
        #expect(reading.packsAwaited == nil)
        reading.add(.retrieving(packs: 6))
        for _ in 1...3 { reading.add(.restoreStatus(RestoreStatus(percentDone: 0.25))) }
        #expect(reading.packsAwaited == 6)
        reading.add(.restoreStatus(RestoreStatus(percentDone: 0.26)))
        #expect(reading.packsAwaited == nil && reading.status?.fraction == 0.26 && reading.packsNotReady == 6)
    }

    @Test(arguments: [
        ("Fatal: unable to open config file: Stat: Access Denied.", ResticOutcome.s3Refused),
        ("The AWS Access Key Id you provided does not exist in our records.", .s3Refused),
        ("Stat: 400 Bad Request", .s3Refused),
        ("The provided token has expired.", .s3Refused),
        ("Fatal: unable to open repository: feature flag `s3-restore` is required to use `-o s3.enable-restore=true`", .cannotRetrieve),
        ("unknown feature flag \"s3-restore\"", .cannotRetrieve),
        ("Fatal: dial tcp: no such host", nil),
        // What a file or folder is called says nothing about S3.
        ("ignoring error for /x/feature flags.md: connection reset", nil),
        ("ignoring error for /x/unknown feature flag \"s3-restore\": connection reset", nil),
        ("ignoring error for /Access Denied: no space left on device", nil),
        // Nor is another reason hidden.
        ("ignoring error for /a: Access Denied.\nignoring error for /b: no space left on device", nil),
        ("ignoring error for /a: Access Denied.\nFatal: There were 1 errors", .s3Refused),
        ("ignoring error for /a: Access Denied.\nignoring error for /a: open /t/a: no such file or directory", .s3Refused),
        ("Fatal: User: arn:aws:iam::111122223333:user/x is not authorized to perform: s3:RestoreObject on resource: \"arn\" because no policy allows it", .s3Refused),
    ])
    func whatS3RefusesIsToldInSvalbardsOwnWords(_ text: String, _ outcome: ResticOutcome?) {
        #expect(ResticOutcome(s3Error: text) == outcome)
        guard let outcome else { return }
        var operation = ResticOperation(command: command, repository: "/r", savedAt: start)
        operation.state = .failed
        operation.lastError = .init(ResticResult(outcome: outcome, errorText: text))
        let detail = operation.problem?.detail ?? ""
        #expect(!detail.contains(text))
        #expect(detail.contains(outcome == .s3Refused ? "Check the S3 access key in Settings" : "Install the latest Svalbard"))
    }
}

struct ArchiveRestoreRetryTests {
    private func next(_ outcome: ResticOutcome, failedRuns: Int, at now: Date) -> ResticOperation.Next {
        ResticOperation.next(after: outcome, failedRuns: failedRuns, deadline: start + 36 * hour, cancelRequested: false, now: now)
    }

    @Test func aRunIsRetriedEveryHourUntilTheDeadline() {
        #expect(next(.failed(.exit(1)), failedRuns: 0, at: start) == .retry(at: start + 5 * minute))
        #expect(next(.failed(.exit(1)), failedRuns: 1, at: start) == .retry(at: start + 15 * minute))
        #expect(next(.s3Refused, failedRuns: 30, at: start + 35 * hour) == .retry(at: start + 36 * hour))
        #expect(next(.failed(.exit(1)), failedRuns: 1, at: start + 36 * hour) == .end(.failed))
        // A deadline never stops a run, so one that ends well after it counts.
        #expect(next(.finished, failedRuns: 30, at: start + 90 * hour) == .end(.finished))
        #expect(next(.cannotRetrieve, failedRuns: 0, at: start) == .end(.failed))
    }

    @Test func theDeadlineIsADayAfterTheLongestWait() {
        func retrieval(_ tier: RetrievalTier) -> Restore.Retrieval { .init(tier: tier, startedAt: start - 20 * hour, requestedAt: start) }
        #expect(retrieval(.standard).latestExpectedEnd == start + 12 * hour)
        #expect(retrieval(.standard).deadline == start + 36 * hour)
        #expect(retrieval(.bulk).latestExpectedEnd == start + 48 * hour)
        #expect(retrieval(.bulk).deadline == start + 72 * hour)
        #expect(Restore.Retrieval(tier: .bulk).deadline == nil)
        // No packs are expected before S3 has said so.
        let started = Restore.Retrieval(tier: .standard, startedAt: start)
        #expect(started.latestExpectedEnd == nil && started.deadline == start + 36 * hour)
    }

    /// Nothing else may have two restic processes on one repository.
    @Test func onlyABackupAndAnArchiveRestoreRunSideBySide() {
        func operation(_ name: String, _ repository: String = "/r", tier: RetrievalTier? = nil) -> ResticOperation {
            let restore = name == "restore"
                ? Restore(plan: "", destination: "", snapshot: "", snapshotTime: start, items: [], folder: "", retrieval: tier.map { .init(tier: $0) }) : nil
            return ResticOperation(command: ResticCommand(name: name), repository: repository, savedAt: start, restore: restore)
        }
        let all = [operation("backup"), operation("restore", tier: .bulk), operation("restore"), operation("check"),
                   operation("forget"), operation("prune")]
        for (i, one) in all.enumerated() {
            for (j, other) in all.enumerated() {
                #expect(one.mayRun(beside: other) == (Set([i, j]) == [0, 1]), "\(i) \(j)")
            }
        }
        #expect(operation("prune").mayRun(beside: operation("prune", "/other")))
    }
}

/// The runner with a script in restic's place, which logs each call and does
/// what the file `restore` or `backup` holds.
private final class Setup: Sendable {
    let folder: URL
    let store: OperationStore
    private let clock = Mutex(start)
    private let shown = Mutex<[MenuBarStatus.Problem]>([])
    private let awakeFor = Mutex<[String]>([])

    init(_ folder: URL) throws {
        self.folder = folder
        store = OperationStore(folder: folder.appending(path: "operations"))
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        let stub = """
            #!/bin/sh
            cd '\(folder.path)'
            \(confirming)
            echo "$1" >>log
            [ "$1" = restore ] && { printf '%s\\n' "$*" >>commands; env | grep -E '^RESTIC_(FEATURES|PROGRESS)' | sort >environment; }
            [ -e "$1" ] && . "./$1"
            exit 0

            """
        try Data(stub.utf8).write(to: folder.appending(path: "restic"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appending(path: "restic").path)
    }

    var chosen: URL { folder.appending(path: "chosen") }
    var problems: [MenuBarStatus.Problem] { shown.withLock { $0 } }
    var awake: [String] { awakeFor.withLock { $0 } }
    var log: [String] { read("log").split(separator: "\n").map(String.init) }
    func advance(_ interval: TimeInterval) { clock.withLock { $0 += interval } }
    func script(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: folder.appending(path: name)) }
    func read(_ name: String) -> String { (try? String(contentsOf: folder.appending(path: name), encoding: .utf8)) ?? "" }

    func runner() -> OperationRunner {
        OperationRunner(
            store: store,
            restic: ResticRunner(executable: folder.appending(path: "restic"), gracePeriod: .seconds(5)),
            repositories: { ResticRepository(location: $0, password: "disposable") },
            now: { self.clock.withLock { $0 } },
            onProblems: { problems in self.shown.withLock { $0 = problems } },
            keepAwake: KeepAwake { reason in
                self.awakeFor.withLock { $0.append(reason) }
                return {
                    self.awakeFor.withLock { all in
                        if let index = all.firstIndex(of: reason) { all.remove(at: index) }
                    }
                }
            })
    }

    /// A restore of the file `a`, from an archive class unless there is no
    /// tier. Every operation is saved a second after the one before.
    @discardableResult
    func restore(_ tier: RetrievalTier?, with runner: OperationRunner) async throws -> ResticOperation.ID {
        advance(1)
        let set = BackupSet(id: UUID(), planID: UUID(), destinationID: archive.id, repository: "/r", repositoryID: "abc",
                            storageClass: tier == nil ? .standard : .glacierDeepArchive)
        let item = try JSONDecoder().decode(SnapshotItem.self, from: Data(#"{"name":"a","path":"/x/a","type":"file"}"#.utf8))
        return try await Restorer(operations: runner, sets: BackupSetStore(folder: folder.appending(path: "sets"))).restore(
            [item], in: "/x", of: Snapshot(id: "abc", time: start, paths: ["/x"]), from: set, plan: "Plan", at: archive, to: chosen, tier: tier)
    }

    @discardableResult
    func add(_ name: String, to runner: OperationRunner) async throws -> ResticOperation.ID {
        advance(1)
        return try await runner.add(ResticCommand(name: name), to: "/r", backupSet: UUID(), confirmation: name == "backup" ? stubConfirmation : nil)
    }

    func until(_ condition: () async -> Bool) async throws {
        while !(await condition()) { try await Task.sleep(for: .milliseconds(20)) }
    }
}

/// Restores `a`, then ends.
private let restores = #"for f in chosen/*; do touch "$f/a"; done"#
/// Waits for S3 until the file `ready` is there.
private let waits = """
    echo 'Info: warming up 6 packs from cold storage, this may take a while...'
    echo '[0:01] 0.00%  0 files/dirs 0 B, total 1 files/dirs 9 B'
    touch waiting
    while [ ! -e ready ]; do sleep 0.05; done
    echo '[0:02] 50.00%  0 files/dirs 4 B, total 1 files/dirs 9 B'
    touch moving
    while [ ! -e done ]; do sleep 0.05; done
    \(restores)
    """

private func withSetup(_ body: (Setup) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(Setup(folder))
}

struct ArchiveRestoreRunTests {
    @Test(.timeLimit(.minutes(1)), arguments: [(RetrievalTier.standard, "24h"), (.bulk, "72h")])
    func theCommandAsksS3ForTheTier(_ tier: RetrievalTier, _ timeout: String) async throws {
        try await withSetup { setup in
            try setup.script("restore", restores)
            let runner = setup.runner()
            await runner.start()
            try await setup.restore(tier, with: runner)
            await runner.idle()
            #expect(await runner.restores().map(\.operation.state) == [.finished])
            #expect(setup.read("commands").hasPrefix("restore -o s3.region=us-east-1 -o s3.storage-class=DEEP_ARCHIVE -o s3.enable-restore=true -o s3.restore-tier=\(tier.rawValue) -o s3.restore-days=7 -o s3.restore-timeout=\(timeout) --verify --target "))
            #expect(setup.read("environment") == "RESTIC_FEATURES=s3-restore\nRESTIC_PROGRESS_FPS=1\n")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aClassThatIsReadAtOnceGetsNoneOfIt() async throws {
        try await withSetup { setup in
            try setup.script("restore", restores)
            let runner = setup.runner()
            await runner.start()
            try await setup.restore(nil, with: runner)
            await runner.idle()
            #expect(setup.read("commands").hasPrefix("restore --json -o s3.region=us-east-1 -o s3.storage-class=STANDARD --verify "))
            #expect(setup.read("environment").isEmpty)
        }
    }

    @Test func anArchiveIsNeverRestoredWithoutATier() async throws {
        try await withSetup { setup in
            let set = BackupSet(id: UUID(), planID: UUID(), destinationID: archive.id, repository: "/r", repositoryID: "abc", storageClass: .glacierDeepArchive)
            await #expect(throws: Restorer.Failure.self) {
                try await Restorer(operations: setup.runner(), sets: BackupSetStore(folder: setup.folder)).restore(
                    [], in: "/x", of: Snapshot(id: "abc", time: start, paths: []), from: set, plan: "", at: archive, to: setup.chosen)
            }
            let made = try FileManager.default.contentsOfDirectory(atPath: setup.chosen.path)
            #expect(made.isEmpty)
            #expect(setup.store.loadAll().items.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func whileItWaitsBackupsRunAndTheMacMaySleepButNothingElseStarts() async throws {
        try await withSetup { setup in
            try setup.script("restore", waits)
            let runner = setup.runner()
            await runner.start()
            let id = try await setup.restore(.bulk, with: runner)
            func progress() async -> RestoreProgress? { await runner.restores().first { $0.id == id } }
            try await setup.until { await progress()?.packsAwaited == 6 && setup.awake.isEmpty }
            // Saved, for after a crash too.
            try await setup.until { setup.store.loadAll().items.first?.restore?.retrieval?.packsNotReady == 6 }
            #expect(await progress()?.operation.restore?.retrieval?.requestedAt == start + 1)

            // These wait for the restore, and do not hold the backups back.
            try await setup.add("check", to: runner)
            try await setup.restore(.bulk, with: runner)
            for count in 1...2 {
                try await setup.add("backup", to: runner)
                try await setup.until { await runner.backups().isEmpty }
                #expect(setup.log == ["restore"] + Array(repeating: "backup", count: count))
            }
            #expect(await progress()?.packsAwaited == 6)

            try setup.script("ready", "")
            try await setup.until { await progress()?.packsAwaited == nil && setup.awake == ["Restoring files"] }
            #expect(await progress()?.status?.fraction == 0.5)
            try setup.script("done", "")
            await runner.idle()
            #expect(setup.log == ["restore", "backup", "backup", "check", "restore"])
            #expect(await runner.restores().map(\.operation.state) == [.finished, .finished])
            #expect(setup.awake.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anOrdinaryRestoreStillHoldsBackupsBack() async throws {
        try await withSetup { setup in
            try setup.script("restore", waits)
            let runner = setup.runner()
            await runner.start()
            try await setup.restore(nil, with: runner)
            try await setup.until { setup.read("log") == "restore\n" }
            try await setup.add("backup", to: runner)
            try await Task.sleep(for: .milliseconds(300))
            #expect(setup.log == ["restore"])
            #expect(setup.awake == ["Restoring files"])
            try setup.script("ready", "")
            try setup.script("done", "")
            await runner.idle()
            #expect(setup.log == ["restore", "backup"])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aBackupThatRunsOrWaitsHoldsNoArchiveRestoreBackButACheckBetweenThemDoes() async throws {
        try await withSetup { setup in
            try setup.script("backup", "touch backing; while [ ! -e go ]; do sleep 0.05; done")
            try setup.script("restore", restores)
            let runner = setup.runner()
            await runner.start()
            try await setup.add("backup", to: runner)
            try await setup.until { setup.log == ["backup"] }
            try await setup.restore(.standard, with: runner)
            try await setup.until { await runner.restores().first?.operation.state == .finished }
            #expect(await runner.backups().count == 1)

            // It would never get its turn otherwise.
            try await setup.add("check", to: runner)
            try await setup.restore(.standard, with: runner)
            try await Task.sleep(for: .milliseconds(300))
            #expect(setup.log == ["backup", "restore"])
            try setup.script("go", "")
            await runner.idle()
            #expect(setup.log == ["backup", "restore", "check", "restore"])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aQuitStopsBothAndTheNextLaunchStartsBothAgain() async throws {
        try await withSetup { setup in
            try setup.script("restore", "touch restoring; while :; do sleep 0.05; done")
            try setup.script("backup", "touch backing; while :; do sleep 0.05; done")
            let first = setup.runner()
            await first.start()
            try await setup.restore(.standard, with: first)
            try await setup.until { setup.store.loadAll().items.first?.currentRun != nil }
            try await setup.add("backup", to: first)
            try await setup.until { setup.store.loadAll().items.filter { $0.currentRun != nil }.count == 2 && setup.log.count == 2 }
            await first.stop()
            let saved = setup.store.loadAll().items
            #expect(saved.count == 2)
            #expect(saved.allSatisfy { $0.state == .pending && $0.failedRuns == 0 && $0.currentRun == nil })
            #expect(setup.awake.isEmpty)

            try setup.script("restore", restores)
            try setup.script("backup", "")
            setup.advance(hour)
            let second = setup.runner()
            await second.start()
            await second.idle()
            #expect(setup.log.sorted() == ["backup", "backup", "restore", "restore"])
            let restore = try #require(await second.restores().first?.operation)
            #expect(restore.state == .finished)
            // The wait still counts from the first run.
            #expect(restore.restore?.retrieval?.startedAt == start + 1)
            let commands = setup.read("commands").split(separator: "\n")
            #expect(commands.count == 2 && commands[0] == commands[1])
        }
    }

    /// `/bin/sleep` stands in for the two restics of a crashed Svalbard.
    @Test(.timeLimit(.minutes(1)))
    func aLaunchAfterACrashStopsBothLeftovers() async throws {
        try await withSetup { setup in
            let left = try (1...2).map { _ in
                let process = Process()
                process.executableURL = URL(filePath: "/bin/sleep")
                process.arguments = ["30"]
                try process.run()
                return process
            }
            let restore = Restore(plan: "", destination: "", snapshot: "", snapshotTime: start, items: [], folder: "", retrieval: .init(tier: .bulk, startedAt: start))
            for (process, name) in zip(left, ["restore", "backup"]) {
                var operation = ResticOperation(command: ResticCommand(name: name), repository: "/r", savedAt: start, restore: name == "restore" ? restore : nil)
                operation.currentRun = try #require(ResticProcess.running(process.processIdentifier)).process
                operation.nextRun = .distantFuture
                try setup.store.save(operation)
            }
            let runner = OperationRunner(
                store: setup.store, restic: ResticRunner(executable: URL(filePath: "/bin/sleep"), gracePeriod: .seconds(5)),
                repositories: { ResticRepository(location: $0, password: "") }, now: { start }, onProblems: { _ in })
            await runner.start()
            for process in left {
                process.waitUntilExit()
                #expect(process.terminationReason == .uncaughtSignal)
            }
            #expect(await runner.all().allSatisfy { $0.currentRun == nil && $0.state == .pending })
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func failedRunsGoOnWithTheSameCommandAcrossARelaunchUntilTheDeadline() async throws {
        try await withSetup { setup in
            try setup.script("restore", "echo 'connection lost' >&2; exit 1")
            var runner = setup.runner()
            await runner.start()
            try await setup.restore(.standard, with: runner)
            await runner.idle()
            // 5 and 15 minutes, then every hour.
            for wait in [5 * minute, 15 * minute] + Array(repeating: hour, count: 35) {
                setup.advance(wait)
                await runner.stop()
                runner = setup.runner()
                await runner.start()
                await runner.idle()
            }
            var restore = try #require(await runner.restores().first?.operation)
            #expect(restore.state == .pending && restore.failedRuns == 38)
            #expect(setup.problems.isEmpty)
            // Backups go on between the tries too.
            try await setup.add("backup", to: runner)
            await runner.idle()
            #expect(setup.log.last == "backup")

            setup.advance(hour)
            await runner.startDue()
            await runner.idle()
            restore = try #require(await runner.restores().first?.operation)
            #expect(restore.state == .failed)
            #expect(Set(setup.read("commands").split(separator: "\n")).count == 1)
            #expect(setup.problems.map(\.title) == ["Restore Failed"])
            #expect(setup.problems.first?.detail.contains("Svalbard kept trying until a day after the longest wait.") == true)
            #expect(setup.problems.first?.detail.contains("still billed") == true)
        }
    }

    /// The runs before could not reach S3, so nothing was being retrieved.
    @Test(.timeLimit(.minutes(1)))
    func theWaitCountsFromWhenS3WasAskedAndIsToldBetweenRuns() async throws {
        try await withSetup { setup in
            try setup.script("restore", "echo 'no route' >&2; exit 1")
            let runner = setup.runner()
            await runner.start()
            try await setup.restore(.standard, with: runner)
            await runner.idle()
            #expect(await runner.restores().first?.stateText.contains("expected by") == false)

            try setup.script("restore", "echo 'Info: warming up 6 packs from cold storage, this may take a while...'; echo 'no route' >&2; exit 1")
            setup.advance(30 * hour)
            await runner.startDue()
            await runner.idle()
            var restore = try #require(await runner.restores().first)
            #expect(restore.operation.restore?.retrieval?.requestedAt == start + 1 + 30 * hour)
            #expect(restore.stateText.contains("6 packs were not ready yet") && restore.stateText.contains("expected by"))

            // A run that finds every pack ready, or fails before it asks, says
            // nothing of a wait, so the text must stay true after either.
            try setup.script("restore", "echo '[0:01] 0.00%  0'; echo '[0:02] 40.00%  1'; exit 1")
            setup.advance(hour)
            await runner.startDue()
            await runner.idle()
            restore = try #require(await runner.restores().first)
            #expect(restore.stateText.contains("last time Svalbard had to wait for Amazon S3, 6 packs were not ready yet") && restore.operation.restore?.retrieval?.requestedAt == start + 1 + 30 * hour)

            // Ends it: the deadline counts from the first wait, not the last.
            try setup.script("restore", "exit 1")
            setup.advance(47 * hour)
            await runner.startDue()
            await runner.idle()
            restore = try #require(await runner.restores().first)
            #expect(restore.operation.state == .failed)
            #expect(restore.operation.restore?.retrieval?.requestedAt == start + 1 + 30 * hour)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aRestoreGoesOnPastTheDeadlineThatItsFirstRunWouldGive() async throws {
        try await withSetup { setup in
            try setup.script("restore", "exit 1")
            let runner = setup.runner()
            await runner.start()
            try await setup.restore(.standard, with: runner)
            await runner.idle()
            try setup.script("restore", "echo 'Info: warming up 6 packs from cold storage, this may take a while...'; exit 1")
            setup.advance(30 * hour)
            await runner.startDue()
            await runner.idle()
            setup.advance(10 * hour)
            await runner.startDue()
            await runner.idle()
            #expect(await runner.restores().first?.operation.state == .pending)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func refusedCredentialsAreToldWhileItTriesAgainAndACorrectedKeyFinishesIt() async throws {
        try await withSetup { setup in
            try setup.script("restore", "echo 'Fatal: unable to open config file: Stat: Access Denied.' >&2; exit 1")
            let runner = setup.runner()
            await runner.start()
            try await setup.restore(.standard, with: runner)
            await runner.idle()
            let text = try #require(await runner.restores().first).stateText
            #expect(text.contains("Amazon S3 refused the access key") && text.contains("Check the S3 access key in Settings"))
            #expect(!text.contains("Access Denied"))
            try setup.script("restore", restores)
            setup.advance(5 * minute)
            await runner.startDue()
            await runner.idle()
            #expect(await runner.restores().first?.operation.state == .finished)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingStopsOnlyTheRestoreAndTellsThatRetrievalsAreBilled() async throws {
        try await withSetup { setup in
            try setup.script("restore", waits)
            try setup.script("backup", "touch backing; while [ ! -e go ]; do sleep 0.05; done")
            let runner = setup.runner()
            await runner.start()
            let id = try await setup.restore(.standard, with: runner)
            try await setup.until { await runner.restores().first?.packsAwaited == 6 }
            let waiting = try #require(await runner.restores().first).stateText
            #expect(waiting.contains("6 packs") && waiting.contains("Started") && waiting.contains("at the latest"))
            try await setup.add("backup", to: runner)
            try await setup.until { setup.log == ["restore", "backup"] }
            await runner.cancel(id)
            try await setup.until { await runner.restores().first?.operation.state == .cancelled }
            #expect(await runner.restores().first?.stateText.contains(ResticOperation.stillBilled) == true)
            #expect(await runner.backups().count == 1)
            try setup.script("go", "")
            await runner.idle()
            #expect(await runner.backups().isEmpty)
            #expect(setup.problems.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func oneCancelledBeforeItStartedWasNeverBilled() async throws {
        try await withSetup { setup in
            // Not started, so nothing is requested.
            let runner = setup.runner()
            let id = try await setup.restore(.standard, with: runner)
            await runner.cancel(id)
            #expect(await runner.restores().first?.stateText.contains("billed") == false)
        }
    }
}

struct ArchiveRestoreSizeTests {
    /// With the bundled restic, on a throwaway repository.
    @Test(.timeLimit(.minutes(1)))
    @MainActor func theSizeIsReadWithoutRestoringOrRequestingAnything() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "files")
        try FileManager.default.createDirectory(at: source.appending(path: "inner"), withIntermediateDirectories: true)
        try Data(count: 3000).write(to: source.appending(path: "inner/a"))
        try Data(count: 500).write(to: source.appending(path: "b*"))
        try Data(count: 70).write(to: source.appending(path: "bc"))
        let repository = ResticRepository(location: folder.path + "/repository", password: "disposable")
        for (name, arguments) in [("init", []), ("backup", ["--", source.path])] {
            let result = await ResticRunner().run(ResticCommand(name: name, arguments: ["--no-cache"] + arguments), in: repository)
            try #require(result.outcome == .finished)
        }
        let set = BackupSet(id: UUID(), planID: UUID(), destinationID: archive.id, repository: repository.location, repositoryID: "abc", storageClass: nil)
        let disk = Destination(id: UUID(), name: "Disk", kind: .folder(path: folder.path))
        let reader = SnapshotReader(repositories: { _ in repository }, options: ["--no-cache"])
        let snapshot = try #require(try await reader.snapshots(of: set, at: disk).first)
        let path = try #require(snapshot.paths.first)
        let items = try await reader.items(in: path, of: snapshot, in: set, at: disk).filter { $0.name != "bc" }
        let before = try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()

        let offer = ArchiveRestoreOffer(items, at: .init(snapshot: snapshot, folder: path), to: folder, from: set, at: disk, reader: reader)
        #expect(offer.tier == .standard && offer.costText == nil)
        await offer.loadSize()
        #expect(offer.bytes == 3500)
        #expect(offer.costText == "No estimate available")
        #expect(try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted() == before)
    }

    @Test @MainActor func aSizeThatCannotBeReadSaysWhatToDo() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stub = folder.appending(path: "restic")
        try Data("#!/bin/sh\necho '{\"message_type\":\"exit_error\",\"code\":1,\"message\":\"Fatal: unable to open config file: Stat: Access Denied.\\nIs there a repository?\"}' >&2\nexit 1\n".utf8).write(to: stub)
        chmod(stub.path, 0o755)
        let reader = SnapshotReader(restic: ResticRunner(executable: stub), repositories: { ResticRepository(location: $0, password: "") })
        let set = BackupSet(id: UUID(), planID: UUID(), destinationID: archive.id, repository: "/r", repositoryID: "abc", storageClass: .glacierDeepArchive)
        let snapshot = Snapshot(id: "abc", time: start, paths: [])
        func failure(_ names: [String]) async throws -> String {
            let items = try names.map {
                try JSONDecoder().decode(SnapshotItem.self, from: Data(#"{"name":"\#($0)","path":"/x/\#($0)","type":"file"}"#.utf8))
            }
            let offer = ArchiveRestoreOffer(items, at: .init(snapshot: snapshot, folder: "/x"), to: folder, from: set, at: archive, reader: reader)
            await offer.loadSize()
            guard case .failed(let reason) = offer.size else { return "" }
            return reason
        }
        let refused = try await failure(["a"])
        #expect(refused.contains("Amazon S3 refused the access key") && refused.contains("in Settings") && !refused.contains("Access Denied"))
        let many = try await failure((0..<20_000).map { "a name of about thirty chars \($0)" })
        #expect(many == Restorer.Failure.tooManyItems.localizedDescription)
    }

    @Test @MainActor func theSizeIsReadWithoutTheRetrievalOptions() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stub = folder.appending(path: "restic")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$@\" >'\(folder.path)/arguments'\necho '{\"message_type\":\"summary\",\"total_bytes\":100000000000}'\n".utf8).write(to: stub)
        chmod(stub.path, 0o755)
        let reader = SnapshotReader(restic: ResticRunner(executable: stub), repositories: { ResticRepository(location: $0, password: "") })
        let set = BackupSet(id: UUID(), planID: UUID(), destinationID: archive.id, repository: "/r", repositoryID: "abc", storageClass: .glacierDeepArchive)
        let offer = ArchiveRestoreOffer([], at: .init(snapshot: Snapshot(id: "abc", time: start, paths: []), folder: "/x"), to: folder, from: set, at: archive, reader: reader)
        await offer.loadSize()
        #expect(offer.costText?.contains(11.6.formatted(.number.precision(.fractionLength(2)))) == true)
        offer.tier = .bulk
        #expect(offer.costText?.contains(9.4.formatted(.number.precision(.fractionLength(2)))) == true)
        let arguments = try String(contentsOf: folder.appending(path: "arguments"), encoding: .utf8)
        #expect(arguments.contains("--dry-run") && arguments.contains("--no-lock") && !arguments.contains("enable-restore"))
    }
}
