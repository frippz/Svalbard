import Foundation
import OSLog
import Synchronization

/// Owns every operation, and finishes each by starting its next run after a
/// quit, crash, relaunch or failure: docs/backup-runner.md#shape. One restic
/// process at a time for each repository, except a backup beside an archive
/// restore: `ResticOperation.mayRun(beside:)`.
actor OperationRunner {
    /// Reads a repository's secrets for one run.
    typealias Repositories = @Sendable (_ location: String) async throws -> ResticRepository

    private let store: OperationStore
    private let restic: ResticRunner
    private let volumes: Volumes
    private let repositories: Repositories
    private let now: @Sendable () -> Date
    private let onProblems: @Sendable ([MenuBarStatus.Problem]) -> Void
    private let onEnded: @Sendable (ResticOperation) -> Void
    private let onChange: @Sendable () -> Void
    private let keepAwake: KeepAwake

    private var operations: [ResticOperation.ID: ResticOperation] = [:]
    private var unreadable: [URL] = []
    private var runs: [ResticOperation.ID: Task<Void, Never>] = [:]
    private var timer: Task<Void, Never>?
    private var quitting = false
    private var starting = false
    private var launched = false
    /// The running backups' and restores' latest progress. Written outside
    /// the actor, as restic prints it.
    private let progress = Progress()

    init(
        store: OperationStore,
        restic: ResticRunner = ResticRunner(),
        volumes: Volumes = .system,
        repositories: @escaping Repositories,
        now: @escaping @Sendable () -> Date = Date.init,
        onProblems: @escaping @Sendable ([MenuBarStatus.Problem]) -> Void = { _ in },
        onEnded: @escaping @Sendable (ResticOperation) -> Void = { _ in },
        onChange: @escaping @Sendable () -> Void = {},
        keepAwake: KeepAwake = .system
    ) {
        self.store = store
        self.restic = restic
        self.volumes = volumes
        self.repositories = repositories
        self.now = now
        self.onProblems = onProblems
        self.onEnded = onEnded
        self.onChange = onChange
        self.keepAwake = keepAwake
    }

    /// At launch: stops what a crashed Svalbard left running, then starts
    /// what is due. Only the first call does anything, since a second would
    /// take this Svalbard's own restic for a leftover.
    func start() async {
        guard !starting else { return }
        starting = true
        let loaded = store.loadAll()
        unreadable = loaded.unreadable
        for file in unreadable {
            Self.logger.error("Svalbard could not read the saved operation \(file.path, privacy: .public); it is left as it is")
        }
        var operations = loaded.items
        for index in operations.indices where operations[index].state == .pending {
            if let run = operations[index].currentRun {
                await Self.stopLeftover(run, of: restic)
                operations[index].currentRun = nil
            }
            // A crash came between the user's cancel and its end.
            if operations[index].cancelRequested {
                operations[index].state = .cancelled
                onEnded(operations[index])
            }
        }
        // Only now, so no run starts while a leftover is being stopped, not
        // even one added meanwhile.
        for operation in operations {
            self.operations[operation.id] = operation
            keep(operation)
        }
        launched = true
        reportProblems()
        startDue()
    }

    /// Saves the operation, and starts it when its repository is free. Throws
    /// when it cannot be saved, and then it never starts.
    @discardableResult
    func add(_ command: ResticCommand, to repository: String, backupSet: BackupSet.ID? = nil, restore: Restore? = nil, confirmation: BackupConfirmation? = nil) throws -> ResticOperation.ID {
        let operation = ResticOperation(command: command, repository: repository, savedAt: now(), backupSet: backupSet, restore: restore, confirmation: confirmation)
        try store.save(operation)
        operations[operation.id] = operation
        Self.logger.notice("Operation \(operation.id, privacy: .public) saved: restic \(command.name, privacy: .public)")
        startDue()
        return operation.id
    }

    /// Ends the operation as cancelled. That is saved before restic is
    /// stopped, so a quit or crash in between cannot make it a failure that
    /// is retried.
    func cancel(_ id: ResticOperation.ID) {
        guard var operation = operations[id], operation.state == .pending else { return }
        operation.cancelRequested = true
        operations[id] = operation
        save(operation)
        Self.logger.notice("Operation \(id, privacy: .public) cancelled by the user")
        if let run = runs[id] {
            run.cancel()
        } else {
            operation.state = .cancelled
            operations[id] = operation
            onEnded(operation)
            keep(operation)
            // What waited behind it.
            startDue()
        }
    }

    /// Cancels the backup set's waiting or running backup.
    func cancelBackup(of set: BackupSet.ID) {
        for operation in pendingBackups where operation.backupSet == set { cancel(operation.id) }
    }

    /// Drops the ended backups of a backup set that was removed, since no
    /// later backup can clear their problems.
    func removeEndedBackups(of set: BackupSet.ID) {
        for operation in operations.values where operation.command.isBackup && operation.backupSet == set && operation.state != .pending {
            Self.logger.notice("The \(operation.state.rawValue, privacy: .public) backup \(operation.id, privacy: .public) is no longer shown, since its backup set was removed")
            remove(operation)
        }
        reportProblems()
    }

    /// Takes an ended restore off the list. Restored files stay.
    func removeRestore(_ id: ResticOperation.ID) throws {
        guard let operation = operations[id], operation.restore != nil, operation.state != .pending else { return }
        try store.remove(id)
        operations[id] = nil
        Self.logger.notice("Restore \(id, privacy: .public) removed from the list")
        reportProblems()
    }

    /// Every restore, newest first, and how far the running ones are.
    func restores() -> [RestoreProgress] {
        all().reversed().compactMap { operation in
            guard operation.restore != nil else { return nil }
            let reading = progress.restores.withLock { $0[operation.id] }
            return RestoreProgress(
                operation: operation, isRunning: runs[operation.id] != nil,
                status: reading?.status,
                packsAwaited: reading?.packsAwaited)
        }
    }

    /// Starts each repository's earliest saved operation when it is due and
    /// no run of that repository is going, and sets a timer for the next one.
    /// A backup and an archive restore do not wait for each other.
    /// Also called on wake, and after every operation that is added or ends,
    /// so `onChange` is called here.
    func startDue() {
        guard launched, !quitting else { return }
        let date = now()
        var ahead = runs.keys.compactMap { operations[$0] }
        for operation in waiting {
            let blocking = ahead.filter { !operation.mayRun(beside: $0) }
            // What waits for an archive restore, such as removing snapshots,
            // does so for up to days, and must not hold back backups too.
            if blocking.contains(where: \.isArchiveRestore) { continue }
            // Later operations wait their turn, also while this one waits to
            // be retried.
            ahead.append(operation)
            if blocking.isEmpty, operation.nextRun ?? .distantPast <= date {
                runs[operation.id] = Task { await self.run(operation.id) }
            }
        }
        setTimer(after: date)
        onChange()
    }

    /// Pending operations without a run, in the order they were saved.
    private var waiting: [ResticOperation] {
        operations.values
            .filter { $0.state == .pending && runs[$0.id] == nil }
            .sorted { $0.savedAt < $1.savedAt }
    }

    /// For a full quit: stops restic, and leaves each operation to start
    /// again at the next launch, not counting the stopped run as a failure.
    func stop() async {
        quitting = true
        timer?.cancel()
        let running = Array(runs.values)
        running.forEach { $0.cancel() }
        for run in running { await run.value }
    }

    /// Returns once no run is going. For tests.
    func idle() async {
        while let run = runs.values.first { await run.value }
    }

    func all() -> [ResticOperation] {
        operations.values.sorted { $0.savedAt < $1.savedAt }
    }

    private var pendingBackups: [ResticOperation] {
        operations.values.filter { $0.state == .pending && $0.command.isBackup }
    }

    /// What each backup set's waiting or running backup is doing.
    func backups() -> [BackupSet.ID: BackupActivity] {
        var backups: [BackupSet.ID: BackupActivity] = [:]
        for operation in pendingBackups {
            if let set = operation.backupSet { backups[set] = activity(of: operation) }
        }
        return backups
    }

    private func activity(of operation: ResticOperation) -> BackupActivity {
        if operation.cancelRequested { return .cancelling }
        // Before `nextRun`, which a retry keeps while it runs.
        if runs[operation.id] != nil {
            return progress.backups.withLock { $0[operation.id] ?? BackupReading() }.activity(at: now())
        }
        if let retry = operation.nextRun, retry > now() {
            if case .diskNotConnected(let name) = operation.lastError?.outcome { return .retrying(at: retry, disk: name) }
            return .retrying(at: retry)
        }
        return .waiting
    }

    private func run(_ id: ResticOperation.ID) async {
        guard let operation = operations[id] else { return }
        // While data moves: docs/backup-runner.md#sleep-wake-and-quit.
        let awake = Awake(keepAwake, operation.restore != nil ? "Restoring files" : operation.command.isBackup ? "Backing up" : nil)
        awake.hold(true)
        defer { awake.hold(false) }
        var result: ResticResult
        // Before the secrets, since a retry cannot help it.
        if operation.command.isBackup, operation.confirmation == nil {
            return ended(id, ResticResult(outcome: .nothingToConfirm))
        }
        // restic would find no repository, which is not retried.
        if let disk = volumes.disconnectedDisk(of: operation.repository) {
            return ended(id, ResticResult(outcome: .diskNotConnected(name: disk)))
        }
        do {
            let repository = try await repositories(operation.repository)
            // Last before restic starts, which would make a missing folder
            // again, such as on the empty mount point of a disk that is gone:
            // https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/restorer/restorer.go#L381-L385
            if let restore = operation.restore, await !restore.prepareFolder() {
                result = ResticResult(outcome: .restoreFolderMissing)
            } else if let confirmation = operation.confirmation {
                result = await backUp(operation, confirmedBy: confirmation, in: repository)
            } else {
                result = await runRestic(operation.command, for: id, in: repository, awake)
            }
        } catch {
            // The error itself could carry a secret, as Keychain errors can.
            result = ResticResult(outcome: Task.isCancelled
                ? .cancelled
                : .failed(.notStarted(reason: ResticOperation.secretsUnreadable)))
        }
        // Also after exit 0, which restic gives when it found nothing to
        // restore (seen with 0.20.0; unverified as a guarantee). Not after a
        // cancel, which should not wait for a slow disk.
        if result.outcome != .cancelled, let restore = operation.restore {
            result.missing = await restore.missingItems()
            if result.outcome == .finished, !result.missing.isEmpty { result.outcome = .notRestored }
        }
        // It may have been disconnected during the run, and then restic named
        // only the files it could not write (seen with 0.20.0; unverified as
        // a guarantee).
        switch result.outcome {
        case .finished, .someFilesUnreadable, .cancelled: break
        default:
            if let disk = volumes.disconnectedDisk(of: operation.repository) {
                Self.logger.error("The repository's disk was disconnected during operation \(id, privacy: .public)")
                result.outcome = .diskNotConnected(name: disk)
            }
        }
        ended(id, result)
    }

    /// The backup between its checks: docs/backup-runner.md#a-backup-run.
    private func backUp(_ operation: ResticOperation, confirmedBy confirmation: BackupConfirmation, in repository: ResticRepository) async -> ResticResult {
        let check: BackupConfirmation.Restic = { command, onMessage in
            await self.restic.run(command, in: repository, onMessage: onMessage) { await self.started(operation.id, $0) }
        }
        let before = await confirmation.checkRepository(check)
        guard before.outcome == .finished else { return before }
        let result = await runRestic(operation.command, for: operation.id, in: repository)
        return await confirmation.confirm(result, check)
    }

    private func runRestic(_ command: ResticCommand, for id: ResticOperation.ID, in repository: ResticRepository, _ awake: Awake? = nil) async -> ResticResult {
        await restic.run(command, in: repository, onMessage: { [progress, now] message in
            switch message {
            case .status(let status):
                progress.backups.withLock { $0[id, default: BackupReading()].add(status, at: now()) }
            case .restoreStatus, .retrieving:
                let waits = progress.restores.withLock {
                    $0[id, default: RestoreReading()].add(message)
                    return $0[id]?.packsAwaited != nil
                }
                awake?.hold(!waits)
                // Saved at once, for after a crash too.
                if case .retrieving = message { Task { await self.saveRetrieval(id) } }
            default: break
            }
        }, onStart: { process in
            await self.started(id, process)
        })
    }

    private func started(_ id: ResticOperation.ID, _ process: ResticProcess) {
        guard var operation = operations[id] else { return }
        operation.currentRun = process
        if operation.isArchiveRestore, operation.restore?.retrieval?.startedAt == nil {
            operation.restore?.retrieval?.startedAt = now()
        }
        operations[id] = operation
        save(operation)
    }

    /// Keeps what the run said about its retrieval, if anything.
    private func saveRetrieval(_ id: ResticOperation.ID) {
        guard let packs = progress.restores.withLock({ $0[id]?.packsNotReady }), var operation = operations[id] else { return }
        if operation.restore?.retrieval?.requestedAt == nil { operation.restore?.retrieval?.requestedAt = now() }
        operation.restore?.retrieval?.packsNotReady = packs
        operations[id] = operation
        save(operation)
    }

    private func ended(_ id: ResticOperation.ID, _ result: ResticResult) {
        saveRetrieval(id)
        runs[id] = nil
        progress.backups.withLock { $0[id] = nil }
        progress.restores.withLock { $0[id] = nil }
        guard var operation = operations[id] else { return }
        operation.currentRun = nil
        defer {
            operations[id] = operation
            keep(operation)
            reportProblems()
            startDue()
        }
        // A run that ended by itself just before the quit keeps its outcome.
        if quitting && !operation.cancelRequested && result.outcome == .cancelled {
            Self.logger.notice("Operation \(id, privacy: .public) stopped by quitting; it starts again at the next launch")
            return
        }
        switch ResticOperation.next(after: result.outcome, failedRuns: operation.failedRuns,
                              deadline: operation.restore?.retrieval?.deadline, cancelRequested: operation.cancelRequested, now: now()) {
        case .end(let state):
            operation.state = state
            operation.nextRun = nil
            // Before `keep` can remove it, so it is never both gone and
            // unrecorded.
            defer { onEnded(operation) }
            if state.isProblem {
                if state == .failed { operation.failedRuns += 1 }
                operation.lastError = ResticOperation.Failure(result)
                Self.logger.error("Operation \(id, privacy: .public) ended \(state.rawValue, privacy: .public) after \(operation.failedRuns, privacy: .public) failed runs: \(operation.lastError?.summary ?? "", privacy: .private)")
            } else {
                Self.logger.notice("Operation \(id, privacy: .public) ended \(state.rawValue, privacy: .public)")
                if state == .finished { clearProblems(before: operation) }
            }
        case .retry(let date):
            operation.failedRuns += 1
            operation.nextRun = date
            operation.lastError = ResticOperation.Failure(result)
            Self.logger.error("Operation \(id, privacy: .public) failed run \(operation.failedRuns, privacy: .public); it is tried again at \(date.formatted(.iso8601), privacy: .public): \(operation.lastError?.summary ?? "", privacy: .private)")
        }
    }

    /// Writes the operation to disk, or removes it once nothing is left to
    /// show. Failed and incomplete ones stay, so they are shown after a
    /// relaunch too, a backup's until a later one finishes. A restore stays
    /// until the user removes it.
    private func keep(_ operation: ResticOperation) {
        switch operation.state {
        case .finished where operation.restore != nil, .cancelled where operation.restore != nil:
            save(operation)
        case .finished, .cancelled:
            remove(operation)
        case .pending, .failed, .incomplete:
            save(operation)
        }
    }

    /// What a backup set's earlier backups left out is in the backup that
    /// finished, which `BackupConfirmation` confirmed.
    private func clearProblems(before finished: ResticOperation) {
        guard finished.command.isBackup, let set = finished.backupSet else { return }
        for earlier in operations.values where earlier.command.isBackup && earlier.backupSet == set && earlier.state.isProblem {
            Self.logger.notice("Backup \(finished.id, privacy: .public) finished, so the \(earlier.state.rawValue, privacy: .public) backup \(earlier.id, privacy: .public) of its backup set is no longer shown")
            remove(earlier)
        }
    }

    private func remove(_ operation: ResticOperation) {
        operations[operation.id] = nil
        do { try store.remove(operation.id) } catch {
            Self.logger.error("Operation \(operation.id, privacy: .public) ended, but its file could not be removed: \(error, privacy: .public)")
        }
    }

    private func save(_ operation: ResticOperation) {
        do { try store.save(operation) } catch {
            Self.logger.error("Operation \(operation.id, privacy: .public) could not be saved: \(error, privacy: .public)")
        }
    }

    private func reportProblems() {
        let files = unreadable.map {
            MenuBarStatus.Problem(
                title: "Saved Operation Can’t Be Read",
                // Short lines, since a menu does not wrap them.
                detail: """
                    Svalbard can’t tell what \($0.lastPathComponent) asked for.
                    It was not finished, and no backup was changed.
                    The file is kept in \(($0.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath).
                    """,
                action: "Show Details")
        }
        onProblems(all().compactMap(\.problem) + files)
    }

    /// A timer on the clock that counts sleep too. Wake and launch also call
    /// `startDue()`, so a missed timer only delays a run.
    ///
    /// - Parameter date: what was due by then has started, or starts when what
    ///   it waits for ends.
    private func setTimer(after date: Date) {
        timer?.cancel()
        let next = waiting.compactMap(\.nextRun).filter { $0 > date }.min()
        guard let next else { return }
        let wait = max(next.timeIntervalSince(now()), 0)
        timer = Task {
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self.startDue()
        }
    }

    /// Stops a restic that a crashed Svalbard left running, as restic's cancel
    /// does, only when the process with that ID started at the saved time and
    /// is this restic. Otherwise the ID may now belong to another program.
    static func stopLeftover(_ saved: ResticProcess, of restic: ResticRunner) async {
        let program = restic.executable.resolvingSymlinksInPath().path
        guard let live = ResticProcess.running(saved.id), live.process == saved, live.executable == program else {
            logger.notice("No restic left running as process \(saved.id, privacy: .public)")
            return
        }
        logger.notice("Stopping restic left running as process \(saved.id, privacy: .public)")
        kill(saved.id, SIGINT)
        let deadline = ContinuousClock.now + restic.gracePeriod
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            if ResticProcess.running(saved.id)?.process != saved { return }
        }
        guard ResticProcess.running(saved.id)?.process == saved else { return }
        logger.error("restic left running as process \(saved.id, privacy: .public) did not stop, so it is killed")
        kill(saved.id, SIGKILL)
    }

    private final class Progress: Sendable {
        let backups = Mutex<[ResticOperation.ID: BackupReading]>([:])
        let restores = Mutex<[ResticOperation.ID: RestoreReading]>([:])
    }

    /// Holds the Mac awake for a run, except while it only waits. Called
    /// outside the actor, as restic prints.
    private final class Awake: Sendable {
        private let keepAwake: KeepAwake
        private let reason: String?
        private let release = Mutex<(@Sendable () -> Void)?>(nil)

        init(_ keepAwake: KeepAwake, _ reason: String?) {
            self.keepAwake = keepAwake
            self.reason = reason
        }

        func hold(_ hold: Bool) {
            guard let reason else { return }
            release.withLock { release in
                if hold {
                    if release == nil { release = keepAwake.hold(reason) }
                } else {
                    release?()
                    release = nil
                }
            }
        }
    }

    private static let logger = Logger(subsystem: "se.frodlund.Svalbard", category: "operations")
}

