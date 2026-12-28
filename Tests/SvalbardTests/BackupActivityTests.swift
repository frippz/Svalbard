import Foundation
import Testing
@testable import Svalbard

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let britain = Locale(identifier: "en_GB")

struct BackupReadingTests {
    /// The activity after each status, given with the second it came at.
    private func activity(_ statuses: [(TimeInterval, BackupStatus)], at second: TimeInterval) -> BackupActivity {
        var reading = BackupReading()
        for (second, status) in statuses { reading.add(status, at: start + second) }
        return reading.activity(at: start + second)
    }

    private func status(_ done: UInt64?, of total: UInt64?, secondsLeft: UInt64? = nil) -> BackupStatus {
        BackupStatus(totalBytes: total, bytesDone: done, secondsRemaining: secondsLeft)
    }

    @Test func theSizeIsKnownOnceTheTotalHasNotChangedFor3Seconds() {
        let growing = [(0, status(10, of: 100)), (2, status(20, of: 200)), (4, status(50, of: 200))] as [(TimeInterval, BackupStatus)]
        #expect(activity(growing, at: 4.9) == .calculatingSize)
        #expect(activity(growing, at: 5) == .backingUp(.init(bytesDone: 50, bytesTotal: 200)))
        // It grew again, so the percentage could fall.
        #expect(activity(growing + [(6, status(60, of: 300))], at: 6) == .calculatingSize)
    }

    @Test func withoutASizeItIsStillCalculating() {
        #expect(activity([], at: 100) == .calculatingSize)
        #expect(activity([(0, status(nil, of: nil))], at: 100) == .calculatingSize)
        #expect(activity([(0, status(0, of: 0))], at: 100) == .calculatingSize)
    }

    @Test func everythingReadIsFinishing() {
        #expect(activity([(0, status(200, of: 200))], at: 1) == .calculatingSize)
        #expect(activity([(0, status(200, of: 200))], at: 3) == .finishing)
        // A file grew while it was read.
        #expect(activity([(0, status(210, of: 200))], at: 3) == .finishing)
    }

    @Test func theTimeLeftIsKeptWhenResticGivesIt() {
        #expect(activity([(0, status(50, of: 200, secondsLeft: 240))], at: 3)
            == .backingUp(.init(bytesDone: 50, bytesTotal: 200, secondsLeft: 240)))
    }
}

struct BackupActivityTextTests {
    private let progress = BackupActivity.backingUp(.init(bytesDone: 1_216_000_000, bytesTotal: 1_900_000_000, secondsLeft: 230))
    private let retry = BackupActivity.retrying(at: Date(timeIntervalSince1970: 1_800_000_000))
    private var retryTime: String { start.formatted(date: .omitted, time: .shortened) }

    @Test func theMainWindowSaysWhatIsHappening() {
        func text(_ activity: BackupActivity) -> [String?] { [activity.title, activity.percentage, activity.detail(locale: britain)] }
        #expect(text(.waiting) == ["Backup waiting", nil, "Waiting for this backup set’s earlier work to end"])
        #expect(text(.calculatingSize) == ["Backing up", nil, "Calculating size…"])
        #expect(text(progress) == ["Backing up", "64%", "1.22 GB of 1.9 GB, about 4 minutes left"])
        #expect(text(.finishing) == ["Backing up", nil, "Finishing…"])
        #expect(text(.cancelling) == ["Backing up", nil, "Cancelling…"])
        #expect(text(retry) == ["Backup failed", nil,
            "Trying again at \(retryTime). Changes since the last complete backup are not backed up."])
    }

    @Test func thePlanListSaysItInAFewWords() {
        #expect(BackupActivity.summary(of: []) == nil)
        #expect(BackupActivity.summary(of: [.waiting]) == "Waiting")
        #expect(BackupActivity.summary(of: [.calculatingSize]) == "Backing up")
        #expect(BackupActivity.summary(of: [progress]) == "Backing up, 64%")
        #expect(BackupActivity.summary(of: [.finishing]) == "Backing up, finishing")
        #expect(BackupActivity.summary(of: [.cancelling]) == "Cancelling…")
        #expect(BackupActivity.summary(of: [retry]) == "Trying again at \(retryTime)")
        #expect(BackupActivity.summary(of: [progress, .waiting]) == "Backing up to 2 destinations")
        #expect(BackupActivity.summary(of: [progress, retry]) == "Backing up to 2 destinations")
        // Nothing is backing up, so it says when the first is tried again.
        #expect(BackupActivity.retrying(at: Date(timeIntervalSince1970: 1_800_000_000), disk: "Backup").detail()
            == "The disk “Backup” is not connected. Connect it. " + retry.detail())
        #expect(BackupActivity.summary(of: [.retrying(at: start + 600), retry]) == "Trying again at \(retryTime)")
    }

    @Test(arguments: [(29, "29%"), (58, "58%"), (99, "99%")] as [(UInt64, String)])
    func thePercentageIsExact(done: UInt64, percentage: String) {
        #expect(BackupActivity.backingUp(.init(bytesDone: done, bytesTotal: 100)).percentage == percentage)
    }

    @Test func anUnfinishedBackupIsNever100Percent() {
        let almost = BackupActivity.backingUp(.init(bytesDone: 1_899_999_999, bytesTotal: 1_900_000_000))
        #expect(almost.percentage == "99%")
        #expect(almost.detail(locale: britain) == "1.9 GB of 1.9 GB")
    }

    @Test(arguments: [
        (nil, nil), (5, "1 minute"), (60, "1 minute"), (61, "2 minutes"), (59 * 60, "59 minutes"),
        (60 * 60, "1 hour"), (150 * 60, "3 hours"),
    ] as [(UInt64?, String?)])
    func theTimeLeftIsRoughAndLeftOutWhenUnknown(seconds: UInt64?, text: String?) {
        #expect(BackupActivity.Progress(bytesDone: 1, bytesTotal: 2, secondsLeft: seconds).timeLeft == text)
    }
}
