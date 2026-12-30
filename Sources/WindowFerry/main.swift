import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem!
    private var menu: MenuPanelController!
    private var dockList: DockListController!
    private var settings: NSWindow?
    private var model: FerryModel!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        guard quitOtherCopies() else { NSApp.terminate(nil); return }
        model = FerryModel()
        menu = MenuPanelController()
        dockList = DockListController(model: model)
        menu.onClose = { [weak self] in self?.model.menuClosed() }
        model.showSettings = { [weak self] in self?.showSettings() }
        model.openMenu = { [weak self] in self?.openMenu() }
        model.closeMenu = { [weak self] in self?.menu.close() }
        NSApp.mainMenu = mainMenu()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = Self.statusIcon()
            button.toolTip = "Window Ferry — bring windows to this display"
            button.target = self; button.action = #selector(toggleMenu)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        // macOS asks right away and lists the app in Settings; the panel opens by itself once access is on.
        if !model.trusted { model.requestAccessibility() }
    }

    /// Never drawn for a menu-bar app, but it supplies ⌘C/⌘V in search, ⌘W, ⌘, and ⌘Q while a Ferry window has focus.
    private func mainMenu() -> NSMenu {
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let parent = NSMenuItem(), menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            parent.submenu = menu
            return parent
        }
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        settings.allowsAutomaticKeyEquivalentLocalization = false  // Otherwise ⌘, becomes ⌘ö on a Turkish layout, for example.
        let main = NSMenu()
        main.addItem(submenu("Window Ferry", [
            settings, NSMenuItem(title: "Quit Window Ferry", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        ]))
        main.addItem(submenu("Edit", [
            NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"),
            NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"),
            NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
            NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
            NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
            NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        ]))
        main.addItem(submenu("Window", [
            NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        ]))
        return main
    }
    @objc private func openSettings() { menu.close(); showSettings() }

    /// Menu-bar glyph matching the app icon: a window riding a ferry hull over a wave.
    /// Template image, so macOS tints it for light, dark, and tinted menu bars.
    private static func statusIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.set()
            let frame = NSRect(x: 4.5, y: 1.5, width: 10, height: 7.5)
            let window = NSBezierPath(roundedRect: frame, xRadius: 1.6, yRadius: 1.6)
            window.lineWidth = 1.3
            window.stroke()
            NSGraphicsContext.saveGraphicsState()
            window.addClip()
            NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: 2.4).fill()  // title bar
            NSGraphicsContext.restoreGraphicsState()
            let hull = NSBezierPath()
            hull.move(to: NSPoint(x: 1.5, y: 10.4))
            hull.line(to: NSPoint(x: 17, y: 10.4))
            hull.curve(to: NSPoint(x: 13.6, y: 14.2), controlPoint1: NSPoint(x: 16, y: 12.6), controlPoint2: NSPoint(x: 15, y: 13.9))
            hull.line(to: NSPoint(x: 4.2, y: 14.2))
            hull.close()
            hull.fill()
            let wave = NSBezierPath()
            wave.move(to: NSPoint(x: 1, y: 16.6))
            wave.curve(to: NSPoint(x: 9, y: 16.6), controlPoint1: NSPoint(x: 3.5, y: 15.2), controlPoint2: NSPoint(x: 6.5, y: 18))
            wave.curve(to: NSPoint(x: 17, y: 16.6), controlPoint1: NSPoint(x: 11.5, y: 15.2), controlPoint2: NSPoint(x: 14.5, y: 18))
            wave.lineWidth = 1.2
            wave.lineCapStyle = .round
            wave.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Window Ferry"
        return image
    }

    /// Two running copies would fight over the same status item and shortcuts.
    private func quitOtherCopies() -> Bool {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        guard !others.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = "Window Ferry is already running"
        alert.informativeText = "Quit the other copy and continue with this one?"
        alert.addButton(withTitle: "Quit Other Copy")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        others.forEach { $0.terminate() }
        return true
    }

    @objc private func toggleMenu() {
        if menu.isShown { menu.close() }
        else if !menu.justLostFocus {
            // Keyboard and VoiceOver can press the icon while the pointer is on another display.
            let type = NSApp.currentEvent?.type
            openMenu(at: type == .leftMouseUp || type == .rightMouseUp ? NSEvent.mouseLocation : nil)
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openMenu()
        return false
    }
    /// The status item's on-screen center, or nil before the menu bar has placed it (its frame is empty then).
    private var iconCenter: NSPoint? {
        guard let frame = item.button?.window?.frame, frame.height > 0 else { return nil }
        return NSPoint(x: frame.midX, y: frame.midY)
    }

    /// A click opens at the pointer: every display's menu bar has its own copy of the icon, and the
    /// pointer says which was clicked. Other opens (launch, reopen) anchor under the status item.
    private func openMenu(at point: NSPoint? = nil) {
        guard !menu.isShown else { return }
        let anchor = point ?? iconCenter ?? NSEvent.mouseLocation
        model.menuOpened(at: anchor)
        if !menu.show(model: model, at: anchor) { model.menuClosed() }
    }

    private func showSettings() {
        if settings == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 640),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "Window Ferry Settings"
            window.contentViewController = NSHostingController(rootView: FerrySettings(model: model))
            window.isReleasedWhenClosed = false
            settings = window
        }
        if let settings, !settings.isVisible, let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) {
            let area = screen.visibleFrame
            settings.setFrameOrigin(NSPoint(x: area.midX - settings.frame.width / 2, y: area.midY - settings.frame.height / 2))
        }
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
    }
}

MainActor.assumeIsolated {
    let delegate = AppDelegate()
    NSApplication.shared.delegate = delegate
    withExtendedLifetime(delegate) { NSApplication.shared.run() }  // NSApplication holds its delegate weakly.
}
