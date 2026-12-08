import Foundation

/// Facts about the running app. Exists so the unit tests have a seam to
/// prove they run against the app target; replace it with real code.
enum AppInfo {
    static let name = "Svalbard"
    static let bundleIdentifier = "se.frodlund.Svalbard"
}
