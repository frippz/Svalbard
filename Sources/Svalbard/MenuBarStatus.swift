import Foundation

/// What the menu bar extra shows. Display data only: it settles no domain
/// term, and nothing fills it in until there is a backup engine.
struct MenuBarStatus {
    enum Activity {
        case nothingSetUp
        case backingUp(RunningBackup)
    }

    struct RunningBackup {
        var plan: String
        var bytesDone: Int64
        /// Zero until the size is known.
        var bytesTotal: Int64
        var minutesLeft: Int?
        var latestVerifiedRestore: Date?
    }

    struct Problem {
        var title: String
        var detail: String
        var action: String
    }

    struct WaitingRestore {
        var name: String
        var readyAt: Date
    }

    var activity = Activity.nothingSetUp
    var problems: [Problem] = []
    var waitingRestores: [WaitingRestore] = []

    var needsAttention: Bool { !problems.isEmpty }

    var accessibilityLabel: String {
        needsAttention ? "Svalbard, needs attention" : "Svalbard"
    }

    var activityTitle: String {
        switch activity {
        case .nothingSetUp: "No backups set up"
        case .backingUp(let backup): "Backing Up “\(backup.plan)”…"
        }
    }

    func activityDetails(calendar: Calendar = .current) -> [String] {
        switch activity {
        case .nothingSetUp: []
        case .backingUp(let backup): backup.details(calendar: calendar)
        }
    }
}

extension MenuBarStatus.RunningBackup {
    fileprivate func details(calendar: Calendar) -> [String] {
        var lines = [progress(calendar: calendar)]
        if let minutesLeft {
            lines.append("About \(minutesLeft) \(minutesLeft == 1 ? "minute" : "minutes") left")
        }
        if let latestVerifiedRestore {
            let day = latestVerifiedRestore.formatted(
                .menuBar(calendar).day().month(.abbreviated))
            lines.append("Latest verified restore: \(day)")
        } else {
            lines.append("No verified restore yet")
        }
        return lines
    }

    private func progress(calendar: Calendar) -> String {
        guard bytesTotal > 0 else { return "Calculating size…" }
        // Rounded down, so an unfinished backup never shows as 100%, and
        // capped, since files can grow while they are backed up.
        let percent = min(bytesDone * 100 / bytesTotal, 100)
        let size = ByteCountFormatStyle(style: .file, locale: calendar.locale ?? .current)
        return "\(percent)% · \(bytesDone.formatted(size)) of \(bytesTotal.formatted(size))"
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
    fileprivate static func menuBar(_ calendar: Calendar) -> Self {
        Date.FormatStyle(
            locale: calendar.locale ?? .current, calendar: calendar,
            timeZone: calendar.timeZone)
    }
}

#if DEBUG
extension MenuBarStatus {
    /// Fills every section, to look at and test the menu without an engine.
    static var sample: MenuBarStatus {
        MenuBarStatus(
            activity: .backingUp(.init(
                plan: "Photos", bytesDone: 1_216_000_000, bytesTotal: 1_900_000_000,
                minutesLeft: 4, latestVerifiedRestore: .now.addingTimeInterval(-3 * 86_400))),
            problems: [.init(
                title: "NAS Isn't Mounted", detail: "“Documents” skipped its 08:00 backup.",
                action: "Reconnect NAS")],
            waitingRestores: [.init(
                name: "Older Scans", readyAt: .now.addingTimeInterval(9 * 3_600))])
    }
}
#endif
