import Foundation
import Synchronization
import Testing
@testable import Svalbard

private let hour: TimeInterval = 60 * 60

private let stockholm: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Stockholm")!
    return calendar
}()

private func at(_ text: String) -> Date {
    try! Date(text, strategy: .iso8601)
}

struct BackupScheduleTests {
    private let now = at("2027-01-15T12:00:00Z")
    private let set = UUID()

    private func due(_ schedule: BackupSchedule, lastEnded: Date?, pending: Bool = false) -> (due: [UUID], next: Date?) {
        BackupSchedule.due(
            [.init(backupSet: set, schedule: schedule, lastEnded: lastEnded, isPending: pending)],
            now: now, calendar: stockholm)
    }

    @Test func anIntervalIsDueOnceItHasPassedSinceTheLastEndedBackup() {
        #expect(due(.every(hours: 1), lastEnded: now - 2 * hour).due == [set])
        let notYet = due(.every(hours: 1), lastEnded: now - hour / 2)
        #expect(notYet.due.isEmpty)
        #expect(notYet.next == now + hour / 2)
        #expect(due(.every(hours: 12), lastEnded: now - 11 * hour).next == now + hour)
    }

    @Test func missedTimesCollapseIntoOneBackup() {
        // Slept through six hourly backups.
        #expect(due(.every(hours: 1), lastEnded: now - 6 * hour).due == [set])
    }

    @Test func aSetNeverBackedUpIsDueAtOnceUnlessManual() {
        #expect(due(.every(hours: 4), lastEnded: nil).due == [set])
        #expect(due(.daily(hour: 3, minute: 0), lastEnded: nil).due == [set])
        let manual = due(.manual, lastEnded: nil)
        #expect(manual.due.isEmpty)
        #expect(manual.next == nil)
        #expect(due(.manual, lastEnded: now - 100 * hour).due.isEmpty)
    }

    @Test func aPendingBackupGetsNoSecond() {
        let pending = due(.every(hours: 1), lastEnded: now - 2 * hour, pending: true)
        #expect(pending.due.isEmpty)
        #expect(pending.next == nil)
    }

    /// The last ended backup counts whatever its state, so this holds for a
    /// backup that failed after its retries too.
    @Test func aRecentlyEndedBackupWaitsForTheNextTime() {
        #expect(due(.every(hours: 1), lastEnded: now - 60).due.isEmpty)
    }

    @Test func dailyIsDueOncePerDayAtItsTime() {
        let daily = BackupSchedule.daily(hour: 9, minute: 30)
        // 09:30 in Stockholm is 08:30 UTC in winter.
        #expect(daily.nextBackup(after: at("2027-01-15T07:00:00Z"), calendar: stockholm) == at("2027-01-15T08:30:00Z"))
        #expect(daily.nextBackup(after: at("2027-01-15T08:40:00Z"), calendar: stockholm) == at("2027-01-16T08:30:00Z"))
        // Now is 13:00 in Stockholm. Backed up after today's time: not due.
        #expect(due(daily, lastEnded: at("2027-01-15T09:00:00Z")).due.isEmpty)
        // Backed up yesterday after its time: today's is due.
        #expect(due(daily, lastEnded: at("2027-01-14T09:00:00Z")).due == [set])
        // Backed up two days ago: one backup, not two.
        #expect(due(daily, lastEnded: at("2027-01-13T09:00:00Z")).due == [set])
    }

    /// 2027-03-28 has no 02:30 in Stockholm, and 2027-10-31 has two.
    @Test(arguments: [
        ("2027-03-27T02:00:00Z", "2027-03-28", "2027-03-29"),
        ("2027-10-30T01:00:00Z", "2027-10-31", "2027-11-01"),
    ])
    func dailyIsDueOnceOnDaylightSavingDays(_ dayBefore: String, _ day: String, _ dayAfter: String) throws {
        let daily = BackupSchedule.daily(hour: 2, minute: 30)
        let local = Date.ISO8601FormatStyle(timeZone: stockholm.timeZone).year().month().day()
        let first = try #require(daily.nextBackup(after: at(dayBefore), calendar: stockholm))
        #expect(first.formatted(local) == day)
        // A backup ending five minutes later, in the first of two 02:35s in
        // October, waits for the next day.
        let second = try #require(daily.nextBackup(after: first + 5 * 60, calendar: stockholm))
        #expect(second.formatted(local) == dayAfter)
    }

