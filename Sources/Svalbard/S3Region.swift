/// The AWS regions an S3 destination offers, by area, so nobody needs to know
/// region codes. The list is AWS's standard partition, as botocore lists it:
/// https://github.com/boto/botocore/blob/0f8f35140017785e798d29cec25c61ba30a41ba7/botocore/data/endpoints.json#L22-L131
/// China and GovCloud are other partitions, with their own accounts, and
/// China its own endpoints, which `Destination.repositoryLocation` does not
/// build. A region added later is missing until this list is updated; a
/// saved code that is not here still works.
struct S3Region: Identifiable {
    struct Area: Identifiable {
        let name: String
        let regions: [S3Region]
        var id: String { name }
    }

    let code: String
    let name: String
    var id: String { code }

    static let areas: [Area] = [
        Area(name: "Europe", regions: [
            S3Region(code: "eu-central-1", name: "Frankfurt"),
            S3Region(code: "eu-west-1", name: "Ireland"),
            S3Region(code: "eu-west-2", name: "London"),
            S3Region(code: "eu-south-1", name: "Milan"),
            S3Region(code: "eu-west-3", name: "Paris"),
            S3Region(code: "eu-south-2", name: "Spain"),
            S3Region(code: "eu-north-1", name: "Stockholm"),
            S3Region(code: "eu-central-2", name: "Zurich"),
        ]),
        Area(name: "North America", regions: [
            S3Region(code: "ca-west-1", name: "Canada West (Calgary)"),
            S3Region(code: "ca-central-1", name: "Canada (Central)"),
            S3Region(code: "mx-central-1", name: "Mexico (Central)"),
            S3Region(code: "us-east-1", name: "US East (N. Virginia)"),
            S3Region(code: "us-east-2", name: "US East (Ohio)"),
            S3Region(code: "us-west-1", name: "US West (N. California)"),
            S3Region(code: "us-west-2", name: "US West (Oregon)"),
        ]),
        Area(name: "South America", regions: [
            S3Region(code: "sa-west-1", name: "Chile"),
            S3Region(code: "sa-east-1", name: "São Paulo"),
        ]),
        Area(name: "Asia Pacific", regions: [
            S3Region(code: "ap-east-1", name: "Hong Kong"),
            S3Region(code: "ap-south-2", name: "Hyderabad"),
            S3Region(code: "ap-southeast-3", name: "Jakarta"),
            S3Region(code: "ap-southeast-5", name: "Malaysia"),
            S3Region(code: "ap-southeast-4", name: "Melbourne"),
            S3Region(code: "ap-south-1", name: "Mumbai"),
            S3Region(code: "ap-southeast-6", name: "New Zealand"),
            S3Region(code: "ap-northeast-3", name: "Osaka"),
            S3Region(code: "ap-northeast-2", name: "Seoul"),
            S3Region(code: "ap-southeast-1", name: "Singapore"),
            S3Region(code: "ap-southeast-2", name: "Sydney"),
            S3Region(code: "ap-east-2", name: "Taipei"),
            S3Region(code: "ap-southeast-7", name: "Thailand"),
            S3Region(code: "ap-northeast-1", name: "Tokyo"),
        ]),
        Area(name: "Middle East", regions: [
            S3Region(code: "me-south-1", name: "Bahrain"),
            S3Region(code: "il-central-1", name: "Israel (Tel Aviv)"),
            S3Region(code: "me-central-1", name: "UAE"),
        ]),
        Area(name: "Africa", regions: [
            S3Region(code: "af-south-1", name: "Cape Town"),
        ]),
    ]

    static func isListed(_ code: String) -> Bool {
        areas.contains { $0.regions.contains { $0.code == code } }
    }
}
