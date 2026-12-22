import Foundation
import Synchronization

/// A program started with its arguments' bytes unchanged. Foundation's
/// `Process` decomposes them, å into "a" and a combining ring, and
/// restic, which compares bytes, then finds no file whose name is stored
/// composed (seen on macOS 27.3; unverified as a guarantee).
final class ChildProcess: Sendable {
    enum End: Sendable {
        case exit(Int32)
        case signal(Int32)
    }

    struct NotStarted: Error, LocalizedError {
        var code: Int32
        var errorDescription: String? { String(cString: strerror(code)) }
    }

    let id: pid_t
    private let hasEnded = Mutex(false)
    private let ends: AsyncStream<End>

    /// - Parameter environment: everything the program gets. Its values are
    ///   decomposed, as `Process` did, since the password that opens the
    ///   repositories made so far was passed that way (#77).
    init(executable: URL, arguments: [String], environment: [String: String], stdout: Pipe, stderr: Pipe) throws {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // So that restic can never wait for someone to type a password.
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderr.fileHandleForWriting.fileDescriptor, STDERR_FILENO)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Nothing of the calling thread's signal settings, which could block
        // the SIGINT that cancels restic, and none of the app's other files:
        // posix_spawnattr_setflags(3).
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        // A process group of its own, as `Process` gives it. In the app's,
        // launchd would kill restic with a crashed app, before `stopLeftover`
        // could stop it cleanly:
        // docs/research/0005-background-execution/README.md#crash-quit-and-cancel
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(
            POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP))

        var argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0)=" + Self.decomposed($1)) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var id: pid_t = 0
        let code = posix_spawn(&id, executable.path, &actions, &attributes, &argv, &envp)
        // Or reading would never reach the end.
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()
        guard code == 0 else { throw NotStarted(code: code) }

        self.id = id
        let (ends, ended) = AsyncStream<End>.makeStream()
        self.ends = ends
        // A thread of its own, since it waits for as long as restic runs.
        Thread.detachNewThread { [self] in
            ended.yield(wait())
            ended.finish()
        }
    }

    var isRunning: Bool { hasEnded.withLock { !$0 } }

    /// Nothing once the program has ended, when its ID may be another's.
    func signal(_ signal: Int32) {
        hasEnded.withLock { if !$0 { _ = kill(id, signal) } }
    }

    /// Returns when the program has ended, also when the task is cancelled.
    /// Called once.
    func end() async -> End {
        // Not a child of this task, which would stop waiting when cancelled.
        await Task { [ends] in
            for await end in ends { return end }
            return .exit(-1)
        }.value
    }

    private func wait() -> End {
        // Leaves the ended program in place, so its ID stays its own until
        // `signal` can no longer use it.
        var info = siginfo_t()
        while waitid(P_PID, id_t(id), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
        return hasEnded.withLock { hasEnded in
            hasEnded = true
            var status: Int32 = 0
            while waitpid(id, &status, 0) == -1, errno == EINTR {}
            // WIFEXITED and the like are macros that Swift does not import.
            let signal = status & 0x7f
            return signal == 0 ? .exit((status >> 8) & 0xff) : .signal(signal)
        }
    }

    private static func decomposed(_ value: String) -> String {
        // An empty path has no such form.
        value.isEmpty ? value : String(cString: (value as NSString).fileSystemRepresentation)
    }
}
