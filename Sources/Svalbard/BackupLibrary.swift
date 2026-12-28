import Foundation
import Observation
import OSLog

/// The saved backup plans, destinations and backup sets, as the main window
/// shows and changes them.
@MainActor @Observable
final class BackupLibrary {
    /// What went wrong, for an alert.
    struct Failure: Equatable {
        var title = "Something Went Wrong"
        var message: String
        /// The fix is in Settings, such as a missing S3 access key.
        var opensSettings = false
    }

    private(set) var plans: [BackupPlan] = []
    private(set) var destinations: [Destination] = []
    private(set) var backupSets: [BackupSet] = []
    /// Saved files that could not be read, for each section to report.
    private(set) var unreadablePlans: [URL] = []
    private(set) var unreadableDestinations: [URL] = []
    private(set) var unreadableBackupSets: [URL] = []
    private(set) var isLoaded = false
    /// `nil` until read, or when the Keychain could not be read.
    private(set) var hasS3AccessKey: Bool?
    /// Why the S3 access key could not be read.
    private(set) var s3AccessKeyProblem: String?
    /// The plan and destination whose backup set is being created. One at a
    /// time, since the user waits for each.
    private(set) var creating: (plan: UUID, destination: UUID)?
    /// How each backup set's backups went, and which are under way.
    private(set) var backups = BackupScheduler.Status()
    /// Newest first.
    private(set) var restores: [RestoreProgress] = []
    var failure: Failure?

    @ObservationIgnored private let planStore: BackupPlanStore
    @ObservationIgnored private let destinationStore: DestinationStore
    @ObservationIgnored private let sets: BackupSets
    /// `nil` where nothing runs backups, as in previews.
    @ObservationIgnored private let scheduler: BackupScheduler?
    /// Runs the restores; `nil` as `scheduler`.
    @ObservationIgnored private let operations: OperationRunner?
    /// After every read, which follows every change made here.
    @ObservationIgnored private let onLoad: () -> Void
    @ObservationIgnored private let logger = Logger(subsystem: "se.frodlund.Svalbard", category: "backup-sets")

    init(plans: BackupPlanStore = .app, destinations: DestinationStore = .app, sets: BackupSets = .app, scheduler: BackupScheduler?, operations: OperationRunner? = nil, onLoad: @escaping () -> Void = {}) {
        planStore = plans
        destinationStore = destinations
        self.sets = sets
        self.scheduler = scheduler
        self.operations = operations
        self.onLoad = onLoad
    }

    var isCreating: Bool { creating != nil }

    func load() async {
        let (plans, destinations, sets) = await (Self.loadAll(planStore), Self.loadAll(destinationStore), Self.loadAll(self.sets.store))
        self.plans = plans.items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        self.destinations = destinations.items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        backupSets = sets.items
        unreadablePlans = plans.unreadable
        unreadableDestinations = destinations.unreadable
        unreadableBackupSets = sets.unreadable
        for file in plans.unreadable + destinations.unreadable + sets.unreadable {
            logger.error("Could not read \(file.path, privacy: .public)")
        }
        await refreshS3AccessKey()
        await refreshBackups()
        isLoaded = true
        onLoad()
    }

    /// Backups start and end without the window, so it asks again while
    /// shown.
    func refreshBackups() async {
        guard let scheduler else { return }
        backups = await scheduler.status()
    }

    /// Saves the backup set's new schedule, which then decides when it is due.
    func setSchedule(_ schedule: BackupSchedule, of backupSet: BackupSet) async {
        do {
            guard let scheduler else { throw BackupScheduler.Failure.notStarted }
            try await scheduler.setSchedule(schedule, of: backupSet.id)
        } catch {
            failure = report("The schedule was not saved.", error)
        }
        await load()
    }

    func backUpNow(_ backupSet: BackupSet) async {
        do {
            try await scheduler?.backUpNow(backupSet.id)
        } catch {
            // The scheduler logs it.
            failure = Failure(message: "The backup was not started. \(BackupScheduler.Failure.risk) \(error.localizedDescription)")
        }
        await refreshBackups()
    }

