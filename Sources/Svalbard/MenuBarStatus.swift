import Foundation

/// What the menu bar extra shows. Display data only: it settles no domain
/// term, and nothing fills in `waitingRestores` yet.
struct MenuBarStatus: Equatable {
    struct Backup: Equatable, Sendable {
        var plan: String
        var destination: String
        /// `nil` when no backup is waiting or running.
        var activity: BackupActivity?
        var lastBackup: LastBackup?
        var next: BackupScheduler.Status.Next
    }

    struct Problem: Equatable {
        var title: String
        var detail: String
        var action: String
    }

    struct WaitingRestore: Equatable {
        var name: String
        var readyAt: Date
    }

    /// One for each backup set; `nil` until they are read.
    var backups: [Backup]?
    var hasUnreadableBackupSets = false
    var problems: [Problem] = []
    var waitingRestores: [WaitingRestore] = []

    var needsAttention: Bool { !problems.isEmpty }
    var isBackingUp: Bool { backups?.contains { $0.activity?.isRunning == true } == true }

    var accessibilityLabel: String {
        if needsAttention { return "Svalbard, needs attention" }
        return isBackingUp ? "Svalbard, backing up" : "Svalbard"
    }

    /// Shown above the backup sets, when there is more to say than they do.
    var notice: String? {
        guard let backups else { return "Reading backup sets…" }
        if hasUnreadableBackupSets { return "Some backup sets can’t be read. Open Svalbard to see what to do." }
        return backups.isEmpty ? "No backups set up" : nil
    }
}

extension MenuBarStatus.Backup {
    var title: String { "“\(plan)” to \(destination)" }

    /// Dates in full, not "today", since the menu is not read again at
    /// midnight.
    func details(calendar: Calendar = .current) -> [String] {
        switch activity {
        case .waiting: ["Waiting for earlier work to end"]
        case .calculatingSize: ["Calculating size…"]
        case .backingUp(let progress):
            ["\(progress.percentage) · \(progress.amount(locale: calendar.locale ?? .current))"]
                + (progress.timeLeft.map { ["About \($0) left"] } ?? [])
        case .finishing: ["Finishing…"]
        case .cancelling: ["Cancelling…"]
        case .retrying(let date, let disk):
            (disk.map { ["Connect the disk “\($0)”"] } ?? []) + ["Failed, trying again at \(date.formatted(.menuBar(calendar).hour().minute()))"]
        case nil: ["Last backup: \(lastBackup.map { $0.text(calendar: calendar) } ?? "never")", "Next backup: \(nextText(calendar))"]
        }
    }

    private func nextText(_ calendar: Calendar) -> String {
        switch next {
        case .manual: "when you choose Back Up Now"
        case .at(let date): date.formatted(.menuBar(calendar, date: .abbreviated, time: .shortened))
        case .due: "due now"
        }
    }
}

extension LastBackup {
    /// When it ended, and how.
    func text(calendar: Calendar = .current) -> String {
        let how = switch state {
        case .finished: "completed"
        case .incomplete: "incomplete"
        case .failed: "failed"
        case .cancelled: "cancelled"
        case .pending: "running"
        }
        return "\(endedAt.formatted(.menuBar(calendar, date: .abbreviated, time: .shortened))), \(how)"
    }
}

extension MenuBarStatus.WaitingRestore {
    var title: String { "Restoring \(name)" }

    /// Names the weekday, since a Deep Archive restore can take up to 48
    /// hours (docs/research/0002-glacier-restic/README.md).
    func detail(calendar: Calendar = .current) -> String {
        let ready = readyAt.formatted(
            .menuBar(calendar).weekday(.abbreviated).hour().minute())
        return "Waiting for Deep Archive · ready about \(ready)"
    }
}

extension FormatStyle where Self == Date.FormatStyle {
    fileprivate static func menuBar(
        _ calendar: Calendar, date: Date.FormatStyle.DateStyle? = nil, time: Date.FormatStyle.TimeStyle? = nil
    ) -> Self {
        Date.FormatStyle(
            date: date, time: time,
            locale: calendar.locale ?? .current, calendar: calendar,
            timeZone: calendar.timeZone)
    }
}

#if DEBUG
extension MenuBarStatus {
    /// Fills every section, to look at and test the menu without backing up.
    static var sample: MenuBarStatus {
        MenuBarStatus(
            backups: [
                .init(plan: "Photos", destination: "Amazon S3", activity: .backingUp(.init(
                    bytesDone: 1_216_000_000, bytesTotal: 1_900_000_000, secondsLeft: 230)), next: .manual),
                .init(plan: "Documents", destination: "External Disk", lastBackup: LastBackup(
                    id: UUID(), endedAt: .now.addingTimeInterval(-3_600), state: .finished),
                    next: .at(.now.addingTimeInterval(3 * 3_600))),
            ],
            problems: [.init(
                title: "NAS Isn't Mounted", detail: "“Documents” skipped its 08:00 backup.",
                action: "Reconnect NAS")],
            waitingRestores: [.init(
                name: "Older Scans", readyAt: .now.addingTimeInterval(9 * 3_600))])
    }
}
#endif
