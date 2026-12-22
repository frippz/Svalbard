import SwiftUI

struct MainWindow: View {
    @State private var selection: SidebarItem? = .backupPlans
    @State private var library = BackupLibrary(
        scheduler: AppDelegate.shared?.scheduler, operations: AppDelegate.shared?.operations,
        onLoad: { AppDelegate.shared?.refreshMenu() })

    var body: some View {
        NavigationSplitView {
            List(SidebarItem.allCases, selection: $selection) { item in
                Label(item.title, systemImage: item.symbol)
                    .accessibilityIdentifier("sidebar.\(item.rawValue)")
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } detail: {
            // The selection is optional, so the detail needs a fallback.
            switch selection ?? .backupPlans {
            case .backupPlans:
                BackupPlansView(library: library) { selection = .restores }
            case .destinations:
                DestinationsView(library: library)
            case .restores:
                RestoresView(library: library)
            case let item:
                ContentUnavailableView {
                    Label(item.emptyTitle, systemImage: item.symbol)
                } description: {
                    Text(item.emptyDescription)
                }
                .navigationTitle(item.title)
            }
        }
        .frame(minWidth: 640, minHeight: 400)
        .task { await library.load() }
    }
}

#Preview {
    MainWindow()
}
