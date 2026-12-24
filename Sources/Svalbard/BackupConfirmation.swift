import Foundation
import Synchronization

/// Checks that a backup is where it should be, since restic's exit 0 does not
/// prove that: docs/backup-runner.md#a-backup-run. Saved with the backup's
/// operation. That proves the snapshot is there, not that it can be restored.
struct BackupConfirmation: Codable, Equatable, Sendable {
    /// Runs restic on the backup's repository.
    typealias Restic = @Sendable (ResticCommand, @escaping @Sendable (ResticMessage) -> Void) async -> ResticResult

    /// The one saved in the backup set when its repository was created.
    var repositoryID: String
    /// What restic needs besides the location: `Destination.resticOptions(_:)`.
    var resticOptions: [String]

    /// Finished only when the repository at the location is the expected one.
    func checkRepository(_ restic: Restic) async -> ResticResult {
        let found = Mutex<String?>(nil)
        var result = await restic(command("cat", "config")) { message in
            if case .config(let id) = message { found.withLock { $0 = id } }
        }
        guard result.outcome == .finished else { return result }
        guard let id = found.withLock({ $0 }) else {
            result.outcome = .notConfirmed
            result.errorText = "restic did not report the repository's ID."
            return result
        }
        if id != repositoryID { result.outcome = .otherRepository }
        return result
    }

    /// The backup's result, as it was when the repository and the snapshot
    /// are both there, otherwise not confirmed. A backup that ended any other
    /// way has nothing to confirm.
    func confirm(_ backup: ResticResult, _ restic: Restic) async -> ResticResult {
        guard backup.outcome == .finished || backup.outcome == .someFilesUnreadable else { return backup }
        func not(_ reason: String) -> ResticResult {
            var result = backup
            result.outcome = .notConfirmed
            result.errorText = ["Not confirmed at the destination: \(reason)", backup.errorText].filter { !$0.isEmpty }.joined(separator: "\n")
            return result
        }
        guard let snapshot = backup.summary?.snapshotId else { return not("restic did not name the new snapshot.") }

        let repository = await checkRepository(restic)
        switch repository.outcome {
        case .finished: break
        case .cancelled: return repository
        case .noRepository: return not("the repository is no longer there.")
        case .otherRepository: return not("another repository is there now.")
        default: return not(lastLine(of: repository))
        }

        let isThere = Mutex(false)
        let listing = await restic(command("snapshots", snapshot)) { message in
            if case .snapshots(let snapshots) = message, snapshots.contains(where: { $0.id == snapshot }) {
                isThere.withLock { $0 = true }
            }
        }
        switch listing.outcome {
        case .finished where isThere.withLock { $0 }: return backup
        case .finished: return not("the new snapshot is not in the repository.")
        case .cancelled: return listing
        default: return not(lastLine(of: listing))
        }
    }

    /// restic gives its reason last, after a line for each try (seen with
    /// 0.20.0; unverified as a guarantee). The log keeps them all.
    private func lastLine(of result: ResticResult) -> String {
        ResticOperation.Failure(outcome: result.outcome, unreadable: [], errorText: result.errorText.split(separator: "\n").last.map(String.init) ?? "").summary
    }

    /// Without restic's cache, which is on this Mac and proves nothing about
    /// the destination, and without a lock, since it only reads.
    private func command(_ name: String, _ argument: String) -> ResticCommand {
        ResticCommand(name: name, arguments: resticOptions + ["--no-cache", "--no-lock", "--", argument])
    }
}
