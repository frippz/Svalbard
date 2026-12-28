import Foundation

/// One thing to finish against one repository, saved to disk before its first
/// run, so it outlives the process: docs/backup-runner.md#shape. It never
/// holds a secret; each run reads them afresh.
struct ResticOperation: Codable, Equatable, Sendable, Identifiable {
    enum State: String, Codable, Sendable {
        /// Waiting for its next run, or running.
        case pending
        case finished
        /// A backup that could not read everything.
        case incomplete
        case failed
        case cancelled

        /// Shown to the user until it is dealt with, which for a backup is
        /// when a later one of its backup set finishes.
        var isProblem: Bool { self == .failed || self == .incomplete }
    }

    /// What the last failed run left to show.
    struct Failure: Codable, Equatable, Sendable {
        var outcome: ResticOutcome
        var unreadable: [BackupError]
        var errorText: String
        /// The selected items that a restore left out. Optional, so that
        /// operations saved before it still load.
        var missing: [String]?
    }

    let id: UUID
    let command: ResticCommand
    /// The repository's location, which is also where its secrets are found.
    let repository: String
    /// Operations for one repository run in this order.
    let savedAt: Date
    var state = State.pending
    var failedRuns = 0
    /// `nil`: as soon as its repository is free.
    var nextRun: Date?
    /// So that a restic left by a crashed Svalbard can be stopped.
    var currentRun: ResticProcess?
    var cancelRequested = false
    var lastError: Failure?
    /// The backup set a backup is for. `nil` for other operations, and in a
    /// file saved before backups were scheduled.
    var backupSet: UUID?
    /// What a restore restores. `nil` for other operations.
    var restore: Restore?
    /// How a backup is confirmed. `nil` for other operations, and in a file
    /// saved before backups were confirmed.
    var confirmation: BackupConfirmation?

    init(command: ResticCommand, repository: String, savedAt: Date, backupSet: UUID? = nil, restore: Restore? = nil, confirmation: BackupConfirmation? = nil) {
        id = UUID()
        self.command = command
        self.repository = repository
        self.savedAt = savedAt
        self.backupSet = backupSet
        self.restore = restore
        self.confirmation = confirmation
    }
}

extension ResticOperation {
    /// Waits for hours while S3 brings its packs back, and is the only
    /// operation that another may run beside: see `mayRun(beside:)`.
    var isArchiveRestore: Bool { restore?.retrieval != nil }

    /// Whether both may have a restic process on one repository at a time:
    /// only a backup and an archive restore, since neither takes an exclusive
    /// lock: docs/backup-runner.md#shape.
    func mayRun(beside other: ResticOperation) -> Bool {
        repository != other.repository
            || command.isBackup && other.isArchiveRestore
            || isArchiveRestore && other.command.isBackup
    }

    /// Restoring is a permission of its own:
    /// https://docs.aws.amazon.com/AmazonS3/latest/API/API_RestoreObject.html
    static let s3RefusedAdvice = "Check the S3 access key in Settings, and that AWS allows it to read and restore objects in the bucket (s3:GetObject and s3:RestoreObject)."

    static let s3Refused = "Amazon S3 refused the access key, or the key has expired."

    static let stillBilled = "Any retrievals already requested from Amazon S3 are still billed."

    static let retryDelays: [TimeInterval] = [5 * 60, 15 * 60, 60 * 60]

    enum Next: Equatable {
        case end(State)
        case retry(at: Date)
    }

    /// What follows a run: docs/backup-runner.md#a-backup-run. A stale lock is
    /// retried like any failure until it can be cleared (#86). After the last
    /// retry a backup waits for its next scheduled time: `BackupScheduler`.
    ///
    /// - Parameters:
    ///   - failedRuns: those before this one.
    ///   - deadline: an archive restore's, until which it is retried, every
    ///     hour in the end, however often it failed.
    static func next(after outcome: ResticOutcome, failedRuns: Int, deadline: Date? = nil, cancelRequested: Bool, now: Date) -> Next {
        if cancelRequested { return .end(.cancelled) }
        switch outcome {
        case .finished: return .end(.finished)
        case .someFilesUnreadable: return .end(.incomplete)
        // Another run cannot fix these.
        case .noRepository, .wrongPassword, .restoreFolderMissing, .notRestored, .otherRepository, .nothingToConfirm, .cannotRetrieve: return .end(.failed)
        case .someSnapshotsNotRemoved, .locked, .cancelled, .notConfirmed, .s3Refused, .diskNotConnected, .failed:
            guard deadline.map({ now < $0 }) ?? (failedRuns < retryDelays.count) else { return .end(.failed) }
            return .retry(at: now.addingTimeInterval(retryDelays[min(failedRuns, retryDelays.count - 1)]))
        }
    }

