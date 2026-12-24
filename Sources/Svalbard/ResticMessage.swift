import Foundation

/// One message in restic's `--json` output that Svalbard understands: a line,
/// or all of it from a command that prints one object. Lines and
/// fields it does not know are no error, because restic adds new ones:
/// https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/075_scripting.rst?plain=1#L178-L193
enum ResticMessage: Equatable, Sendable {
    case status(BackupStatus)
    case error(BackupError)
    case summary(BackupSummary)
    /// Why restic is about to exit with an error.
    case exitError(code: Int32, message: String)
    /// `init` created the repository with this ID (seen with restic 0.20.0;
    /// unverified as a guarantee).
    case initialized(repositoryID: String)
    /// The ID in what `cat config` prints, the same one `init` reported
    /// (seen with restic 0.20.0; unverified as a guarantee).
    case config(repositoryID: String)
    /// All that `snapshots` prints: one line, without a message type.
    case snapshots([Snapshot])
    /// One line of `ls`. The folder itself comes first, then what is in it.
    case item(SnapshotItem)
    case restoreStatus(RestoreStatus)
    /// An archive restore waits for S3 to bring this many packs back.
    case retrieving(packs: Int)

    /// `nil` for anything else. `check` has a `summary` and an `error` with other
    /// fields, so a backup's messages are read for a backup only:
    /// https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/075_scripting.rst?plain=1#L387-L415
    init?(line: Data, from command: ResticCommand) {
        if command.retrieves {
            self.init(archiveRestoreLine: String(decoding: line, as: UTF8.self))
            return
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        func decode<T: Decodable>(_ type: T.Type) -> T? { try? decoder.decode(type, from: line) }

        // An error is an object, as every message with a type is.
        if command.name == "snapshots", let snapshots = decode([Snapshot].self) {
            self = .snapshots(snapshots)
            return
        }
        if command.name == "cat", let config = decode(Config.self) {
            self = .config(repositoryID: config.id)
            return
        }
        switch (decode(Kind.self)?.messageType, command.isBackup) {
        case ("exit_error", _):
            guard let error = decode(ExitError.self) else { return nil }
            self = .exitError(code: error.code, message: error.message)
        case ("status", true):
            guard let status = decode(BackupStatus.self) else { return nil }
            self = .status(status)
        case ("status", false) where command.name == "restore", ("summary", false) where command.name == "restore":
            guard let status = decode(RestoreStatus.self) else { return nil }
            self = .restoreStatus(status)
        case ("node", false) where command.name == "ls":
            guard let item = decode(SnapshotItem.self) else { return nil }
            self = .item(item)
        case ("error", _) where command.isBackup || command.name == "restore":
            guard let error = decode(BackupErrorLine.self) else { return nil }
            self = .error(BackupError(item: error.item ?? "", message: error.error.message))
        case ("summary", true):
            guard let summary = decode(BackupSummary.self) else { return nil }
            self = .summary(summary)
        case ("initialized", false) where command.name == "init":
            guard let initialized = decode(Initialized.self) else { return nil }
            self = .initialized(repositoryID: initialized.id)
        default:
            return nil
        }
    }

    /// An archive restore prints text, since with `--json` restic leaves out
    /// that it waits:
    /// https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/cmd/restic/cmd_restore.go#L188-L193
    /// The lines (seen with restic 0.20.0; unverified as a guarantee):
    /// `Info: warming up 6 packs from cold storage, this may take a while...`
    /// `[1:01] 97.74%  2 files/dirs 83.894 MiB, total 4 files/dirs 85.831 MiB`
    /// `verifying files in /folder`
    private init?(archiveRestoreLine line: String) {
        if let packs = line.wholeMatch(of: #/Info: warming up ([0-9]+) packs .*/#).flatMap({ Int($0.1) }) {
            self = .retrieving(packs: packs)
        } else if let percent = line.prefixMatch(of: #/\[[0-9:]+\] +([0-9.]+)%/#).flatMap({ Double($0.1) }) {
            self = .restoreStatus(RestoreStatus(percentDone: percent / 100))
        } else if line.hasPrefix("verifying files in ") {
            self = .restoreStatus(RestoreStatus(percentDone: 1))
        } else {
            return nil
        }
    }

    private struct Kind: Decodable { var messageType: String }
    private struct ExitError: Decodable { var code: Int32; var message: String }
    private struct Initialized: Decodable { var id: String }
    private struct Config: Decodable { var id: String }
    private struct BackupErrorLine: Decodable {
        struct Detail: Decodable { var message: String }
        var item: String?
        var error: Detail
    }
}

/// How far a backup is. restic may leave out a field that is zero:
/// https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/075_scripting.rst?plain=1#L234
struct BackupStatus: Decodable, Equatable, Sendable {
    var percentDone: Double?
    var totalFiles: UInt64?
    var filesDone: UInt64?
    var totalBytes: UInt64?
    var bytesDone: UInt64?
    var secondsRemaining: UInt64?
}

/// How far a restore is. Not whether it succeeded: restic counted a file it
/// could not write as restored (seen with 0.20.0; unverified as a guarantee).
struct RestoreStatus: Decodable, Equatable, Sendable {
    var totalFiles: UInt64?
    var filesRestored: UInt64?
    var totalBytes: UInt64?
    var bytesRestored: UInt64?
    /// All that an archive restore says, and only read from its text.
    var percentDone: Double?

    private enum CodingKeys: CodingKey { case totalFiles, filesRestored, totalBytes, bytesRestored }

    /// `nil` until restic knows the size.
    var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return percentDone }
        return min(Double(bytesRestored ?? 0) / Double(totalBytes), 1)
    }
}

/// Something a backup could not read, or a restore could not write.
struct BackupError: Codable, Hashable, Sendable {
    /// Usually the file's path:
    /// https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/075_scripting.rst?plain=1#L285-L298
    var item: String
    var message: String
}

struct BackupSummary: Decodable, Equatable, Sendable {
    /// `nil` when restic made no snapshot:
    /// https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/075_scripting.rst?plain=1#L375-L376
    var snapshotId: String?
    var totalFilesProcessed: UInt64?
    var totalBytesProcessed: UInt64?
    /// What the backup added to the repository, after compression.
    var dataAddedPacked: UInt64?
}
