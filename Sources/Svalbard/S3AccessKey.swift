/// The access key of an AWS IAM user.
struct S3AccessKey: Equatable, Sendable {
    var id: String
    var secret: String
}

// Printing, interpolating, dumping or logging a key must not reveal it.
extension S3AccessKey: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "S3AccessKey(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}
