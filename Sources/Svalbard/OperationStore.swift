import Foundation

/// One JSON file for each operation.
struct OperationStore: Sendable {
    /// Where the app keeps them.
    static let app = OperationStore(folder: .applicationSupportDirectory.appending(path: "Svalbard/Operations"))

    let folder: URL

    /// Replaces the file whole, so a crash never leaves half of one.
    func save(_ operation: ResticOperation) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(operation).write(to: file(of: operation.id), options: .atomic)
    }

    func remove(_ id: ResticOperation.ID) throws {
        try FileManager.default.removeItem(at: file(of: id))
    }

    /// Also the files it could not read, which it leaves where they are.
    func loadAll() -> (operations: [ResticOperation], unreadable: [URL]) {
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
        var operations: [ResticOperation] = [], unreadable: [URL] = []
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file), let operation = try? decoder.decode(ResticOperation.self, from: data) {
                operations.append(operation)
            } else {
                unreadable.append(file)
            }
        }
        return (operations, unreadable)
    }

    private func file(of id: ResticOperation.ID) -> URL {
        folder.appending(path: "\(id.uuidString).json")
    }
}
