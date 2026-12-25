import Foundation
import OSLog

/// What a restore restores and where to. Saved with its operation, so the
/// Restores section can show it after the plan or destination is renamed.
struct Restore: Codable, Equatable, Sendable {
    var plan: String
    var destination: String
    var snapshot: String
    var snapshotTime: Date
    /// The names of the items, which are all in one folder of the snapshot.
    var items: [String]
    /// The new folder they are restored into.
    var folder: String
    /// Only for a restore from an archive class.
    var retrieval: Retrieval?

    /// What the user accepted for a restore that S3 must bring back first.
    struct Retrieval: Codable, Equatable, Sendable {
        var tier: RetrievalTier
        /// When restic first started. It may have asked S3 for some packs
        /// from then on.
        var startedAt: Date?
        /// When restic first said that S3 brings packs back. Later than
        /// `startedAt` when the first runs could not reach S3.
        var requestedAt: Date?
        /// How many packs were not ready the last time restic had to wait.
        /// They may be by now: `RestoreReading.packsAwaited`.
        var packsNotReady: Int?

        private var longestWait: TimeInterval { TimeInterval(tier.longestWaitHours) * 3600 }
        var latestExpectedEnd: Date? { requestedAt?.addingTimeInterval(longestWait) }
        /// The first run to fail after it ends the restore:
        /// docs/backup-runner.md#restoring-from-glacier.
        var deadline: Date? { (requestedAt ?? startedAt)?.addingTimeInterval(longestWait + 24 * 3600) }
    }

    // These read the disk, which may be slow or gone, so never on an actor.

    @concurrent func folderExists() async -> Bool { hasFolder }

    private var hasFolder: Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// The items that are not in the folder. Does not follow links, since a
    /// restored one may lead nowhere.
    @concurrent func missingItems() async -> [String] {
        items.filter { (try? FileManager.default.attributesOfItem(atPath: folder + "/" + $0)) == nil }
    }

    /// Makes the folder ready for a run; returns whether it still exists.
    /// Lets the run write into the folders that an earlier one made.
    /// After an error restic still gives a folder its saved permissions, so a
    /// read-only one could never get the file it lacks (seen with restic
    /// 0.20.0; unverified as a guarantee). A run that succeeds sets the saved
    /// permissions again. Links are not followed.
    @concurrent func prepareFolder() async -> Bool {
        func open(_ folder: String) {
            // Cancel and quit wait for the run.
            if Task.isCancelled { return }
            var info = stat()
            guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return }
            if info.st_mode & S_IRWXU != S_IRWXU { chmod(folder, info.st_mode & 0o7777 | S_IRWXU) }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] { open(folder + "/" + name) }
        }
        if hasFolder { open(folder) }
        return hasFolder
    }

    /// `--verify` reads every restored file again and compares it with the
    /// backup. A pattern that starts with a slash matches only at the top of
    /// the snapshot's folder.
    static func command(_ items: [String], in folder: String, of snapshot: String, to target: String, options: [String]) -> ResticCommand {
        ResticCommand(name: "restore", arguments: options + ["--verify", "--target", target] + selection(items, in: folder, of: snapshot))
    }

    static func selection(_ items: [String], in folder: String, of snapshot: String) -> [String] {
        items.flatMap { ["--include", "/" + ResticCommand.escapedPattern($0)] } + ["--", "\(snapshot):\(folder)"]
    }
}

/// Starts restores, each into a new folder of its own.
struct Restorer: Sendable {
    enum Failure: Error, LocalizedError {
        case noItems
        case tooManyItems
        case noTier
        case inRepository
        case folderNotMade(reason: String)
        case notSaved(reason: String)

        var errorDescription: String? {
            switch self {
            case .noItems: "Select the files or folders to restore."
            case .tooManyItems: "So many items cannot be restored one by one. Go to the enclosing folder and restore the whole folder, or select fewer."
            case .noTier: "This backup is in an archive storage class. Choose how fast S3 brings the files back."
            case .inRepository: "This folder holds backups. Choose a folder outside them."
            case .folderNotMade(let reason): "Svalbard could not make a folder there: \(reason) Choose another folder."
            case .notSaved(let reason): "Svalbard could not save the restore to start it: \(reason) Check that Svalbard can write to its folder in Application Support, then try again."
            }
        }
    }

    let operations: OperationRunner
    let sets: BackupSetStore
    /// Tests keep restic out of the user's own cache.
    var options: [String] = []

