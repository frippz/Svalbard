import Foundation
import ServiceManagement
import Testing
@testable import Svalbard

struct LaunchTests {
    @Test(arguments: [
        ([], false, Launch.Opening.mainWindow),
        (["--sample-menu-bar-status", "-NSDocumentRevisionsDebugMode", "YES"], false, .mainWindow),
        (["--open-settings"], false, .settings),
        (["--launch-agent"], false, .nothing),
        (["--launch-agent"], true, .settings),
    ])
    func opens(arguments: [String], replacedAWindow: Bool, opening: Launch.Opening) {
        #expect(Launch.opening(arguments: ["Svalbard"] + arguments, replacedAWindow: replacedAWindow) == opening)
    }

    /// Reads what the build put in the bundle, since a wrong path or name
    /// shows only when a signed build registers.
    @Test func theBundledAgentStartsThisAppWithItsArgument() throws {
        let url = Bundle.main.bundleURL
            .appending(path: "Contents/Library/LaunchAgents/se.frodlund.Svalbard.plist")
        let agent = try #require(try PropertyListSerialization.propertyList(
            from: Data(contentsOf: url), format: nil) as? [String: Any])
        let program = try #require(agent["BundleProgram"] as? String)
        #expect(Bundle.main.bundleURL.appending(path: program).path == Bundle.main.executablePath)
        #expect((agent["ProgramArguments"] as? [String])?.last == Launch.agentArgument)
        #expect(agent["KeepAlive"] as? [String: Bool] == ["SuccessfulExit": false])
    }
}

/// Stands in for macOS: no test may register the real agent, see
/// `SystemLaunchAgent.canRegister`.
private actor FakeAgent: LaunchAgent {
    var current: SMAppService.Status
    let mayRegister: Bool
    let error: (any Error)?
    let statusAfterRegistering: SMAppService.Status
    private(set) var changes: [String] = []

    init(
        _ current: SMAppService.Status, mayRegister: Bool = true, error: (any Error)? = nil,
        statusAfterRegistering: SMAppService.Status = .enabled
    ) {
        self.current = current
        self.mayRegister = mayRegister
        self.error = error
        self.statusAfterRegistering = statusAfterRegistering
    }

    func canRegister() -> Bool { mayRegister }
    func status() -> SMAppService.Status { current }
    func set(_ status: SMAppService.Status) { current = status }
    func register() throws {
        changes.append("register")
        // kSMErrorLaunchDeniedByUser: the user has not approved the agent
        // (SMAppService.h). That the status is then requiresApproval is
        // unverified.
        if error == nil || statusAfterRegistering == .requiresApproval { current = statusAfterRegistering }
        if let error { throw error }
    }
    func unregister() throws {
        changes.append("unregister")
        if let error { throw error }
        current = .notRegistered
    }
}

private let refused = NSError(
    domain: "SMAppServiceErrorDomain", code: 1,
    userInfo: [NSLocalizedDescriptionKey: "Operation not permitted."])

@MainActor
struct StartAtLoginSettingsTests {
    @Test(arguments: [
        (SMAppService.Status.notRegistered, StartAtLoginSettings.State.off, false),
        (.notFound, .off, false),
        (.enabled, .on, true),
        (.requiresApproval, .blocked, true),
    ])
    func showsWhatMacOSReports(
        status: SMAppService.Status, state: StartAtLoginSettings.State, isOn: Bool
    ) async {
        let settings = StartAtLoginSettings(agent: FakeAgent(status))
        #expect(!settings.canChange)
        await settings.load()
        #expect(settings.state == state)
        #expect(settings.isOn == isOn)
        #expect(settings.canChange)
    }

    @Test func noticesAChangeMadeInSystemSettings() async {
        let agent = FakeAgent(.enabled)
        let settings = StartAtLoginSettings(agent: agent)
        await settings.load()
        await agent.set(.requiresApproval)
        await settings.load()
        #expect(settings.state == .blocked)
    }

    @Test func turnsOnAndOff() async {
        let agent = FakeAgent(.notRegistered)
        let settings = StartAtLoginSettings(agent: agent)
        await settings.load()
        await settings.turn(on: true)
        #expect(settings.state == .on)
        await settings.turn(on: true)
        await settings.turn(on: false)
        #expect(settings.state == .off)
        #expect(await agent.changes == ["register", "unregister"])
        #expect(settings.failure == nil)
    }

    @Test func aBuildThatMustNotRegisterNeverDoes() async {
        let agent = FakeAgent(.notRegistered, mayRegister: false)
        let settings = StartAtLoginSettings(agent: agent)
        await settings.turn(on: true)
        await settings.load()
        #expect(settings.state == .unavailable)
        #expect(!settings.canChange)
        await settings.turn(on: true)
        #expect(await agent.changes.isEmpty)
    }

    @Test(arguments: [(SMAppService.Status.notRegistered, true), (.enabled, false)])
    func aFailureReachesTheUserAndTheSwitchStays(status: SMAppService.Status, on: Bool) async throws {
        let settings = StartAtLoginSettings(agent: FakeAgent(status, error: refused))
        await settings.load()
        await settings.turn(on: on)
        #expect(settings.isOn == !on)
        #expect(settings.canChange)
        let message = try #require(settings.failure)
        #expect(message.contains("Operation not permitted."))
        #expect(message.contains("Your files are not affected."))
    }

    @Test func aRegistrationThatSystemSettingsBlocksIsShownAsBlocked() async {
        let settings = StartAtLoginSettings(agent: FakeAgent(
            .notRegistered, error: refused, statusAfterRegistering: .requiresApproval))
        await settings.load()
        await settings.turn(on: true)
        #expect(settings.state == .blocked)
        #expect(settings.failure == nil)
    }
}
