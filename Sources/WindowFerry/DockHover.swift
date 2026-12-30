import AppKit
import ApplicationServices
import Combine
import SwiftUI
import FerryCore

/// The app icon under the pointer in the Dock. `frame` is in AX global points.
struct DockIcon { let app: String; let frame: CGRect; let vertical: Bool }

/// Listens for the Dock's own selection changes, so hovering costs nothing while the pointer is elsewhere.
/// Uses its own queue: a hung app can hold up the window service, but not this.
/// Unchecked: every stored property is used only on that queue, except `onHover`.
final class DockWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.github.satournine.dock", qos: .userInitiated)
    private var active = false
    private var observer: AXObserver?
    private var list: AXUIElement?
    private var exit: DispatchSourceProcess?
    /// Carries when the Dock signalled, since reading the icon takes a moment.
    @MainActor var onHover: ((DockIcon?, Date) -> Void)?

    func setActive(_ next: Bool) {
        queue.async { [self] in
            guard next != active else { return }
            active = next
            if next { start() } else { stop() }
        }
    }

    /// The icon under the pointer right now; the Dock may still be sliding in or magnifying when the hover starts.
    func current(_ completion: @escaping @MainActor @Sendable (DockIcon?) -> Void) {
        queue.async { [self] in
            let icon = read()
            DispatchQueue.main.async { completion(icon) }
        }
    }

    private func start() {
        guard active, observer == nil else { return }
        guard connect() else {
            // The Dock may still be launching.
            queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.start() }
            return
        }
    }

    private func connect() -> Bool {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier else { return false }
        let dock = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(dock, 0.2)
        let children = AX.value(dock, kAXChildrenAttribute) as? [AXUIElement] ?? []
        guard let list = children.first(where: { AX.value($0, kAXRoleAttribute) as? String == kAXListRole }) else { return false }
        AXUIElementSetMessagingTimeout(list, 0.2)
        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, _, context in
            guard let context else { return }
            let watcher = Unmanaged<DockWatcher>.fromOpaque(context).takeUnretainedValue()
            let signalled = Date()
            watcher.current { watcher.onHover?($0, signalled) }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created,
              AXObserverAddNotification(created, list, kAXSelectedChildrenChangedNotification as CFString,
                                        Unmanaged.passUnretained(self).toOpaque()) == .success else { return false }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        observer = created
        self.list = list
        // The Dock restarts after crashes and some settings changes, which silently ends the subscription.
        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        exit.setEventHandler { [weak self] in self?.stop(); self?.start() }
        exit.resume()
        self.exit = exit
        return true
    }

    private func stop() {
        exit?.cancel(); exit = nil
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil; list = nil
        DispatchQueue.main.async { [weak self] in self?.onHover?(nil, Date()) }
    }

    private func read() -> DockIcon? {
        guard let list, let item = (AX.value(list, kAXSelectedChildrenAttribute) as? [AXUIElement])?.first else { return nil }
        AXUIElementSetMessagingTimeout(item, 0.2)
        guard AX.value(item, kAXSubroleAttribute) as? String == kAXApplicationDockItemSubrole,
              let app = AX.value(item, kAXURLAttribute) as? URL, let frame = AX.frame(item), let bar = AX.frame(list) else { return nil }
        return DockIcon(app: app.resolvingSymlinksInPath().path, frame: frame, vertical: bar.height > bar.width)
    }
}

