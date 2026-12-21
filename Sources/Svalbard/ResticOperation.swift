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
    }

    /// What the last failed run left to show.
    struct Failure: Codable, Equatable, Sendable {
        var outcome: String
        var unreadable: [BackupError]
        var errorText: String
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

    init(command: ResticCommand, repository: String, savedAt: Date) {
        id = UUID()
        self.command = command
        self.repository = repository
        self.savedAt = savedAt
    }
}

extension ResticOperation {
    static let retryDelays: [TimeInterval] = [5 * 60, 15 * 60, 60 * 60]

    enum Next: Equatable {
        case end(State)
        case retry(at: Date)
    }

    /// What follows a run: docs/backup-runner.md#a-backup-run. A stale lock is
    /// retried like any failure until it can be cleared (#52), and the next
    /// scheduled backup after the last retry is #54's.
    ///
    /// - Parameter failedRuns: those before this one.
    static func next(after outcome: ResticOutcome, failedRuns: Int, cancelRequested: Bool, now: Date) -> Next {
        if cancelRequested { return .end(.cancelled) }
        switch outcome {
        case .finished: return .end(.finished)
        case .someFilesUnreadable: return .end(.incomplete)
        // Only the user can fix these.
        case .noRepository, .wrongPassword: return .end(.failed)
        case .someSnapshotsNotRemoved, .locked, .cancelled, .failed:
            guard failedRuns < retryDelays.count else { return .end(.failed) }
            return .retry(at: now.addingTimeInterval(retryDelays[failedRuns]))
        }
    }

    /// What the menu bar shows for an operation that ended badly.
    var problem: MenuBarStatus.Problem? {
        guard let lastError, state == .failed || state == .incomplete else { return nil }
        let what = command.name.capitalized
        return MenuBarStatus.Problem(
            title: state == .incomplete ? "\(what) Incomplete" : "\(what) Failed",
            detail: lastError.summary,
            action: "Show Details")
    }
}

extension ResticOperation.Failure {
    init(_ result: ResticResult) {
        self.init(outcome: String(describing: result.outcome), unreadable: result.errors, errorText: result.errorText)
    }

    /// Both what could not be read and restic's own text, since a source that
    /// is missing is named only in the text: see
    /// `ResticOutcome.someFilesUnreadable`.
    var summary: String {
        let lines = unreadable.map { "\($0.item): \($0.message)" }
            + errorText.split(separator: "\n").map(String.init)
        guard !lines.isEmpty else { return "restic ended with \(outcome)." }
        let shown = 3
        guard lines.count > shown else { return lines.joined(separator: "\n") }
        return (lines.prefix(shown) + ["and \(lines.count - shown) more"]).joined(separator: "\n")
    }
}