    /// The reason a run gives when the Keychain refused a secret. Not the
    /// Keychain's error, whose text could carry the secret.
    static let secretsUnreadable = "the encryption password or S3 access key could not be read from the Keychain."

    /// What the menu bar shows for an operation that ended badly: what
    /// failed, what is at risk and what to do.
    var problem: MenuBarStatus.Problem? {
        guard let lastError, state.isProblem else { return nil }
        let (what, risk): (String, String) = switch command.name {
        case "backup": ("Backup", state == .incomplete
            ? "These were not backed up:"
            : "Changes since the last complete backup are not backed up.")
        case "restore": ("Restore", "Not every file was restored. The backup was not changed.")
        case "check": ("Check", "The backup could not be verified.")
        case "forget", "prune": ("Removal of Old Snapshots", "Old snapshots were kept; nothing was lost.")
        default: ("restic \(command.name)", "")
        }
        let advice = switch lastError.outcome {
        case .someFilesUnreadable: "Check that they exist and that Svalbard has Full Disk Access."
        case .noRepository: "Check that the destination is connected and holds this backup."
        case .wrongPassword: "Check the encryption password."
        case .otherRepository: "Connect the destination that holds this backup, then back up again."
        case .nothingToConfirm: "Back up again."
        case .diskNotConnected: "Connect it, then \(command.isBackup ? "back up" : command.name == "restore" ? "restore the files" : "try") again."
        case .restoreFolderMissing: "Restore the files again to another folder."
        case .notRestored: "Browse the snapshot and restore them again."
        case .s3Refused: "\(Self.s3RefusedAdvice) Then restore the files again. \(Self.stillBilled)"
        case .cannotRetrieve: "Install the latest Svalbard, then restore the files again."
        case .failed(.notStarted(reason: Self.secretsUnreadable)): "Check the S3 access key in Settings and the encryption password."
        default: restore?.retrieval?.deadline != nil
            ? "Svalbard kept trying until a day after the longest wait. Check the network and the S3 access key, then restore the files again. \(Self.stillBilled)"
            : "Svalbard tried \(failedRuns) times. Check the destination, then \(command.name == "restore" ? "restore the files" : "try") again."
        }
        return MenuBarStatus.Problem(
            title: state == .incomplete ? "\(what) Incomplete" : "\(what) Failed",
            detail: [risk, lastError.summary, advice].filter { !$0.isEmpty }.joined(separator: "\n"),
            action: "Show Details")
    }
}

extension ResticOperation.Failure {
    init(_ result: ResticResult) {
        self.init(outcome: result.outcome, unreadable: result.errors, errorText: result.errorText, missing: result.missing)
    }

    /// What a restore left out, what could not be read or written, and
    /// restic's own text, since a source that is missing is named only in the
    /// text: see `ResticOutcome.someFilesUnreadable`. Each is shortened by
    /// itself, so many of one never hide the reason in another.
    var summary: String {
        func shorten(_ lines: [String], _ more: String) -> [String] {
            lines.count <= 3 ? lines : lines.prefix(2) + ["and \(lines.count - 2) more \(more)"]
        }
        var text = errorText.split(separator: "\n").map(String.init)
        switch outcome {
        case .restoreFolderMissing: text = ["The folder to restore into no longer exists."]
        case .otherRepository: text = ["The destination holds another repository than this backup's."]
        case .nothingToConfirm: text = ["An earlier version of Svalbard saved this backup, so it can't be confirmed."]
        case .diskNotConnected(let name): text = [Volumes.notConnected(name)]
        case .s3Refused: text = [ResticOperation.s3Refused]
        case .cannotRetrieve: text = ["This Svalbard can't ask Amazon S3 to bring archived files back."]
        default: break
        }
        let files = unreadable.map { "\($0.item): \($0.message)" }.map(Self.short)
        // Otherwise nothing would say what failed.
        if text.isEmpty, case .failed(let failure) = outcome {
            let line = switch failure {
            case .exit(let code): "restic ended with exit code \(code)."
            case .signal(let signal): "restic was ended by signal \(signal)."
            case .notStarted(let reason): "restic could not start: \(reason)"
            }
            text = [line]
        }
        let missing = shorten((self.missing ?? []).map(Self.short), "items").joined(separator: ", ")
        return ((missing.isEmpty ? [] : ["Not restored: \(missing)"]) + shorten(files, "items") + shorten(text.map(Self.short), "lines")).joined(separator: "\n")
    }

    /// A menu does not wrap a line, and restic's can be long. Cut in the
    /// middle, since restic gives the reason last, often after a long path (seen with
    /// 0.20.0; unverified as a guarantee).
    /// The log keeps the whole line.
    private static func short(_ line: String) -> String {
        line.count <= 120 ? line : line.prefix(40) + "…" + line.suffix(79)
    }
}
