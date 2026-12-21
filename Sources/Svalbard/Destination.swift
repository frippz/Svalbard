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

    /// Why the destination cannot be used, or `nil`. Checks only what it holds,
    /// not whether a folder exists.
    var problem: DestinationError? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .noName }
        switch kind {
        case .folder(let path):
            guard path.hasPrefix("/") else { return .notAbsolute }
            if Self.isOnVolume(path) { return .onVolume }
        case .s3(let region, let bucket, _):
            if region.wholeMatch(of: #/[a-z]{2}(-[a-z]+)+-[0-9]+/#) == nil { return .noRegion }
            if bucket.isEmpty || bucket.contains("/") { return .noBucket }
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

    /// Volumes under /Volumes can vanish and leave an empty mount point that
    /// restic would write into, until #53 and #57 guard them. Links are
    /// followed, and case is ignored, since APFS volumes usually ignore it.
    private static func isOnVolume(_ path: String) -> Bool {
        let resolved = URL(filePath: path).standardizedFileURL.resolvingSymlinksInPath().path
        let lowered = resolved.lowercased()
        return lowered == "/volumes" || lowered.hasPrefix("/volumes/")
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
        case .noRegion: "Enter the bucket's AWS region, such as eu-north-1."
        case .noBucket: "Enter the bucket's name, without slashes."
        case .missingFolder:
            "The destination's folder does not exist. Create it, or choose another destination."
        }
    }
}

typealias DestinationStore = JSONFileStore<Destination>
