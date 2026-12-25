import Foundation
import OSLog
import Synchronization

/// How a backup set's last backup ended. Kept apart from the backup set's own
/// file, so writing it after every backup never risks the set's
/// configuration.
struct LastBackup: Codable, Equatable, Sendable, Identifiable {
    /// The backup set's ID.
    let id: UUID
    var endedAt: Date
    var state: ResticOperation.State
}

typealias LastBackupStore = JSONFileStore<LastBackup>

/// Starts each backup set's backups when its schedule says they are due, and
/// when the user chooses Back Up Now: docs/backup-runner.md#scheduling. The
/// backups themselves are `OperationRunner`'s operations, so they are resumed
/// and retried like any other.
actor BackupScheduler {
    /// What a backup set's view shows.
    struct Status: Equatable, Sendable {
        var lastBackups: [UUID: LastBackup] = [:]
        /// Of the backup sets with a waiting or running backup.
        var active: [UUID: BackupActivity] = [:]

        /// When a backup set without a waiting or running backup is backed up
        /// next.
        enum Next: Equatable, Sendable {
            case manual
            case at(Date)
            /// `nil` when the set was never backed up.
            case due(since: Date?)
        }

        func next(of backupSet: BackupSet, now: Date, calendar: Calendar) -> Next {
            let lastEnded = lastBackups[backupSet.id]?.endedAt
            guard let next = (backupSet.schedule ?? .manual).nextBackup(after: lastEnded, calendar: calendar) else {
                return .manual
            }
            if next > now { return .at(next) }
            return .due(since: lastEnded == nil ? nil : next)
        }
    }

    /// Why no backup was started, or a backup set was not changed. Each says
    /// what to do; the caller adds what is at risk.
    enum Failure: Error, LocalizedError {
        case notStarted
        case noBackupSet
        case noPlan
        case noDestination
        case noFolders
        case notSaved(reason: String)
        case backupPending

        var errorDescription: String? {
            switch self {
            case .notStarted: "Svalbard is still starting. Try again in a moment."
            case .noBackupSet: "The backup set could not be found. Open Svalbard again to see the backup sets it has."
            case .noPlan: "The backup set's plan could not be found. Open the backup plan, or restart Svalbard."
            case .noDestination: "The backup set's destination could not be found. Check Destinations, or restart Svalbard."
            case .noFolders: "The backup plan has no folders. Add a folder to the plan."
            case .notSaved(let reason): "Svalbard could not save the backup to start it: \(reason) Check that Svalbard can write to its folder in Application Support, then try again."
            case .backupPending: "A backup is waiting or running. Cancel it, then try again once it has ended."
            }
        }

        /// For an alert or the menu bar.
        static let risk = "Changes since the last backup are not backed up yet."
    }

    private let operations: OperationRunner
    private let sets: BackupSetStore
    private let plans: BackupPlanStore
    private let destinations: DestinationStore
    private let lastBackups: LastBackupStore
    private let now: @Sendable () -> Date
    private let calendar: @Sendable () -> Calendar
    private let onProblems: @Sendable ([MenuBarStatus.Problem]) -> Void

    private var started = false
    private var timer: Task<Void, Never>?
    /// The last of the evaluations and Back Up Nows, which run one at a time:
    /// two at once could both find a set without a pending backup and each
    /// add one.
    private var queue = Task<Void, Never> {}
    /// By backup set and what failed, so a later success clears it.
    private var problems: [String: MenuBarStatus.Problem] = [:]
    /// When backups ended whose record could not be written. Without it such
    /// a set would look never backed up, and be backed up again at once, for
    /// as long as the writes fail. Written outside the actor, by `ended`.
    private let unrecorded = Mutex<[UUID: LastBackup]>([:])
    private var unreadableRecords: [URL] = []

    init(
        operations: OperationRunner,
        sets: BackupSetStore,
        plans: BackupPlanStore,
        destinations: DestinationStore,
        lastBackups: LastBackupStore,
        now: @escaping @Sendable () -> Date = Date.init,
        calendar: @escaping @Sendable () -> Calendar = { .autoupdatingCurrent },
        onProblems: @escaping @Sendable ([MenuBarStatus.Problem]) -> Void = { _ in }
    ) {
        self.operations = operations
        self.sets = sets
        self.plans = plans
        self.destinations = destinations
        self.lastBackups = lastBackups
        self.now = now
        self.calendar = calendar
        self.onProblems = onProblems
    }

    /// After `OperationRunner.start()`, which must know the saved operations
    /// first, or a pending backup would get a second one.
    func start() async {
        started = true
        await evaluate()
    }

    /// Adds a backup for each backup set that is due, and sets a timer for
    /// the next. Called at start, on wake, when a schedule changes and when a
    /// backup ends.
    func evaluate() async {
        guard started else { return }
        try? await serially { await self.addDue() }
    }

    /// Not the reverse order: a backup that ends between the two reads would
    /// then look neither pending nor recorded, and get a second one. Its
    /// record is written before it stops being pending.
    private func addDue() async {
        let pending = await operations.backups()
        let ended = loadLastBackups()
        let entries = sets.loadAll().items.map {
            BackupSchedule.Entry(
                backupSet: $0.id, schedule: $0.schedule ?? .manual,
                lastEnded: ended[$0.id]?.endedAt, isPending: pending[$0.id] != nil)
        }
        let (due, next) = BackupSchedule.due(entries, now: now(), calendar: calendar())
        for id in due {
            Self.logger.notice("Backup set \(id, privacy: .public) is due")
            try? await add(id)
        }
        setTimer(next)
    }

    /// Adds a backup of the set at once, unless one is already pending.
    func backUpNow(_ id: BackupSet.ID) async throws {
        // Until then the runner does not know the saved operations, so a
        // pending backup would look absent.
        guard started else { throw Failure.notStarted }
        try await serially {
            guard await self.operations.backups()[id] == nil else { return }
            Self.logger.notice("Back Up Now for backup set \(id, privacy: .public)")
            try await self.add(id)
        }
    }

    /// Saves the backup set's new schedule. Serially and from its file, so a
    /// change made while the set is being removed cannot bring it back.
    func setSchedule(_ schedule: BackupSchedule, of id: BackupSet.ID) async throws {
        try await serially {
            guard var set = self.sets.loadAll().items.first(where: { $0.id == id }) else { throw Failure.noBackupSet }
            set.schedule = schedule
            try self.sets.save(set)
        }
        Self.logger.notice("Backup set \(id, privacy: .public) scheduled \(String(describing: schedule), privacy: .public)")
        await evaluate()
    }

    /// Removes the backup set, never anything in its repository. Serially, so
    /// no backup of it can be added between the check and the removal.
    func remove(_ id: BackupSet.ID) async throws {
        // As for `backUpNow`.
        guard started else { throw Failure.notStarted }
        try await serially { try await self.removeIdle(id) }
    }

    private func removeIdle(_ id: BackupSet.ID) async throws {
        guard await operations.backups()[id] == nil else { throw Failure.backupPending }
        // Without its file it is gone, as asked.
        do { try sets.remove(id) } catch CocoaError.fileNoSuchFile {}
        Self.logger.notice("Backup set \(id, privacy: .public) removed; its repository is kept")
        // What is left without the set does no harm, so it cannot fail the
        // removal.
        unrecorded.withLock { $0[id] = nil }
        do { try lastBackups.remove(id) } catch CocoaError.fileNoSuchFile {} catch {
            Self.logger.error("The last backup of the removed backup set \(id, privacy: .public) could not be removed: \(error.localizedDescription, privacy: .public)")
        }
        show("add \(id)", nil)
        show("record \(id)", nil)
        await operations.removeEndedBackups(of: id)
    }

    private func serially(_ work: @escaping @Sendable () async throws -> Void) async throws {
        let previous = queue
        let task = Task {
            await previous.value
            try await work()
        }
        queue = Task { _ = try? await task.value }
        try await task.value
    }

    func status() async -> Status {
        let active = await operations.backups()
        return Status(lastBackups: loadLastBackups(), active: active)
    }

    /// Every backup set as the menu bar menu shows it, and whether some could
    /// not be read. From the stores, since the menu also shows them when no
    /// window has been opened.
    func menu() async -> (backups: [MenuBarStatus.Backup], hasUnreadable: Bool) {
        let status = await status()
        let loaded = sets.loadAll()
        let plans = plans.loadAll().items, destinations = destinations.loadAll().items
        let backups = loaded.items.map { set in
            MenuBarStatus.Backup(
                plan: plans.first { $0.id == set.planID }?.name ?? "Unknown plan",
                destination: destinations.first { $0.id == set.destinationID }?.name ?? "Unknown destination",
                activity: status.active[set.id],
                lastBackup: status.lastBackups[set.id],
                next: status.next(of: set, now: now(), calendar: calendar()))
        }
        return (backups.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }, !loaded.unreadable.isEmpty)
    }

    /// Records how a backup ended. `OperationRunner` calls it before the
    /// operation stops being pending, and it writes at once, so `addDue()`
    /// always sees one of the two.
    nonisolated func ended(_ operation: ResticOperation) {
        guard operation.command.isBackup, let id = operation.backupSet else { return }
        let record = LastBackup(id: id, endedAt: now(), state: operation.state)
        var failure: String?
        do {
            try lastBackups.save(record)
            unrecorded.withLock { $0[id] = nil }
            Self.logger.notice("Backup of backup set \(id, privacy: .public) ended \(operation.state.rawValue, privacy: .public)")
        } catch {
            unrecorded.withLock { $0[id] = record }
            failure = error.localizedDescription
            Self.logger.error("Backup of backup set \(id, privacy: .public) ended \(operation.state.rawValue, privacy: .public), but that could not be recorded: \(error.localizedDescription, privacy: .public)")
        }
        Task { await self.recorded(id, failure: failure) }
    }

    private func recorded(_ id: UUID, failure: String?) async {
        show("record \(id)", failure.map {
            MenuBarStatus.Problem(
                title: "Last Backup Not Recorded",
                detail: """
                    Svalbard could not record when a backup ended: \($0)
                    The backup itself is not affected. Until Svalbard is opened again, its schedule counts from that end.
                    Check that Svalbard can write to its folder in Application Support.
                    """,
                action: "Show Details")
        })
        await evaluate()
    }

    private func add(_ id: BackupSet.ID) async throws {
        do {
            guard let set = sets.loadAll().items.first(where: { $0.id == id }) else { throw Failure.noBackupSet }
            guard let plan = plans.loadAll().items.first(where: { $0.id == set.planID }) else { throw Failure.noPlan }
            guard let destination = destinations.loadAll().items.first(where: { $0.id == set.destinationID }) else {
                throw Failure.noDestination
            }
            guard !plan.folders.isEmpty else { throw Failure.noFolders }
            do {
                try await operations.add(Self.backupCommand(plan: plan, destination: destination, storageClass: set.storageClass), to: set.repository, backupSet: id,
                    confirmation: BackupConfirmation(repositoryID: set.repositoryID, resticOptions: destination.resticOptions(set.storageClass)))
            } catch {
                throw Failure.notSaved(reason: error.localizedDescription)
            }
            show("add \(id)", nil)
        } catch let failure as Failure {
            Self.logger.error("No backup of backup set \(id, privacy: .public) was started: \(failure.localizedDescription, privacy: .public)")
            // It was removed, so nothing could clear the problem.
            if case .noBackupSet = failure { throw failure }
            show("add \(id)", MenuBarStatus.Problem(
                title: "Backup Not Started",
                detail: """
                    \(Failure.risk)
                    \(failure.localizedDescription)
                    """,
                action: "Show Details"))
            throw failure
        }
    }

    /// The plan's folders as they are now, after `--`, so no folder can be
    /// read as an option.
    static func backupCommand(plan: BackupPlan, destination: Destination, storageClass: S3StorageClass?) -> ResticCommand {
        let excludes = plan.folders.flatMap { folder in
            leftOut.map { (folder == "/" ? "" : folder) + "/" + $0 }
                // Leaving it out would also drop a folder of the plan in it,
                // without an error (seen with restic 0.20.0). By the bytes,
                // since "/" and a combining accent are one `Character`.
                .filter { path in !plan.folders.contains { ($0 + "/").utf8.starts(with: (path + "/").utf8) } }
                .flatMap { ["--exclude", ResticCommand.escapedPattern($0)] }
        }
        return ResticCommand(name: "backup", arguments: destination.resticOptions(storageClass) + excludes + ["--"] + plan.folders)
    }

    /// The search index and Trash that macOS keeps at the top of a disk. It
    /// refused restic both, which made every backup of a whole disk incomplete
    /// (seen on macOS 27.3; unverified as a guarantee). Left out only at the
    /// top of a plan's folder, so nothing of the user's deeper down is.
    static let leftOut = [".Spotlight-V100", ".Trashes"]

    private func loadLastBackups() -> [UUID: LastBackup] {
        let loaded = lastBackups.loadAll()
        // A set whose record cannot be read is backed up once more than
        // needed, which loses nothing; its next end writes the file afresh.
        // Shown and logged only when that changes, since the window asks
        // every second.
        guard loaded.unreadable != unreadableRecords else { return byID(loaded.items) }
        for file in loaded.unreadable {
            Self.logger.error("Could not read \(file.path, privacy: .public); its backup set counts as never backed up")
        }
        unreadableRecords = loaded.unreadable
        show("unreadable records", loaded.unreadable.isEmpty ? nil : MenuBarStatus.Problem(
            title: "Last Backup Can’t Be Read",
            detail: """
                Svalbard can’t read \(loaded.unreadable.map(\.lastPathComponent).formatted()), so it can’t tell when some backup sets last backed up.
                A scheduled one among them is backed up at once, which writes its file afresh; no backup was changed.
                The files are kept in \((lastBackups.folder.path as NSString).abbreviatingWithTildeInPath).
                """,
            action: "Show Details"))
        return byID(loaded.items)
    }

    /// With the ends that could not be written, where they are later, so the
    /// scheduler and the window agree.
    private func byID(_ records: [LastBackup]) -> [UUID: LastBackup] {
        var all = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for record in unrecorded.withLock({ $0.values }) where record.endedAt > all[record.id]?.endedAt ?? .distantPast {
            all[record.id] = record
        }
        return all
    }

    private func show(_ key: String, _ problem: MenuBarStatus.Problem?) {
        problems[key] = problem
        onProblems(problems.keys.sorted().compactMap { problems[$0] })
    }

    /// As `OperationRunner`'s: a missed timer only delays a backup, since
    /// wake and launch also evaluate.
    private func setTimer(_ next: Date?) {
        timer?.cancel()
        guard let next else { return }
        let wait = max(next.timeIntervalSince(now()), 0)
        timer = Task {
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            await self.evaluate()
        }
    }

    private static let logger = Logger(subsystem: "se.frodlund.Svalbard", category: "schedule")
}
