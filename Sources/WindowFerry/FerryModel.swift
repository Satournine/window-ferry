import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI
import FerryCore

/// What pointing at an app’s Dock icon does. Off until the user asks for it: this app is first a window mover.
enum DockMode: String { case off, names, previews }

@MainActor
final class FerryModel: ObservableObject {
    @Published var displays: [Display] = []
    @Published var windows: [ManagedWindow] = []
    /// Unavailable right now. `savedIgnored` holds the user's choices, including disconnected displays.
    @Published var ignored: Set<String> = []
    @Published var hereID: String?
    @Published var trusted = false
    @Published var loading = false
    @Published var moving = false
    @Published private(set) var status = Status(text: "Click a window to open it, or move it to another display.")
    @Published var unavailableApps: [String] = []
    @Published var collapsed: Set<String> = []
    @Published private(set) var launchAtLogin = false
    @Published private(set) var launchAtLoginNote: String?
    @Published var shortcuts: [ShortcutAction: Shortcut] = [:]
    @Published var shortcutErrors: [ShortcutAction: String] = [:]
    @Published var routingEnabled: Bool {
        didSet { defaults.set(routingEnabled, forKey: "routingEnabled"); configure() }
    }
    @Published var dockMode: DockMode {
        didSet {
            defaults.set(dockMode.rawValue, forKey: "dockMode"); configure()
            updateCapture()
            askForCapture()
        }
    }
    @Published private(set) var canCapture = WindowPreviews.allowed
    struct Status: Equatable { let text: String; var isProblem = false }
    var showSettings: (() -> Void)?
    var openMenu: (() -> Void)?
    var closeMenu: (() -> Void)?
    private var savedIgnored: Set<String>
    private var preferredID: String?
    private let defaults = UserDefaults.standard
    private let service = WindowService()
    private let hotKeys = HotKeys()
    let dock = DockWatcher()
    private var timer: Timer?
    private var notifications: [NSObjectProtocol] = []
    private var scanning = false
    private var reopenWhenTrusted = false
    private var menuVisible = false
    private var icons: [pid_t: NSImage] = [:]
    private var prompted = false
    /// Shortcuts pressed while a move was still settling.
    private var queuedShortcuts: [ShortcutAction] = []

    var here: Display? { displays.first { $0.id == hereID } }

    init() {
        savedIgnored = Set(UserDefaults.standard.stringArray(forKey: "ignoredDisplays") ?? [])
        routingEnabled = UserDefaults.standard.object(forKey: "routingEnabled") as? Bool ?? true
        dockMode = UserDefaults.standard.string(forKey: "dockMode").flatMap(DockMode.init) ?? .off
        for action in ShortcutAction.allCases {
            let key = "shortcut.\(action.rawValue)"
            if let data = defaults.data(forKey: key), let stored = try? JSONDecoder().decode(Shortcut.self, from: data) { shortcuts[action] = stored }
            else if !defaults.bool(forKey: "disabled.\(action.rawValue)") { shortcuts[action] = action.defaultShortcut }
        }
        hotKeys.onAction = { [weak self] in self?.handleShortcut($0) }
        shortcutErrors = hotKeys.register(shortcuts)
        service.onAutomaticResult = { [weak self] message in
            self?.report(message)
            self?.refreshIfVisible()
        }
        updateDisplays()
        trusted = AXIsProcessTrusted()
        if !trusted { status = Status(text: "Turn on Accessibility access to get started.") }
        else { askForCapture() }
        updateLaunchAtLogin()
        configure()
        observe(.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in
            self?.updateDisplays(); self?.configure(); self?.refreshIfVisible()
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observe(workspace, name) { [weak self] in
                self?.icons = [:]; self?.updateTrust(); self?.configure(); self?.refreshIfVisible()
            }
        }
        observe(workspace, NSWorkspace.activeSpaceDidChangeNotification) { [weak self] in self?.service.spaceChanged() }
        // Returning from System Settings is when the permission or login item is most likely to have changed.
        observe(.default, NSApplication.didBecomeActiveNotification) { [weak self] in
            self?.updateTrust(); self?.updateLaunchAtLogin(); self?.updateCapture()
        }
    }