    func cancelBackup(of backupSet: BackupSet) async {
        await operations?.cancelBackup(of: backupSet.id)
        await refreshBackups()
    }

    /// What the backup set's waiting or running backup is doing.
    func activity(of backupSet: BackupSet) -> BackupActivity? { backups.active[backupSet.id] }

    var snapshotReader: SnapshotReader {
        SnapshotReader(restic: sets.restic, volumes: sets.volumes, repositories: sets.repository(at:))
    }

    func backupSet(_ id: UUID) -> BackupSet? { backupSets.first { $0.id == id } }

    func restoreNotStarted(_ error: any Error) {
        logger.error("No restore was started: \(error.localizedDescription, privacy: .private)")
        // The restorer's own errors already say what to do.
        let advice = error is Restorer.Failure || error is BackupScheduler.Failure ? "" : " Try again, or choose another folder."
        failure = Failure(message: "Nothing was restored. \(error.localizedDescription)\(advice)")
    }

    /// Starts restoring the items into a new folder in `parent`. Returns
    /// whether it was started.
    func restore(_ items: [SnapshotItem], in folder: String, of snapshot: Snapshot, from backupSet: BackupSet, to parent: URL, tier: RetrievalTier?) async -> Bool {
        do {
            guard let operations, let destination = destination(backupSet.destinationID) else { throw BackupScheduler.Failure.noDestination }
            try await Restorer(operations: operations, sets: sets.store).restore(
                items, in: folder, of: snapshot, from: backupSet,
                plan: plan(backupSet.planID)?.name ?? "", at: destination, to: parent, tier: tier)
        } catch {
            restoreNotStarted(error)
            return false
        }
        await refreshRestores()
        return true
    }

    /// Restores go on without the window, so it asks again while shown.
    func refreshRestores() async {
        guard let operations else { return }
        restores = await operations.restores()
    }

    func cancelRestore(_ id: ResticOperation.ID) async {
        await operations?.cancel(id)
        await refreshRestores()
    }

    func removeRestore(_ id: ResticOperation.ID) async {
        do { try await operations?.removeRestore(id) } catch {
            failure = report("The restore was not removed from the list.", error)
        }
        await refreshRestores()
    }

    /// Settings can add or remove the key while the main window is open.
    func refreshS3AccessKey() async {
        do {
            hasS3AccessKey = try await sets.s3AccessKeys.savedID() != nil
            s3AccessKeyProblem = nil
        } catch {
            let reason = (error as? KeychainError)?.reason ?? "unknown error"
            hasS3AccessKey = nil
            s3AccessKeyProblem = "Could not read the Amazon S3 access key from the Keychain: \(reason) Unlock your login keychain, then open Svalbard again."
            logger.error("Could not read the S3 access key's Keychain item: \(reason, privacy: .public)")
        }
    }

    func plan(_ id: UUID) -> BackupPlan? { plans.first { $0.id == id } }
    func destination(_ id: UUID) -> Destination? { destinations.first { $0.id == id } }
    func backupSets(of plan: BackupPlan) -> [BackupSet] { backupSets.filter { $0.planID == plan.id } }
    func backupSets(at destination: Destination) -> [BackupSet] { backupSets.filter { $0.destinationID == destination.id } }
    func isUsed(_ destination: Destination) -> Bool { !backupSets(at: destination).isEmpty }

