import XCTest

final class LaunchTests: XCTestCase {
    @MainActor
    func testSidebarLeadsToEachEmptyState() {
        let app = XCUIApplication()
        app.launch()
        for (item, title) in [
            ("backupPlans", "No Backup Plans"),
            ("destinations", "No Destinations"),
            ("activity", "No Activity"),
            ("restores", "No Restores"),
        ] {
            let row = app.descendants(matching: .any)["sidebar.\(item)"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10), item)
            row.click()
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5), title)
        }
    }

    /// Opens Settings only; it never saves or removes, since the app under
    /// test uses the developer's own Keychain item.
    @MainActor
    func testSettingsOpensFromTheMenuAndTheDestinationsView() {
        let app = XCUIApplication()
        app.launch()
        let header = app.staticTexts["Amazon S3 Access Key"]

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(header.waitForExistence(timeout: 10))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(header.waitForNonExistence(timeout: 5))

        app.descendants(matching: .any)["sidebar.destinations"].firstMatch.click()
        app.buttons["openSettings"].click()
        XCTAssertTrue(header.waitForExistence(timeout: 10))
    }
}