    /// Delivered on the main queue, which the compiler can't see from the notification API.
    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping @MainActor @Sendable () -> Void) {
        notifications.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { action() } })
    }

    private var routing: Bool { routingEnabled && !ignored.isEmpty }

    /// Polls only while there is something to watch: an open panel or missing permission (1 s), or routing (4 s).
    private func updateTimer() {
        let interval: TimeInterval? = menuVisible || !trusted ? 1 : routing ? 4 : nil
        guard interval != timer?.timeInterval else { return }
        timer?.invalidate()
        timer = interval.map { Timer.scheduledTimer(withTimeInterval: $0, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.heartbeat() } } }
        timer?.tolerance = (interval ?? 0) * 0.3
    }

    private func heartbeat() {
        updateTrust()
        guard trusted else { return }
        configure()
        // Full inventory only while the panel is visible; routing alone needs a cheap discovery poll.
        if menuVisible { refresh() } else { service.poll() }
    }

    private func updateTrust() {
        let current = AXIsProcessTrusted()
        guard current != trusted else { return }
        trusted = current
        if current { report("Accessibility is on. Your windows are ready."); askForCapture() }
        else {
            windows = []; unavailableApps = []
            report("Accessibility access is off. Window control is paused.", isProblem: true)
        }
        configure()
        if current && reopenWhenTrusted { reopenWhenTrusted = false; openMenu?() }
    }

    private func report(_ text: String, isProblem: Bool = false) {
        status = Status(text: text, isProblem: isProblem)
        announce(text, priority: .high)
    }
    /// Spoken by VoiceOver while the panel is open.
    func announce(_ text: String, priority: NSAccessibilityPriorityLevel = .medium) {
        guard menuVisible else { return }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: priority.rawValue])
    }

    private func updateDisplays() {
        displays = Displays.snapshot()
        updateIgnored()
        if !displays.contains(where: { $0.id == hereID }) { hereID = nil }
    }

    /// At least one connected display always stays available, without forgetting what the user chose.
    private func updateIgnored() {
        let next = Geometry.effectiveIgnored(saved: savedIgnored, displays: displays, fallback: Displays.pointerID(in: displays))
        guard next != ignored else { return }
        ignored = next
        if next != savedIgnored { report("Every connected display was marked unavailable, so one stays available for now.") }
    }

    func menuOpened(at point: NSPoint) {
        menuVisible = true
        updateDisplays()
        hereID = Displays.id(at: point, in: displays) ?? Geometry.destination(displays: displays, ignored: ignored, pointer: nil, preferred: preferredID)?.id
        if let hereID, !ignored.contains(hereID) { preferredID = hereID }
        reopenWhenTrusted = false
        updateTrust()
        configure(); refresh()
    }
    func menuClosed() { menuVisible = false; updateTimer() }

    private func configure() {
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier > 0 && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
        }.map { AppRecord(pid: $0.processIdentifier, name: $0.localizedName ?? "App") }
        let config = RoutingConfiguration(displays: displays, ignored: ignored, preferred: preferredID, enabled: routingEnabled)
        service.configure(apps: apps, configuration: config)
        dock.setActive(trusted && dockMode != .off)
        updateTimer()
    }

    func refresh() {
        updateTrust()
        guard trusted, !scanning else { return }
        scanning = true
        // Only a first load is worth showing; publishing every background scan would re-render the panel twice a second.
        if windows.isEmpty { loading = true }
        service.scan { [weak self] result in
            guard let self else { return }
            self.scanning = false
            if self.loading { self.loading = false }
            guard self.trusted else { return }
            let sorted = result.windows.sorted {
                if $0.app != $1.app { return $0.app.localizedStandardCompare($1.app) == .orderedAscending }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
            // Publishing only real changes keeps the once-a-second refresh from re-rendering the panel.
            if sorted != self.windows { self.windows = sorted }
            if result.unavailableApps != self.unavailableApps { self.unavailableApps = result.unavailableApps }
        }
    }
    private func refreshIfVisible() { if menuVisible { refresh() } }

    func icon(for pid: pid_t) -> NSImage? {
        if let icon = icons[pid] { return icon }
        let icon = NSRunningApplication(processIdentifier: pid)?.icon
        icons[pid] = icon
        return icon
    }

    func toggleIgnored(_ display: Display) {
        if ignored.contains(display.id) { savedIgnored.remove(display.id) }
        else {
            guard displays.contains(where: { $0.id != display.id && !ignored.contains($0.id) }) else {
                report("Keep at least one connected display available.", isProblem: true); return
            }
            savedIgnored.insert(display.id)
        }
        defaults.set(Array(savedIgnored), forKey: "ignoredDisplays")
        updateIgnored(); configure()
        report(ignored.contains(display.id)
            ? "\(display.name) is unavailable. " + (routingEnabled ? "New windows will be routed when possible. " : "") + "Existing windows stay until you move them."
            : "\(display.name) is available again. Moved windows stay where they are.")
        refresh()
    }

    func canMove(to display: Display) -> Bool {
        trusted && !moving && !ignored.contains(display.id) && displays.contains(where: { $0.id == display.id })
    }
    func destinationLabel(_ display: Display) -> String {
        let index = displays.firstIndex(where: { $0.id == display.id }).map { $0 + 1 } ?? 0
        return "\(index). \(display.name)" + (display.id == hereID ? " (This Display)" : "")
            + (ignored.contains(display.id) ? " — Unavailable" : "")
    }
    func dockWindows(of app: String, completion: @escaping @MainActor @Sendable ([ManagedWindow]) -> Void) {
        // Resolved because Safari, for one, runs from behind a symlink. Never our own pid: AX calls to ourselves would touch AppKit off the main thread.
        let pids = NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != getpid() && $0.bundleURL?.resolvingSymlinksInPath().path == app
        }.map(\.processIdentifier)
        service.windows(of: pids, completion: completion)
    }
    /// The panel closes once the window is up; on failure it stays open to show why.
    func focus(_ window: ManagedWindow) {
        guard !moving else { return }
        service.focus(window.id) { [weak self] outcome in
            guard let self else { return }
            if outcome.succeeded { self.closeMenu?() } else if !self.menuVisible { NSSound.beep() }
            self.report(outcome.message, isProblem: !outcome.succeeded)
        }
    }
    func move(_ window: ManagedWindow, to display: Display) {
        guard canMove(to: display), window.restriction == nil else { return }
        moving = true; report("Moving window to \(display.name)…")
        configure()
        service.move(window.id, targetID: display.id, restore: window.minimized == true) { [weak self] in self?.completed($0) }
    }
    func moveAll(from source: Display, to target: Display) {
        guard source.id != target.id, canMove(to: target) else { return }
        moving = true; report("Moving windows to \(target.name)…")
        configure()
        service.moveAll(from: source.id, to: target.id) { [weak self] in self?.completed($0) }
    }
    private func completed(_ outcome: MoveOutcome) {
        moving = false
        report(outcome.message, isProblem: !outcome.succeeded)
        // A shortcut has no visible status, so a refused move must at least be audible.
        if !outcome.succeeded && !menuVisible { NSSound.beep() }
        refreshIfVisible()
        if !outcome.succeeded { queuedShortcuts = [] }
        else if !queuedShortcuts.isEmpty { handleShortcut(queuedShortcuts.removeFirst()) }
    }

    func requestAccessibility() {
        closeMenu?()
        reopenWhenTrusted = true
        report("Turn on Window Ferry in Privacy & Security → Accessibility.")
        // The system prompt registers the app and offers its own Open System Settings button.
        // macOS may not show it again, so later requests open Settings directly.
        guard prompted else {
            prompted = true
            // The value of kAXTrustedCheckOptionPrompt, a global variable Swift can't prove safe to read.
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            return
        }
        openAccessibilitySettings()
    }
    func checkAccessibility() {
        updateTrust()
        if trusted { refresh() }
        else { report("Still off. If the switch already looks on, remove Window Ferry with −, then add it again.", isProblem: true) }
    }
    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(url) }
    }

    private func updateCapture() {
        let current = WindowPreviews.allowed
        if canCapture != current { canCapture = current }
    }
    /// Lets macOS ask when previews are on but not allowed, as after an update. It stays quiet once the user has answered.
    func askForCapture() {
        guard dockMode == .previews, !canCapture else { return }
        defaults.set(true, forKey: "askedToCapture")
        _ = CGRequestScreenCaptureAccess()
        WindowPreviews.register()
        updateCapture()
    }
    /// macOS asks only once, so a second request also opens its settings page.
    func requestCapture() {
        let asked = defaults.bool(forKey: "askedToCapture")
        askForCapture()
        if asked, !canCapture, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
    }

    private func updateLaunchAtLogin() {
        let state = SMAppService.mainApp.status
        if launchAtLogin != (state == .enabled) { launchAtLogin = state == .enabled }
        let note = state == .requiresApproval ? "Allow Window Ferry in System Settings → General → Login Items." : nil
        if launchAtLoginNote != note { launchAtLoginNote = note }
    }
    func setLaunchAtLogin(_ on: Bool) {
        var failure: String?
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { failure = error.localizedDescription }
        updateLaunchAtLogin()
        if launchAtLogin != on && launchAtLoginNote == nil { launchAtLoginNote = failure }
    }

    func recording(_ recording: Bool) {
        if recording { hotKeys.unregister() } else { shortcutErrors = hotKeys.register(shortcuts) }
    }
    func setShortcut(_ action: ShortcutAction, _ shortcut: Shortcut?) {
        if let shortcut, shortcuts.contains(where: { $0.key != action && $0.value.sameKeys(as: shortcut) }) {
            shortcutErrors[action] = "Already assigned to another Window Ferry action."; return
        }
        shortcuts[action] = shortcut
        defaults.set(shortcut == nil, forKey: "disabled.\(action.rawValue)")
        if let shortcut { defaults.set(try? JSONEncoder().encode(shortcut), forKey: "shortcut.\(action.rawValue)") }
        else { defaults.removeObject(forKey: "shortcut.\(action.rawValue)") }
        shortcutErrors = hotKeys.register(shortcuts)
    }
    func resetShortcuts() {
        for action in ShortcutAction.allCases { setShortcut(action, nil) }
        for action in ShortcutAction.allCases { setShortcut(action, action.defaultShortcut) }
    }
    private func handleShortcut(_ action: ShortcutAction) {
        if action == .openPanel { menuVisible ? closeMenu?() : openMenu?(); return }
        guard !moving else { queuedShortcuts.append(action); return }
        updateTrust()
        guard trusted else { openMenu?(); return }  // The panel explains how to turn access on.
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        configure()
        let target = Displays.pointerID(in: displays)
        moving = true
        service.moveFocused(pid: pid, direction: action == .bringHere ? nil : action == .previous ? -1 : 1, here: target) { [weak self] result in
            self?.completed(result)
        }
    }
}
