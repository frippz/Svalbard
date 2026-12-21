import Foundation
import OSLog

/// Owns every operation, and finishes each by starting its next run after a
/// quit, crash, relaunch or failure: docs/backup-runner.md#shape. One restic
/// process at a time for each repository.
actor OperationRunner {
    /// Reads a repository's secrets for one run.
    typealias Repositories = @Sendable (_ location: String) async throws -> ResticRepository

    private let store: OperationStore
    private let restic: ResticRunner
    private let repositories: Repositories
    private let now: @Sendable () -> Date
    private let onProblems: @Sendable ([MenuBarStatus.Problem]) -> Void

    private var operations: [ResticOperation.ID: ResticOperation] = [:]
    private var unreadable: [URL] = []
    private var runs: [ResticOperation.ID: Task<Void, Never>] = [:]
    private var timer: Task<Void, Never>?
    private var quitting = false

    init(
        store: OperationStore,
        restic: ResticRunner = ResticRunner(),
        repositories: @escaping Repositories,
        now: @escaping @Sendable () -> Date = Date.init,
        onProblems: @escaping @Sendable ([MenuBarStatus.Problem]) -> Void = { _ in }
    ) {
        self.store = store
        self.restic = restic
        self.repositories = repositories
        self.now = now
        self.onProblems = onProblems
    }

    /// At launch: stops what a crashed Svalbard left running, then starts
    /// what is due.
    func start() async {
        let loaded = store.loadAll()
        unreadable = loaded.unreadable
        for file in unreadable {
            Self.logger.error("Svalbard could not read the saved operation \(file.path, privacy: .public); it is left as it is")
        }
        for var operation in loaded.operations {
            if operation.state == .pending, let run = operation.currentRun {
                await Self.stopLeftover(run, of: restic)
                operation.currentRun = nil
            }
            // A crash came between the user's cancel and its end.
            if operation.state == .pending, operation.cancelRequested {
                operation.state = .cancelled
            }
            operations[operation.id] = operation
            keep(operation)
        }
        reportProblems()
        startDue()
    }

    /// Saves the operation, and starts it when its repository is free. Throws
    /// when it cannot be saved, and then it never starts.
    @discardableResult
    func add(_ command: ResticCommand, to repository: String) throws -> ResticOperation.ID {
        let operation = ResticOperation(command: command, repository: repository, savedAt: now())
        try store.save(operation)
        operations[operation.id] = operation
        Self.logger.notice("Operation \(operation.id, privacy: .public) saved: restic \(command.name, privacy: .public)")
        startDue()
        return operation.id
    }

    /// Ends the operation as cancelled. That is saved before restic is
    /// stopped, so a quit or crash in between cannot make it a failure that
    /// is retried.
    func cancel(_ id: ResticOperation.ID) {
        guard var operation = operations[id], operation.state == .pending else { return }
        operation.cancelRequested = true
        operations[id] = operation
        save(operation)
        Self.logger.notice("Operation \(id, privacy: .public) cancelled by the user")
        if let run = runs[id] {
            run.cancel()
        } else {
            operation.state = .cancelled
            operations[id] = operation
            keep(operation)
        }
    }

    /// Starts every operation that is due and whose repository is free, and
    /// sets a timer for the next one. Also called on wake.
    func startDue() {
        guard !quitting else { return }
        let date = now()
        var busy = Set(runs.keys.compactMap { operations[$0]?.repository })
        let waiting = operations.values
            .filter { $0.state == .pending && runs[$0.id] == nil }
            .sorted { $0.savedAt < $1.savedAt }
        for operation in waiting where !busy.contains(operation.repository) && operation.nextRun ?? .distantPast <= date {
            busy.insert(operation.repository)
            runs[operation.id] = Task { await self.run(operation.id) }
        }
        setTimer()
    }

    /// For a full quit: stops restic, and leaves each operation to start
    /// again at the next launch, not counting the stopped run as a failure.
    func stop() async {
        quitting = true
        timer?.cancel()
        let running = Array(runs.values)
        running.forEach { $0.cancel() }
        for run in running { await run.value }
    }

    /// Returns once no run is going. For tests.
    func idle() async {
        while let run = runs.values.first { await run.value }
    }

    func all() -> [ResticOperation] {
        operations.values.sorted { $0.savedAt < $1.savedAt }
    }

    private func run(_ id: ResticOperation.ID) async {
        guard let operation = operations[id] else { return }
        let result: ResticResult
        do {
            let repository = try await repositories(operation.repository)
            result = await restic.run(operation.command, in: repository) { process in
                await self.started(id, process)
            }
        } catch {
            // The error itself could carry a secret, as Keychain errors can.
            result = ResticResult(outcome: .failed(.notStarted(reason: "Its password or access key could not be read.")))
        }
        ended(id, result)
    }

    private func started(_ id: ResticOperation.ID, _ process: ResticProcess) {
        guard var operation = operations[id] else { return }
        operation.currentRun = process
        operations[id] = operation
        save(operation)
    }

    private func ended(_ id: ResticOperation.ID, _ result: ResticResult) {
        runs[id] = nil
        guard var operation = operations[id] else { return }
        operation.currentRun = nil
        defer {
            operations[id] = operation
            keep(operation)
            reportProblems()
            startDue()
        }
        if quitting && !operation.cancelRequested {
            Self.logger.notice("Operation \(id, privacy: .public) stopped by quitting; it starts again at the next launch")
            return
        }
        switch ResticOperation.next(after: result.outcome, failedRuns: operation.failedRuns,
                              cancelRequested: operation.cancelRequested, now: now()) {
        case .end(let state):
            operation.state = state
            operation.nextRun = nil
            if state == .failed || state == .incomplete {
                if state == .failed { operation.failedRuns += 1 }
                operation.lastError = ResticOperation.Failure(result)
                Self.logger.error("Operation \(id, privacy: .public) ended \(state.rawValue, privacy: .public) after \(operation.failedRuns, privacy: .public) failed runs")
            } else {
                Self.logger.notice("Operation \(id, privacy: .public) ended \(state.rawValue, privacy: .public)")
            }
        case .retry(let date):
            operation.failedRuns += 1
            operation.nextRun = date
            operation.lastError = ResticOperation.Failure(result)
            Self.logger.error("Operation \(id, privacy: .public) failed run \(operation.failedRuns, privacy: .public); it is tried again at \(date.formatted(.iso8601), privacy: .public)")
        }
    }

    /// Writes the operation to disk, or removes it once nothing is left to
    /// show. Failed and incomplete ones stay, so they are shown after a
    /// relaunch too.
    private func keep(_ operation: ResticOperation) {
        switch operation.state {
        case .finished, .cancelled:
            operations[operation.id] = nil
            do { try store.remove(operation.id) } catch {
                Self.logger.error("Operation \(operation.id, privacy: .public) ended, but its file could not be removed: \(error, privacy: .public)")
            }
        case .pending, .failed, .incomplete:
            save(operation)
        }
    }

    private func save(_ operation: ResticOperation) {
        do { try store.save(operation) } catch {
            Self.logger.error("Operation \(operation.id, privacy: .public) could not be saved: \(error, privacy: .public)")
        }
    }

    private func reportProblems() {
        let files = unreadable.map {
            MenuBarStatus.Problem(
                title: "Saved Operation Can’t Be Read",
                detail: $0.lastPathComponent,
                action: "Show Details")
        }
        onProblems(all().compactMap(\.problem) + files)
    }

    /// A timer on the clock that counts sleep too. Wake and launch also call
    /// `startDue()`, so a missed timer only delays a run.
    private func setTimer() {
        timer?.cancel()
        let next = operations.values
            .filter { $0.state == .pending && runs[$0.id] == nil }
            .compactMap(\.nextRun)
            .min()
        guard let next else { return }
        let wait = max(next.timeIntervalSince(now()), 0)
        timer = Task {
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self.startDue()
        }
    }

    /// Stops a restic that a crashed Svalbard left running, as restic's cancel
    /// does, only when the process with that ID started at the saved time and
    /// is this restic. Otherwise the ID may now belong to another program.
    static func stopLeftover(_ saved: ResticProcess, of restic: ResticRunner) async {
        let program = restic.executable.resolvingSymlinksInPath().path
        guard let live = ResticProcess.running(saved.id), live.process == saved, live.executable == program else {
            logger.notice("No restic left running as process \(saved.id, privacy: .public)")
            return
        }
        logger.notice("Stopping restic left running as process \(saved.id, privacy: .public)")
        kill(saved.id, SIGINT)
        let deadline = ContinuousClock.now + restic.gracePeriod
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            if ResticProcess.running(saved.id)?.process != saved { return }
        }
        guard ResticProcess.running(saved.id)?.process == saved else { return }
        logger.error("restic left running as process \(saved.id, privacy: .public) did not stop, so it is killed")
        kill(saved.id, SIGKILL)
    }

    private static let logger = Logger(subsystem: "se.frodlund.Svalbard", category: "operations")
}