    @Test func anIntervalCountsElapsedTimeAcrossDaylightSaving() {
        let beforeChange = at("2027-03-28T00:30:00Z")
        #expect(BackupSchedule.every(hours: 2).nextBackup(after: beforeChange, calendar: stockholm) == beforeChange + 2 * hour)
    }
}

struct NextBackupTests {
    private let now = at("2027-01-15T12:00:00Z")
    private let set = BackupSet(id: UUID(), planID: UUID(), destinationID: UUID(), repository: "/r", repositoryID: "abc", storageClass: nil, schedule: .every(hours: 1))

    private func next(_ status: BackupScheduler.Status, schedule: BackupSchedule? = .every(hours: 1)) -> BackupScheduler.Status.Next {
        var set = set
        set.schedule = schedule
        return status.next(of: set, now: now, calendar: stockholm)
    }

    private func ended(_ date: Date) -> BackupScheduler.Status {
        BackupScheduler.Status(lastBackups: [set.id: LastBackup(id: set.id, endedAt: date, state: .finished)])
    }

    @Test func saysWhatComesNext() {
        #expect(next(.init(), schedule: nil) == .manual)
        #expect(next(.init()) == .due(since: nil))
        #expect(next(ended(now - hour / 2)) == .at(now + hour / 2))
        #expect(next(ended(now - 3 * hour)) == .due(since: now - 2 * hour))
    }
}

struct SavedBeforeSchedulesTests {
    @Test func aBackupSetWithoutAScheduleLoadsAsManual() throws {
        let json = """
            {"destinationID":"\(UUID())","id":"\(UUID())","planID":"\(UUID())","repository":"/r","repositoryID":"abc"}
            """
        let set = try JSONDecoder().decode(BackupSet.self, from: Data(json.utf8))
        #expect(set.schedule == nil)
    }

    @Test func aScheduleIsSavedAndLoadsBack() throws {
        for schedule in [BackupSchedule.manual, .every(hours: 6), .daily(hour: 21, minute: 15)] {
            let set = BackupSet(id: UUID(), planID: UUID(), destinationID: UUID(), repository: "/r", repositoryID: "abc", storageClass: nil, schedule: schedule)
            #expect(try JSONDecoder().decode(BackupSet.self, from: JSONEncoder().encode(set)) == set)
        }
    }

    @Test func anOperationWithoutABackupSetLoads() throws {
        let operation = ResticOperation(command: ResticCommand(name: "backup"), repository: "/r", savedAt: .now)
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(operation)) as? [String: Any])
        object["backupSet"] = nil
        let loaded = try JSONDecoder().decode(ResticOperation.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(loaded.backupSet == nil)
        #expect(loaded.id == operation.id)
    }
}

/// A clock that tests move by hand.
private final class Clock: Sendable {
    private let date = Mutex(at("2027-01-15T12:00:00Z"))
    var now: Date { date.withLock { $0 } }
    func advance(_ interval: TimeInterval) { date.withLock { $0 += interval } }
}

private final class Recorder<Value: Sendable>: Sendable {
    private let all = Mutex<[Value]>([])
    private let ever = Mutex<[Value]>([])
    var list: [Value] { all.withLock { $0 } }
    /// Everything ever set, also what was later cleared.
    var history: [Value] { ever.withLock { $0 } }
    func set(_ values: [Value]) {
        all.withLock { $0 = values }
        ever.withLock { $0 += values }
    }
    func append(_ value: Value) { all.withLock { $0.append(value) } }
}

