/// The S3 storage classes a new backup set can use, by their names in S3 and
/// in restic's `s3.storage-class`: those that can be read at once.
/// docs/backup-runner.md#s3-storage-classes. A name that is not here, from a
/// newer Svalbard, makes the backup set's file unreadable, which is reported,
/// so it is never taken for another class.
enum S3StorageClass: String, Codable, CaseIterable, Sendable, Identifiable {
    case standard = "STANDARD"
    case standardIA = "STANDARD_IA"
    case oneZoneIA = "ONEZONE_IA"
    case glacierInstantRetrieval = "GLACIER_IR"

    var id: Self { self }

    var name: String {
        switch self {
        case .standard: "Standard"
        case .standardIA: "Standard-IA"
        case .oneZoneIA: "One Zone-IA"
        case .glacierInstantRetrieval: "Glacier Instant Retrieval"
        }
    }

    /// What sets the class apart. Minimum durations and zones:
    /// https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage-class-intro.html
    /// Order of storage cost, and the fees for reading:
    /// https://aws.amazon.com/s3/pricing/
    var summary: String {
        switch self {
        case .standard:
            "Highest storage cost. No fee for reading and no minimum storage time."
        case .standardIA:
            "Lower storage cost than Standard. Reading has a fee, and data is billed for at least 30 days."
        case .oneZoneIA:
            "Lower storage cost than Standard-IA. Reading has a fee, and data is billed for at least 30 days. Kept in a single Availability Zone: the backup is lost if that zone is destroyed."
        case .glacierInstantRetrieval:
            "Lowest storage cost of these. Reading has the highest fee, and data is billed for at least 90 days."
        }
    }
}
