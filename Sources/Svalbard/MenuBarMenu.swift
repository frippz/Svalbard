import SwiftUI

/// The menu bar extra's menu. Actions that need a backup engine are disabled
/// until there is one.
struct MenuBarMenu: View {
    let status: MenuBarStatus
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        // The headings open Svalbard, since macOS draws a row without an
        // action as faint as a disabled command, whatever its style.
        Button(status.activityTitle, action: openSvalbard)
        ForEach(status.activityDetails(), id: \.self) { Text($0) }
        Divider()

        ForEach(status.problems, id: \.title) { problem in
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
            Text(problem.detail)
            Button(problem.action) {}.disabled(true)
            Divider()
        }

        ForEach(status.waitingRestores, id: \.name) { restore in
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
            NSApp.activate()
            openSettings()
        }
        .keyboardShortcut(",")
        Divider()

        Button("Quit Svalbard") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    /// Activates the app first: it is usually in the background when this
    /// menu is used, and its window would open behind the active app's.
    private func openSvalbard() {
        NSApp.activate()
        openWindow(id: SvalbardApp.mainWindowID)
    }
}

struct MenuBarGlyph: View {
    let status: MenuBarStatus

    var body: some View {
        Image(nsImage: status.needsAttention ? .menuBarGlyphWithDot : NSImage(resource: .menuBarGlyph))
            .accessibilityLabel(status.accessibilityLabel)
    }
}

extension NSImage {
    /// Not a template image, since macOS would tint the dot too. The handler
    /// runs at drawing time, so the label colour follows the menu bar.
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
