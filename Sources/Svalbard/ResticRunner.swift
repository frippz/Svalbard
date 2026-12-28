import Foundation
import OSLog

struct ResticCommand: Codable, Equatable, Sendable {
    /// restic's name for it, such as `backup`.
    var name: String
    /// What follows the name. Never a secret: other processes can read it.
    var arguments: [String] = []

    var isBackup: Bool { name == "backup" }

    /// Whether it asks S3 to bring archived data back: `RetrievalTier`.
    var retrieves: Bool { arguments.contains(RetrievalTier.enableOption) }

    /// `cat` spreads one JSON object over several lines, also with `--json`
    /// (seen with restic 0.20.0; unverified as a guarantee).
    var printsOneObject: Bool { name == "cat" }

    /// Text that a restic pattern matches as it is. These characters would
    /// mean more: https://pkg.go.dev/path/filepath#Match. By Unicode scalar,
    /// since "[" and a combining accent are one `Character`, and not "[".
    static func escapedPattern(_ text: String) -> String {
        text.replacing(#/[\\*?\[]/#.matchingSemantics(.unicodeScalar)) { "\\" + $0.output }
    }
}

/// Where a repository is and what opens it.
struct ResticRepository: Sendable {
    var location: String
    var password: String
    var s3AccessKey: S3AccessKey?
}

// Printing, interpolating, dumping or logging it must not reveal the password.
extension ResticRepository: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "ResticRepository(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// How a restic process ended. It repeats what restic said, which is not yet
/// proof of a backup: see docs/backup-runner.md#a-backup-run.
enum ResticOutcome: Codable, Equatable, Sendable {
    /// Exit 0. For a backup's operation, `BackupConfirmation` found the
    /// snapshot too.
    case finished
    /// A backup that left something out. Show both `ResticResult.errors` and
    /// `ResticResult.errorText`: a whole source that is missing or cannot be
    /// reached is named only in the text (seen with restic 0.20.0; unverified
    /// as a guarantee).
    case someFilesUnreadable
    /// A `forget` that kept snapshots it should have removed.
    case someSnapshotsNotRemoved
    case noRepository
    case locked
    case wrongPassword
    /// The caller cancelled the run.
    case cancelled
    /// The repository's disk is not in `/Volumes`: `Volumes`.
    case diskNotConnected(name: String)
    /// Svalbard's own checks of a restore, which restic does not make.
    case restoreFolderMissing
    case notRestored
    /// Svalbard's own checks of a backup: `BackupConfirmation`.
    case otherRepository
    case notConfirmed
    /// Saved by a Svalbard that did not yet save what to confirm.
    case nothingToConfirm
    /// Why an archive restore failed, read from restic's text, which does not
    /// say what to do.
    case s3Refused
    case cannotRetrieve
    case failed(Failure)

    enum Failure: Codable, Equatable, Sendable {
        case exit(Int32)
        case signal(Int32)
        case notStarted(reason: String)
    }

    /// https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/075_scripting.rst?plain=1#L148-L176
    /// An exit 130 that the caller did not ask for is a failure, like every
    /// code not listed here.
    init(exitCode: Int32, of command: ResticCommand) {
        self = switch (exitCode, command.name) {
        case (0, _): .finished
        case (3, "backup"): .someFilesUnreadable
        case (3, "forget"): .someSnapshotsNotRemoved
        case (10, _): .noRepository
        case (11, _): .locked
        case (12, _): .wrongPassword
        default: .failed(.exit(exitCode))
        }
    }

