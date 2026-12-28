import Foundation
import OSLog
import Synchronization

/// What one backup plan keeps at one destination, in a repository of its own:
/// docs/adr/0003-backup-sets.md. It never holds a secret.
struct BackupSet: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let planID: UUID
    let destinationID: UUID
    /// Where the repository is, as restic writes it.
    let repository: String
    /// The ID restic gave the repository, which tells it apart wherever it
    /// is reached: docs/backup-runner.md#a-backup-run.
    let repositoryID: String
    /// Never changes, since restic would use another class only for what it
    /// writes from then on: docs/adr/0003-backup-sets.md. `nil` for a folder
    /// and in a file saved before classes existed; `Destination.storageClass`
    /// says what that means.
    let storageClass: S3StorageClass?
    /// `nil` in a file saved before schedules existed, which means manual.
    var schedule: BackupSchedule?
}

/// Why a backup set was not created. No case carries a secret.
enum BackupSetError: Error, Equatable, LocalizedError {
    case unsupportedLocation
    case destination(DestinationError)
    case noFolders
    case alreadyExists
    case noS3AccessKey
    case passwordNeeded
    case passwordTooShort
    case copyNotConfirmed
    case passwordAlreadySaved
    case keychain(reason: String)
    /// restic's own reason, which never contains the password.
    case initFailed(reason: String)
    /// restic's own reason, when S3 answered that the bucket is missing or
    /// the access key was refused.
    case bucketUnavailable(reason: String)
    /// The repository was created, but Svalbard does not record it.
    case notSaved(repository: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .unsupportedLocation:
            "Svalbard can back up only to a folder on this Mac or an external disk, or to Amazon S3. Choose another destination."
        case .destination(let problem):
            problem.errorDescription
        case .noFolders:
            "Add a folder to the backup plan first."
        case .alreadyExists:
            "The backup plan already backs up to this destination."
        case .noS3AccessKey:
            "No Amazon S3 access key is saved. Add one in Settings."
        case .passwordNeeded:
            "Choose an encryption password for your backups."
        case .passwordTooShort:
            "The encryption password must be at least \(BackupSets.minimumPasswordLength) characters."
        case .copyNotConfirmed:
            "Save a copy of the encryption password somewhere other than this Mac. Without it, your backups cannot be read."
        case .passwordAlreadySaved:
            "An encryption password is already saved, and every backup uses it."
        case .keychain(let reason):
            "The Keychain refused: \(reason) No backup was changed. Unlock the Keychain or allow Svalbard access, then try again."
        case .initFailed(let reason):
            "The repository could not be created: \(reason) No existing backup was changed. Check the destination, then try again."
        case .bucketUnavailable(let reason):
            "The repository could not be created: \(reason) The bucket may not exist, and the access key may lack permission to create it (s3:CreateBucket). No existing backup was changed. Check the bucket and the key's permissions, then try again."
        case .notSaved(let repository, let reason):
            "The repository at \(repository) was created, but Svalbard could not save the backup set: \(reason) Nothing is backed up to it. Delete it before you try again, since Svalbard never overwrites a repository."
        }
    }
}

/// Creates backup sets, and opens their repositories for a run.
struct BackupSets: Sendable {
    static let minimumPasswordLength = 12

    /// The encryption password for the first backup set, when none is saved.
    struct NewPassword: Sendable {
        var password: String
        /// The user said they saved a copy somewhere other than this Mac:
        /// docs/backup-runner.md#credentials.
        var copySaved: Bool
    }

    var store: BackupSetStore
    var passwords: any EncryptionPasswordStore
    var s3AccessKeys: any S3AccessKeyStore
    var restic = ResticRunner()
    var volumes = Volumes.system

    static let app = BackupSets(
        store: .app,
        passwords: KeychainEncryptionPasswordStore(),
        s3AccessKeys: KeychainS3AccessKeyStore())

    /// Creates the backup set's repository with `restic init`, then saves the
    /// backup set. Svalbard runs init only here: docs/backup-runner.md#a-backup-run.
    /// Runs at once, not as a saved operation, since the user waits for it.
    ///
    /// The repository is a new folder of its own in the destination, so no
    /// two backup sets share one.
    ///
    /// - Parameters:
    ///   - storageClass: ignored for a folder.
    ///   - newPassword: only when no password is saved yet.
    ///   - id: the new backup set's ID; tests choose it to reach a repository
    ///     that already exists.
    func create(plan: BackupPlan, destination: Destination, storageClass: S3StorageClass?, newPassword: NewPassword?, id: UUID = UUID()) async throws -> BackupSet {
        do {
            return try await makeBackupSet(plan: plan, destination: destination, storageClass: storageClass, newPassword: newPassword, id: id)
        } catch {
            Self.logger.error("Backup set of plan \(plan.id, privacy: .public) at destination \(destination.id, privacy: .public) not created: \(error.localizedDescription, privacy: .private)")
            throw error
        }
    }

