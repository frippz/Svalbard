import Foundation

/// A place where backups are stored. Each backup set gets a repository of its
/// own inside it.
struct Destination: Codable, Equatable, Sendable, Identifiable {
    enum Kind: Codable, Equatable, Sendable {
        /// An absolute path on this Mac.
        case folder(path: String)
        /// A bucket in Amazon S3, and an optional path in it.
        case s3(region: String, bucket: String, path: String)
    }

    let id: UUID
    var name: String
    var kind: Kind

    /// Why the destination cannot be used, or `nil`. Checks only the text it
    /// holds, never the disk, so views can ask at every redraw;
    /// `BackupSets.create` checks the folder itself.
    var problem: DestinationError? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .noName }
        switch kind {
        case .folder(let path):
            guard path.hasPrefix("/") else { return .notAbsolute }
            if Self.isOnVolume(path) { return .onVolume }
        case .s3(let region, let bucket, _):
            if region.wholeMatch(of: #/[a-z]{2}(-[a-z]+)+-[0-9]+/#) == nil { return .noRegion }
            if !Self.isBucketName(bucket) { return .noBucket }
        }
        return nil
    }

    /// Where the repository named `name` goes, as restic writes it.
    func repositoryLocation(named name: String) -> String {
        switch kind {
        case .folder(let path):
            return URL(filePath: path).appending(path: name).path
        case .s3(let region, let bucket, let path):
            // restic needs the region's own endpoint:
            // https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/030_preparing_a_new_repo.rst?plain=1#L264-L270
            let parts = [bucket] + path.split(separator: "/").map(String.init) + [name]
            return "s3:s3.\(region).amazonaws.com/" + parts.joined(separator: "/")
        }
    }

    /// What restic needs besides the location. restic creates a missing
    /// bucket in the client's region
    /// (https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L228-L231),
    /// which `s3.region` sets
    /// (https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L69-L74),
    /// so the bucket is made in the destination's region.
    ///
    /// - Parameter storageClass: the backup set's.
    func resticOptions(_ storageClass: S3StorageClass?) -> [String] {
        guard case .s3(let region, _, _) = kind, let storageClass = self.storageClass(storageClass) else { return [] }
        return ["-o", "s3.region=\(region)", "-o", "s3.storage-class=\(storageClass.rawValue)"]
    }

    /// The class of a backup set here that was saved with `saved`: none in a
    /// folder, and on S3 Standard when it was saved before classes existed,
    /// since restic then used S3's default:
    /// https://docs.aws.amazon.com/AmazonS3/latest/API/API_PutObject.html
    func storageClass(_ saved: S3StorageClass?) -> S3StorageClass? {
        switch kind {
        case .folder: nil
        case .s3: saved ?? .standard
        }
    }

    /// Whether S3 must bring the backup set's data back before a restore.
    func needsRetrieval(_ backupSet: BackupSet) -> Bool {
        storageClass(backupSet.storageClass)?.needsRetrieval ?? false
    }

    /// S3's naming rules for a general purpose bucket, which matter since
    /// restic creates a missing one:
    /// https://docs.aws.amazon.com/AmazonS3/latest/userguide/bucketnamingrules.html
    /// Its reserved prefixes and suffixes are left to S3's own answer.
    static func isBucketName(_ name: String) -> Bool {
        guard name.wholeMatch(of: #/[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]/#) != nil, !name.contains("..") else { return false }
        return name.wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/#) == nil
    }

    /// Volumes under /Volumes can vanish and leave an empty mount point that
    /// restic writes into
    /// (docs/research/0007-nas-lifecycle/README.md#unavailable-destination),
    /// until #53 and #57 guard them. Case is ignored, since the startup disk
    /// usually ignores it (unverified). A link or a mount elsewhere is caught
    /// by `isOnStartupDisk`.
    private static func isOnVolume(_ path: String) -> Bool {
        let lowered = URL(filePath: path).standardizedFileURL.path.lowercased()
        return lowered == "/volumes" || lowered.hasPrefix("/volumes/")
    }

    /// Whether the folder, after links, is on the startup disk: its system or
    /// its data volume, which holds the home folder, and not under /Volumes,
    /// where an unmounted volume's empty mount point is on the startup disk
    /// too. Any other volume, however it is reached, could vanish as
    /// `isOnVolume` says. Reads the disk.
    static func isOnStartupDisk(_ path: String) -> Bool {
        func volume(_ url: URL) -> URL? {
            try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeURLKey]).volume?.standardizedFileURL
        }
        let resolved = URL(filePath: path).resolvingSymlinksInPath().path
        guard !isOnVolume(resolved), let own = volume(URL(filePath: path)) else { return false }
        let startup = [URL(filePath: "/"), FileManager.default.homeDirectoryForCurrentUser].compactMap(volume)
        return startup.contains(own)
    }
}

/// Why a destination cannot be used.
enum DestinationError: Error, Equatable, LocalizedError {
    case noName
    case notAbsolute
    case onVolume
    case noRegion
    case noBucket
    case missingFolder

    var errorDescription: String? {
        switch self {
        case .noName: "Give the destination a name."
        case .notAbsolute: "Choose a folder on this Mac."
        case .onVolume:
            "Svalbard cannot back up to external disks or network shares yet. Choose a folder on this Mac's disk."
        case .noRegion: "Choose the bucket's AWS region."
        case .noBucket:
            "Enter a bucket name of 3 to 63 lowercase letters, digits, hyphens and dots that starts and ends with a letter or digit, has no two dots in a row and is not an IP address."
        case .missingFolder:
            "The destination's folder does not exist. Create it, or choose another destination."
        }
    }
}

typealias DestinationStore = JSONFileStore<Destination>
