import SwiftUI

/// The Backup Plans section: the plans, and each plan's folders and backup
/// sets.
struct BackupPlansView: View {
    let library: BackupLibrary
    let showRestores: () -> Void
    @State private var path = NavigationPath()
    @State private var isAdding = false

    var body: some View {
        NavigationStack(path: $path) {
            content
                .navigationTitle(SidebarItem.backupPlans.title)
                .navigationDestination(for: UUID.self) { id in
                    PlanDetailView(library: library, planID: id)
                }
                .navigationDestination(for: SnapshotBrowserLink.self) { link in
                    SnapshotBrowserView(library: library, backupSetID: link.backupSet, showRestores: showRestores)
                }
                .toolbar {
                    ToolbarItem {
                        Button("Add Backup Plan", systemImage: "plus") { isAdding = true }
                            .accessibilityIdentifier("addBackupPlan")
                    }
                }
        }
        // Backups start and end on their own.
        .task {
            while !Task.isCancelled {
                await library.refreshBackups()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .sheet(isPresented: $isAdding) {
            PlanEditor(library: library, plan: BackupPlan(id: UUID(), name: "", folders: []), isNew: true)
        }
    }

    @ViewBuilder private var content: some View {
        if library.plans.isEmpty && library.unreadablePlans.isEmpty && library.unreadableBackupSets.isEmpty {
            ContentUnavailableView {
                Label(SidebarItem.backupPlans.emptyTitle, systemImage: SidebarItem.backupPlans.symbol)
            } description: {
                Text(SidebarItem.backupPlans.emptyDescription)
            } actions: {
                if library.isLoaded {
                    Button("Add Backup Plan…") { isAdding = true }
                }
            }
        } else {
            List {
                Section {
                    ForEach(library.plans) { plan in
                        NavigationLink(value: plan.id) {
                            LabeledContent {
                                Text(summary(of: plan))
                            } label: {
                                Label(plan.name, systemImage: "folder")
                            }
                        }
                        // The row's cell showed neither text to accessibility
                        // (seen on macOS 27.3).
                        .accessibilityLabel(plan.name)
                        .accessibilityValue(summary(of: plan))
                    }
                } footer: {
                    UnreadableFiles(files: library.unreadablePlans + library.unreadableBackupSets)
                }
            }
        }
    }

    private func summary(of plan: BackupPlan) -> String {
        let backupSets = library.backupSets(of: plan)
        if let active = BackupActivity.summary(of: backupSets.compactMap(library.activity(of:))) { return active }
        let sets = backupSets.count
        let folders = plan.folders.count == 1 ? "1 folder" : "\(plan.folders.count) folders"
        let destinations = sets == 1 ? "1 destination" : "\(sets) destinations"
        return "\(folders), \(destinations)"
    }
}

private struct PlanDetailView: View {
    let library: BackupLibrary
    let planID: UUID
    @State private var isEditing = false
    @State private var entry = PasswordEntry()
    /// The new backup set waiting for its sheet.
    @State private var waiting: NewBackupSet?
    @AppStorage(SettingsTab.key) private var settingsTab = SettingsTab.general
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if let plan = library.plan(planID) {
            form(plan)
        } else {
            ContentUnavailableView("No Such Backup Plan", systemImage: "folder")
        }
    }

    private func form(_ plan: BackupPlan) -> some View {
        Form {
            Section {
                if plan.folders.isEmpty {
                    Text("No folders yet. Edit the plan to add the folders to back up.")
                        .foregroundStyle(.secondary)
                }
                ForEach(plan.folders, id: \.self) { folder in
                    Label(folder, systemImage: "folder").textSelection(.enabled)
                }
            } header: {
                Text("Folders")
            } footer: {
                Text("A disk’s search index and Trash (\(BackupScheduler.leftOut.formatted())) are not backed up when they are directly inside one of these folders, unless you add them here.")
                    .foregroundStyle(.secondary)
            }
            ForEach(library.backupSets(of: plan)) { set in
                BackupSetSection(library: library, backupSet: set)
            }
            Section {
                if let creating = library.creating, creating.plan == plan.id {
                    LabeledContent(library.destination(creating.destination)?.name ?? "Unknown destination") {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Creating the repository…")
                        }
                    }
                }
                addDestination(plan)
            } header: {
                Text("Destinations")
            } footer: {
                Text("Each destination gets an encrypted repository of its own for this plan.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(plan.name)
        .toolbar {
            ToolbarItem {
                Button("Edit…") { isEditing = true }
                    .accessibilityIdentifier("editBackupPlan")
            }
        }
        .sheet(isPresented: $isEditing) {
            PlanEditor(library: library, plan: plan, isNew: false)
        }
        .sheet(item: $waiting, onDismiss: entry.clear) { new in
            NewBackupSetSheet(new: new, entry: entry) { storageClass in
                // Taken before the sheet clears it.
                let newPassword = new.needsPassword ? entry.newPassword : nil
                waiting = nil
                Task { await library.createBackupSet(plan: plan, destination: new.destination, storageClass: storageClass, newPassword: newPassword) }
            }
        }
        // Cmd-Q closes the window under an open sheet; without this the
        // typed password could come back in the next window, as in Settings.
        .onDisappear {
            entry.clear()
            waiting = nil
        }
        // The sheets show their own failures.
        .failureAlert(library, isActive: !isEditing && waiting == nil) {
            settingsTab = .destinations
            openSettings()
        }
    }

    @ViewBuilder private func addDestination(_ plan: BackupPlan) -> some View {
        let addable = library.destinations(addableTo: plan)
        if library.destinations.isEmpty {
            Text("Add a destination in Destinations first.").foregroundStyle(.secondary)
        } else if plan.folders.isEmpty {
            Text("Add a folder to the plan before choosing where to back it up.").foregroundStyle(.secondary)
        } else if !addable.isEmpty {
            HStack {
                Spacer()
                Menu("Add Destination") {
                    ForEach(addable) { destination in
                        Button(destination.name) { add(plan, at: destination) }
                    }
                }
                .fixedSize()
                .disabled(library.isCreating)
                .accessibilityIdentifier("addDestinationToPlan")
            }
        }
    }

    private func add(_ plan: BackupPlan, at destination: Destination) {
        Task {
            // Without an answer, the library shows the Keychain failure.
            guard let needsPassword = await library.needsPassword() else { return }
            let new = NewBackupSet(destination: destination, needsPassword: needsPassword)
            if needsPassword || new.asksStorageClass {
                waiting = new
            } else {
                await library.createBackupSet(plan: plan, destination: destination, storageClass: nil, newPassword: nil)
            }
        }
    }
}

/// One backup set: where it is, its schedule and how its backups went.
private struct BackupSetSection: View {
    let library: BackupLibrary
    let backupSet: BackupSet
    @State private var isConfirmingStop = false

    var body: some View {
        Section(destinationName) {
            if let activity { BackupActivityRow(activity: activity) }
            LabeledContent("Repository") {
                Text(backupSet.repository).textSelection(.enabled).truncationMode(.middle)
            }
            if let storageClass = library.destination(backupSet.destinationID)?.storageClass(backupSet.storageClass) {
                LabeledContent("Storage Class", value: storageClass.name)
                    .accessibilityIdentifier("storageClass")
            }
            Picker("Back Up", selection: choice) {
                Text("Manually").tag(ScheduleChoice.manual)
                ForEach(BackupSchedule.intervals, id: \.self) { hours in
                    Text(hours == 1 ? "Every Hour" : "Every \(hours) Hours").tag(ScheduleChoice.every(hours))
                }
                Text("Daily").tag(ScheduleChoice.daily)
            }
            .accessibilityIdentifier("backupSchedule")
            if case .daily(let hour, let minute) = schedule {
                DatePicker("At", selection: dailyTime(hour: hour, minute: minute), displayedComponents: .hourAndMinute)
            }
            LabeledContent("Last Backup", value: library.backups.lastBackups[backupSet.id]?.text() ?? "Never")
            if activity == nil { LabeledContent("Next Backup", value: nextBackup) }
            // A row of its own: a form makes the whole row the link.
            NavigationLink("Browse Snapshots", value: SnapshotBrowserLink(backupSet: backupSet.id))
                .disabled(library.destination(backupSet.destinationID) == nil)
                .accessibilityIdentifier("browseSnapshots")
            HStack {
                Button("Stop Backing Up Here…") { isConfirmingStop = true }
                    .disabled(activity != nil)
                    .help(activity == nil ? "" : "Cancel the backup first.")
                    .accessibilityIdentifier("stopBackingUp")
                    .confirmationDialog(stopTitle, isPresented: $isConfirmingStop) {
                        Button("Stop Backing Up", role: .destructive) { Task { await library.stopBackingUp(backupSet) } }
                    } message: {
                        Text(stopMessage)
                    }
                Spacer()
                if let activity {
                    Button("Cancel Backup") { Task { await library.cancelBackup(of: backupSet) } }
                        .disabled(activity == .cancelling)
                } else {
                    Button("Back Up Now") { Task { await library.backUpNow(backupSet) } }
                }
            }
        }
    }

    private var stopTitle: String {
        "Stop backing up “\(library.plan(backupSet.planID)?.name ?? "Unknown plan")” to “\(destinationName)”?"
    }

    private var destinationName: String { library.destination(backupSet.destinationID)?.name ?? "Unknown destination" }

    private var stopMessage: String {
        let isS3 = BackupSets.isS3(backupSet.repository)
        let cost = isS3 ? " Amazon S3 keeps charging for them." : ""
        let retrieval = library.destination(backupSet.destinationID)?.needsRetrieval(backupSet) == true
            ? " Amazon S3 must first bring the files back from the archive." : ""
        return """
            The backups already made are kept in \(backupSet.repository).\(cost)

            Svalbard can no longer browse or restore them. restic can, with this location\(isS3 ? ", an S3 access key" : "") and your encryption password.\(retrieval)

            If you add the destination to this plan again, Svalbard starts over with a full backup.
            """
    }

    private var activity: BackupActivity? { library.activity(of: backupSet) }

    private var schedule: BackupSchedule { backupSet.schedule ?? .manual }

    /// The picker's choice, without the daily time, so changing the time
    /// does not change the picker.
    private enum ScheduleChoice: Hashable {
        case manual, every(Int), daily
    }

    private var choice: Binding<ScheduleChoice> {
        Binding {
            switch schedule {
            case .manual: .manual
            case .every(let hours): .every(hours)
            case .daily: .daily
            }
        } set: { choice in
            let new: BackupSchedule = switch choice {
            case .manual: .manual
            case .every(let hours): .every(hours: hours)
            // A time the Mac is often awake, since Svalbard does not wake it.
            case .daily: .daily(hour: 12, minute: 0)
            }
            guard choice != self.choice.wrappedValue else { return }
            Task { await library.setSchedule(new, of: backupSet) }
        }
    }

    private func dailyTime(hour: Int, minute: Int) -> Binding<Date> {
        Binding {
            Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: .now) ?? .now
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            let new = BackupSchedule.daily(hour: parts.hour ?? hour, minute: parts.minute ?? minute)
            guard new != schedule else { return }
            Task { await library.setSchedule(new, of: backupSet) }
        }
    }

    private var nextBackup: String {
        switch library.backups.next(of: backupSet, now: .now, calendar: .current) {
        case .manual: "When you choose Back Up Now"
        case .at(let date): date.formatted(date: .abbreviated, time: .shortened)
        case .due(nil): "Due now"
        case .due(let since?): "Due for \((since..<max(since, .now)).formatted(.components(style: .wide, fields: [.day, .hour, .minute])))"
        }
    }
}

/// What a backup set's waiting or running backup is doing.
private struct BackupActivityRow: View {
    let activity: BackupActivity

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if case .retrying = activity {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Text(activity.title).fontWeight(.medium)
                Spacer()
                if let percentage = activity.percentage { Text(percentage).monospacedDigit() }
            }
            if activity.isRunning { ProgressView(value: activity.fraction).progressViewStyle(.linear) }
            Text(activity.detail()).foregroundStyle(.secondary).monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([activity.title, activity.percentage, activity.detail()].compactMap(\.self).joined(separator: ", "))
        // Without it, the row's role was unknown (seen on macOS 27.3;
        // unverified as a guarantee).
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("backupActivity")
    }
}

/// Adds a plan, or changes a plan's name and folders. A change to the
/// folders changes no repository.
private struct PlanEditor: View {
    let library: BackupLibrary
    @State var plan: BackupPlan
    let isNew: Bool
    @State private var isChoosing = false
    @State private var isSaving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $plan.name)
                    .accessibilityIdentifier("planName")
            }
            Section {
                if plan.folders.isEmpty {
                    Text("No folders").foregroundStyle(.secondary)
                }
                ForEach(plan.folders, id: \.self) { folder in
                    LabeledContent {
                        Button("Remove", systemImage: "minus.circle") {
                            plan.folders.removeAll { $0 == folder }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(folder)")
                    } label: {
                        Label(folder, systemImage: "folder")
                    }
                }
                HStack {
                    Spacer()
                    Button("Add Folders…") { isChoosing = true }
                }
            } header: {
                Text("Folders to Back Up")
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls where !plan.folders.contains(url.path) { plan.folders.append(url.path) }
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
                        if await library.save(plan) { dismiss() }
                        isSaving = false
                    }
                }
                .disabled(plan.name.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityIdentifier("savePlan")
            }
        }
        .failureAlert(library, isActive: true)
    }
}

