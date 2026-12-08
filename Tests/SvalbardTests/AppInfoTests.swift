import Foundation
import Testing
@testable import Svalbard

struct AppInfoTests {
    @Test func bundleIdentifierMatchesTheRunningApp() {
        #expect(Bundle.main.bundleIdentifier == AppInfo.bundleIdentifier)
    }
}
