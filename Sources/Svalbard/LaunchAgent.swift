import AppKit
import Security
import ServiceManagement

/// Svalbard's registration as its own launch agent (docs/adr/0005-launch-agent.md).
protocol LaunchAgent: Sendable {
    /// Whether this build may register; see `SystemLaunchAgent`.
    func canRegister() async -> Bool
    func status() async -> SMAppService.Status
    func register() async throws
    func unregister() async throws
}

/// Every call here can wait for another process, so none runs on the main actor.
struct SystemLaunchAgent: LaunchAgent {
    /// Made for each call, since it is not Sendable.
    private var service: SMAppService { .agent(plistName: "se.frodlund.Svalbard.plist") }

    /// No for an ad-hoc signed build. Its registration ties the bundle ID to
    /// that one build: macOS then refused every other build, one signed with a
    /// certificate included (docs/research/0005-background-execution/README.md#signing).
    @concurrent func canRegister() async -> Bool {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, [], &information) == errSecSuccess,
              let flags = (information as? [CFString: Any])?[kSecCodeInfoFlags] as? UInt32
        else { return false }
        return !SecCodeSignatureFlags(rawValue: flags).contains(.adhoc)
    }

    @concurrent func status() async -> SMAppService.Status { service.status }

    /// launchd starts its instance at once (SMAppService.h), which then
    /// replaces this one.
    @concurrent func register() async throws { try service.register() }

    /// Unregistering kills the instance launchd started (SMAppService.h), so
    /// that one first opens another to go on in its place.
    @concurrent func unregister() async throws {
        guard Launch.isByLaunchd else { return try await service.unregister() }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [Launch.settingsArgument]
        let successor = try await NSWorkspace.shared.openApplication(
            at: Bundle.main.bundleURL, configuration: configuration)
        do {
            try await service.unregister()
        } catch {
            successor.terminate()
            throw error
        }
        await NSApp.terminate(nil)
    }
}
