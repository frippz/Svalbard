import AppKit
import OSLog

/// How this instance of Svalbard was started, and what it opens.
enum Launch {
    enum Opening {
        case mainWindow, settings, nothing
    }

    /// Passed by the launch agent's property list and by nothing else.
    static let agentArgument = "--launch-agent"
    /// Passed by an instance that is about to end and is replaced by this one.
    static let settingsArgument = "--open-settings"

    static let isByLaunchd = CommandLine.arguments.contains(agentArgument)

    /// - Parameter replacedAWindow: whether this instance took over from one
    ///   that had a window open.
    static func opening(arguments: [String], replacedAWindow: Bool) -> Opening {
        if arguments.contains(agentArgument) {
            // Nearly always the user just turned on "Start at login" in
            // Settings, so show that it worked.
            return replacedAWindow ? .settings : .nothing
        }
        return arguments.contains(settingsArgument) ? .settings : .mainWindow
    }

    /// Called once the app has launched. launchd watches only the instance it
    /// started, so that one replaces an instance the user opened
    /// (docs/research/0005-background-execution/README.md#crash-quit-and-cancel).
    @MainActor
    static func start() async -> Opening {
        let arguments = CommandLine.arguments
        let others = NSRunningApplication
            .runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0 != .current && !$0.isTerminated }
        var replacedAWindow = false
        if isByLaunchd {
            // A window puts an instance in the Dock, see NSApplication.enterDock.
            replacedAWindow = others.contains { $0.activationPolicy == .regular }
            for other in others { other.terminate() }
            guard await end(of: others) else {
                logger.error("Another Svalbard did not quit, so the one launchd started ends")
                // Ends with 0, so launchd does not start it again
                // (`SuccessfulExit` in launchd.plist(5)).
                NSApp.terminate(nil)
                return .nothing
            }
        } else if arguments.contains(settingsArgument), !(await end(of: others)) {
            // Settings would otherwise read that Svalbard still starts at
            // login, while the other instance is unregistering it.
            logger.error("The Svalbard that this one replaces is still running")
        }
        return opening(arguments: arguments, replacedAWindow: replacedAWindow)
    }

    @MainActor
    private static func end(of others: [NSRunningApplication]) async -> Bool {
        for _ in 0..<100 where !others.allSatisfy(\.isTerminated) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return others.allSatisfy(\.isTerminated)
    }

    private static let logger = Logger(subsystem: "se.frodlund.Svalbard", category: "launch")
}
