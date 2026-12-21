import Foundation

/// One line of restic's `--json` output that Svalbard understands. Lines and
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

    /// `nil` for anything else. `check` has a `summary` and an `error` with other
    /// fields, so a backup's messages are read for a backup only:
    /// https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/075_scripting.rst?plain=1#L387-L415
    init?(line: Data, from command: ResticCommand) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        func decode<T: Decodable>(_ type: T.Type) -> T? { try? decoder.decode(type, from: line) }

        switch (decode(Kind.self)?.messageType, command.isBackup) {
        case ("exit_error", _):
            guard let error = decode(ExitError.self) else { return nil }
            self = .exitError(code: error.code, message: error.message)
        case ("status", true):
            guard let status = decode(BackupStatus.self) else { return nil }
            self = .status(status)
        case ("error", true):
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

    private struct Kind: Decodable { var messageType: String }
    private struct ExitError: Decodable { var code: Int32; var message: String }
    private struct Initialized: Decodable { var id: String }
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

/// Something a backup could not read.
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
