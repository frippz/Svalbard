import Foundation
import Synchronization

/// A backup plan's files as they were at one point in time.
struct Snapshot: Decodable, Hashable, Sendable, Identifiable {
    let id: String
    let time: Date
    /// The folders that were backed up.
    let paths: [String]

    init(id: String, time: Date, paths: [String]) {
        self.id = id
        self.time = time
        self.paths = paths
    }

    private enum CodingKeys: CodingKey { case id, time, paths }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        paths = try values.decode([String].self, forKey: .paths)
        guard let time = Date(restic: try values.decode(String.self, forKey: .time)) else {
            throw DecodingError.dataCorruptedError(forKey: .time, in: values, debugDescription: "Not a time")
        }
        self.time = time
    }

    /// Where browsing starts: the folder that holds everything backed up, so
    /// a backed up folder can itself be selected.
    var startFolder: String {
        let parents = paths.map { Array($0.split(separator: "/").dropLast()) }
        guard var common = parents.first else { return "/" }
        for parent in parents.dropFirst() {
            common = zip(common, parent).prefix { $0 == $1 }.map(\.0)
        }
        return "/" + common.joined(separator: "/")
    }
}

/// A file or folder in a snapshot.
struct SnapshotItem: Decodable, Hashable, Sendable, Identifiable {
    let name: String
    let path: String
    /// restic's word for it, such as `file`, `dir` or `symlink`.
    let type: String
    /// `nil` for anything but a file.
    let size: UInt64?
    let modified: Date?

    var id: String { path }
    var isFolder: Bool { type == "dir" }

    private enum CodingKeys: String, CodingKey { case name, path, type, size, modified = "mtime" }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        path = try values.decode(String.self, forKey: .path)
        type = try values.decode(String.self, forKey: .type)
        size = type == "file" ? try? values.decode(UInt64.self, forKey: .size) : nil
        // Never a reason to hide a file.
        modified = (try? values.decode(String.self, forKey: .modified)).flatMap { Date(restic: $0) }
    }
}

extension Date {
    /// A time as restic writes it, to the second. Go writes from none to nine
    /// digits of a second, https://pkg.go.dev/time#Time.MarshalJSON, which
    /// Foundation's parsers do not all take (unverified).
    init?(restic text: String) {
        let whole = text.replacing(#/\.[0-9]+/#, with: "")
        guard let date = try? Date(whole, strategy: Date.ISO8601FormatStyle(timeZoneSeparator: .colon)) else { return nil }
        self = date
    }
}

/// Lists a backup set's snapshots and what is in them. It only reads, without
/// a lock, so it may run beside the backup set's operations:
/// docs/backup-runner.md#listing-snapshots.
struct SnapshotReader: Sendable {
    enum Failure: Error, LocalizedError {
        case secrets(reason: String)
        case restic(ResticResult)
        case noList
        case noSize

        var errorDescription: String? {
            switch self {
            case .secrets(let reason): reason
            case .restic(let result):
                switch result.outcome {
                case .noRepository: "The backup could not be found. Check that the destination is connected and holds this backup."
                case .diskNotConnected(let name): "\(Volumes.notConnected(name)) No backup was changed. Connect it, then try again."
                case .wrongPassword: "The encryption password does not open this backup. Check the encryption password."
                case .failed where ResticOutcome(s3Error: result.errorText) == .s3Refused:
                    "\(ResticOperation.s3Refused) No backup was changed. \(ResticOperation.s3RefusedAdvice) Then try again."
                default: "\(ResticOperation.Failure(result).summary)\nNo backup was changed. Check the destination, then try again."
                }
            case .noSize: "restic did not say how large the files are. Nothing was restored or requested. Try again, or restart Svalbard."
            case .noList: "restic gave no list of snapshots that Svalbard understands. No backup was changed. Try again, or restart Svalbard."
            }
        }
    }

    var restic = ResticRunner()
    var volumes = Volumes.system
    /// Reads a repository's secrets for one run.
    var repositories: OperationRunner.Repositories
    /// Tests keep restic out of the user's own cache.
    var options: [String] = []

    /// Newest first.
    func snapshots(of backupSet: BackupSet, at destination: Destination) async throws -> [Snapshot] {
        let messages = try await read("snapshots", [], in: backupSet, at: destination)
        for case .snapshots(let snapshots) in messages {
            return snapshots.sorted { $0.time > $1.time }
        }
        throw Failure.noList
    }

    /// What is directly in the folder, by name.
    func items(in folder: String, of snapshot: Snapshot, in backupSet: BackupSet, at destination: Destination) async throws -> [SnapshotItem] {
        try await read("ls", ["--", snapshot.id, folder], in: backupSet, at: destination)
            .compactMap { if case .item(let item) = $0, item.path != folder { item } else { nil } }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// How many bytes restoring the items writes. A dry run reads no backed up
    /// data, so S3 has nothing to bring back:
    /// docs/backup-runner.md#restoring-from-glacier.
    func size(of items: [String], in folder: String, of snapshot: Snapshot, in backupSet: BackupSet, at destination: Destination) async throws -> UInt64 {
        // Refused here too, before the user has accepted anything.
        try Restorer.checkCount(items, in: folder, of: snapshot, to: "")
        // Nothing is written, but restic wants a folder. This one never
        // exists, so no file can count as already restored.
        let messages = try await read(
            "restore", ["--dry-run", "--target", "/var/empty/svalbard"] + Restore.selection(items, in: folder, of: snapshot.id),
            in: backupSet, at: destination)
        for case .restoreStatus(let status) in messages.reversed() { return status.totalBytes ?? 0 }
        throw Failure.noSize
    }

    private func read(_ name: String, _ arguments: [String], in backupSet: BackupSet, at destination: Destination) async throws -> [ResticMessage] {
        if let disk = volumes.disconnectedDisk(of: backupSet.repository) {
            throw Failure.restic(ResticResult(outcome: .diskNotConnected(name: disk)))
        }
        let repository: ResticRepository
        do { repository = try await repositories(backupSet.repository) } catch {
            // Only Svalbard's own text, since a Keychain error could carry
            // the secret.
            throw Failure.secrets(reason: (error as? BackupSetError)?.localizedDescription ?? "The encryption password or S3 access key could not be read from the Keychain. Check the S3 access key in Settings and the encryption password.")
        }
        let messages = Mutex<[ResticMessage]>([])
        let command = ResticCommand(name: name, arguments: destination.resticOptions(backupSet.storageClass) + options + ["--no-lock"] + arguments)
        let result = await restic.run(command, in: repository) { message in
            messages.withLock { $0.append(message) }
        }
        try Task.checkCancellation()
        guard result.outcome == .finished else {
            // It may have been disconnected while restic read.
            if let disk = volumes.disconnectedDisk(of: backupSet.repository) {
                throw Failure.restic(ResticResult(outcome: .diskNotConnected(name: disk)))
            }
            throw Failure.restic(result)
        }
        return messages.withLock { $0 }
    }
}