/// A backup set the user is adding, and what its sheet must ask.
private struct NewBackupSet: Identifiable {
    let destination: Destination
    /// No encryption password is saved yet.
    let needsPassword: Bool
    var id: UUID { destination.id }

    var asksStorageClass: Bool {
        if case .s3 = destination.kind { true } else { false }
    }
}

/// Asks for what the new backup set needs before its repository is created:
/// the storage class on S3, and the encryption password before the first
/// repository, docs/backup-runner.md#credentials.
private struct NewBackupSetSheet: View {
    let new: NewBackupSet
    @Bindable var entry: PasswordEntry
    let create: (S3StorageClass?) -> Void
    @State private var storageClass = S3StorageClass.standard
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            if new.asksStorageClass { storageClassSection }
            if new.needsPassword { passwordSection }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(new.needsPassword ? "Save Password and Create" : "Create") {
                    create(new.asksStorageClass ? storageClass : nil)
                }
                .disabled(new.needsPassword && entry.newPassword == nil)
            }
        }
    }

    private var storageClassSection: some View {
        Section {
            Picker("Storage Class", selection: $storageClass) {
                ForEach(S3StorageClass.allCases) { storageClass in
                    VStack(alignment: .leading) {
                        Text(storageClass.name)
                        Text(storageClass.summary).font(.callout).foregroundStyle(.secondary)
                    }
                    .tag(storageClass)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .accessibilityIdentifier("storageClassChoice")
        } header: {
            Text("Storage Class")
        } footer: {
            Text("The storage class cannot be changed later. To use another one, add a second destination with the same bucket to the plan: that makes a new backup set and uploads everything again.")
                .foregroundStyle(.secondary)
        }
    }

    private var passwordSection: some View {
        Section {
            SecureField("Password", text: $entry.password)
            SecureField("Repeat password", text: $entry.confirmation)
            Toggle("I saved a copy somewhere other than this Mac", isOn: $entry.copySaved)
        } header: {
            Text("Encryption Password")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let problem = entry.problem {
                    ProblemText(problem)
                }
                Text("Every backup is encrypted with this password, and it cannot be changed. Without it, your backups cannot be read, even by Svalbard: keep a copy in a password manager or on paper, somewhere other than this Mac.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Saved files that could not be read, so they are never hidden.
struct UnreadableFiles: View {
    let files: [URL]

    var body: some View {
        if !files.isEmpty {
            Label {
                Text("Svalbard could not read \(files.map(\.path).formatted()). Nothing in them is shown, and no backup was changed. Restore the files from a backup, or remove them.")
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }
    }
}

extension View {
    /// Shows the library's failure, with an Open Settings button when the fix
    /// is there.
    func failureAlert(_ library: BackupLibrary, isActive: Bool, openSettings: (() -> Void)? = nil) -> some View {
        alert(
            library.failure?.title ?? "",
            isPresented: Binding(get: { isActive && library.failure != nil }, set: { if !$0 { library.failure = nil } }),
            presenting: library.failure
        ) { failure in
            if failure.opensSettings, let openSettings {
                Button("Open Settings…", action: openSettings)
            }
            Button("OK") {}
        } message: { failure in
            Text(failure.message)
        }
    }
}
