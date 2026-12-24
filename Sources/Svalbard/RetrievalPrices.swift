import Foundation

/// How fast S3 brings archived data back, which the user chooses for each
/// restore. The raw values are what restic's `s3.restore-tier` takes. Deep
/// Archive has no faster tier:
/// docs/research/0002-glacier-restic/README.md#what-each-storage-class-needs.
enum RetrievalTier: String, Codable, CaseIterable, Sendable, Identifiable {
    case standard = "Standard"
    case bulk = "Bulk"

    var id: Self { self }

    /// From Deep Archive:
    /// https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html
    var longestWaitHours: Int {
        switch self {
        case .standard: 12
        case .bulk: 48
        }
    }

    /// Also how a command that retrieves is known: `ResticCommand.retrieves`.
    static let enableOption = "s3.enable-restore=true"

    /// Why each: docs/backup-runner.md#restoring-from-glacier.
    var resticOptions: [String] {
        let timeout = switch self {
        case .standard: "24h"
        case .bulk: "72h"
        }
        return ["-o", Self.enableOption, "-o", "s3.restore-tier=\(rawValue)", "-o", "s3.restore-days=7", "-o", "s3.restore-timeout=\(timeout)"]
    }
}

/// What a restore from Glacier Deep Archive costs in one region, in US
/// dollars before tax.
struct RetrievalPrices: Equatable, Sendable {
    struct Tier: Equatable, Sendable {
        var perGB: Double
        var per1000Requests: Double
    }

    var standard: Tier
    var bulk: Tier
    /// Out of AWS to the internet, for the first 10 TB in a month, which is
    /// the highest price.
    var downloadPerGB: Double

    /// The estimated cost of restoring that much, or `nil` when the region's
    /// prices are not known.
    ///
    /// restic fetches whole packs of about 16 MiB, with one request for each:
    /// https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/047_tuning_parameters.rst?plain=1#L100-L102
    /// A GB is 10^9 bytes here, so a larger one would only cost less.
    static func estimate(bytes: UInt64, tier: RetrievalTier, region: String) -> Double? {
        guard let prices = byRegion[region] else { return nil }
        let price = tier == .standard ? prices.standard : prices.bulk
        let packs = (Double(bytes) / Double(16 << 20)).rounded(.up)
        return Double(bytes) / 1e9 * (price.perGB + prices.downloadPerGB) + packs * price.per1000Requests / 1000
    }

    /// When AWS published the prices, for the user to see.
    static let published = "December 2026"