    /// The names of the plans that back up to the destination.
    func planNames(using destination: Destination) -> [String] {
        backupSets(at: destination)
            .map { plan($0.planID)?.name ?? "an unknown backup plan" }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Which plans use the destination, in words.
    func usage(of destination: Destination) -> String {
        let plans = planNames(using: destination)
        if !plans.isEmpty { return "Used by \(plans.formatted())" }
        // Never "not used", which the file could contradict.
        return unreadableBackupSets.isEmpty ? "Not used by any backup plan" : "May be used by a backup set that can’t be read"
    }

    /// Why the destination cannot be removed, or `nil`. A backup set without
    /// its destination could not be backed up, browsed or restored, and
    /// adding the same place again would not repair it.
    func removalProblem(of destination: Destination) -> Failure? {
        let plans = planNames(using: destination)
        if !plans.isEmpty {
            let hasUnknown = backupSets(at: destination).contains { plan($0.planID) == nil }
            return Failure(
                title: "“\(destination.name)” Is in Use",
                message: "It is used by \(plans.formatted()). To remove it, first open each plan in Backup Plans and choose Stop Backing Up Here… for this destination."
                    + (hasUnknown ? " Svalbard can’t find the file of the unknown plan: restore it from a backup, then open Svalbard again." : ""))
        }
        let title = "“\(destination.name)” Can’t Be Removed"
        if creating?.destination == destination.id {
            return Failure(title: title, message: "A backup plan is being set up to back up here. Try again when that has finished.")
        }
        if !unreadableBackupSets.isEmpty {
            return Failure(title: title, message: "Svalbard could not read \(unreadableBackupSets.map(\.path).formatted()), so it can’t tell whether this destination is in use. Restore the file from a backup, then open Svalbard again.")
        }
        return nil
    }

    /// Forgets the destination. Nothing stored there is changed.
    func remove(_ destination: Destination) async {
        // The files decide, not what the window last read.
        await load()
        if let problem = removalProblem(of: destination) {
            failure = problem
            return
        }
        // At once, so no backup set is created there meanwhile.
        destinations.removeAll { $0.id == destination.id }
        do {
            try await Self.remove(destination.id, from: destinationStore)
        } catch {
            failure = report("The destination “\(destination.name)” was not removed.", error)
            await load()
            return
        }
        logger.notice("Destination \(destination.id, privacy: .public) removed; nothing stored there was changed")
        await load()
    }

    /// Stops the plan's backups to the destination by removing the backup
    /// set. Its repository is kept.
    func stopBackingUp(_ backupSet: BackupSet) async {
        // At once, so its controls are gone while it is removed.
        backupSets.removeAll { $0.id == backupSet.id }
        do {
            guard let scheduler else { throw BackupScheduler.Failure.notStarted }
            try await scheduler.remove(backupSet.id)
        } catch {
            logger.error("Backup set \(backupSet.id, privacy: .public) was not removed: \(error.localizedDescription, privacy: .public)")
            // The scheduler's own errors already say what to do.
            let advice = error is BackupScheduler.Failure ? "" : " Check that Svalbard can write to its folder in Application Support, then try again."
            failure = Failure(message: "Svalbard still backs up here. \(error.localizedDescription)\(advice)")
        }
        await load()
    }

    /// The destinations the plan does not back up to yet.
    func destinations(addableTo plan: BackupPlan) -> [Destination] {
        let used = Set(backupSets(of: plan).map(\.destinationID))
        return destinations.filter { !used.contains($0.id) }
    }

    /// Adds or replaces the plan. Returns whether it was saved.
    func save(_ plan: BackupPlan) async -> Bool {
        var plan = plan
        plan.name = plan.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plan.name.isEmpty else {
            failure = Failure(message: "Give the backup plan a name.")
            return false
        }
        do {
            try await Self.save(plan, to: planStore)
        } catch {
            failure = report("The backup plan \u{201C}\(plan.name)\u{201D} was not saved.", error)
            return false
        }
        logger.notice("Backup plan \(plan.id, privacy: .public) saved with \(plan.folders.count, privacy: .public) folders")
        await load()
        return true
    }

    /// Adds or replaces the destination. Its location cannot change once a
    /// backup set uses it, since that set's repository stays where it is.
    func save(_ destination: Destination) async -> Bool {
        var destination = destination
        destination.name = destination.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = destination.problem {
            failure = Failure(message: problem.localizedDescription)
            return false
        }
        if let saved = self.destination(destination.id), isUsed(saved), saved.kind != destination.kind {
            failure = Failure(message: "A backup set uses this destination, so its location cannot change.")
            return false
        }
        // Only a new place, so a destination can be renamed while its disk is
        // disconnected. Creating a backup set checks again, and then the
        // folder must exist.
        if case .folder(let path) = destination.kind, self.destination(destination.id)?.kind != destination.kind,
           let problem = await sets.volumes.problem(ofFolder: path), problem != .missingFolder {
            failure = Failure(message: problem.localizedDescription)
            return false
        }
        do {
            try await Self.save(destination, to: destinationStore)
        } catch {
            failure = report("The destination \u{201C}\(destination.name)\u{201D} was not saved.", error)
            return false
        }
        logger.notice("Destination \(destination.id, privacy: .public) saved")
        await load()
        return true
    }

    /// Whether the first backup set must ask for the encryption password;
    /// `nil` when the Keychain could not be read, which sets `failure`.
    func needsPassword() async -> Bool? {
        do {
            return try await sets.passwords.load() == nil
        } catch {
            let reason = (error as? KeychainError)?.reason ?? "unknown error"
            failure = Failure(message: BackupSetError.keychain(reason: reason).localizedDescription)
            logger.error("Could not read the encryption password's Keychain item: \(reason, privacy: .public)")
            return nil
        }
    }

    /// Creates the plan's backup set at the destination. `BackupSets` logs
    /// every failure; this shows it.
    func createBackupSet(plan: BackupPlan, destination: Destination, storageClass: S3StorageClass?, newPassword: BackupSets.NewPassword?) async {
        guard creating == nil else { return }
        // It can be removed while the Keychain or a sheet waits for the user.
        guard self.destination(destination.id) != nil else {
            failure = Failure(message: "The destination “\(destination.name)” was removed, so nothing is backed up there. Add it again in Destinations first.")
            return
        }
        creating = (plan.id, destination.id)
        defer { creating = nil }
        do {
            _ = try await sets.create(plan: plan, destination: destination, storageClass: storageClass, newPassword: newPassword)
        } catch let error as BackupSetError {
            failure = Failure(message: error.localizedDescription, opensSettings: error == .noS3AccessKey)
        } catch {
            failure = Failure(message: error.localizedDescription)
        }
        await load()
    }

    private func report(_ what: String, _ error: any Error) -> Failure {
        logger.error("\(what, privacy: .public) \(error.localizedDescription, privacy: .public)")
        return Failure(message: "\(what) \(error.localizedDescription) No backup was changed. Try again.")
    }

    /// Off the main actor: the files are small, but still disk I/O.
    @concurrent private static func loadAll<Item: Codable & Identifiable<UUID> & Sendable>(_ store: JSONFileStore<Item>) async -> (items: [Item], unreadable: [URL]) {
        store.loadAll()
    }

    @concurrent private static func save<Item: Codable & Identifiable<UUID> & Sendable>(_ item: Item, to store: JSONFileStore<Item>) async throws {
        try store.save(item)
    }

    @concurrent private static func remove<Item: Codable & Identifiable<UUID> & Sendable>(_ id: UUID, from store: JSONFileStore<Item>) async throws {
        try store.remove(id)
    }
}

/// The encryption password the user types for the first backup set, and
/// whether it may be used.
@MainActor @Observable
final class PasswordEntry {
    var password = ""
    var confirmation = ""
    /// "I saved a copy somewhere other than this Mac":
    /// docs/backup-runner.md#credentials.
    var copySaved = false

    /// What still keeps the password from being used.
    var problem: String? {
        let missing = BackupSets.minimumPasswordLength - password.count
        if missing > 0 {
            return "Use at least \(BackupSets.minimumPasswordLength) characters: \(missing) more."
        }
        // Not the strings, which are also equal when å is typed in one and
        // pasted as "a" and a combining ring in the other. The bytes decide:
        // see `ChildProcess`.
        if Array(confirmation.utf8) != Array(password.utf8) { return "The two passwords are not the same." }
        if !copySaved { return "Save a copy of the password somewhere other than this Mac, then confirm it." }
        return nil
    }

    var newPassword: BackupSets.NewPassword? {
        problem == nil ? BackupSets.NewPassword(password: password, copySaved: copySaved) : nil
    }

    /// Drops what was typed, so the password does not outlive its sheet.
    func clear() {
        password = ""
        confirmation = ""
        copySaved = false
    }
}