/// A small list of one app's windows beside its Dock icon. It never takes keyboard focus.
@MainActor
final class DockListController {
    private final class ListPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
    private final class Host: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }  // The panel is never key, so every click is a first one.
    }

    private let model: FerryModel
    private let previews = WindowPreviews()
    private var forget: AnyCancellable?
    private let panel = ListPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private var pending: DispatchWorkItem?
    private var hovered: String?
    private var hoverStart = Date()
    private var shown: (app: String, zone: NSRect)?
    private var lastInside = Date()
    private var timer: Timer?

    init(model: FerryModel) {
        self.model = model
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .popUpMenu  // Above the Dock and its name label.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.title = "Window Ferry Dock List"
        forget = model.$dockMode.sink { [previews] in if $0 != .previews { previews.images = [:] } }
        model.dock.onHover = { [weak self] in self?.hover($0, at: $1) }
    }

    private func hover(_ icon: DockIcon?, at time: Date) {
        // The Dock can repeat itself. Ignoring repeats also keeps a list closed after its icon was clicked.
        guard icon?.app != hovered else { return }
        hovered = icon?.app
        hoverStart = time
        pending?.cancel()
        // Nothing hovered: the pointer may be on its way to the list, so leave closing to `track`.
        guard let app = hovered, app != shown?.app else { return }
        // Passing over the Dock shows nothing; once a list is open, its neighbours follow quickly.
        schedule(app, after: shown == nil ? 0.35 : 0.15)
    }

    private func schedule(_ app: String, after delay: TimeInterval, retry: Bool = true) {
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.load(app, retry: retry) } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func load(_ app: String, retry: Bool) {
        let start = hoverStart
        model.dock.current { [weak self] icon in
            guard let self, let icon, icon.app == app else { return }
            self.model.dockWindows(of: app) { windows in
                guard start == self.hoverStart, NSEvent.pressedMouseButtons == 0, !Self.interrupted(since: start) else { return }
                // The pointer already reached the open list; don't swap it out from under a click.
                if self.shown != nil && self.panel.frame.contains(NSEvent.mouseLocation) { return }
                // Even one window is shown, so every app with a window behaves the same.
                guard !windows.isEmpty else { self.hide(); return }
                // An auto-hiding Dock may still have been sliding in, so its icon wasn't under the pointer yet.
                if !self.show(windows, beside: icon) && retry { self.schedule(app, after: 0.25, retry: false) }
            }
        }
    }

    private func show(_ windows: [ManagedWindow], beside icon: DockIcon) -> Bool {
        let frame = Geometry.axRect(fromAppKit: icon.frame, primaryHeight: NSScreen.screens.first?.frame.height ?? 0)  // The flip is its own inverse.
        let zone = frame.insetBy(dx: -20, dy: -20)  // Covers the gap to the list and the Dock's edge.
        guard zone.contains(NSEvent.mouseLocation),
              let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) }) else { return false }
        // A long strip is harder to scan than a list, and a small display may not fit one.
        let strip = DockPreviews.size(count: windows.count, vertical: icon.vertical)
        let pictures = model.dockMode == .previews && WindowPreviews.allowed && windows.count <= 6
            && strip.width < screen.frame.width - 16 && strip.height < screen.frame.height * 0.6
        let size = pictures ? strip : CGSize(width: DockList.width, height: DockList.height(rows: windows.count))
        let target = MenuPlacement.frame(beside: frame, vertical: icon.vertical, screen: screen.frame, preferredSize: size)
        let open = { [weak self] (window: ManagedWindow) in
            self?.hide()
            self?.model.focus(window)
        }
        let host = Host(rootView: pictures
            ? AnyView(DockPreviews(previews: previews, windows: windows, vertical: icon.vertical, icon: model.icon, open: open))
            : AnyView(DockList(windows: windows, open: open)))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: target.size)
        let present = { [self] in
            panel.contentView = MenuPanelController.glass(around: host, cornerRadius: pictures ? 18 : 14)
            panel.setFrame(target, display: true)
            panel.orderFrontRegardless()
            shown = (icon.app, zone)
            lastInside = Date()
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.track() } }
        }
        guard pictures else { present(); return true }
        let start = hoverStart
        previews.refresh(windows) { [self] in
            guard start == hoverStart, model.dockMode == .previews, zone.contains(NSEvent.mouseLocation), !Self.interrupted(since: start) else { return }
            present()
        }
        return true
    }

    /// Runs only while a list is open. Following the pointer directly means a missed Dock signal can't leave the list stuck.
    private func track() {
        guard let shown else { return }
        let pointer = NSEvent.mouseLocation
        if panel.frame.insetBy(dx: -12, dy: -12).contains(pointer) { lastInside = Date(); return }
        // A click on the icon opens the app or the Dock's own menu; either way the list is in the way. Any key, Escape included, dismisses it too.
        if NSEvent.pressedMouseButtons != 0 || Self.interrupted(since: hoverStart) { hide(); return }
        if shown.zone.contains(pointer) { lastInside = Date() }
        else if Date().timeIntervalSince(lastInside) > 0.3 { hide() }
    }

    private func hide() {
        timer?.invalidate(); timer = nil
        shown = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }

    private static func interrupted(since start: Date) -> Bool {
        let elapsed = Date().timeIntervalSince(start)
        return [CGEventType.leftMouseDown, .rightMouseDown, .keyDown].contains {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < elapsed
        }
    }
}

struct DockList: View {
    static let width: CGFloat = 300
    static func height(rows: Int) -> CGFloat { CGFloat(rows) * 32 + 12 }
    let windows: [ManagedWindow]
    let open: (ManagedWindow) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(windows) { window in
                    Button { open(window) } label: {
                        HStack(spacing: 8) {
                            Text(window.title).font(.callout).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            if window.minimized == true { pill("Minimized") }
                        }.frame(height: 20)
                    }.buttonStyle(WindowRowStyle(selected: false)).accessibilityHint("Brings this window to the front")
                }
            }.padding(6)
        }
    }
}

/// One picture per window, along the Dock. Without a picture, the app icon holds its place.
struct DockPreviews: View {
    static func size(count: Int, vertical: Bool) -> CGSize {
        let card = CGSize(width: WindowPreviews.size.width + 12, height: WindowPreviews.size.height + 40), count = CGFloat(count)
        return CGSize(width: card.width * (vertical ? 1 : count) + 16, height: card.height * (vertical ? count : 1) + 16)
    }
    @ObservedObject var previews: WindowPreviews
    let windows: [ManagedWindow]
    let vertical: Bool
    let icon: @MainActor (pid_t) -> NSImage?
    let open: (ManagedWindow) -> Void

    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            ForEach(windows) { window in
                Button { open(window) } label: {
                    VStack(spacing: 6) {
                        picture(window).frame(width: WindowPreviews.size.width, height: WindowPreviews.size.height)
                        HStack(spacing: 6) {
                            Text(window.title).font(.callout).lineLimit(1)
                            if window.minimized == true { pill("Minimized") }
                        }.frame(width: WindowPreviews.size.width, height: 22)
                    }
                }.buttonStyle(WindowRowStyle(selected: false)).help(window.title)
                    .accessibilityHint("Brings this window to the front")
            }
        }.padding(8)
    }

    @ViewBuilder private func picture(_ window: ManagedWindow) -> some View {
        if let image = previews.images[window.id] {
            Image(decorative: image, scale: 2).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06))
                .overlay { if let icon = icon(window.id.pid) { Image(nsImage: icon).resizable().frame(width: 44, height: 44) } }
        }
    }
}
