import Foundation

/// When a backup set backs up by itself: docs/backup-runner.md#scheduling.
enum BackupSchedule: Codable, Hashable, Sendable {
    /// Only when the user chooses Back Up Now.
    case manual
    case every(hours: Int)
    /// Once a day, at this time of the user's calendar.
    case daily(hour: Int, minute: Int)

    /// The hours an interval schedule can have.
    static let intervals = [1, 2, 4, 6, 12]

    /// When the next backup is due, counted from the last one that ended,
    /// whatever its state, so a set whose retries are used up waits for its
    /// next time instead of starting again at once. Missed times collapse
    /// into this one date. A set never backed up is due at once; a manual
    /// one never is.
    func nextBackup(after lastEnded: Date?, calendar: Calendar) -> Date? {
        switch self {
        case .manual:
            return nil
        case .every(let hours):
            guard let lastEnded else { return .distantPast }
            // Elapsed time, so a daylight saving change neither adds nor
            // removes an hour.
            return lastEnded.addingTimeInterval(TimeInterval(hours) * 60 * 60)
        case .daily(let hour, let minute):
            guard let lastEnded else { return .distantPast }
            // By calendar day, so a backup ending in a repeated autumn hour
            // never makes a second one that day.
            let day = calendar.startOfDay(for: lastEnded)
            if let time = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day), time > lastEnded {
                return time
            }
            guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: day) else { return nil }
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: tomorrow)
        }
    }

    /// A backup set as `due(_:now:calendar:)` sees it.
    struct Entry: Equatable, Sendable {
        var backupSet: UUID
        var schedule: BackupSchedule
        var lastEnded: Date?
        /// A backup operation of the set is waiting or running.
        var isPending: Bool
    }

    /// The backup sets due now, and when the next one falls due. A set with
    /// a pending backup gets no second one.
    static func due(_ entries: [Entry], now: Date, calendar: Calendar) -> (due: [UUID], next: Date?) {
        var due: [UUID] = [], next: Date?
        for entry in entries where !entry.isPending {
            guard let date = entry.schedule.nextBackup(after: entry.lastEnded, calendar: calendar) else { continue }
            if date <= now {
                due.append(entry.backupSet)
            } else if next.map({ date < $0 }) ?? true {
                next = date
            }
        }
        return (due, next)
    }
}
