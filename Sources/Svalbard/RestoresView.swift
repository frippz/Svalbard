import SwiftUI

/// The Restores section: every restore until the user removes it.
struct RestoresView: View {
    let library: BackupLibrary

    var body: some View {
        Group {
            if library.restores.isEmpty {
                ContentUnavailableView {
                    Label(SidebarItem.restores.emptyTitle, systemImage: SidebarItem.restores.symbol)
                } description: {
                    Text(SidebarItem.restores.emptyDescription)
                }
            } else {
                List(library.restores) { restore in
                    RestoreRow(library: library, progress: restore)
                }
            }
        }
        .navigationTitle(SidebarItem.restores.title)
        .task {
            while !Task.isCancelled {
                await library.refreshRestores()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .failureAlert(library, isActive: true)
    }
}

private struct RestoreRow: View {
    let library: BackupLibrary
    let progress: RestoreProgress

    var body: some View {
        if let restore = progress.operation.restore {
            HStack(alignment: .top) {
                Image(systemName: progress.symbol).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(restore.title).fontWeight(.medium)
                    Text("From \(restore.plan) on \(restore.destination), \(restore.snapshotTime.formatted(date: .abbreviated, time: .shortened))")
                        .foregroundStyle(.secondary)
                    Text((restore.folder as NSString).abbreviatingWithTildeInPath)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if progress.isRunning {
                        ProgressView(value: progress.status?.fraction).accessibilityLabel("Restore progress")
                    }
                    Text(progress.stateText).textSelection(.enabled)
                }
                Spacer()
                VStack(alignment: .trailing) {
                    if progress.operation.state == .pending {
                        Button("Cancel") { Task { await library.cancelRestore(progress.id) } }
                            .accessibilityLabel("Cancel restoring \(restore.title)")
                            .disabled(progress.operation.cancelRequested)
                    } else {
                        Button("Remove from List") { Task { await library.removeRestore(progress.id) } }
                            .accessibilityLabel("Remove \(restore.title) from the list")
                    }
                    Button("Show in Finder") {
                        Task {
                            if await restore.folderExists() {
                                return NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: restore.folder)])
                            }
                            library.failure = .init(message: "The folder with the restored files is no longer there. If you did not move it, check that its disk is connected, or restore the files again.")
                        }
                    }
                    .accessibilityLabel("Show \(restore.title) in Finder")
                }
            }
            .padding(.vertical, 6)
        }
    }
}

extension Restore {
    var title: String {
        guard let first = items.first else { return "Nothing" }
        return items.count == 1 ? first : "\(first) and \(items.count - 1) more"
    }
}

extension RestoreProgress {
    var symbol: String {
        switch operation.state {
        case .pending: operation.lastError == nil ? "clock.arrow.circlepath" : "exclamationmark.triangle"
        case .finished: "checkmark.circle"
        case .cancelled: "xmark.circle"
        case .failed, .incomplete: "exclamationmark.triangle"
        }
    }

    /// The state in words, with what to do when it is not good.
    var stateText: String {
        switch operation.state {
        case .finished: return "Restored, and checked against the backup"
        case .cancelled: return "Cancelled. Files restored before that are still in the folder."
        case .failed, .incomplete:
            return operation.problem.map { "\($0.title). \($0.detail)" } ?? "Failed"
        case .pending:
            if operation.cancelRequested { return "Cancelling…" }
            if isRunning {
                guard let status, let total = status.totalBytes, total > 0 else { return "Restoring…" }
                func size(_ bytes: UInt64) -> String { Int64(clamping: bytes).formatted(.byteCount(style: .file)) }
                // All bytes are written before they are read again:
                // https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/cmd/restic/cmd_restore.go#L249-L267
                if status.fraction == 1 { return "Checking the restored files…" }
                return "Restoring: \(size(status.bytesRestored ?? 0)) of \(size(total))"
            }
            if let error = operation.lastError, let next = operation.nextRun {
                return "Failed, and tried again at \(next.formatted(date: .omitted, time: .shortened)). The backup was not changed.\n\(error.summary)"
            }
            return "Waiting for this backup set’s earlier work to end"
        }
    }
}