/// A restore as the Restores section shows it.
struct RestoreProgress: Sendable, Identifiable {
    var operation: ResticOperation
    var isRunning: Bool
    /// `nil` until restic reports it.
    var status: RestoreStatus?
    /// How many packs S3 is bringing back, while the restore only waits.
    var packsAwaited: Int?

    var id: ResticOperation.ID { operation.id }
}

/// What a running restore said last.
struct RestoreReading: Sendable {
    private(set) var status: RestoreStatus?
    /// As restic said when this run began to wait; `nil` if it did not. Kept
    /// after the wait, unlike `packsAwaited`.
    private(set) var packsNotReady: Int?
    /// `nil` unless it only waits. restic does not say when the wait is over,
    /// so it is once the first data has come:
    /// https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/restorer/filerestorer.go#L209-L215
    private(set) var packsAwaited: Int?
    /// How far the restore was when the wait began, as a later run finds some
    /// files already there.
    private var fractionAtWait: Double?

    mutating func add(_ message: ResticMessage) {
        switch message {
        case .retrieving(let packs):
            packsNotReady = packs
            packsAwaited = packs
            fractionAtWait = nil
        case .restoreStatus(let status):
            self.status = status
            guard packsAwaited != nil else { return }
            if fractionAtWait == nil {
                fractionAtWait = status.fraction
            } else if status.fraction != fractionAtWait {
                packsAwaited = nil
            }
        default: break
        }
    }
}

/// Keeps the Mac from idle sleep until the returned closure is called.
struct KeepAwake: Sendable {
    var hold: @Sendable (_ reason: String) -> @Sendable () -> Void

    /// Covers idle sleep only; closing the lid still sleeps (unverified):
    /// https://developer.apple.com/documentation/foundation/processinfo/activityoptions/idlesystemsleepdisabled
    static let system = KeepAwake { reason in
        let activity = Activity(ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: reason))
        return { ProcessInfo.processInfo.endActivity(activity.token) }
    }

    /// The token `beginActivity` returns, kept only to pass to `endActivity`
    /// (https://developer.apple.com/documentation/foundation/processinfo/endactivity(_:));
    /// that this is safe from another thread is unverified.
    private final class Activity: @unchecked Sendable {
        let token: any NSObjectProtocol
        init(_ token: any NSObjectProtocol) { self.token = token }
    }
}
