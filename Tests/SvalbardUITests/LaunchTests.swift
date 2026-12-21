import XCTest

final class LaunchTests: XCTestCase {
    /// A data folder of its own, so the developer's backup plans neither
    /// change the test nor are changed by it.
    private let dataFolder = FileManager.default.temporaryDirectory.appending(path: "SvalbardUITests-\(UUID().uuidString)")

    override func tearDown() {
        try? FileManager.default.removeItem(at: dataFolder)
        super.tearDown()
    }

    @MainActor
    private func launchWithOwnData() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--data-folder", dataFolder.path]
        app.launch()
        return app
    }

    @MainActor
    func testSidebarLeadsToEachEmptyState() {
        let app = launchWithOwnData()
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
    /// Saves only a plan's name: choosing folders needs the open panel.
    @MainActor
    func testAnAddedBackupPlanIsListedAfterARelaunch() {
        var app = launchWithOwnData()
        app.descendants(matching: .any)["sidebar.backupPlans"].firstMatch.click()
        app.buttons["addBackupPlan"].firstMatch.click()
        let name = app.textFields["planName"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Holiday Photos")
        app.buttons["savePlan"].click()
        XCTAssertTrue(app.descendants(matching: .any)["Holiday Photos"].firstMatch.waitForExistence(timeout: 5))

        app.terminate()
        app = launchWithOwnData()
        app.descendants(matching: .any)["sidebar.backupPlans"].firstMatch.click()
        XCTAssertTrue(app.descendants(matching: .any)["Holiday Photos"].firstMatch.waitForExistence(timeout: 10))
    }

    @MainActor
    func testSettingsOpensFromTheMenuAndTheDestinationsView() {
        let app = launchWithOwnData()
        let header = app.staticTexts["Amazon S3 Access Key"]

        app.typeKey(",", modifierFlags: .command)
        app.buttons["Destinations"].firstMatch.click()
        XCTAssertTrue(header.waitForExistence(timeout: 10))
        app.buttons["General"].firstMatch.click()
        XCTAssertTrue(header.waitForNonExistence(timeout: 5))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.buttons["General"].waitForNonExistence(timeout: 5))

        // It leads to its own tab, whichever was open last.
        app.descendants(matching: .any)["sidebar.destinations"].firstMatch.click()
        app.buttons["openSettings"].click()
        XCTAssertTrue(header.waitForExistence(timeout: 10))
    }

    /// Reads the switch and never clicks it: registering an ad-hoc signed build
    /// would keep macOS from registering any other, see SystemLaunchAgent.
    @MainActor
    func testGeneralSettingsHasTheStartAtLoginSwitch() {
        let app = XCUIApplication()
        app.launchArguments = ["--open-settings"]
        app.launch()
        app.buttons["General"].firstMatch.click()
        XCTAssertTrue(app.switches["startAtLogin"].waitForExistence(timeout: 10))
    }

    /// As launchd starts it at login and after a crash.
    @MainActor
    func testStartedByLaunchdShowsOnlyTheMenuBarExtra() {
        let app = XCUIApplication()
        app.launchArguments = ["--launch-agent"]
        app.launch()
        let extra = app.statusItems["Svalbard"]
        XCTAssertTrue(extra.waitForExistence(timeout: 10))
        XCTAssertFalse(app.windows.firstMatch.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForActivationPolicy(.accessory))

        extra.click()
        extra.menuItems["Open Svalbard"].click()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForActivationPolicy(.regular))
    }

    /// As from Finder or Spotlight, where macOS passes the open on to the
    /// running instance.
    @MainActor
    func testOpeningTheWindowlessAppAgainShowsTheMainWindow() async throws {
        let app = XCUIApplication()
        app.launchArguments = ["--launch-agent"]
        app.launch()
        XCTAssertTrue(app.statusItems["Svalbard"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.windows.firstMatch.exists)

        let running = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "se.frodlund.Svalbard").first)
        try await NSWorkspace.shared.openApplication(
            at: XCTUnwrap(running.bundleURL), configuration: .init())
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForActivationPolicy(.regular))
    }

    @MainActor
    func testMenuBarExtraOutlivesTheMainWindowAndReopensIt() {
        let app = XCUIApplication()
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 5))
        XCTAssertTrue(waitForActivationPolicy(.accessory))
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))

        let extra = app.statusItems["Svalbard"]
        XCTAssertTrue(extra.waitForExistence(timeout: 5))
        extra.click()
        XCTAssertTrue(extra.menuItems["No backups set up"].waitForExistence(timeout: 5))
        XCTAssertFalse(extra.menuItems["Back Up Now"].isEnabled)
        XCTAssertFalse(extra.menuItems["NAS Isn't Mounted"].exists)
        XCTAssertTrue(extra.menuItems["Settings…"].exists)
        XCTAssertTrue(extra.menuItems["Quit Svalbard"].exists)

        extra.menuItems["Pause Backups"].hover()
        for choice in ["For 1 Hour", "Until Tomorrow", "Until I Resume"] {
            XCTAssertTrue(extra.menuItems[choice].waitForExistence(timeout: 5), choice)
            XCTAssertFalse(extra.menuItems[choice].isEnabled, choice)
        }

        extra.menuItems["Open Svalbard"].click()
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))

        finder.activate()
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        extra.click()
        extra.menuItems["Settings…"].click()
        XCTAssertTrue(app.buttons["General"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
    }

    @MainActor
    func testMenuBarExtraShowsEverySectionOfTheSampleStatus() {
        let app = XCUIApplication()
        app.launchArguments = ["--sample-menu-bar-status"]
        app.launch()
        let extra = app.statusItems["Svalbard, needs attention"]
        XCTAssertTrue(extra.waitForExistence(timeout: 10))
        extra.click()
        for title in ["Backing Up “Photos”…", "NAS Isn't Mounted", "Restoring Older Scans"] {
            XCTAssertTrue(extra.menuItems[title].waitForExistence(timeout: 5), title)
        }
        XCTAssertFalse(extra.menuItems["Reconnect NAS"].isEnabled)
    }

    @MainActor
    func testCommandQClosesEveryWindowAndLeavesTheMenuBarExtra() throws {
        let app = XCUIApplication()
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(waitForActivationPolicy(.regular))
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.buttons["General"].waitForExistence(timeout: 10))

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 5))
        XCTAssertTrue(waitForActivationPolicy(.accessory))
        let extra = app.statusItems["Svalbard"]
        XCTAssertTrue(extra.waitForExistence(timeout: 5))

        extra.click()
        extra.menuItems["Open Svalbard"].click()
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertTrue(waitForActivationPolicy(.regular))

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(waitForActivationPolicy(.accessory))
        extra.click()
        extra.menuItems["Settings…"].click()
        XCTAssertTrue(app.buttons["General"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertTrue(waitForActivationPolicy(.regular))
    }

    @MainActor
    func testQuitSvalbardInTheMenuBarMenuEndsTheApp() {
        let app = XCUIApplication()
        app.launch()
        let extra = app.statusItems["Svalbard"]
        XCTAssertTrue(extra.waitForExistence(timeout: 10))
        extra.click()
        extra.menuItems["Quit Svalbard"].click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
    }

    /// Reads it from outside the app, as the Dock does: a regular app has a
    /// Dock icon and an accessory app has none
    /// (https://developer.apple.com/documentation/appkit/nsapplication/activationpolicy-swift.enum).
    @MainActor
    private func waitForActivationPolicy(_ policy: NSApplication.ActivationPolicy) -> Bool {
        let matches = NSPredicate { _, _ in
            NSRunningApplication.runningApplications(withBundleIdentifier: "se.frodlund.Svalbard")
                .contains { $0.activationPolicy == policy }
        }
        let expectation = XCTNSPredicateExpectation(predicate: matches, object: nil)
        return XCTWaiter.wait(for: [expectation], timeout: 5) == .completed
    }
}
