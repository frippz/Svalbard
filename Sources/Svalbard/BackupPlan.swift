import Foundation

/// A named selection of folders to back up. It says only what to back up:
/// where and when belong to its backup sets, docs/adr/0003-backup-sets.md.
struct BackupPlan: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    var name: String
    var folders: [String]
}

typealias BackupPlanStore = JSONFileStore<BackupPlan>