    private func makeBackupSet(plan: BackupPlan, destination: Destination, storageClass: S3StorageClass?, newPassword: NewPassword?, id: UUID) async throws -> BackupSet {
        // Everything is checked before anything is saved or restic runs.
        guard !plan.folders.isEmpty else { throw BackupSetError.noFolders }
        if let problem = destination.problem { throw BackupSetError.destination(problem) }
        if case .folder(let path) = destination.kind {
            // A missing folder is a problem too, since restic creates every one
            // on the way
            // (https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/local/local.go#L62-L80),
            // and the user chose only the destination's.
            if let problem = await volumes.problem(ofFolder: path) { throw BackupSetError.destination(problem) }
        }
        if store.loadAll().items.contains(where: { $0.planID == plan.id && $0.destinationID == destination.id }) {
            throw BackupSetError.alreadyExists
        }
        let location = destination.repositoryLocation(named: Self.repositoryName(plan: plan, backupSet: id))
        guard Self.isLocal(location) || Self.isS3(location) else { throw BackupSetError.unsupportedLocation }
        var repository = try await open(location, newPassword: newPassword)

        if let newPassword {
            do { try await passwords.save(newPassword.password) } catch {
                throw Self.keychain(error)
            }
            Self.logger.notice("Encryption password saved to the Keychain")
            repository.password = newPassword.password
        }

        let reportedID = Mutex<String?>(nil)
        let result = await restic.run(Self.initCommand(at: destination, storageClass: storageClass), in: repository) { message in
            if case .initialized(let repositoryID) = message { reportedID.withLock { $0 = repositoryID } }
        }
        guard result.outcome == .finished else {
            if let disk = volumes.disconnectedDisk(of: location) { throw BackupSetError.destination(.diskNotConnected(name: disk)) }
            let reason = result.errorText.isEmpty ? "restic ended with \(result.outcome)." : result.errorText
            throw Self.initFailure(reason: reason, at: destination)
        }
        // Without its ID the repository can never be told apart from another.
        guard let repositoryID = reportedID.withLock({ $0 }) else {
            throw BackupSetError.notSaved(repository: location, reason: "restic did not report the repository's ID.")
        }

        let backupSet = BackupSet(
            id: id, planID: plan.id, destinationID: destination.id, repository: location, repositoryID: repositoryID,
            storageClass: destination.storageClass(storageClass))
        do { try store.save(backupSet) } catch {
            throw BackupSetError.notSaved(repository: location, reason: error.localizedDescription)
        }
        Self.logger.notice("Backup set \(backupSet.id, privacy: .public) created with repository \(repositoryID, privacy: .public) at \(location, privacy: .private)")
        return backupSet
    }

    /// A new repository has nothing to cache, so the user's own restic cache
    /// is left alone.
    static func initCommand(at destination: Destination, storageClass: S3StorageClass?) -> ResticCommand {
        ResticCommand(name: "init", arguments: ["--no-cache"] + destination.resticOptions(storageClass))
    }

    /// restic's reason for a failed init, with a hint when S3 says the bucket
    /// is missing or the key was refused. restic takes a refused bucket check
    /// for an existing bucket, so a key that may not create one fails later:
    /// https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L210-L237
    static func initFailure(reason: String, at destination: Destination) -> BackupSetError {
        guard case .s3 = destination.kind else { return .initFailed(reason: reason) }
        let signs = ["NoSuchBucket", "AccessDenied", "Access Denied", "bucket does not exist", "MakeBucket"]
        return signs.contains(where: reason.contains) ? .bucketUnavailable(reason: reason) : .initFailed(reason: reason)
    }

    /// The plan's name, made safe for a folder or an S3 key, and the start of
    /// the backup set's ID, so the name tells the user whose it is and never
    /// repeats.
    static func repositoryName(plan: BackupPlan, backupSet: UUID) -> String {
        var name = ""
        for character in plan.name {
            let safe = character.isLetter || character.isNumber || character == "_"
            if safe { name.append(character) } else if !name.isEmpty, name.last != "-" { name.append("-") }
        }
        name = String(name.prefix(40))
        while name.last == "-" { name.removeLast() }
        let suffix = backupSet.uuidString.prefix(8).lowercased()
        return name.isEmpty ? "backup-\(suffix)" : "\(name)-\(suffix)"
    }

    /// The repository with its secrets, read from the Keychain for each run:
    /// docs/backup-runner.md#credentials.
    func repository(at location: String) async throws -> ResticRepository {
        try await open(location, newPassword: nil)
    }

    /// Checks the password rules and reads the secrets, saving nothing. With
    /// a new password, the repository's password is left empty.
    private func open(_ location: String, newPassword: NewPassword?) async throws -> ResticRepository {
        let key: S3AccessKey?
        let saved: String?
        do {
            key = Self.isS3(location) ? try await s3AccessKeys.load() : nil
            saved = try await passwords.load()
        } catch {
            throw Self.keychain(error)
        }
        if Self.isS3(location) && key == nil { throw BackupSetError.noS3AccessKey }
        switch (saved, newPassword) {
        case (nil, nil): throw BackupSetError.passwordNeeded
        case (_?, _?): throw BackupSetError.passwordAlreadySaved
        case (nil, let new?):
            guard new.password.count >= Self.minimumPasswordLength else { throw BackupSetError.passwordTooShort }
            guard new.copySaved else { throw BackupSetError.copyNotConfirmed }
            return ResticRepository(location: location, password: "", s3AccessKey: key)
        case (let password?, nil):
            return ResticRepository(location: location, password: password, s3AccessKey: key)
        }
    }

    /// Only the Keychain's own text, which cannot carry an item's values.
    private static func keychain(_ error: any Error) -> BackupSetError {
        .keychain(reason: (error as? KeychainError)?.reason ?? "unknown error")
    }

    private static func isLocal(_ location: String) -> Bool {
        location.hasPrefix("/")
    }

    /// restic's form, `s3:` with the endpoint, then the bucket and an
    /// optional path:
    /// https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/030_preparing_a_new_repo.rst?plain=1#L270-L305
    static func isS3(_ location: String) -> Bool {
        guard location.hasPrefix("s3:") else { return false }
        var rest = location.dropFirst(3)
        for scheme in ["https://", "http://"] where rest.hasPrefix(scheme) { rest = rest.dropFirst(scheme.count) }
        let parts = rest.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count >= 2 && !parts[0].isEmpty && !parts[1].isEmpty
    }

    private static let logger = Logger(subsystem: "se.frodlund.Svalbard", category: "backup-sets")
}