    /// What the text of a failed run on S3 means, or `nil`. Seen with
    /// restic 0.20.0 against a stand-in for S3, and unverified as a guarantee:
    /// "Access Denied" for any 403, since HEAD has no body that says more, and
    /// "400 Bad Request", which is probably an expired session:
    /// docs/research/0008-glacier-live-run/README.md#what-went-wrong-while-waiting.
    /// S3 itself may say more, such as which permission is missing:
    /// https://docs.aws.amazon.com/AmazonS3/latest/userguide/troubleshoot-403-errors.html#access-denied-message-examples
    /// https://docs.aws.amazon.com/AmazonS3/latest/API/API_Error.html
    /// (the texts about a signature or token: unverified). The feature flag's
    /// are restic's own.
    ///
    /// The words of a short text count only at the end of a line, since a
    /// file's name can hold them before it.
    init?(s3Error text: String) {
        let refusal = #/.*User: .* is not authorized to perform: .*|.*(Access Denied|400 Bad Request|does not exist in our records|Check your key and signing method|token has expired|token included in the request is (invalid|expired))\.?/#
        let flag = #/Fatal: .*(feature flag `s3-restore` is required|unknown feature flag "s3-restore").*/#
        let lines = text.split(separator: "\n")
        // Another reason, such as a full disk, must not be hidden. A file
        // that was refused is also reported as missing afterwards:
        // https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/restorer/restorer.go#L467-L487
        let items = lines.filter { $0.hasPrefix("ignoring error for ") && !$0.hasSuffix("no such file or directory") }
        if lines.contains(where: { $0.wholeMatch(of: flag) != nil || $0.hasPrefix("unknown feature flag ") }) {
            self = .cannotRetrieve
        } else if lines.contains(where: { $0.wholeMatch(of: refusal) != nil }), items.allSatisfy({ $0.wholeMatch(of: refusal) != nil }) {
            self = .s3Refused
        } else {
            return nil
        }
    }
}

struct ResticResult: Equatable, Sendable {
    var outcome: ResticOutcome
    /// The last one a backup printed.
    var summary: BackupSummary?
    /// What a restore could not write, or a backup could not read, except whole sources: see
    /// `ResticOutcome.someFilesUnreadable`. Without repeats.
    var errors: [BackupError] = []
    /// The selected items that a restore left out.
    var missing: [String] = []
    /// Everything else restic wrote to stderr, for an error report.
    var errorText = ""
}

/// Starts one restic process for each call.
struct ResticRunner: Sendable {
    /// The restic inside the app, put there by the "Copy restic" build phase.
    static let bundled = Bundle.main.bundleURL.appending(path: "Contents/MacOS/restic")

    var executable = bundled
    /// How long a cancelled restic gets to stop by itself.
    var gracePeriod: Duration = .seconds(30)

    /// Returns when restic has ended. Cancelling the task stops restic.
    ///
    /// - Parameters:
    ///   - onMessage: called with each message as it arrives, from two
    ///     tasks at once: one reads stdout and the other stderr. Before
    ///     `onStart`, so a trailing closure is this one.
    ///   - onStart: awaited as soon as restic has started, unless it has
    ///     already ended, so the caller can save which process it is.
    func run(
        _ command: ResticCommand,
        in repository: ResticRepository,
        onMessage: @escaping @Sendable (ResticMessage) -> Void = { _ in },
        onStart: @Sendable (ResticProcess) async -> Void = { _ in }
    ) async -> ResticResult {
        let result = await start(command, in: repository, onStart: onStart, onMessage: onMessage)
        log(result, of: command)
        return result
    }

    private func start(
        _ command: ResticCommand,
        in repository: ResticRepository,
        onStart: @Sendable (ResticProcess) async -> Void,
        onMessage: @escaping @Sendable (ResticMessage) -> Void
    ) async -> ResticResult {
        if Task.isCancelled { return ResticResult(outcome: .cancelled) }

        let stdout = Pipe(), stderr = Pipe()
        let process: ChildProcess
        do {
            process = try ChildProcess(
                executable: executable, arguments: [command.name] + (command.retrieves ? [] : ["--json"]) + command.arguments,
                environment: environment(for: repository, command), stdout: stdout, stderr: stderr)
        } catch {
            return ResticResult(outcome: .failed(.notStarted(reason: error.localizedDescription)))
        }

        // Both are read all the time, so a full pipe never makes restic wait.
        // Tasks of their own, so cancelling this one does not stop them.
        let out = PipeReader(stdout), err = PipeReader(stderr)
        // After the readers, which keep the pipes from filling meanwhile.
        if let started = ResticProcess.running(process.id) {
            await onStart(started.process)
        }
        let reading = Task {
            var summary: BackupSummary?
            var object = Data()
            for await line in out.lines {
                if command.printsOneObject {
                    object.append(line)
                    continue
                }
                guard let message = ResticMessage(line: line, from: command) else { continue }
                if case .summary(let last) = message { summary = last }
                onMessage(message)
            }
            if let message = ResticMessage(line: object, from: command) { onMessage(message) }
            return summary
        }
        let readingErrors = Task {
            var errors: [BackupError] = [], text: [String] = []
            // restic can report the same error twice, such as for an unreadable
            // folder (seen with 0.20.0; unverified as a guarantee).
            var seen: Set<BackupError> = []
            for await line in err.lines {
                let message = ResticMessage(line: line, from: command)
                switch message {
                case .error(let error):
                    if seen.insert(error).inserted { errors.append(error) }
                case .exitError(_, let reason): text.append(reason)
                default: text.append(String(decoding: line, as: UTF8.self))
                }
                if let message { onMessage(message) }
            }
            return (errors, text.joined(separator: "\n"))
        }

        let end = await withTaskCancellationHandler {
            await process.end()
        } onCancel: {
            process.signal(SIGINT)
            Task {
                try? await Task.sleep(for: gracePeriod)
                if process.isRunning {
                    Self.logger.error("restic \(command.name, privacy: .public) did not stop when cancelled, so it is killed")
                    process.signal(SIGKILL)
                }
            }
        }
        // A program that restic started, such as ssh, could hold the pipes open
        // after restic was killed (unverified for ssh). What restic itself wrote is read long before this.
        let giveUp = Task {
            try await Task.sleep(for: .seconds(5))
            out.stop()
            err.stop()
        }
        let summary = await reading.value
        let (errors, errorText) = await readingErrors.value
        giveUp.cancel()

        var outcome: ResticOutcome = if Task.isCancelled {
            .cancelled
        } else {
            switch end {
            case .signal(let signal): .failed(.signal(signal))
            case .exit(let code): ResticOutcome(exitCode: code, of: command)
            }
        }
        if command.retrieves, case .failed(.exit) = outcome {
            outcome = ResticOutcome(s3Error: errorText) ?? outcome
        }
        return ResticResult(outcome: outcome, summary: summary, errors: errors, errorText: errorText)
    }

