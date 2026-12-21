import Foundation
import Testing
@testable import Svalbard

struct DestinationTests {
    @Test func repositoriesGoInsideTheDestination() {
        let disk = Destination(id: UUID(), name: "Disk", kind: .folder(path: "/Users/me/Backups"))
        #expect(disk.repositoryLocation(named: "Photos-1a2b3c4d") == "/Users/me/Backups/Photos-1a2b3c4d")

        let s3 = Destination(id: UUID(), name: "S3", kind: .s3(region: "eu-north-1", bucket: "bucket", path: "/svalbard/mac/"))
        #expect(s3.repositoryLocation(named: "Photos-1a2b3c4d") == "s3:s3.eu-north-1.amazonaws.com/bucket/svalbard/mac/Photos-1a2b3c4d")
        let bare = Destination(id: UUID(), name: "S3", kind: .s3(region: "us-east-1", bucket: "bucket", path: ""))
        #expect(bare.repositoryLocation(named: "x") == "s3:s3.us-east-1.amazonaws.com/bucket/x")
    }

    @Test(arguments: [
        (Destination.Kind.folder(path: "/Users/me/Backups"), nil),
        (.folder(path: "Backups"), DestinationError.notAbsolute),
        (.folder(path: "/Volumes/NAS"), .onVolume),
        (.folder(path: "/volumes/NAS/backups"), .onVolume),
        (.folder(path: "/Users/../Volumes/NAS"), .onVolume),
        (.folder(path: "/System/Volumes/Data/Volumes/NAS"), nil),
        (.s3(region: "eu-north-1", bucket: "bucket", path: ""), nil),
        (.s3(region: "EU", bucket: "bucket", path: ""), .noRegion),
        (.s3(region: "eu-north-1", bucket: "a/b", path: ""), .noBucket),
    ])
    func problems(_ kind: Destination.Kind, _ expected: DestinationError?) {
        #expect(Destination(id: UUID(), name: "Somewhere", kind: kind).problem == expected)
    }

    @Test func everyListedRegionIsAValidDestinationOnce() {
        let codes = S3Region.areas.flatMap(\.regions).map(\.code)
        #expect(codes.count == 35)
        #expect(Set(codes).count == codes.count)
        for code in codes {
            #expect(Destination(id: UUID(), name: "S3", kind: .s3(region: code, bucket: "bucket", path: "")).problem == nil, "\(code)")
        }
        #expect(S3Region.isListed("eu-north-1"))
        #expect(!S3Region.isListed("xx-new-1"))
    }

    @Test(arguments: [
        ("my-bucket.backups-2", true),
        ("abc", true),
        (String(repeating: "a", count: 63), true),
        ("ab", false),
        (String(repeating: "a", count: 64), false),
        ("My-Bucket", false),
        ("my_bucket", false),
        ("-bucket", false),
        ("bucket-", false),
        (".bucket", false),
        ("bucket.", false),
        ("my..bucket", false),
        ("192.168.5.4", false),
        ("a/b", false),
        ("", false),
    ])
    func bucketNamesFollowS3sRules(_ bucket: String, _ isValid: Bool) {
        let destination = Destination(id: UUID(), name: "S3", kind: .s3(region: "eu-north-1", bucket: bucket, path: ""))
        #expect(destination.problem == (isValid ? nil : .noBucket))
    }

    @Test func aNameIsNeeded() {
        #expect(Destination(id: UUID(), name: "  ", kind: .folder(path: "/Users/me")).problem == .noName)
    }

    /// The link's text passes `problem`; the disk check catches it.
    @Test func onlyTheStartupDiskIsAccepted() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = folder.appending(path: "NAS")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/Volumes")
        #expect(Destination(id: UUID(), name: "NAS", kind: .folder(path: link.path)).problem == nil)
        #expect(!Destination.isOnStartupDisk(link.path))
        #expect(Destination.isOnStartupDisk(folder.path))
        #expect(Destination.isOnStartupDisk(NSHomeDirectory()))
    }

    @Test func plansAndDestinationsLoadBack() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SvalbardTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let plans = BackupPlanStore(folder: folder.appending(path: "plans"))
        let destinations = DestinationStore(folder: folder.appending(path: "destinations"))
        var plan = BackupPlan(id: UUID(), name: "Photos", folders: ["/Users/me/Pictures"])
        let destination = Destination(id: UUID(), name: "S3", kind: .s3(region: "eu-north-1", bucket: "bucket", path: "p"))
        try plans.save(plan)
        try destinations.save(destination)
        plan.name = "Pictures"
        try plans.save(plan)
        try Data("{".utf8).write(to: folder.appending(path: "plans/broken.json"))

        #expect(plans.loadAll().items == [plan])
        #expect(plans.loadAll().unreadable.map(\.lastPathComponent) == ["broken.json"])
        #expect(destinations.loadAll().items == [destination])
    }
}
