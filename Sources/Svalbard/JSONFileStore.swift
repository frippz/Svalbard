import Foundation

/// One JSON file for each item, named by its ID.
struct JSONFileStore<Item: Codable & Identifiable<UUID>>: Sendable {
    let folder: URL

    /// Replaces the file whole, so a crash never leaves half of one.
    func save(_ item: Item) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(item).write(to: file(of: item.id), options: .atomic)
    }

    func remove(_ id: UUID) throws {
        try FileManager.default.removeItem(at: file(of: id))
    }

    /// Also the files it could not read, which it leaves where they are.
    func loadAll() -> (items: [Item], unreadable: [URL]) {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            files = []
        } catch {
            return ([], [folder])
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var items: [Item] = [], unreadable: [URL] = []
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file), let item = try? decoder.decode(Item.self, from: data) {
                items.append(item)
            } else {
                unreadable.append(file)
            }
        }
        return (items, unreadable)
    }

    private func file(of id: UUID) -> URL {
        folder.appending(path: "\(id.uuidString).json")
    }
}

typealias OperationStore = JSONFileStore<ResticOperation>
typealias BackupSetStore = JSONFileStore<BackupSet>

/// Where the app keeps its files.
enum AppData {
    /// Svalbard's own folder in Application Support. Debug builds take another
    /// with `--data-folder <path>`, so UI tests and looking at the app never
    /// touch the developer's own backup plans.
    static let folder: URL = testFolder ?? .applicationSupportDirectory.appending(path: "Svalbard")

    static let testFolder: URL? = {
        #if DEBUG
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--data-folder"), arguments.indices.contains(index + 1) {
            return URL(filePath: arguments[index + 1])
        }
        #endif
        return nil
    }()
}

extension JSONFileStore {
    fileprivate static func app(_ name: String) -> Self {
        Self(folder: AppData.folder.appending(path: name))
    }
}

extension OperationStore {
    static var app: Self { app("Operations") }
}

extension BackupSetStore {
    static var app: Self { app("Backup Sets") }
}

extension BackupPlanStore {
    static var app: Self { app("Backup Plans") }
}

extension DestinationStore {
    static var app: Self { app("Destinations") }
}

extension LastBackupStore {
    static var app: Self { app("Last Backups") }
}
