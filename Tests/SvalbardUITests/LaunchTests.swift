import XCTest

final class LaunchTests: XCTestCase {
    @MainActor
    func testLaunchShowsTheAppName() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["appName"].waitForExistence(timeout: 10))
    }
}
