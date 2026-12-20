import SwiftUI

struct MainWindow: View {
    @State private var selection: SidebarItem? = .backupPlans
    @AppStorage(SettingsTab.key) private var settingsTab = SettingsTab.general
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        NavigationSplitView {
            List(SidebarItem.allCases, selection: $selection) { item in
                Label(item.title, systemImage: item.symbol)
                    .accessibilityIdentifier("sidebar.\(item.rawValue)")
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } detail: {
            // The selection is optional, so the detail needs a fallback.
            let item = selection ?? .backupPlans
            ContentUnavailableView {
                Label(item.emptyTitle, systemImage: item.symbol)
            } description: {
                Text(item.emptyDescription)
            } actions: {
                if item == .destinations {
                    Button("Open Settings…") {
                        settingsTab = .destinations
                        openSettings()
                    }
                    .accessibilityIdentifier("openSettings")
                }
            }
            .navigationTitle(item.title)
        }
        .frame(minWidth: 640, minHeight: 400)
    }
}

#Preview {
    MainWindow()
}
