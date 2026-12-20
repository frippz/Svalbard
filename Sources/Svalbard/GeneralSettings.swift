import ServiceManagement
import SwiftUI

struct GeneralSettingsView: View {
    @State private var settings = StartAtLoginSettings()

    var body: some View {
        Form {
            Section {
                Toggle("Start Svalbard at login", isOn: Binding(
                    get: { settings.isOn },
                    set: { on in Task { await settings.turn(on: on) } }))
                    .disabled(!settings.canChange)
                    .accessibilityIdentifier("startAtLogin")
                if settings.state == .blocked {
                    LabeledContent {
                        Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    } label: {
                        Label(
                            "Svalbard will not start at login, because it is turned off in System Settings.",
                            systemImage: "exclamationmark.triangle")
                    }
                }
            } footer: {
                Text(footer).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .task { await settings.load() }
        // The user may come back from System Settings.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await settings.load() }
        }
        .alert(
            "Start at Login Problem",
            isPresented: Binding(
                get: { settings.failure != nil },
                set: { if !$0 { settings.failure = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(settings.failure ?? "")
        }
    }

    private var footer: String {
        settings.state == .unavailable
            ? "Not available in this build, because it is not signed with a certificate. Config/Project.xcconfig says how to sign it."
            : "Svalbard starts in the menu bar, without a window, and starts again if it crashes. Settings may close and open again when you change this."
    }
}

#Preview {
    GeneralSettingsView()
}
