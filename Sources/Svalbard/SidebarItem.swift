/// The places the main window's sidebar leads to.
enum SidebarItem: String, CaseIterable, Identifiable {
    case backupPlans
    case destinations
    case activity
    case restores

    var id: Self { self }

    var title: String {
        switch self {
        case .backupPlans: "Backup Plans"
        case .destinations: "Destinations"
        case .activity: "Activity"
        case .restores: "Restores"
        }
    }

    var symbol: String {
        switch self {
        case .backupPlans: "folder"
        case .destinations: "externaldrive"
        case .activity: "waveform.path.ecg"
        case .restores: "clock.arrow.circlepath"
        }
    }

    var emptyTitle: String {
        switch self {
        case .backupPlans: "No Backup Plans"
        case .destinations: "No Destinations"
        case .activity: "No Activity"
        case .restores: "No Restores"
        }
    }

    var emptyDescription: String {
        switch self {
        case .backupPlans:
            "What Svalbard backs up, and when, will appear here. Creating plans is not available yet."
        case .destinations:
            "Where your backups are stored will appear here. Adding destinations is not available yet, but you can save an Amazon S3 access key in Settings."
        case .activity:
            "Backups, checks and anything that failed will appear here. Svalbard does not back up anything yet."
        case .restores:
            "Files you restore from a backup will appear here. Restoring is not available yet."
        }
    }
}
