import Foundation
import OSLog

/// How a backup set's last backup ended. Kept apart from the backup set's own
/// file, so writing it after every backup never risks the set's
/// configuration. A finished backup only ended: confirming its snapshot is
/// #52's.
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
    struct Status: Sendable {
        var lastBackups: [UUID: LastBackup] = [:]
        /// Backup sets with a waiting or running backup, and when it runs
        /// next: `nil` or a past date when it is running or about to.
        var pending: [UUID: Date?] = [:]
    }

    enum Failure: Error, LocalizedError {
        case noPlan
        case noDestination
        case noFolders
        case notSaved(reason: String)

        var errorDescription: String? {
            switch self {
            case .noPlan: "Its backup plan could not be found."
            case .noDestination: "Its destination could not be found."
            case .noFolders: "Its backup plan has no folders. Add one to the plan."
            case .notSaved(let reason): "The backup could not be saved: \(reason)"
            }
        }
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
        let pending = await operations.pendingBackups()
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
        try await serially {
            guard await self.operations.pendingBackups()[id] == nil else { return }
            Self.logger.notice("Back Up Now for backup set \(id, privacy: .public)")
            try await self.add(id)
        }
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
        let pending = await operations.pendingBackups()
        return Status(lastBackups: loadLastBackups(), pending: pending)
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
            Self.logger.notice("Backup of backup set \(id, privacy: .public) ended \(operation.state.rawValue, privacy: .public)")
        } catch {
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
                    The backup itself is not affected, but it may run again sooner than scheduled.
                    Check that Svalbard can write to its folder in Application Support.
                    """,
                action: "Show Details")
        })
        await evaluate()
    }

    private func add(_ id: BackupSet.ID) async throws {
        do {
            guard let set = sets.loadAll().items.first(where: { $0.id == id }) else { return }
            guard let plan = plans.loadAll().items.first(where: { $0.id == set.planID }) else { throw Failure.noPlan }
            guard let destination = destinations.loadAll().items.first(where: { $0.id == set.destinationID }) else {
                throw Failure.noDestination
            }
            guard !plan.folders.isEmpty else { throw Failure.noFolders }
            do {
                try await operations.add(Self.backupCommand(plan: plan, destination: destination), to: set.repository, backupSet: id)
            } catch {
                throw Failure.notSaved(reason: error.localizedDescription)
            }
            show("add \(id)", nil)
        } catch let failure as Failure {
            Self.logger.error("No backup of backup set \(id, privacy: .public) was started: \(failure.localizedDescription, privacy: .public)")
            show("add \(id)", MenuBarStatus.Problem(
                title: "Backup Not Started",
                detail: """
                    \(failure.localizedDescription)
                    Changes since the last backup are not backed up.
                    """,
                action: "Show Details"))
            throw failure
        }
    }

    /// The plan's folders as they are now, after `--`, so no folder can be
    /// read as an option.
    static func backupCommand(plan: BackupPlan, destination: Destination) -> ResticCommand {
        ResticCommand(name: "backup", arguments: destination.resticOptions + ["--"] + plan.folders)
    }

    private func loadLastBackups() -> [UUID: LastBackup] {
        let loaded = lastBackups.loadAll()
        for file in loaded.unreadable {
            Self.logger.error("Could not read \(file.path, privacy: .public); its backup set counts as never backed up")
        }
        return Dictionary(loaded.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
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
