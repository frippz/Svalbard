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
            "A backup plan is the folders Svalbard backs up. Add one, then choose the destinations to back it up to."
        case .destinations:
            "A destination is where backups are stored: a folder on this Mac, or an Amazon S3 bucket. An S3 bucket also needs the access key saved in Settings."
        case .activity:
            "Backups, checks and anything that failed will appear here. Svalbard does not back up anything yet."
        case .restores:
            "Files you restore from a backup will appear here. Restoring is not available yet."
        }
    }
}