    /// From the public AWS Price List, read on 2026-12-24:
    /// `https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/<offer>/current/<region>/index.json`.
    /// Retrievals and their requests are in the offer
    /// `AmazonS3GlacierDeepArchive`, published 2026-12-10, and downloads in
    /// `AWSDataTransfer`, published 2026-12-16. For Chile (sa-west-1) the
    /// offer `AmazonS3` has lower retrieval prices, 0.022 and 0.00275; the
    /// higher ones are used.
    static let byRegion: [String: RetrievalPrices] = [
        "af-south-1": .init(standard: .init(perGB: 0.024, per1000Requests: 0.12), bulk: .init(perGB: 0.005, per1000Requests: 0.03), downloadPerGB: 0.154),
        "ap-east-1": .init(standard: .init(perGB: 0.024, per1000Requests: 0.12), bulk: .init(perGB: 0.005, per1000Requests: 0.03), downloadPerGB: 0.12),
        "ap-east-2": .init(standard: .init(perGB: 0.022, per1000Requests: 0.1142), bulk: .init(perGB: 0.005, per1000Requests: 0.025), downloadPerGB: 0.1083),
        "ap-northeast-1": .init(standard: .init(perGB: 0.022, per1000Requests: 0.1142), bulk: .init(perGB: 0.005, per1000Requests: 0.025), downloadPerGB: 0.114),
        "ap-northeast-2": .init(standard: .init(perGB: 0.022, per1000Requests: 0.1086), bulk: .init(perGB: 0.005, per1000Requests: 0.0275), downloadPerGB: 0.126),
        "ap-northeast-3": .init(standard: .init(perGB: 0.022, per1000Requests: 0.1142), bulk: .init(perGB: 0.005, per1000Requests: 0.025), downloadPerGB: 0.114),
        "ap-south-1": .init(standard: .init(perGB: 0.024, per1000Requests: 0.12), bulk: .init(perGB: 0.005, per1000Requests: 0.03), downloadPerGB: 0.1093),
        "ap-south-2": .init(standard: .init(perGB: 0.024, per1000Requests: 0.12), bulk: .init(perGB: 0.005, per1000Requests: 0.03), downloadPerGB: 0.1093),
        "ap-southeast-1": .init(standard: .init(perGB: 0.024, per1000Requests: 0.12), bulk: .init(perGB: 0.005, per1000Requests: 0.03), downloadPerGB: 0.12),
        "ap-southeast-2": .init(standard: .init(perGB: 0.024, per1000Requests: 0.12), bulk: .init(perGB: 0.005, per1000Requests: 0.03), downloadPerGB: 0.114),
        "ap-southeast-3": .init(standard: .init(perGB: 0.024, per1000Requests: 0.12), bulk: .init(perGB: 0.005, per1000Requests: 0.03), downloadPerGB: 0.132),
        "ap-southeast-4": .init(standard: .init(perGB: 0.024, per1000Requests: 0.12), bulk: .init(perGB: 0.005, per1000Requests: 0.03), downloadPerGB: 0.114),
        "ap-southeast-5": .init(standard: .init(perGB: 0.0216, per1000Requests: 0.108), bulk: .init(perGB: 0.0045, per1000Requests: 0.027), downloadPerGB: 0.108),
        "ap-southeast-6": .init(standard: .init(perGB: 0.0252, per1000Requests: 0.126), bulk: .init(perGB: 0.00525, per1000Requests: 0.0315), downloadPerGB: 0.114),
        "ap-southeast-7": .init(standard: .init(perGB: 0.0216, per1000Requests: 0.108), bulk: .init(perGB: 0.0045, per1000Requests: 0.027), downloadPerGB: 0.108),
        "ca-central-1": .init(standard: .init(perGB: 0.022, per1000Requests: 0.11), bulk: .init(perGB: 0.005, per1000Requests: 0.0275), downloadPerGB: 0.09),
        "ca-west-1": .init(standard: .init(perGB: 0.022, per1000Requests: 0.11), bulk: .init(perGB: 0.005, per1000Requests: 0.0275), downloadPerGB: 0.09),
        "eu-central-1": .init(standard: .init(perGB: 0.024, per1000Requests: 0.12), bulk: .init(perGB: 0.005, per1000Requests: 0.03), downloadPerGB: 0.09),
        "eu-central-2": .init(standard: .init(perGB: 0.024, per1000Requests: 0.12), bulk: .init(perGB: 0.005, per1000Requests: 0.03), downloadPerGB: 0.09),
        "eu-north-1": .init(standard: .init(perGB: 0.02, per1000Requests: 0.11), bulk: .init(perGB: 0.003, per1000Requests: 0.025), downloadPerGB: 0.09),
        "eu-south-1": .init(standard: .init(perGB: 0.024, per1000Requests: 0.12), bulk: .init(perGB: 0.005, per1000Requests: 0.03), downloadPerGB: 0.09),
        "eu-south-2": .init(standard: .init(perGB: 0.024, per1000Requests: 0.12), bulk: .init(perGB: 0.005, per1000Requests: 0.03), downloadPerGB: 0.09),
        "eu-west-1": .init(standard: .init(perGB: 0.02, per1000Requests: 0.11), bulk: .init(perGB: 0.003, per1000Requests: 0.025), downloadPerGB: 0.09),
        "eu-west-2": .init(standard: .init(perGB: 0.021, per1000Requests: 0.106), bulk: .init(perGB: 0.005, per1000Requests: 0.026), downloadPerGB: 0.09),
        "eu-west-3": .init(standard: .init(perGB: 0.021, per1000Requests: 0.106), bulk: .init(perGB: 0.005, per1000Requests: 0.02625), downloadPerGB: 0.09),
        "il-central-1": .init(standard: .init(perGB: 0.022, per1000Requests: 0.121), bulk: .init(perGB: 0.0033, per1000Requests: 0.0275), downloadPerGB: 0.11),
        "me-central-1": .init(standard: .init(perGB: 0.022, per1000Requests: 0.121), bulk: .init(perGB: 0.0033, per1000Requests: 0.0275), downloadPerGB: 0.11),
        "me-south-1": .init(standard: .init(perGB: 0.022, per1000Requests: 0.121), bulk: .init(perGB: 0.0033, per1000Requests: 0.03025), downloadPerGB: 0.117),
        "mx-central-1": .init(standard: .init(perGB: 0.021, per1000Requests: 0.105), bulk: .init(perGB: 0.002625, per1000Requests: 0.02625), downloadPerGB: 0.09),
        "sa-east-1": .init(standard: .init(perGB: 0.028, per1000Requests: 0.14), bulk: .init(perGB: 0.008, per1000Requests: 0.035), downloadPerGB: 0.15),
        "sa-west-1": .init(standard: .init(perGB: 0.046, per1000Requests: 0.23), bulk: .init(perGB: 0.00575, per1000Requests: 0.0575), downloadPerGB: 0.15),
        "us-east-1": .init(standard: .init(perGB: 0.02, per1000Requests: 0.1), bulk: .init(perGB: 0.0025, per1000Requests: 0.025), downloadPerGB: 0.09),
        "us-east-2": .init(standard: .init(perGB: 0.02, per1000Requests: 0.1), bulk: .init(perGB: 0.0025, per1000Requests: 0.025), downloadPerGB: 0.09),
        "us-west-1": .init(standard: .init(perGB: 0.022, per1000Requests: 0.11), bulk: .init(perGB: 0.0035, per1000Requests: 0.0275), downloadPerGB: 0.09),
        "us-west-2": .init(standard: .init(perGB: 0.02, per1000Requests: 0.1), bulk: .init(perGB: 0.0025, per1000Requests: 0.025), downloadPerGB: 0.09),
    ]
}