    /// All that restic gets, so nothing in Svalbard's own environment can
    /// change a run: docs/backup-runner.md#credentials.
    private func environment(for repository: ResticRepository, _ command: ResticCommand) -> [String: String] {
        var environment = [
            "RESTIC_REPOSITORY": repository.location,
            "RESTIC_PASSWORD": repository.password,
            "HOME": NSHomeDirectory(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        if let key = repository.s3AccessKey {
            environment["AWS_ACCESS_KEY_ID"] = key.id
            environment["AWS_SECRET_ACCESS_KEY"] = key.secret
        }
        if command.retrieves {
            environment["RESTIC_FEATURES"] = "s3-restore"
            // Otherwise its text has no progress outside a terminal:
            // https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/ui/progress/terminal.go#L13-L29
            environment["RESTIC_PROGRESS_FPS"] = "1"
        }
        return environment
    }

    private func log(_ result: ResticResult, of command: ResticCommand) {
        let name = command.name
        switch result.outcome {
        case .finished:
            Self.logger.notice("restic \(name, privacy: .public) finished")
        case .cancelled:
            Self.logger.notice("restic \(name, privacy: .public) was cancelled")
        case .failed(.notStarted(let reason)):
            Self.logger.error("restic \(name, privacy: .public) could not start: \(reason, privacy: .private)")
        default:
            let outcome = String(describing: result.outcome)
            Self.logger.error("restic \(name, privacy: .public) ended with \(outcome, privacy: .public)")
        }
        // Whatever the outcome.
        logErrors(result.errorText, of: name)
        for error in result.errors {
            logErrors("\(error.item): \(error.message)", of: name)
        }
    }

    private func logErrors(_ text: String, of name: String) {
        for piece in Self.logPieces(of: text) {
            Self.logger.error("restic \(name, privacy: .public): \(piece, privacy: .private)")
        }
    }

    /// The text's lines, cut into pieces of at most 800 bytes, because the log
    /// cuts off a message at about 1,000 bytes and restic often gives the
    /// reason last (seen on macOS 27.3; unverified as a guarantee). Cut between
    /// Unicode scalars, as one character can be longer than a piece.
    static func logPieces(of text: String) -> [String] {
        var pieces: [String] = []
        for line in text.split(separator: "\n") {
            var piece = String.UnicodeScalarView(), bytes = 0
            for scalar in line.unicodeScalars {
                let size = String(scalar).utf8.count
                if bytes + size > 800 {
                    pieces.append(String(piece))
                    piece = String.UnicodeScalarView()
                    bytes = 0
                }
                piece.append(scalar)
                bytes += size
            }
            pieces.append(String(piece))
        }
        return pieces
    }

    private static let logger = Logger(subsystem: "se.frodlund.Svalbard", category: "restic")
}

/// Splits what arrives in a pipe into lines.
private struct PipeReader: Sendable {
    let lines: AsyncStream<Data>
    private let stopReading: @Sendable () -> Void

    init(_ pipe: Pipe) {
        let handle = pipe.fileHandleForReading
        let (chunks, continuation) = AsyncStream<Data>.makeStream()
        handle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            } else {
                continuation.yield(data)
            }
        }
        stopReading = {
            handle.readabilityHandler = nil
            continuation.finish()
        }
        lines = AsyncStream { output in
            Task {
                var rest = Data()
                for await chunk in chunks {
                    var parts = chunk.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
                    let last = parts.removeLast()
                    for part in parts {
                        rest.append(part)
                        if !rest.isEmpty { output.yield(rest) }
                        rest = Data()
                    }
                    rest.append(last)
                }
                if !rest.isEmpty { output.yield(rest) }
                output.finish()
            }
        }
    }

    /// Ends `lines` after what has already arrived.
    func stop() { stopReading() }
}