    /// - Parameters:
    ///   - parent: where the user chose to restore to.
    ///   - tier: what the user accepted, for a class that needs retrieval.
    ///     Any other class ignores it.
    @discardableResult
    func restore(
        _ items: [SnapshotItem], in folder: String, of snapshot: Snapshot,
        from backupSet: BackupSet, plan: String, at destination: Destination, to parent: URL, tier: RetrievalTier? = nil
    ) async throws -> ResticOperation.ID {
        do {
            guard !items.isEmpty else { throw Failure.noItems }
            guard !isInRepository(parent) else { throw Failure.inRepository }
            let retrieves = destination.needsRetrieval(backupSet)
            guard tier != nil || !retrieves else { throw Failure.noTier }
            let tier = retrieves ? tier : nil
            let names = items.map(\.name)
            try Self.checkCount(names, in: folder, of: snapshot, to: parent.path)
            let target = try makeFolder(named: Self.folderName(plan: plan, time: snapshot.time), in: parent)
            let command = Restore.command(names, in: folder, of: snapshot.id, to: target.path, options: destination.resticOptions(backupSet.storageClass) + (tier?.resticOptions ?? []) + options)
            do {
                let id = try await operations.add(command, to: backupSet.repository, restore: Restore(
                    plan: plan, destination: destination.name, snapshot: snapshot.id, snapshotTime: snapshot.time,
                    items: names, folder: target.path, retrieval: tier.map { .init(tier: $0) }))
                Self.logger.notice("Restore \(id, privacy: .public) of \(names.count, privacy: .public) items from snapshot \(snapshot.id, privacy: .public)")
                return id
            } catch {
                // Only when it is still empty.
                rmdir(target.path)
                throw Failure.notSaved(reason: error.localizedDescription)
            }
        } catch {
            Self.logger.error("No restore was started: \(error.localizedDescription, privacy: .private)")
            throw error
        }
    }

    /// macOS refuses to start a program whose arguments and environment are
    /// over `ARG_MAX`: execve(2). It seems to count a pointer for each
    /// (unverified). Half leaves room for the rest.
    static func checkCount(_ names: [String], in folder: String, of snapshot: Snapshot, to parent: String) throws {
        let size = Restore.command(names, in: folder, of: snapshot.id, to: parent, options: [])
            .arguments.reduce(0) { $0 + $1.utf8.count + 1 + MemoryLayout<Int>.size }
        guard size < Int(ARG_MAX) / 2 else { throw Failure.tooManyItems }
    }

    /// Restored files would be written among a repository's own.
    private func isInRepository(_ folder: URL) -> Bool {
        func parts(_ path: String) -> [String] {
            URL(filePath: path).resolvingSymlinksInPath().pathComponents.map { $0.lowercased() }
        }
        // By what is in it, for one whose backup set was removed. restic's
        // layout: https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/design.rst
        var enclosing = folder.resolvingSymlinksInPath()
        while enclosing.path != "/" {
            if ["config", "data", "index", "keys", "snapshots"].allSatisfy({ FileManager.default.fileExists(atPath: enclosing.appending(path: $0).path) }) {
                return true
            }
            enclosing.deleteLastPathComponent()
        }
        let folder = parts(folder.path)
        return sets.loadAll().items.contains { $0.repository.hasPrefix("/") && folder.starts(with: parts($0.repository)) }
    }

    /// A folder that did not exist, so no file in it can be overwritten.
    private func makeFolder(named name: String, in parent: URL) throws -> URL {
        for number in 1...1000 {
            let folder = parent.appending(path: number == 1 ? name : "\(name) \(number)", directoryHint: .isDirectory)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                return folder
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            } catch {
                throw Failure.folderNotMade(reason: error.localizedDescription)
            }
        }
        throw Failure.folderNotMade(reason: "Too many folders are named \(name).")
    }

    static func folderName(plan: String, time: Date) -> String {
        let safe = plan.replacing(#/[\/:]/#, with: "-").trimmingPrefix(#/\.+/#).prefix(60)
        // Local time, as the browser shows it, without the colon that Finder
        // shows as a slash.
        let day = time.formatted(.verbatim(
            "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits)",
            locale: Locale(identifier: "en_US_POSIX"), timeZone: .current, calendar: Calendar(identifier: .gregorian)))
        return "\(safe.isEmpty ? "Files" : safe) restored from \(day)"
    }

    private static let logger = Logger(subsystem: "se.frodlund.Svalbard", category: "restores")
}