/// The scheduler and the runner it adds backups to, on stores in a folder of
/// its own, with a shell script in restic's place.
private struct Setup {
    let folder: URL
    let clock = Clock()
    let problems = Recorder<MenuBarStatus.Problem>()
    let awake = Recorder<String>()
    let runner: OperationRunner
    let scheduler: BackupScheduler
    let operations: OperationStore
    let sets: BackupSetStore
    let lastBackups: LastBackupStore
    let plan = BackupPlan(id: UUID(), name: "Documents", folders: ["/Users/me/Documents", "/Users/me/-odd"])
    let destination: Destination
    let stub: URL

    init(folder: URL, restic: URL? = nil, repositories: OperationRunner.Repositories? = nil, lastBackups: URL? = nil) throws {
        self.folder = folder
        stub = folder.appending(path: "restic")
        operations = OperationStore(folder: folder.appending(path: "operations"))
        sets = BackupSetStore(folder: folder.appending(path: "sets"))
        self.lastBackups = LastBackupStore(folder: lastBackups ?? folder.appending(path: "last"))
        let plans = BackupPlanStore(folder: folder.appending(path: "plans"))
        let destinations = DestinationStore(folder: folder.appending(path: "destinations"))
        destination = Destination(id: UUID(), name: "Disk", kind: .folder(path: folder.appending(path: "destination").path))
        try plans.save(plan)
        try destinations.save(destination)

        let clock = clock, problems = problems, awake = awake
        let box = Mutex<BackupScheduler?>(nil)
        runner = OperationRunner(
            store: operations,
            restic: ResticRunner(executable: restic ?? stub, gracePeriod: .seconds(5)),
            repositories: repositories ?? { ResticRepository(location: $0, password: "the password") },
            now: { clock.now },
            onEnded: { operation in box.withLock { $0 }?.ended(operation) },
            keepAwake: KeepAwake { reason in
                awake.append("hold \(reason)")
                return { awake.append("release") }
            })
        scheduler = BackupScheduler(
            operations: runner, sets: sets, plans: plans, destinations: destinations,
            lastBackups: self.lastBackups, now: { clock.now }, calendar: { stockholm },
            onProblems: problems.set)
        box.withLock { $0 = scheduler }
    }

