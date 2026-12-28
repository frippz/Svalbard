import Foundation

/// What a backup set's waiting or running backup is doing, and how the main
/// window and the menu bar menu say it. Never that data was uploaded, which
/// restic does not tell: docs/backup-runner.md#backup-progress.
enum BackupActivity: Equatable, Sendable {
    /// For the backup set's earlier work to end.
    case waiting
    case calculatingSize
    case backingUp(Progress)
    /// Everything is read, and restic is still storing the last of it.
    case finishing
    /// Cancelled by the user, and restic has not stopped yet.
    case cancelling
    /// The last run failed, with the disk to connect when that is why.
    case retrying(at: Date, disk: String? = nil)

    struct Progress: Equatable, Sendable {
        var bytesDone: UInt64
        /// More than `bytesDone`.
        var bytesTotal: UInt64
        var secondsLeft: UInt64?
    }

    /// Whether restic is running.
    var isRunning: Bool {
        switch self {
        case .calculatingSize, .backingUp, .finishing, .cancelling: true
        case .waiting, .retrying: false
        }
    }
}

/// What restic has said about one run of a backup, and what that means:
/// docs/backup-runner.md#backup-progress.
struct BackupReading: Sendable {
    private var status: BackupStatus?
    private var totalChanged = Date.distantPast

    /// How long the total must stay the same to count as the size, so an
    /// early percentage does not fall as the total grows.
    private static let settled: TimeInterval = 3

    mutating func add(_ status: BackupStatus, at date: Date) {
        if status.totalBytes != self.status?.totalBytes { totalChanged = date }
        self.status = status
    }

    /// Everything read is not everything stored, so it is not shown as 100%.
    func activity(at date: Date) -> BackupActivity {
        guard let status, let total = status.totalBytes, total > 0,
              date.timeIntervalSince(totalChanged) >= Self.settled else { return .calculatingSize }
        let done = status.bytesDone ?? 0
        guard done < total else { return .finishing }
        return .backingUp(.init(bytesDone: done, bytesTotal: total, secondsLeft: status.secondsRemaining))
    }
}

extension BackupActivity.Progress {
    var fraction: Double { Double(bytesDone) / Double(bytesTotal) }

    /// Rounded down, so an unfinished backup never shows as 100%.
    var percentage: String { "\(bytesDone * 100 / bytesTotal)%" }

    func amount(locale: Locale) -> String {
        let size = ByteCountFormatStyle(style: .file, locale: locale)
        return "\(Int64(clamping: bytesDone).formatted(size)) of \(Int64(clamping: bytesTotal).formatted(size))"
    }

    /// Rough, as restic's guess is.
    var timeLeft: String? {
        guard let secondsLeft else { return nil }
        let minutes = max((secondsLeft + 59) / 60, 1)
        if minutes < 60 { return minutes == 1 ? "1 minute" : "\(minutes) minutes" }
        let hours = (minutes + 30) / 60
        return hours == 1 ? "1 hour" : "\(hours) hours"
    }
}

extension BackupActivity {
    var title: String {
        switch self {
        case .waiting: "Backup waiting"
        case .calculatingSize, .backingUp, .finishing, .cancelling: "Backing up"
        case .retrying: "Backup failed"
        }
    }

    /// `nil` when how much there is to do is not known.
    var fraction: Double? {
        if case .backingUp(let progress) = self { progress.fraction } else { nil }
    }

    var percentage: String? {
        if case .backingUp(let progress) = self { progress.percentage } else { nil }
    }

    func detail(locale: Locale = .current) -> String {
        switch self {
        case .waiting: "Waiting for this backup set’s earlier work to end"
        case .calculatingSize: "Calculating size…"
        case .backingUp(let progress):
            progress.amount(locale: locale) + (progress.timeLeft.map { ", about \($0) left" } ?? "")
        case .finishing: "Finishing…"
        case .cancelling: "Cancelling…"
        case .retrying(let date, let disk):
            (disk.map { "\(Volumes.notConnected($0)) Connect it. " } ?? "") + "Trying again at \(Self.time(date)). Changes since the last complete backup are not backed up."
        }
    }

    /// For a backup plan's row in the list; `nil` without an active backup.
    static func summary(of active: [BackupActivity]) -> String? {
        guard let first = active.first else { return nil }
        let retries = active.compactMap { if case .retrying(let date, _) = $0 { date } else { nil } }
        // When all wait for a retry, "backing up" would hide that they failed.
        guard active.count == 1 || retries.count == active.count else { return "Backing up to \(active.count) destinations" }
        return switch first {
        case .waiting: "Waiting"
        case .calculatingSize: "Backing up"
        case .backingUp(let progress): "Backing up, \(progress.percentage)"
        case .finishing: "Backing up, finishing"
        case .cancelling: "Cancelling…"
        case .retrying(let date, _): "Trying again at \(time(retries.min() ?? date))"
        }
    }

    private static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
}
