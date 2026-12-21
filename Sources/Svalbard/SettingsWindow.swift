import SwiftUI

/// Stored, so a view that opens Settings can choose the tab first.
enum SettingsTab: String {
    static let key = "settingsTab"

    case general, destinations
}

struct SettingsWindow: View {
    @AppStorage(SettingsTab.key) private var tab = SettingsTab.general

    var body: some View {
        TabView(selection: $tab) {
            Tab("General", systemImage: "gearshape", value: .general) {
                GeneralSettingsView()
            }
            Tab("Destinations", systemImage: "externaldrive", value: .destinations) {
                S3AccessKeyView()
            }
        }
        .frame(width: 520)
    }
}

struct S3AccessKeyView: View {
    @State private var settings = S3AccessKeySettings()
    @State private var isEntering = false
    @State private var isConfirmingRemoval = false

    var body: some View {
        Form {
            Section {
                content
            } header: {
                Text("Amazon S3 Access Key")
            } footer: {
                Text("Use the access key of an IAM user that can reach only your backup bucket. It is stored in your Keychain. Backups at Amazon S3 destinations use it.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .task { await settings.load() }
        // Cmd-Q closes the window under an open sheet. Without this the sheet,
        // with the secret typed in it, was there again in the next window
        // (seen on macOS 27.3; unverified as a guarantee).
        .onDisappear {
            settings.clearEntry()
            isEntering = false
            isConfirmingRemoval = false
        }
        .sheet(isPresented: $isEntering, onDismiss: settings.clearEntry) {
            S3AccessKeyEntry(settings: settings)
        }
        .confirmationDialog("Remove the access key?", isPresented: $isConfirmingRemoval) {
            Button("Remove", role: .destructive) { Task { await settings.remove() } }
        } message: {
            Text("This deletes it from your Keychain. To add it again you need the secret access key, which AWS shows only once.")
        }
        // The entry sheet shows its own failures.
        .failureAlert(settings, isActive: !isEntering)
    }

    @ViewBuilder private var content: some View {
        switch settings.saved {
        case .loading:
            ProgressView().controlSize(.small)
        case .none:
            LabeledContent("No access key saved") {
                Button("Add…") { isEntering = true }
                    .accessibilityIdentifier("addAccessKey")
            }
        case .key(let id):
            LabeledContent("Access key ID") { Text(id).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Replace…") { isEntering = true }
                Button("Remove…") { isConfirmingRemoval = true }
            }
            .disabled(settings.isWorking)
        case .unreadable(let message):
            Label(message, systemImage: "exclamationmark.triangle")
            Button("Try Again") { Task { await settings.load() } }
        }
    }
}

private struct S3AccessKeyEntry: View {
    @Bindable var settings: S3AccessKeySettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section("Amazon S3 Access Key") {
                TextField("Access key ID", text: $settings.enteredID)
                SecureField("Secret access key", text: $settings.enteredSecret)
            }
        }
        .formStyle(.grouped)
        // A save cannot be called back once it has started, so the sheet
        // stays until it ends. Cmd-Q still closes it; a failure is then logged
        // and shown when Settings next opens.
        .disabled(settings.isWorking)
        .interactiveDismissDisabled(settings.isWorking)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .disabled(settings.isWorking)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    Task { if await settings.save() { dismiss() } }
                }
                .disabled(!settings.canSave)
            }
        }
        .failureAlert(settings, isActive: true)
    }
}

private extension View {
    func failureAlert(_ settings: S3AccessKeySettings, isActive: Bool) -> some View {
        alert(
            "Keychain Problem",
            isPresented: Binding(
                get: { isActive && settings.failure != nil },
                set: { if !$0 { settings.failure = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(settings.failure ?? "")
        }
    }
}

#Preview {
    SettingsWindow()
}
