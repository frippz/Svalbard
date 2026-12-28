import Foundation
import Testing
@testable import Svalbard

struct MenuBarStatusTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_GB")
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private func date(_ iso: String) throws -> Date {
        try Date(iso, strategy: .iso8601)
    }

    private func backup(_ activity: BackupActivity?, last: LastBackup? = nil, next: BackupScheduler.Status.Next = .manual) -> MenuBarStatus.Backup {
        .init(plan: "Photos", destination: "Amazon S3", activity: activity, lastBackup: last, next: next)
    }

    @Test func nothingSetUpSaysSo() {
        let status = MenuBarStatus(backups: [])
        #expect(status.notice == "No backups set up")
        #expect(!status.needsAttention)
        #expect(status.accessibilityLabel == "Svalbard")
        // Not known to be true.
        #expect(MenuBarStatus().notice == "Reading backup sets…")
        #expect(MenuBarStatus(backups: [], hasUnreadableBackupSets: true).notice == "Some backup sets can’t be read. Open Svalbard to see what to do.")
        #expect(MenuBarStatus(backups: [backup(nil)]).notice == nil)
    }

    @Test func anIdleBackupSetShowsItsLastAndNextBackup() throws {
        let last = LastBackup(id: UUID(), endedAt: try date("2026-12-14T14:48:00Z"), state: .finished)
        let idle = backup(nil, last: last, next: .at(try date("2026-12-14T15:48:00Z")))
        #expect(idle.title == "“Photos” to Amazon S3")
        #expect(idle.details(calendar: calendar) == [
            "Last backup: 14 Dec 2026 at 14:48, completed", "Next backup: 14 Dec 2026 at 15:48",
        ])
        #expect(backup(nil).details(calendar: calendar) == [
            "Last backup: never", "Next backup: when you choose Back Up Now",
        ])
        #expect(backup(nil, next: .due(since: nil)).details(calendar: calendar)[1] == "Next backup: due now")
        #expect(MenuBarStatus(backups: [idle]).accessibilityLabel == "Svalbard")
    }

    @Test func eachRunningBackupShowsItsOwnProgress() {
        let status = MenuBarStatus(backups: [
            backup(.backingUp(.init(bytesDone: 1_216_000_000, bytesTotal: 1_900_000_000, secondsLeft: 230))),
            backup(.calculatingSize),
        ])
        #expect(status.backups?.map { $0.details(calendar: calendar) } == [
            ["64% · 1.22 GB of 1.9 GB", "About 4 minutes left"], ["Calculating size…"],
        ])
        #expect(status.accessibilityLabel == "Svalbard, backing up")
    }

    @Test func otherStatesTakeOneLine() throws {
        func lines(_ activity: BackupActivity) -> [String] { backup(activity).details(calendar: calendar) }
        #expect(lines(.backingUp(.init(bytesDone: 1, bytesTotal: 4))).count == 1)
        #expect(lines(.finishing) == ["Finishing…"])
        #expect(lines(.cancelling) == ["Cancelling…"])
        #expect(lines(.waiting) == ["Waiting for earlier work to end"])
        #expect(lines(.retrying(at: try date("2026-12-14T11:05:00Z"))) == ["Failed, trying again at 11:05"])
        #expect(lines(.retrying(at: try date("2026-12-14T11:05:00Z"), disk: "Backup")) == ["Connect the disk “Backup”", "Failed, trying again at 11:05"])
    }

    @Test func onlyARunningBackupCountsAsBackingUp() {
        #expect(!MenuBarStatus(backups: [backup(.waiting), backup(.retrying(at: .now))]).isBackingUp)
        var status = MenuBarStatus(backups: [backup(.waiting), backup(.finishing)])
        #expect(status.isBackingUp)
        status.problems = [.init(title: "", detail: "", action: "")]
        #expect(status.accessibilityLabel == "Svalbard, needs attention")
    }

    @Test func problemNeedsAttention() {
        let status = MenuBarStatus(problems: [.init(
            title: "NAS Isn't Mounted", detail: "“Documents” skipped its 08:00 backup.",
            action: "Reconnect NAS")])
        #expect(status.needsAttention)
        #expect(status.accessibilityLabel == "Svalbard, needs attention")
    }

    @Test func waitingRestoreSaysWhenItIsReady() throws {
        let status = MenuBarStatus(waitingRestores: [.init(
            name: "Older Scans", readyAt: try date("2026-12-18T18:10:00Z"))])
        #expect(status.waitingRestores[0].title == "Restoring Older Scans")
        #expect(status.waitingRestores[0].detail(calendar: calendar)
            == "Waiting for Deep Archive · ready about Fri 18:10")
        #expect(!status.needsAttention)
    }
}
