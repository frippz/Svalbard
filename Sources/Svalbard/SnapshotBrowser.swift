import Foundation
import Observation

/// Where the user is in a backup set's snapshots, and what they selected.
@MainActor @Observable
final class SnapshotBrowser {
    enum Loading<Value> {
        case loading
        case loaded(Value)
        case failed(String)
    }

    /// Everything that decides which items are shown.
    struct Place: Hashable {
        var snapshot: Snapshot
        var folder: String
    }

    private(set) var snapshots = Loading<[Snapshot]>.loading
    private(set) var items = Loading<[SnapshotItem]>.loading
    /// Set by `open`, so the selection never outlives what it was made in.
    private(set) var place: Place?
    var selection: Set<SnapshotItem.ID> = []

    private let backupSet: BackupSet
    private let destination: Destination
    private let reader: SnapshotReader

    init(backupSet: BackupSet, destination: Destination, reader: SnapshotReader) {
        self.backupSet = backupSet
        self.destination = destination
        self.reader = reader
    }

    var selectedItems: [SnapshotItem] {
        guard case .loaded(let items) = items else { return [] }
        return items.filter { selection.contains($0.id) }
    }

    func loadSnapshots() async {
        snapshots = .loading
        do {
            let list = try await reader.snapshots(of: backupSet, at: destination)
            snapshots = .loaded(list)
            if let newest = list.first { open(newest) }
        } catch {
            // Left the browser, or asked again.
            if Task.isCancelled { return }
            snapshots = .failed(error.localizedDescription)
        }
    }

    /// Where the snapshot's files begin.
    func open(_ snapshot: Snapshot) {
        open(Place(snapshot: snapshot, folder: snapshot.startFolder))
    }

    func open(_ folder: SnapshotItem) {
        guard let place, folder.isFolder else { return }
        open(Place(snapshot: place.snapshot, folder: folder.path))
    }

    /// `nil` at the top.
    var enclosingFolder: String? {
        guard let folder = place?.folder, folder != "/" else { return nil }
        return (folder as NSString).deletingLastPathComponent
    }

    func openEnclosingFolder() {
        guard let place, let enclosingFolder else { return }
        open(Place(snapshot: place.snapshot, folder: enclosingFolder))
    }

    private func open(_ place: Place) {
        selection = []
        // The view lists a place once, so the same one again would stay
        // loading.
        guard place != self.place else { return }
        self.place = place
        items = .loading
    }

    /// Lists the place's folder. The view starts it anew for each place and
    /// cancels the one before.
    func loadItems() async {
        guard let place else { return }
        items = .loading
        let result: Loading<[SnapshotItem]>
        do {
            result = .loaded(try await reader.items(in: place.folder, of: place.snapshot, in: backupSet, at: destination))
        } catch {
            result = .failed(error.localizedDescription)
        }
        guard !Task.isCancelled, place == self.place else { return }
        items = result
    }
}
