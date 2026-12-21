import SwiftUI

/// The menu bar extra's menu. Actions that need a backup engine are disabled
/// until there is one.
struct MenuBarMenu: View {
    let status: MenuBarStatus
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        // The headings open Svalbard, since a row without an action was drawn
        // as faint as a disabled command, whatever its style (seen on macOS
        // 27.3; unverified as a guarantee).
        Button(status.activityTitle, action: openSvalbard)
        ForEach(status.activityDetails(), id: \.self) { Text($0) }
        Divider()

        // By position, since two problems or restores may read the same.
        ForEach(status.problems.enumerated(), id: \.offset) { _, problem in
            Button(action: openSvalbard) {
                Label {
                    Text(problem.title)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .orange)
                }
                .labelStyle(.titleAndIcon)
            }
            // A row per line, since a menu shows a line break as a space
            // (seen on macOS 27.3; unverified as a guarantee).
            ForEach(problem.detail.split(separator: "\n").enumerated(), id: \.offset) { _, line in
                Text(line)
            }
            Button(problem.action) {}.disabled(true)
            Divider()
        }

        ForEach(status.waitingRestores.enumerated(), id: \.offset) { _, restore in
            Button(restore.title, action: openSvalbard)
            Text(restore.detail())
            Divider()
        }

        Button("Back Up Now") {}.disabled(true)
        Menu("Pause Backups") {
            Button("For 1 Hour") {}
            Button("Until Tomorrow") {}
            Button("Until I Resume") {}
        }
        .disabled(true)
        Divider()

        Button("Open Svalbard", action: openSvalbard)
        Button("Settings…") {
            NSApp.comeToFront()
            openSettings()
        }
        .keyboardShortcut(",")
        Divider()

        Button("Quit Svalbard") { NSApp.terminate(nil) }
    }

    /// The UI tests check that the app comes to the front.
    private func openSvalbard() {
        NSApp.comeToFront()
        openWindow(id: SvalbardApp.mainWindowID)
    }
}

struct MenuBarGlyph: View {
    let status: MenuBarStatus
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage(SettingsTab.key) private var settingsTab = SettingsTab.general

    var body: some View {
        Image(nsImage: status.needsAttention ? .menuBarGlyphWithDot : NSImage(resource: .menuBarGlyph))
            .accessibilityLabel(status.accessibilityLabel)
            // Every launch by the user shows the main window. With macOS set to
            // reopen windows, Svalbard launched without one after it had quit
            // without one, whatever the scene's launch and restoration
            // behaviour (seen on macOS 27.3; unverified as a guarantee). This
            // is the one view that is there from launch.
            .task {
                AppDelegate.openMainWindow = { openWindow(id: SvalbardApp.mainWindowID) }
                let opening = await Launch.start()
                AppDelegate.shared?.startOperations()
                switch opening {
                case .mainWindow:
                    openWindow(id: SvalbardApp.mainWindowID)
                case .settings:
                    // To where the user changed "Start at login".
                    settingsTab = .general
                    NSApp.comeToFront()
                    openSettings()
                case .nothing:
                    break
                }
            }
    }
}

extension NSImage {
    /// Not a template image, since the system ignores a template's colours
    /// (https://developer.apple.com/documentation/appkit/nsimage/istemplate).
    /// The label colour is read when the image is drawn, so it can follow the
    /// menu bar; seen in a dark one on macOS 27.3, unverified in a light one.
    static let menuBarGlyphWithDot: NSImage = {
        let glyph = NSImage(resource: .menuBarGlyph)
        return NSImage(size: glyph.size, flipped: false) { bounds in
            glyph.draw(in: bounds)
            NSColor.labelColor.set()
            bounds.fill(using: .sourceIn)

            let dot = NSRect(x: bounds.maxX - 8, y: bounds.maxY - 8, width: 8, height: 8)
            // A gap, so the dot stays apart from the glyph without colour.
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
    }()
}
