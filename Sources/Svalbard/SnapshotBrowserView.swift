import SwiftUI

/// Leads from a backup set to its snapshots.
struct SnapshotBrowserLink: Hashable {
    var backupSet: UUID
}

struct SnapshotBrowserView: View {
    let library: BackupLibrary
    let backupSetID: UUID
    let showRestores: () -> Void

    var body: some View {
        if let backupSet = library.backupSet(backupSetID), let destination = library.destination(backupSet.destinationID) {
            SnapshotBrowserContent(
                library: library, backupSet: backupSet,
                title: library.plan(backupSet.planID)?.name ?? "Snapshots", subtitle: destination.name,
                destination: destination,
                browser: SnapshotBrowser(backupSet: backupSet, destination: destination, reader: library.snapshotReader),
                showRestores: showRestores)
        } else {
            ContentUnavailableView("No Such Backup Set", systemImage: "folder")
        }
    }
}

private struct SnapshotBrowserContent: View {
    let library: BackupLibrary
    let backupSet: BackupSet
    let title: String
    let subtitle: String
    let destination: Destination
    /// The first one stays while the view is shown.
    @State var browser: SnapshotBrowser
    let showRestores: () -> Void
    @State private var isChoosingFolder = false
    @State private var isStarting = false
    /// Shown before a restore from an archive class.
    @State private var offer: ArchiveRestoreOffer?

    var body: some View {
        content
            .navigationTitle(title)
            .navigationSubtitle(subtitle)
            .task { await browser.loadSnapshots() }
            .task(id: browser.place) { await browser.loadItems() }
            .fileImporter(isPresented: $isChoosingFolder, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let folder): choose(folder)
                case .failure(let error): library.restoreNotStarted(error)
                }
            }
            .fileDialogMessage("Svalbard makes a new folder here for the restored files. Your existing files are not changed.")
            .fileDialogConfirmationLabel(needsRetrieval ? "Choose Folder" : "Restore Here")
            .sheet(item: $offer) { offer in
                ArchiveRestoreSheet(offer: offer) { tier in
                    restore(offer.items, at: offer.place, to: offer.parent, tier: tier)
                }
            }
            .failureAlert(library, isActive: true)
    }

    @ViewBuilder private var content: some View {
        switch browser.snapshots {
        case .loading:
            ProgressView("Reading the snapshots…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let reason):
            failed("The Snapshots Could Not Be Read", reason) { await browser.loadSnapshots() }
        case .loaded(let snapshots):
            if snapshots.isEmpty {
                ContentUnavailableView(
                    "No Snapshots", systemImage: SidebarItem.restores.symbol,
                    description: Text("Each backup makes a snapshot. Choose Back Up Now to make the first."))
            } else {
                VStack(spacing: 0) {
                    bar(snapshots)
                    Divider()
                    items.frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    footer
                }
            }
        }
    }

    private func bar(_ snapshots: [Snapshot]) -> some View {
        HStack {
            Button("Enclosing Folder", systemImage: "chevron.up") { browser.openEnclosingFolder() }
                .labelStyle(.iconOnly)
                .disabled(browser.enclosingFolder == nil)
                .keyboardShortcut(.upArrow, modifiers: .command)
                .help("Enclosing Folder")
            Text(browser.place?.folder ?? "")
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .accessibilityLabel("Folder")
                .accessibilityValue(browser.place?.folder ?? "")
            Spacer()
            Picker("Snapshot", selection: Binding(get: { browser.place?.snapshot }, set: { if let new = $0 { browser.open(new) } })) {
                ForEach(snapshots) { snapshot in
                    Text(snapshot.time.formatted(date: .abbreviated, time: .shortened)).tag(Optional(snapshot))
                }
            }
            .fixedSize()
            .accessibilityIdentifier("snapshotPicker")
        }
        .padding(10)
    }

    @ViewBuilder private var items: some View {
        switch browser.items {
        case .loading:
            ProgressView("Reading the folder…")
        case .failed(let reason):
            failed("The Folder Could Not Be Read", reason) { await browser.loadItems() }
        case .loaded(let items):
            if items.isEmpty {
                ContentUnavailableView("Empty Folder", systemImage: "folder")
            } else {
                table(items)
            }
        }
    }

    private func table(_ items: [SnapshotItem]) -> some View {
        Table(items, selection: $browser.selection) {
            TableColumn("Name") { item in
                Label {
                    Text(item.name)
                } icon: {
                    // One width, so the names line up.
                    Image(systemName: item.isFolder ? "folder.fill" : "doc").frame(width: 18)
                }
                .accessibilityLabel("\(item.name), \(item.isFolder ? "folder" : "file")")
            }
            TableColumn("Size") { item in
                Text(item.size.map { Int64(clamping: $0).formatted(.byteCount(style: .file)) } ?? "--")
                    .foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 90, max: 140)
            TableColumn("Date Modified") { item in
                Text(item.modified?.formatted(date: .abbreviated, time: .shortened) ?? "--")
                    .foregroundStyle(.secondary)
            }
            .width(min: 120, ideal: 160, max: 220)
        }
        .contextMenu(forSelectionType: SnapshotItem.ID.self) { ids in
            if let folder = folder(ids, in: items) {
                Button("Open") { browser.open(folder) }
            }
            if !ids.isEmpty {
                Button("Restore…") {
                    browser.selection = ids
                    isChoosingFolder = true
                }
            }
        } primaryAction: { ids in
            if let folder = folder(ids, in: items) { browser.open(folder) }
        }
        .accessibilityIdentifier("snapshotItems")
    }

    private func folder(_ ids: Set<SnapshotItem.ID>, in items: [SnapshotItem]) -> SnapshotItem? {
        guard ids.count == 1 else { return nil }
        return items.first { ids.contains($0.id) && $0.isFolder }
    }

    private var footer: some View {
        HStack {
            let count = browser.selectedItems.count
            Text(count == 0 ? "Select files or folders to restore. Double-click a folder to open it."
                : count == 1 ? "1 item selected" : "\(count) items selected")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Restore…") { isChoosingFolder = true }
                .disabled(count == 0 || isStarting)
                .accessibilityIdentifier("restoreItems")
        }
        .padding(10)
    }

    private func failed(_ title: String, _ reason: String, retry: @escaping () async -> Void) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(reason).textSelection(.enabled)
        } actions: {
            Button("Try Again") { Task { await retry() } }
        }
    }

    private var needsRetrieval: Bool { destination.needsRetrieval(backupSet) }

    private func choose(_ parent: URL) {
        guard let place = browser.place else { return }
        let items = browser.selectedItems
        if needsRetrieval {
            offer = ArchiveRestoreOffer(items, at: place, to: parent, from: backupSet, at: destination, reader: library.snapshotReader)
        } else {
            restore(items, at: place, to: parent, tier: nil)
        }
    }

    private func restore(_ items: [SnapshotItem], at place: SnapshotBrowser.Place, to parent: URL, tier: RetrievalTier?) {
        isStarting = true
        Task {
            if await library.restore(items, in: place.folder, of: place.snapshot, from: backupSet, to: parent, tier: tier) { showRestores() }
            isStarting = false
        }
    }
}
