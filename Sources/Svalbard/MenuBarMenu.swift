import SwiftUI

/// The menu bar extra's menu. Actions that are not built yet are disabled.
struct MenuBarMenu: View {
    let status: MenuBarStatus
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        // The headings open Svalbard, since a row without an action was drawn
        // as faint as a disabled command, whatever its style (seen on macOS
        // 27.3; unverified as a guarantee).
        if let notice = status.notice {
            Button(notice, action: openSvalbard)
            Divider()
        }
        // By position here and below, since two may read the same.
        ForEach((status.backups ?? []).enumerated(), id: \.offset) { _, backup in
            Button(backup.title, action: openSvalbard)
            ForEach(backup.details().enumerated(), id: \.offset) { _, line in Text(line) }
            Divider()
        }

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

    private var image: NSImage {
        if status.needsAttention { return .menuBarGlyphWithWarning }
        return status.isBackingUp ? .menuBarGlyphWithArrow : NSImage(resource: .menuBarGlyph)
    }

    var body: some View {
        Image(nsImage: image)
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
    /// A template image, as the plain glyph is.
    static let menuBarGlyphWithArrow: NSImage = {
        let image = menuBarGlyph(color: .black) {
            NSBezierPath(ovalIn: NSRect(x: 15.4, y: -0.6, width: 11.2, height: 11.2)).fill()
        } badge: {
            let arrow = NSBezierPath(points: [(21, 9.5), (21, 1.5)])
            arrow.append(NSBezierPath(points: [(17.6, 4.7), (21, 1.3), (24.4, 4.7)]))
            arrow.stroke(width: 1.9)
        }
        image.isTemplate = true
        return image
    }()

    /// Not a template image, since the system ignores a template's colours
    /// (https://developer.apple.com/documentation/appkit/nsimage/istemplate).
    /// The label colour is read when the image is drawn, so it can follow the
    /// menu bar; seen in a dark one on macOS 27.3, unverified in a light one.
    static let menuBarGlyphWithWarning: NSImage = {
        let triangle = NSBezierPath(points: [(20.5, 0.9), (25.4, 9.4), (15.6, 9.4)])
        triangle.close()
        return menuBarGlyph(color: .labelColor) {
            triangle.fill()
            triangle.stroke(width: 4.4)
        } badge: {
            NSColor.systemOrange.set()
            triangle.fill()
            triangle.stroke(width: 1.6)
            NSColor.white.set()
            NSBezierPath(points: [(20.5, 3.7), (20.5, 6.2)]).stroke(width: 1.5)
            NSBezierPath(points: [(20.5, 8.5), (20.5, 8.51)]).stroke(width: 1.5)
        }
    }()

    /// The glyph with a badge at its top right. Coordinates are the glyph
    /// file's, from its top left; the image is 2 points wider and 1 higher.
    ///
    /// - Parameter gap: cut from the glyph, so the badge stays apart from it
    ///   without colour.
    private static func menuBarGlyph(color: NSColor, gap: @escaping () -> Void, badge: @escaping () -> Void) -> NSImage {
        let glyph = NSImage(resource: .menuBarGlyph)
        let size = NSSize(width: glyph.size.width + 2, height: glyph.size.height + 1)
        return NSImage(size: size, flipped: true) { bounds in
            glyph.draw(
                in: NSRect(x: 0, y: 1, width: glyph.size.width, height: glyph.size.height),
                from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            color.set()
            bounds.fill(using: .sourceIn)

            let context = NSGraphicsContext.current
            context?.cgContext.translateBy(x: 0, y: 1)
            context?.compositingOperation = .clear
            gap()
            context?.compositingOperation = .sourceOver
            badge()
            return true
        }
    }
}

extension NSBezierPath {
    fileprivate convenience init(points: [(x: Double, y: Double)]) {
        self.init()
        for (index, point) in points.enumerated() {
            let point = NSPoint(x: point.x, y: point.y)
            if index == 0 { move(to: point) } else { line(to: point) }
        }
    }

    fileprivate func stroke(width: Double) {
        lineWidth = width
        lineCapStyle = .round
        lineJoinStyle = .round
        stroke()
    }
}
