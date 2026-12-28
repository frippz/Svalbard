import Foundation

/// The mounted volumes, and what they mean for a destination folder or a
/// repository on this Mac: docs/backup-runner.md#vanished-mounts.
struct Volumes: Sendable {
    struct Volume: Equatable, Sendable {
        var mountPoint: String
        /// Whether it is on a disk, not a network share.
        var isLocal: Bool
    }

    /// Asks no volume, so one that hangs cannot hold it up: `MNT_NOWAIT` in
    /// getfsstat(2).
    var mounted: @Sendable () -> [Volume]

    static let system = Volumes {
        // One may be mounted between the two calls, so room for a few more.
        var list = Array(repeating: statfs(), count: Int(max(getfsstat(nil, 0, MNT_NOWAIT), 0)) + 8)
        let count = getfsstat(&list, Int32(list.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        return list.prefix(Int(max(count, 0))).map { volume in
            let mountPoint = withUnsafeBytes(of: volume.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return Volume(mountPoint: mountPoint, isLocal: volume.f_flags & UInt32(MNT_LOCAL) != 0)
        }
    }

    /// The name of the disk in `/Volumes` that the path is on, or `nil` for
    /// any other place, such as S3. By the text alone.
    static func diskName(in path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let parts = URL(filePath: path).standardizedFileURL.pathComponents
        // The startup disk usually ignores case (unverified).
        guard parts.count > 2, parts[1].lowercased() == "volumes" else { return nil }
        return parts[2]
    }

    /// The disk to connect before restic may use the repository, or `nil`. A
    /// share with the disk's name is not the disk.
    func disconnectedDisk(of location: String) -> String? {
        guard let name = Self.diskName(in: location) else { return nil }
        return disk(name)?.isLocal == true ? nil : name
    }

    static func notConnected(_ name: String) -> String { "The disk “\(name)” is not connected." }

    private func disk(_ name: String) -> Volume? {
        mounted().first { Self.isSame($0.mountPoint, "/Volumes/" + name) }
    }

    private static func isSame(_ one: String, _ other: String) -> Bool { one.lowercased() == other.lowercased() }

    /// Why backups cannot be stored in the folder, or `nil`. Only two places
    /// are safe when a volume vanishes: the startup disk, which cannot, and a
    /// disk that macOS mounts directly in `/Volumes`, where only root can make
    /// the folder again that restic would go on writing into. Reads the disk.
    @concurrent func problem(ofFolder path: String) async -> DestinationError? {
        let resolved = URL(filePath: path).resolvingSymlinksInPath().path
        let name = Self.diskName(in: path)
        // Not a link in `/Volumes` to the startup disk.
        if let name, disk(name) == nil, Self.diskName(in: resolved) != nil { return .diskNotConnected(name: name) }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return .missingFolder }
        guard let name else { return Self.isOnStartupDisk(resolved) ? nil : .unsafeVolume }
        // The path itself must name the disk, since `disconnectedDisk` goes by
        // its text. Another volume may be mounted inside the disk.
        let parts = URL(filePath: resolved).pathComponents
        let innermost = mounted()
            .filter { parts.map { $0.lowercased() }.starts(with: URL(filePath: $0.mountPoint).pathComponents.map { $0.lowercased() }) }
            .max { $0.mountPoint.count < $1.mountPoint.count }
        guard let innermost, innermost.isLocal, Self.isSame(innermost.mountPoint, "/Volumes/" + name) else { return .unsafeVolume }
        return nil
    }

    /// Whether the folder is on the startup disk: its system or its data
    /// volume, which holds the home folder. Not under `/Volumes`, where the
    /// mount point that a volume left behind is on the startup disk too.
    private static func isOnStartupDisk(_ resolved: String) -> Bool {
        func volume(_ url: URL) -> URL? {
            try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeURLKey]).volume?.standardizedFileURL
        }
        guard !isInVolumes(resolved), let own = volume(URL(filePath: resolved)) else { return false }
        let startup = [URL(filePath: "/"), FileManager.default.homeDirectoryForCurrentUser].compactMap(volume)
        return startup.contains(own)
    }

    private static func isInVolumes(_ path: String) -> Bool {
        URL(filePath: path).standardizedFileURL.pathComponents.dropFirst().first?.lowercased() == "volumes"
    }
}
