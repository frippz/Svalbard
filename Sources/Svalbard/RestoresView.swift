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
                    // A bar that never moves for hours says nothing.
                    if progress.isRunning, progress.packsAwaited == nil {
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
    var title: String { Self.title(items) }

    static func title(_ items: [String]) -> String {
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
        case .cancelled:
            return "Cancelled. Files restored before that are still in the folder."
                + (retrieval?.startedAt == nil ? "" : " \(ResticOperation.stillBilled) To get the rest, restore the files again.")
        case .failed, .incomplete:
            return operation.problem.map { "\($0.title). \($0.detail)" } ?? "Failed"
        case .pending:
            if operation.cancelRequested { return "Cancelling…" }
            if isRunning {
                if let packsAwaited {
                    return "Waiting for Amazon S3 to bring back \(Self.packs(packsAwaited)) from the archive.\(wait)\nThe Mac may sleep meanwhile."
                }
                // Text, unlike an ordinary restore's messages, has no bytes.
                if retrieval != nil, let fraction = status?.fraction {
                    return fraction == 1 ? "Checking the restored files…" : "Restoring: \(fraction.formatted(.percent.precision(.fractionLength(0))))"
                }
                guard let status, let total = status.totalBytes, total > 0 else { return "Restoring…" }
                func size(_ bytes: UInt64) -> String { Int64(clamping: bytes).formatted(.byteCount(style: .file)) }
                // All bytes are written before they are read again:
                // https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/cmd/restic/cmd_restore.go#L249-L267
                if status.fraction == 1 { return "Checking the restored files…" }
                return "Restoring: \(size(status.bytesRestored ?? 0)) of \(size(total))"
            }
            if let error = operation.lastError, let next = operation.nextRun {
                if retrieval?.startedAt != nil {
                    let advice = error.outcome == .s3Refused ? "\n\(ResticOperation.s3RefusedAdvice)" : ""
                    return "The last try failed, and Svalbard tries again at \(next.formatted(date: .omitted, time: .shortened)). The backup was not changed.\(lastWait)\n\(error.summary)\(advice)"
                }
                return "Failed, and tried again at \(next.formatted(date: .omitted, time: .shortened)). The backup was not changed.\n\(error.summary)"
            }
            return "Waiting for this backup set’s earlier work to end"
        }
    }

    private var retrieval: Restore.Retrieval? { operation.restore?.retrieval }

    private static func packs(_ count: Int) -> String { "\(count) \(count == 1 ? "pack" : "packs")" }

    /// Only what is known between runs, so not whether S3 is done by now.
    private var lastWait: String {
        retrieval?.packsNotReady.map {
            " The last time Svalbard had to wait for Amazon S3, \(Self.packs($0)) \($0 == 1 ? "was" : "were") not ready yet.\(wait)"
        } ?? ""
    }

    /// When an archive restore began to wait, and when S3 should be done.
    private var wait: String {
        guard let started = retrieval?.requestedAt, let end = retrieval?.latestExpectedEnd else { return "" }
        func text(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
        return " Started \(text(started)), expected by \(text(end)) at the latest."
    }
}
