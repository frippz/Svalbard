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

    @Test func nothingSetUpSaysSo() {
        let status = MenuBarStatus()
        #expect(status.activityTitle == "No backups set up")
        #expect(status.activityDetails(calendar: calendar).isEmpty)
        #expect(!status.needsAttention)
        #expect(status.accessibilityLabel == "Svalbard")
    }

    @Test func runningBackupShowsItsProgress() throws {
        let status = MenuBarStatus(activity: .backingUp(.init(
            plan: "Photos", bytesDone: 1_216_000_000, bytesTotal: 1_900_000_000,
            minutesLeft: 4, latestVerifiedRestore: try date("2026-12-14T10:00:00Z"))))
        #expect(status.activityTitle == "Backing Up “Photos”…")
        #expect(status.activityDetails(calendar: calendar) == [
            "64% · 1.22 GB of 1.9 GB",
            "About 4 minutes left",
            "Latest verified restore: 14 Dec",
        ])
        #expect(!status.needsAttention)
    }

    @Test func unfinishedBackupNeverShowsAsComplete() {
        let status = MenuBarStatus(activity: .backingUp(.init(
            plan: "Photos", bytesDone: 1_899_999_999, bytesTotal: 1_900_000_000,
            minutesLeft: 1, latestVerifiedRestore: nil)))
        #expect(status.activityDetails(calendar: calendar) == [
            "99% · 1.9 GB of 1.9 GB",
            "About 1 minute left",
            "No verified restore yet",
        ])
    }

    @Test(arguments: [(29, "29%"), (58, "58%"), (120, "100%")] as [(Int64, String)])
    func percentageIsExactAndCapped(bytesDone: Int64, percentage: String) {
        let status = MenuBarStatus(activity: .backingUp(.init(
            plan: "Photos", bytesDone: bytesDone, bytesTotal: 100,
            minutesLeft: nil, latestVerifiedRestore: nil)))
        #expect(status.activityDetails(calendar: calendar)[0].hasPrefix("\(percentage) · "))
    }

    @Test func backupOfUnknownSizeHasNoPercentage() {
        let status = MenuBarStatus(activity: .backingUp(.init(
            plan: "Photos", bytesDone: 0, bytesTotal: 0,
            minutesLeft: nil, latestVerifiedRestore: nil)))
        #expect(status.activityDetails(calendar: calendar) == [
            "Calculating size…", "No verified restore yet",
        ])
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
