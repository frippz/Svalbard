import SwiftUI

/// The Destinations section: where backups are stored.
struct DestinationsView: View {
    let library: BackupLibrary
    @State private var selection: Destination.ID?
    @State private var editing: Destination?
    @State private var removing: Destination?
    @AppStorage(SettingsTab.key) private var settingsTab = SettingsTab.general
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        content
            .navigationTitle(SidebarItem.destinations.title)
            .toolbar {
                ToolbarItem {
                    Button("Add Destination", systemImage: "plus") { add() }
                        .accessibilityIdentifier("addDestination")
                }
            }
            .sheet(item: $editing) { destination in
                DestinationEditor(
                    library: library, destination: destination,
                    isNew: library.destination(destination.id) == nil,
                    canMove: !library.isUsed(destination))
            }
            .confirmationDialog(
                "Remove the destination “\(removing?.name ?? "")”?",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                presenting: removing
            ) { destination in
                Button("Remove", role: .destructive) { Task { await library.remove(destination) } }
            } message: { _ in
                Text("Svalbard forgets this destination. Nothing stored there is deleted.")
            }
            .failureAlert(library, isActive: editing == nil)
            // Back from Settings, where the key may have changed.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                Task { await library.refreshS3AccessKey() }
            }
    }

    @ViewBuilder private var content: some View {
        if library.destinations.isEmpty && library.unreadableDestinations.isEmpty {
            ContentUnavailableView {
                Label(SidebarItem.destinations.emptyTitle, systemImage: SidebarItem.destinations.symbol)
            } description: {
                Text(SidebarItem.destinations.emptyDescription)
            } actions: {
                if library.isLoaded {
                    Button("Add Destination…") { add() }
                }
                Button("Open Settings…", action: showSettings)
                    .accessibilityIdentifier("openSettings")
            }
        } else {
            List(selection: $selection) {
                Section {
                    ForEach(library.destinations) { destination in
                        row(destination)
                    }
                } footer: {
                    UnreadableFiles(files: library.unreadableDestinations)
                }
            }
            .contextMenu(forSelectionType: Destination.ID.self) { ids in
                if let id = ids.first, ids.count == 1 {
                    Button("Edit…") { editing = library.destination(id) }
                    Button("Remove…") { remove(id) }
                }
            } primaryAction: { ids in
                if let id = ids.first, ids.count == 1 { editing = library.destination(id) }
            }
            .onDeleteCommand { if let selection { remove(selection) } }
        }
    }

    private func row(_ destination: Destination) -> some View {
        HStack {
            details(of: destination)
            Spacer()
            HStack {
                Button("Edit…") { editing = destination }
                    .accessibilityLabel("Edit \(destination.name)")
                Button("Remove…") { remove(destination.id) }
                    .accessibilityLabel("Remove \(destination.name)")
            }
            .fixedSize()
        }
        .padding(.vertical, 2)
        .tag(destination.id)
    }

    private func details(of destination: Destination) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(destination.name, systemImage: destination.symbol)
            Text(destination.summary)
                .foregroundStyle(.secondary)
                .truncationMode(.middle)
            Text(library.usage(of: destination))
                .foregroundStyle(.secondary)
            if case .s3 = destination.kind, library.hasS3AccessKey != true {
                HStack {
                    Label(library.s3AccessKeyProblem ?? "No Amazon S3 access key is saved.", systemImage: "exclamationmark.triangle")
                    Button("Open Settings…", action: showSettings)
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    /// Asks first, or says why it cannot be removed.
    private func remove(_ id: Destination.ID) {
        guard let destination = library.destination(id) else { return }
        if let problem = library.removalProblem(of: destination) {
            library.failure = problem
        } else {
            removing = destination
        }
    }

    private func add() {
        editing = Destination(id: UUID(), name: "", kind: .folder(path: ""))
    }

    private func showSettings() {
        settingsTab = .destinations
        openSettings()
    }
}

extension Destination {
    var symbol: String {
        switch kind {
        case .folder: "internaldrive"
        case .s3: "cloud"
        }
    }

    /// Where it is, in words.
    var summary: String {
        switch kind {
        case .folder(let path): path
        case .s3(let region, let bucket, let path):
            "Amazon S3, \(([bucket] + (path.isEmpty ? [] : [path])).joined(separator: "/")) in \(region)"
        }
    }
}

/// Adds a destination, or renames one. Its location can change only while no
/// backup set uses it.
private struct DestinationEditor: View {
    enum Kind: String, CaseIterable, Identifiable {
        case folder, s3
        var id: Self { self }
    }

    let library: BackupLibrary
    let isNew: Bool
    let canMove: Bool
    private let id: UUID
    @State private var name: String
    @State private var kind: Kind
    @State private var folder: String
    @State private var region: String
    @State private var bucket: String
    @State private var path: String
    @State private var isChoosing = false
    @State private var isSaving = false
    @Environment(\.dismiss) private var dismiss

    init(library: BackupLibrary, destination: Destination, isNew: Bool, canMove: Bool) {
        self.library = library
        self.isNew = isNew
        self.canMove = canMove
        id = destination.id
        _name = State(initialValue: destination.name)
        switch destination.kind {
        case .folder(let path):
            _kind = State(initialValue: .folder)
            _folder = State(initialValue: path)
            _region = State(initialValue: "")
            _bucket = State(initialValue: "")
            _path = State(initialValue: "")
        case .s3(let region, let bucket, let path):
            _kind = State(initialValue: .s3)
            _folder = State(initialValue: "")
            _region = State(initialValue: region)
            _bucket = State(initialValue: bucket)
            _path = State(initialValue: path)
        }
    }

    private var destination: Destination {
        let trimmed = { (text: String) in text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return switch kind {
        case .folder: Destination(id: id, name: name, kind: .folder(path: folder))
        case .s3: Destination(id: id, name: name, kind: .s3(region: trimmed(region), bucket: trimmed(bucket), path: trimmed(path)))
        }
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name)
                    .accessibilityIdentifier("destinationName")
                Picker("Kind", selection: $kind) {
                    Text("Folder").tag(Kind.folder)
                    Text("Amazon S3").tag(Kind.s3)
                }
                .disabled(!canMove)
            }
            Section {
                switch kind {
                case .folder:
                    LabeledContent("Folder") {
                        HStack {
                            Text(folder.isEmpty ? "None" : folder)
                                .foregroundStyle(folder.isEmpty ? .secondary : .primary)
                                .truncationMode(.middle)
                            Button("Choose…") { isChoosing = true }
                                .disabled(!canMove)
                        }
                    }
                case .s3:
                    Picker("Region", selection: $region) {
                        if region.isEmpty {
                            Text("Choose a Region").tag("")
                        } else if !S3Region.isListed(region) {
                            Text(region).tag(region)
                        }
                        ForEach(S3Region.areas) { area in
                            Section(area.name) {
                                ForEach(area.regions) { listed in
                                    Text("\(listed.name) (\(listed.code))").tag(listed.code)
                                }
                            }
                        }
                    }
                    .disabled(!canMove)
                    TextField("Bucket", text: $bucket)
                        .disabled(!canMove)
                    TextField("Path in bucket", text: $path, prompt: Text("Optional"))
                        .disabled(!canMove)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let problem = destination.problem, problem != .noName {
                        ProblemText(problem.localizedDescription)
                    }
                    Text(footer)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { folder = url.path }
        }
        .disabled(isSaving)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isNew ? "Add" : "Save") {
                    isSaving = true
                    Task {
                        if await library.save(destination) { dismiss() }
                        isSaving = false
                    }
                }
                .disabled(destination.problem != nil)
            }
        }
        .failureAlert(library, isActive: true)
    }

    private var footer: String {
        if !canMove {
            return "A backup plan backs up here, so only the name can change."
        }
        return switch kind {
        case .folder:
            "Choose a folder on this Mac or on an external disk. Each backup plan gets a new folder inside it. Network shares are not supported yet."
        case .s3:
            "If the bucket does not exist, Svalbard creates it in this region when the first backup plan is added here; the access key saved in Settings needs permission to create it. Each backup plan gets a new folder in the bucket."
        }
    }
}
