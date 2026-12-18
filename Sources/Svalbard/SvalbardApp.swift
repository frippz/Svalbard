import SwiftUI

@main
struct SvalbardApp: App {
    var body: some Scene {
        // One window: a backup app has one state to show, so a second window
        // would only repeat the first.
        Window("Svalbard", id: "main") {
            MainWindow()
        }
        .defaultSize(width: 1000, height: 620)

        Settings {
            SettingsWindow()
        }
    }
}
