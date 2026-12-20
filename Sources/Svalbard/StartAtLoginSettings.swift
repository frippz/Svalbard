import Foundation
import Observation
import OSLog
import ServiceManagement

/// What Settings knows about starting at login, and how it changes it.
@MainActor @Observable
final class StartAtLoginSettings {
    enum State: Equatable {
        case loading
        case off
        case on
        /// Registered, but the user turned it off in System Settings.
        case blocked
        /// This build must not register.
        case unavailable
    }

    private(set) var state = State.loading
    private(set) var isWorking = false
    /// Why the last change failed.
    var failure: String?

    private let agent: any LaunchAgent
    private let logger = Logger(subsystem: "se.frodlund.Svalbard", category: "launch-agent")

    init(agent: any LaunchAgent = SystemLaunchAgent()) {
        self.agent = agent
    }

    var isOn: Bool { state == .on || state == .blocked }
    var canChange: Bool { !isWorking && state != .loading && state != .unavailable }

    /// Asks macOS each time, since the user can change it in System Settings.
    func load() async {
        guard await agent.canRegister() else {
            state = .unavailable
            return
        }
        state = switch await agent.status() {
        case .enabled: .on
        case .requiresApproval: .blocked
        case .notRegistered, .notFound: .off
        @unknown default: .off
        }
    }

    func turn(on: Bool) async {
        guard canChange, on != isOn else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            if on { try await agent.register() } else { try await agent.unregister() }
            await load()
        } catch {
            let what = on
                ? "Svalbard was not set to start at login."
                : "Svalbard was not stopped from starting at login."
            let error = error as NSError
            logger.error("\(what, privacy: .public) \(error.domain, privacy: .public) \(error.code, privacy: .public): \(error.localizedDescription, privacy: .public)")
            await load()
            // The view already says what to do when macOS blocks it.
            if !(on && state == .blocked) {
                failure = "\(what) \(error.localizedDescription) Your files are not affected. Try again, or look for Svalbard under Login Items in System Settings."
            }
        }
    }
}