    func script(_ text: String) throws {
        try Data("#!/bin/sh\ncd '\(folder.path)'\n\(confirming)\n\(text)\n".utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
    }

    @discardableResult
    func backupSet(_ schedule: BackupSchedule?, repository: String = "/r") throws -> BackupSet {
        let set = BackupSet(id: UUID(), planID: plan.id, destinationID: destination.id, repository: repository, repositoryID: "abc", storageClass: nil, schedule: schedule)
        try sets.save(set)
        return set
    }

    func start() async {
        await runner.start()
        await scheduler.start()
    }

    /// Until every backup has run, and the scheduler has seen each end.
    func settle() async {
        await runner.idle()
        await scheduler.evaluate()
        await runner.idle()
    }

    func read(_ name: String) -> String {
        (try? String(contentsOf: folder.appending(path: name), encoding: .utf8)) ?? ""
    }

    func waitFor(_ name: String) async throws {
        while !FileManager.default.fileExists(atPath: folder.appending(path: name).path) {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    var last: [LastBackup] { lastBackups.loadAll().items }
}

private func withSetup(restic: URL? = nil, _ body: (Setup) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(Setup(folder: folder, restic: restic))
}

struct BackupSchedulerTests {
    /// Only its own: another backup set's record and problem stay.
    @Test(.timeLimit(.minutes(1)))
    func aRemovedBackupSetIsNotBackedUpAndLeavesNoProblem() async throws {
        try await withSetup { setup in
            // Exit 3: some files could not be read.
            try setup.script("echo run >>runs; exit 3")
            let set = try setup.backupSet(.every(hours: 1)), other = try setup.backupSet(.manual, repository: "/other")
            await setup.start()
            try await setup.scheduler.backUpNow(other.id)
            await setup.settle()
            #expect(await setup.runner.all().map(\.state) == [.incomplete, .incomplete])

            try await setup.scheduler.remove(set.id)
            #expect(setup.sets.loadAll().items == [other])
            #expect(setup.last.map(\.id) == [other.id])
            // Also on disk, for the next launch.
            #expect(await setup.runner.all().map(\.backupSet) == [other.id])
            #expect(setup.operations.loadAll().items.map(\.backupSet) == [other.id])

            let runs = setup.read("runs")
            setup.clock.advance(2 * 60 * 60)
            await setup.settle()
            #expect(setup.read("runs") == runs)
            await #expect(throws: BackupScheduler.Failure.self) { try await setup.scheduler.backUpNow(set.id) }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aBackupSetIsNotRemovedWhileItsBackupRuns() async throws {
        try await withSetup { setup in
            try setup.script("touch running; while [ ! -e go ]; do sleep 0.05; done")
            let set = try setup.backupSet(.manual)
            await setup.start()
            try await setup.scheduler.backUpNow(set.id)
            try await setup.waitFor("running")
            await #expect(throws: BackupScheduler.Failure.self) { try await setup.scheduler.remove(set.id) }
            #expect(setup.sets.loadAll().items == [set])

            try Data().write(to: setup.folder.appending(path: "go"))
            await setup.settle()
            try await setup.scheduler.remove(set.id)
            #expect(setup.sets.loadAll().items.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aBackupSetIsNotRemovedWhileItsBackupWaits() async throws {
        try await withSetup { setup in
            let set = try setup.backupSet(.manual)
            // Only the scheduler, so the backup stays waiting.
            await setup.scheduler.start()
            try await setup.scheduler.backUpNow(set.id)
            await #expect(throws: BackupScheduler.Failure.self) { try await setup.scheduler.remove(set.id) }
            #expect(setup.sets.loadAll().items == [set])
        }
    }

    /// As from a window that still shows it.
    @Test func aRemovedBackupSetDoesNotComeBack() async throws {
        try await withSetup { setup in
            // Any backup finishes.
            try setup.script("exit 0")
            let set = try setup.backupSet(.manual)
            await setup.start()
            try await setup.scheduler.setSchedule(.every(hours: 6), of: set.id)
            #expect(setup.sets.loadAll().items.map(\.schedule) == [.every(hours: 6)])
            await setup.settle()
            try await setup.scheduler.remove(set.id)
            await #expect(throws: BackupScheduler.Failure.self) { try await setup.scheduler.setSchedule(.daily(hour: 1, minute: 0), of: set.id) }
            await #expect(throws: BackupScheduler.Failure.self) { try await setup.scheduler.backUpNow(set.id) }
            #expect(setup.sets.loadAll().items.isEmpty)
            #expect(setup.problems.list.isEmpty)
        }
    }

    /// A restore has its own copy of what it needs.
    @Test(.timeLimit(.minutes(1)))
    func removingABackupSetKeepsItsRestores() async throws {
        try await withSetup { setup in
            let set = try setup.backupSet(.manual)
            // Only the scheduler, so the restore stays waiting.
            await setup.scheduler.start()
            let id = try await setup.runner.add(ResticCommand(name: "restore"), to: "/r", backupSet: set.id)
            try await setup.scheduler.remove(set.id)
            #expect(await setup.runner.all().map(\.id) == [id])
        }
    }

    @Test func eachFolderOfThePlanLeavesOutItsOwn() {
        let plan = BackupPlan(id: UUID(), name: "Plan", folders: ["/", "/a*b"])
        let command = BackupScheduler.backupCommand(plan: plan, destination: Destination(id: UUID(), name: "Disk", kind: .folder(path: "/unused")), storageClass: nil)
        #expect(command.arguments == [
            "--exclude", "/.Spotlight-V100", "--exclude", "/.Trashes",
            "--exclude", #"/a\*b/.Spotlight-V100"#, "--exclude", #"/a\*b/.Trashes"#,
            "--", "/", "/a*b",
        ])
    }

    /// The checks before and after it get the same options.
    @Test(.timeLimit(.minutes(1)), arguments: S3StorageClass.allCases)
    func aBackupToS3GetsItsBackupSetsStorageClass(_ storageClass: S3StorageClass) async throws {
        try await withSetup { setup in
            let s3 = Destination(id: setup.destination.id, name: "S3", kind: .s3(region: "eu-north-1", bucket: "bucket", path: ""))
            try DestinationStore(folder: setup.folder.appending(path: "destinations")).save(s3)
            let set = BackupSet(id: UUID(), planID: setup.plan.id, destinationID: s3.id, repository: "/r", repositoryID: "abc", storageClass: storageClass)
            try setup.sets.save(set)
            // Only the scheduler, so the operation stays as it was added.
            await setup.scheduler.start()
            try await setup.scheduler.backUpNow(set.id)
            let operation = try #require(await setup.runner.all().first)
            let options = ["-o", "s3.region=eu-north-1", "-o", "s3.storage-class=\(storageClass.rawValue)"]
            #expect(operation.command.name == "backup")
            #expect(operation.command.arguments.starts(with: options))
            #expect(operation.confirmation?.resticOptions == options)
        }
    }

    /// Or the folder would be missing from a backup that says it finished.
    @Test(arguments: ["/disk/.Trashes", "/disk/.Trashes/", "/disk/.Trashes/mine", "/disk/.Trashes/\u{301}x"])
    func aFolderOfThePlanIsNeverLeftOut(_ chosen: String) {
        let plan = BackupPlan(id: UUID(), name: "Plan", folders: ["/disk", chosen])
        let command = BackupScheduler.backupCommand(plan: plan, destination: Destination(id: UUID(), name: "Disk", kind: .folder(path: "/unused")), storageClass: nil)
        let options = command.arguments.prefix { $0 != "--" }
        #expect(!options.contains("/disk/.Trashes"))
        #expect(options.contains("/disk/.Spotlight-V100"))
    }

    @Test(.timeLimit(.minutes(1)))
    func aDueSetIsBackedUpAndTheEndRecordedThenWaitsForItsNextTime() async throws {
        try await withSetup { setup in
            try setup.script(#"printf '%s\n' "$@" >>args"#)
            let set = try setup.backupSet(.every(hours: 1))
            await setup.start()
            await setup.settle()
            // restic's own --json comes first, from the runner.
            #expect(setup.read("args") == """
                backup
                --json
                --exclude
                /Users/me/Documents/.Spotlight-V100
                --exclude
                /Users/me/Documents/.Trashes
                --exclude
                /Users/me/-odd/.Spotlight-V100
                --exclude
                /Users/me/-odd/.Trashes
                --
                /Users/me/Documents
                /Users/me/-odd

                """)
            #expect(setup.last == [LastBackup(id: set.id, endedAt: setup.clock.now, state: .finished)])

            setup.clock.advance(59 * 60)
            await setup.scheduler.evaluate()
            await setup.settle()
            #expect(setup.read("args").components(separatedBy: "backup\n").count == 2)

            setup.clock.advance(60)
            await setup.scheduler.evaluate()
            await setup.settle()
            #expect(setup.read("args").components(separatedBy: "backup\n").count == 3)
            #expect(setup.problems.list.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aManualSetOrOneWithoutAScheduleIsNeverBackedUpByItself() async throws {
        try await withSetup { setup in
            try setup.script("echo run >>runs")
            try setup.backupSet(.manual)
            try setup.backupSet(nil, repository: "/other")
            await setup.start()
            setup.clock.advance(1000 * hour)
            await setup.scheduler.evaluate()
            await setup.settle()
            #expect(setup.read("runs").isEmpty)
            #expect(setup.last.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aBackupThatFailedAfterItsRetriesWaitsForItsNextTime() async throws {
        try await withSetup { setup in
            try setup.script("echo run >>runs; exit 1")
            let set = try setup.backupSet(.every(hours: 2))
            await setup.start()
            await setup.settle()
            for wait in [5, 15, 60] as [TimeInterval] {
                setup.clock.advance(wait * 60)
                await setup.runner.startDue()
                await setup.settle()
            }
            #expect(setup.read("runs") == String(repeating: "run\n", count: 4))
            #expect(setup.last == [LastBackup(id: set.id, endedAt: setup.clock.now, state: .failed)])
            #expect(await setup.runner.all().map(\.state) == [.failed])

            setup.clock.advance(hour)
            await setup.scheduler.evaluate()
            await setup.settle()
            #expect(setup.read("runs") == String(repeating: "run\n", count: 4))

            setup.clock.advance(hour)
            await setup.scheduler.evaluate()
            await setup.settle()
            #expect(setup.read("runs") == String(repeating: "run\n", count: 5))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aPendingBackupGetsNoSecondAndBackUpNowWaitsForIt() async throws {
        try await withSetup { setup in
            try setup.script("echo run >>runs; touch started; while [ ! -e go ]; do sleep 0.05; done")
            let set = try setup.backupSet(.every(hours: 1))
            await setup.start()
            try await setup.waitFor("started")
            setup.clock.advance(5 * hour)
            await setup.scheduler.evaluate()
            try await setup.scheduler.backUpNow(set.id)
            #expect(await setup.runner.all().count == 1)
            #expect(await setup.scheduler.status().active == [set.id: .calculatingSize])
            FileManager.default.createFile(atPath: setup.folder.appending(path: "go").path, contents: nil)
            await setup.settle()
            #expect(setup.read("runs") == "run\n")
            #expect(await setup.scheduler.status().active.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func backUpNowBacksUpAManualSet() async throws {
        try await withSetup { setup in
            try setup.script("echo run >>runs")
            let set = try setup.backupSet(.manual)
            await setup.start()
            try await setup.scheduler.backUpNow(set.id)
            await setup.settle()
            #expect(setup.read("runs") == "run\n")
            #expect(await setup.scheduler.status().lastBackups[set.id]?.state == .finished)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func theMenuShowsEachBackupSetWithItsOwnProgress() async throws {
        try await withSetup { setup in
            // The size depends on the repository.
            try setup.script(#"""
                case "$RESTIC_REPOSITORY" in /a) done=25 ;; *) done=50 ;; esac
                echo "{\"message_type\":\"status\",\"total_bytes\":100,\"bytes_done\":$done}"
                while [ ! -e go ]; do sleep 0.05; done
                """#)
            #expect(await setup.scheduler.menu().backups.isEmpty)
            let sets = try [setup.backupSet(.manual, repository: "/a"), setup.backupSet(.manual, repository: "/b")]
            try setup.backupSet(.manual, repository: "/idle")
            await setup.start()
            for set in sets { try await setup.scheduler.backUpNow(set.id) }
            func activities() async -> [BackupActivity?] { await setup.scheduler.menu().backups.map(\.activity) }
            // Until both messages have been read.
            while await activities().count(where: { if case .backingUp = $0 { true } else { false } }) < 2 {
                try await Task.sleep(for: .milliseconds(20))
                setup.clock.advance(1)
            }
            let shown = await activities()
            #expect(shown.count == 3)
            for done in [25, 50] as [UInt64] {
                #expect(shown.contains(.backingUp(.init(bytesDone: done, bytesTotal: 100))))
            }
            #expect(shown.contains(nil))
            #expect(await setup.scheduler.menu().backups.first?.title == "“Documents” to Disk")

            FileManager.default.createFile(atPath: setup.folder.appending(path: "go").path, contents: nil)
            await setup.settle()
            #expect(await activities() == [nil, nil, nil])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelledBackupIsRecordedAndTheNextFollowsTheSchedule() async throws {
        try await withSetup { setup in
            try setup.script("echo run >>runs; touch started; while :; do sleep 0.05; done")
            let set = try setup.backupSet(.every(hours: 1))
            await setup.start()
            try await setup.waitFor("started")
            await setup.runner.cancelBackup(of: set.id)
            await setup.settle()
            #expect(setup.last == [LastBackup(id: set.id, endedAt: setup.clock.now, state: .cancelled)])
            #expect(setup.read("runs") == "run\n")
            #expect(await setup.scheduler.menu().backups.first?.next == .at(setup.clock.now + hour))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func theMacIsKeptAwakeOnlyWhileABackupRuns() async throws {
        try await withSetup { setup in
            try setup.script("touch started; while [ ! -e go ]; do sleep 0.05; done; exit 1")
            try setup.backupSet(.every(hours: 1))
            await setup.start()
            try await setup.waitFor("started")
            #expect(setup.awake.list == ["hold Backing up"])
            FileManager.default.createFile(atPath: setup.folder.appending(path: "go").path, contents: nil)
            await setup.runner.idle()
            // Released after a failed run as well.
            #expect(setup.awake.list == ["hold Backing up", "release"])

            try await setup.runner.add(ResticCommand(name: "check"), to: "/r")
            await setup.runner.stop()
            #expect(setup.awake.list.count == 2)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aBackupThatCannotBeRecordedIsShown() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A file where the records' folder should be.
        let blocked = folder.appending(path: "last")
        try Data().write(to: blocked)
        let setup = try Setup(folder: folder, lastBackups: blocked)
        try setup.script("echo run >>runs")
        try setup.backupSet(.every(hours: 1))
        await setup.start()
        await setup.settle()
        while !setup.problems.list.map(\.title).contains("Last Backup Not Recorded") {
            try await Task.sleep(for: .milliseconds(20))
        }
        await setup.settle()
        // The folder that should hold the records is a file, so they also
        // cannot be read.
        #expect(setup.problems.list.map(\.title) == ["Last Backup Not Recorded", "Last Backup Can’t Be Read"])
        // Its schedule counts from that end, so it is not backed up again
        // and again.
        #expect(setup.read("runs") == "run\n")
        // The window shows that end too.
        #expect(await setup.scheduler.status().lastBackups.values.map(\.state) == [.finished])
        setup.clock.advance(hour)
        await setup.scheduler.evaluate()
        await setup.settle()
        #expect(setup.read("runs") == "run\nrun\n")
    }

    @Test(.timeLimit(.minutes(1)))
    func anUnreadableRecordIsShownAndItsSetBackedUp() async throws {
        try await withSetup { setup in
            try setup.script("echo run >>runs")
            let set = try setup.backupSet(.every(hours: 1))
            try FileManager.default.createDirectory(at: setup.lastBackups.folder, withIntermediateDirectories: true)
            try Data("{".utf8).write(to: setup.lastBackups.folder.appending(path: "\(set.id.uuidString).json"))
            await setup.start()
            await setup.settle()
            #expect(setup.read("runs") == "run\n")
            #expect(setup.problems.history.first?.title == "Last Backup Can’t Be Read")
            // The end wrote the file afresh.
            #expect(setup.last.map(\.id) == [set.id])
            await setup.scheduler.evaluate()
            #expect(setup.problems.list.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func backUpNowBeforeTheStartIsRefused() async throws {
        try await withSetup { setup in
            let set = try setup.backupSet(.manual)
            await #expect(throws: BackupScheduler.Failure.self) { try await setup.scheduler.backUpNow(set.id) }
            #expect(await setup.runner.all().isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aPlanWithoutFoldersIsShownAndNotBackedUp() async throws {
        try await withSetup { setup in
            try setup.script("echo run >>runs")
            let empty = BackupPlan(id: setup.plan.id, name: "Documents", folders: [])
            try BackupPlanStore(folder: setup.folder.appending(path: "plans")).save(empty)
            let set = try setup.backupSet(.manual)
            await setup.start()
            await #expect(throws: BackupScheduler.Failure.self) { try await setup.scheduler.backUpNow(set.id) }
            #expect(setup.problems.list.map(\.title) == ["Backup Not Started"])
            #expect(setup.read("runs").isEmpty)
        }
    }
}

private actor SavedPassword: EncryptionPasswordStore {
    let password: String
    init(_ password: String) { self.password = password }
    func load() -> String? { password }
    func save(_ password: String) {}
}

private actor NoKey: S3AccessKeyStore {
    func savedID() -> String? { nil }
    func load() -> S3AccessKey? { nil }
    func save(_ key: S3AccessKey) {}
    func remove() {}
}

/// The bundled restic, on a repository in the test's own folder.
struct BackUpNowWithResticTests {
    @Test(.timeLimit(.minutes(1)))
    func backUpNowConfirmsItsSnapshotAndRefusesAnotherRepository() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: source.appending(path: "file.txt"))
        let destination = folder.appending(path: "destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        let password = "correct horse battery"
        let sets = BackupSets(store: BackupSetStore(folder: folder.appending(path: "sets")), passwords: SavedPassword(password), s3AccessKeys: NoKey())
        let plan = BackupPlan(id: UUID(), name: "Source", folders: [source.path])
        try BackupPlanStore(folder: folder.appending(path: "plans")).save(plan)
        let disk = Destination(id: UUID(), name: "Disk", kind: .folder(path: destination.path))
        try DestinationStore(folder: folder.appending(path: "destinations")).save(disk)
        let set = try await sets.create(plan: plan, destination: disk, storageClass: nil, newPassword: nil)

        let ended = Recorder<ResticOperation.State>()
        let runner = OperationRunner(
            store: OperationStore(folder: folder.appending(path: "operations")),
            repositories: { try await sets.repository(at: $0) }, onEnded: { ended.append($0.state) })
        let scheduler = BackupScheduler(
            operations: runner, sets: sets.store,
            plans: BackupPlanStore(folder: folder.appending(path: "plans")),
            destinations: DestinationStore(folder: folder.appending(path: "destinations")),
            lastBackups: LastBackupStore(folder: folder.appending(path: "last")))
        await runner.start()
        await scheduler.start()
        try await scheduler.backUpNow(set.id)
        await runner.idle()
        #expect(await runner.all().isEmpty)

        let process = Process()
        process.executableURL = ResticRunner.bundled
        process.arguments = ["snapshots", "--json", "--no-cache", "--no-lock"]
        process.environment = ["RESTIC_REPOSITORY": set.repository, "RESTIC_PASSWORD": password, "HOME": NSHomeDirectory()]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        struct Snapshot: Decodable { var paths: [String] }
        let snapshots = try JSONDecoder().decode([Snapshot].self, from: data)
        #expect(snapshots.map(\.paths) == [[source.path]])
        // Finished means that Svalbard found that snapshot itself.
        #expect(ended.list == [.finished])

        // With another repository in its place, nothing is written to it.
        let repository = URL(filePath: set.repository), aside = folder.appending(path: "aside")
        try FileManager.default.moveItem(at: repository, to: aside)
        let made = await ResticRunner().run(
            ResticCommand(name: "init", arguments: ["--no-cache"]), in: ResticRepository(location: set.repository, password: password))
        #expect(made.outcome == .finished)
        try await scheduler.backUpNow(set.id)
        await runner.idle()
        #expect(await runner.all().first?.lastError?.outcome == .otherRepository)
        #expect(ended.list == [.finished, .failed])
        #expect(try FileManager.default.contentsOfDirectory(atPath: set.repository + "/snapshots").isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSnapshotOrRepositoryThatIsGoneIsNotConfirmed() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "file.txt")
        try Data("hello".utf8).write(to: source)
        let location = folder.appending(path: "repository")
        let repository = ResticRepository(location: location.path, password: "disposable")
        let id = Mutex<String?>(nil)
        _ = await ResticRunner().run(ResticCommand(name: "init", arguments: ["--no-cache"]), in: repository) { message in
            if case .initialized(let new) = message { id.withLock { $0 = new } }
        }
        let confirmation = BackupConfirmation(repositoryID: try #require(id.withLock { $0 }), resticOptions: [])
        let restic: BackupConfirmation.Restic = { await ResticRunner().run($0, in: repository, onMessage: $1) }
        let backup = await ResticRunner().run(ResticCommand(name: "backup", arguments: ["--no-cache", "--", source.path]), in: repository)
        #expect(await confirmation.confirm(backup, restic) == backup)

        let snapshot = try #require(backup.summary?.snapshotId)
        try FileManager.default.removeItem(at: location.appending(path: "snapshots/\(snapshot)"))
        #expect(await confirmation.confirm(backup, restic).outcome == .notConfirmed)

        // As an empty mount point, once its share has vanished.
        try FileManager.default.removeItem(at: location)
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        let gone = await confirmation.confirm(backup, restic)
        #expect(gone.outcome == .notConfirmed)
        #expect(gone.errorText == "Not confirmed at the destination: the repository is no longer there.")
    }
}
