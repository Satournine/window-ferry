import AppKit
import ApplicationServices
import FerryCore

struct AppRecord { let pid: pid_t; let name: String }
struct RoutingConfiguration {
    var displays: [Display] = []
    var ignored: Set<String> = []
    var preferred: String?
    var enabled = true
    var armed: Bool { enabled && !ignored.isEmpty }
    var destination: Display? {
        // CGEvent gives the live pointer in global top-left points, the same space as Display.frame.
        let pointer = CGEvent(source: nil).flatMap { event in displays.first { $0.frame.contains(event.location) }?.id }
        return Geometry.destination(displays: displays, ignored: ignored, pointer: pointer, preferred: preferred)
    }
}

struct ScanResult {
    var windows: [ManagedWindow]
    var unavailableApps: [String]
}

struct MoveOutcome { let message: String; let succeeded: Bool }

/// AX messaging is confined to one worker queue. The menu never waits on another app.
/// Unchecked: every stored property is used only on that queue, except `onAutomaticResult`.
final class WindowService: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.github.satournine.accessibility", qos: .userInitiated)
    private var configuration = RoutingConfiguration()
    private var apps: [pid_t: String] = [:]
    private var observers: [pid_t: AXObserver] = [:]
    private var discovery = WindowDiscovery<WindowID>()
    private var generation = 0
    private var monitoring = false
    private var failedObservers: Set<pid_t> = []
    private var baselinePending: Set<pid_t> = []
    private var quietUntil = DispatchTime.now()
    @MainActor var onAutomaticResult: ((String) -> Void)?

    func configure(apps records: [AppRecord], configuration next: RoutingConfiguration) {
        queue.async { [self] in
            let wasMonitoring = monitoring
            configuration = next
            apps = Dictionary(records.map { ($0.pid, $0.name) }, uniquingKeysWith: { first, _ in first })
            discovery.remove { apps[$0.pid] == nil }
            baselinePending = baselinePending.filter { apps[$0] != nil }
            failedObservers = failedObservers.filter { apps[$0] != nil }
            for pid in Array(observers.keys) where apps[pid] == nil { removeObserver(pid) }
            monitoring = AXIsProcessTrusted() && next.armed
            if !monitoring {
                generation += 1
                for pid in Array(observers.keys) { removeObserver(pid) }
                discovery.seed([])
                baselinePending = []
                failedObservers = []
                return
            }
            // A failed observer is not retried until its app relaunches; the fallback scan covers it.
            for pid in apps.keys where observers[pid] == nil && !failedObservers.contains(pid) { installObserver(pid) }
            if !wasMonitoring {
                // Enabling ignore is not permission to sweep existing windows.
                generation += 1
                var baseline: Set<WindowID> = []
                for pid in apps.keys {
                    guard let windows = AX.windows(pid: pid) else { baselinePending.insert(pid); continue }
                    for window in windows { baseline.insert(WindowID(pid: pid, element: window)) }
                }
                discovery.seed(baseline)
            }
        }
    }

    func scan(completion: @escaping @MainActor @Sendable (ScanResult) -> Void) {
        queue.async { [self] in
            var windows: [ManagedWindow] = [], failures: [String] = []
            if AXIsProcessTrusted() {
                for (pid, name) in apps.sorted(by: { $0.value.localizedStandardCompare($1.value) == .orderedAscending }) {
                    guard let elements = AX.windows(pid: pid) else { failures.append(name); continue }
                    discover(pid, elements)
                    for element in elements {
                        if let window = AX.inspect(WindowID(pid: pid, element: element), app: name, displays: configuration.displays) { windows.append(window) }
                    }
                }
            }
            let result = ScanResult(windows: windows, unavailableApps: failures)
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// The listable windows of one app (or several copies of it), frontmost first as the app reports them.
    func windows(of pids: [pid_t], completion: @escaping @MainActor @Sendable ([ManagedWindow]) -> Void) {
        queue.async { [self] in
            let found = pids.flatMap { pid in
                (AX.windows(pid: pid) ?? []).compactMap { AX.inspect(WindowID(pid: pid, element: $0), app: apps[pid] ?? "App", displays: configuration.displays) }
            }.filter { !$0.unsupported }
            DispatchQueue.main.async { completion(found) }
        }
    }

    /// Routing-only fallback for apps without window-created notifications: lists windows, inspects only new ones.
    func poll() { queue.async { [self] in discoverAll() } }

    /// AXWindows usually lists only the current Space, so a Space switch reveals existing windows.
    /// Absorb them as known instead of routing them.
    // ponytail: fixed 2 s quiet period; widen it if slow Space animations still leak windows through.
    func spaceChanged() {
        queue.async { [self] in
            quietUntil = .now() + 2
            discoverAll()
            queue.asyncAfter(deadline: .now() + 1.5) { [self] in discoverAll() }
        }
    }

    private func discoverAll() {
        guard monitoring else { return }
        for pid in apps.keys { if let elements = AX.windows(pid: pid) { discover(pid, elements) } }
    }

    private func discover(_ pid: pid_t, _ elements: [AXUIElement]) {
        guard monitoring else { return }
        let absorbOnly = baselinePending.remove(pid) != nil || DispatchTime.now() < quietUntil
        for element in elements {
            let id = WindowID(pid: pid, element: element)
            if discovery.insert(id) && !absorbOnly { scheduleRouting(id) }
        }
    }

    private func installObserver(_ pid: pid_t) {
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, _, context in
            guard let context else { return }
            let service = Unmanaged<WindowService>.fromOpaque(context).takeUnretainedValue()
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success else { return }
            let id = WindowID(pid: pid, element: element)
            service.queue.async {
                guard service.monitoring, service.discovery.insert(id), !service.baselinePending.contains(pid) else { return }
                service.scheduleRouting(id)
            }
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { failedObservers.insert(pid); return }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.2)
        let result = AXObserverAddNotification(observer, application, kAXWindowCreatedNotification as CFString,
                                               Unmanaged.passUnretained(self).toOpaque())
        guard result == .success else { failedObservers.insert(pid); return }
        observers[pid] = observer
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    private func removeObserver(_ pid: pid_t) {
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    private func scheduleRouting(_ id: WindowID) {
        attemptRouting(id, generation: generation, attempt: 0)
    }

    private func attemptRouting(_ id: WindowID, generation expected: Int, attempt: Int) {
        let delays = [0.25, 0.65, 1.1]
        queue.asyncAfter(deadline: .now() + delays[attempt]) { [self] in
            guard expected == generation, monitoring, AXIsProcessTrusted(), let name = apps[id.pid] else { return }
            guard let window = AX.inspect(id, app: name, displays: configuration.displays),
                  let sourceID = window.displayID else {
                if attempt < 2 { attemptRouting(id, generation: expected, attempt: attempt + 1) }
                return
            }
            // A window may get its final position after creation; retry briefly, never chase it indefinitely.
            guard configuration.ignored.contains(sourceID) else {
                if attempt < 2 { attemptRouting(id, generation: expected, attempt: attempt + 1) }
                return
            }
            guard window.restriction == nil, window.minimized == false, let target = configuration.destination else { return }
            performMove(id, targetID: target.id, restore: false) { [weak self] result in
                // This completion runs on the worker queue; successful routing never takes focus.
                switch result {
                case .success: self?.announce("Routed a new \(name) window to \(target.name).")
                case .failure(let error): self?.announce("Couldn’t route a new \(name) window: \(error.localizedDescription)")
                }
            }
        }
    }

    private func announce(_ message: String) {
        DispatchQueue.main.async { [weak self] in self?.onAutomaticResult?(message) }
    }

    private struct MoveError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
    /// A window whose new position was accepted by its app but not yet confirmed.
    private struct Placement { let id: WindowID; let targetID: String; let origin: CGPoint }

    private func finish(_ message: String, succeeded: Bool = false, _ completion: @escaping @MainActor @Sendable (MoveOutcome) -> Void) {
        DispatchQueue.main.async { completion(MoveOutcome(message: message, succeeded: succeeded)) }
    }

    private func finish(_ result: Result<Bool, Error>, targetID: String, _ completion: @escaping @MainActor @Sendable (MoveOutcome) -> Void) {
        switch result {
        case .success(let oversized):
            let name = configuration.displays.first { $0.id == targetID }?.name ?? "the selected display"
            finish(oversized ? "Moved the title bar to \(name); the app’s minimum size exceeds that display." : "Moved window to \(name).",
                   succeeded: true, completion)
        case .failure(let error): finish(error.localizedDescription, completion)
        }
    }

    /// Menu moves leave the user's focus alone so the Ferry panel remains usable.
    func move(_ id: WindowID, targetID: String, restore: Bool, completion: @escaping @MainActor @Sendable (MoveOutcome) -> Void) {
        queue.async { [self] in
            performMove(id, targetID: targetID, restore: restore) { [self] in finish($0, targetID: targetID, completion) }
        }
    }

    func moveAll(from sourceID: String, to targetID: String, completion: @escaping @MainActor @Sendable (MoveOutcome) -> Void) {
        queue.async { [self] in
            guard AXIsProcessTrusted() else { finish("Enable Accessibility to move windows.", completion); return }
            var placed: [Placement] = []
            var skipped = 0, failed = 0, unreadable = 0
            for (pid, name) in apps {
                guard let elements = AX.windows(pid: pid) else { unreadable += 1; continue }
                for element in elements {
                    let id = WindowID(pid: pid, element: element)
                    guard let window = AX.inspect(id, app: name, displays: configuration.displays), window.displayID == sourceID else { continue }
                    guard window.ready else { skipped += 1; continue }
                    do { placed.append(try place(id, on: targetID)) } catch { failed += 1 }
                }
            }
            confirm(placed) { [self, placed, skipped, failed, unreadable] unconfirmed in
                let failed = failed + unconfirmed
                let moved = placed.count - unconfirmed
                let name = configuration.displays.first { $0.id == targetID }?.name ?? "the selected display"
                var parts = ["Moved \(moved) \(moved == 1 ? "window" : "windows") to \(name)"]
                if skipped > 0 { parts.append("\(skipped) skipped") }
                if failed > 0 { parts.append("\(failed) failed") }
                if unreadable > 0 { parts.append("\(unreadable) \(unreadable == 1 ? "app" : "apps") unreadable") }
                finish(parts.joined(separator: " · "), succeeded: failed == 0, completion)
            }
        }
    }

    /// Brings one exact window forward on the display it is already on, restoring it first if minimized.
    func focus(_ id: WindowID, completion: @escaping @MainActor @Sendable (MoveOutcome) -> Void) {
        queue.async { [self] in
            guard AXIsProcessTrusted() else { finish("Enable Accessibility to open windows.", completion); return }
            if AX.value(id.element, kAXMinimizedAttribute) as? Bool == true {
                let restored = AXUIElementSetAttributeValue(id.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                guard restored == .success else { finish(AX.errorText(restored), completion); return }
            }
            // Pick the window inside its app before activating, so the app's previous window doesn't come forward instead.
            let main = AXUIElementSetAttributeValue(id.element, kAXMainAttribute as CFString, kCFBooleanTrue)
            let raised = AXUIElementPerformAction(id.element, kAXRaiseAction as CFString)
            guard main == .success || raised == .success else { finish(AX.errorText(raised), completion); return }
            let application = AXUIElementCreateApplication(id.pid)
            AXUIElementSetMessagingTimeout(application, 0.2)
            _ = AXUIElementSetAttributeValue(application, kAXHiddenAttribute as CFString, kCFBooleanFalse)
            // macOS 14+ may ignore activate() from an app that isn't active itself, as the panel's never is; AX is not limited that way.
            if AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue) != .success {
                NSRunningApplication(processIdentifier: id.pid)?.activate(options: [])
            }
            finish("Opened \(apps[id.pid] ?? "window").", succeeded: true, completion)
        }
    }

    /// Confirms a whole batch after one shared wait, giving slow apps a second chance. Reports how many never settled.
    private func confirm(_ pending: [Placement], retry: Bool = true, completion: @escaping @Sendable (Int) -> Void) {
        queue.asyncAfter(deadline: .now() + (retry ? 0.2 : 0.5)) { [self] in
            let unsettled = pending.filter { placement in
                do { _ = try verify(placement); return false } catch { return true }
            }
            if retry && !unsettled.isEmpty { confirm(unsettled, retry: false, completion: completion) }
            else { completion(unsettled.count) }
        }
    }

    /// `direction` picks the previous or next display; nil brings the window to `here`.
    func moveFocused(pid: pid_t?, direction: Int?, here: String?, completion: @escaping @MainActor @Sendable (MoveOutcome) -> Void) {
        queue.async { [self] in
            guard AXIsProcessTrusted() else { finish("Enable Accessibility to use window shortcuts.", completion); return }
            guard let pid else { finish("No foreground app window.", completion); return }
            // AX calls to our own process run in place, and AppKit traps when a window moves off the main thread.
            guard pid != getpid() else { finish("Window Ferry can’t move its own windows.", completion); return }
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, 0.2)
            guard let element = AX.element(application, kAXFocusedWindowAttribute) else {
                finish("The foreground app exposes no focused window.", completion); return
            }
            let id = WindowID(pid: pid, element: element)
            var target = here
            if let direction {
                target = AX.inspect(id, app: apps[pid] ?? "App", displays: configuration.displays)?.displayID.flatMap {
                    Geometry.adjacent(to: $0, direction: direction, displays: configuration.displays, ignored: configuration.ignored)?.id
                }
            }
            guard let target else { finish("No available destination display.", completion); return }
            performMove(id, targetID: target, restore: false) { [self] result in
                // The app is already frontmost; raising keeps the moved window above others on the new display.
                if case .success = result { _ = AXUIElementPerformAction(element, kAXRaiseAction as CFString) }
                finish(result, targetID: target, completion)
            }
        }
    }

    /// Restores if asked, places, then confirms. Success carries whether the window is larger than the display.
    private func performMove(_ id: WindowID, targetID: String, restore: Bool, completion: @escaping @Sendable (Result<Bool, Error>) -> Void) {
        do {
            if restore, try check(id, targetID).window.minimized == true {
                let result = AXUIElementSetAttributeValue(id.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                guard result == .success else { throw MoveError(AX.errorText(result)) }
                waitUntilRestored(id) { [self] in performMove(id, targetID: targetID, restore: false, completion: completion) }
                return
            }
            let placement = try place(id, on: targetID)
            queue.asyncAfter(deadline: .now() + 0.18) { [self] in completion(Result { try verify(placement) }) }
        } catch { completion(.failure(error)) }
    }

    /// Restore animations vary in length, so poll (up to 1.5 s) instead of assuming one fixed delay.
    private func waitUntilRestored(_ id: WindowID, attempts: Int = 6, then: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: .now() + 0.25) { [self] in
            if attempts > 1, AX.value(id.element, kAXMinimizedAttribute) as? Bool == true { waitUntilRestored(id, attempts: attempts - 1, then: then) }
            else { then() }
        }
    }

    private func check(_ id: WindowID, _ targetID: String) throws -> (window: ManagedWindow, target: Display) {
        guard AXIsProcessTrusted() else { throw MoveError("Enable Accessibility to move windows.") }
        guard let target = configuration.displays.first(where: { $0.id == targetID }), !configuration.ignored.contains(targetID) else {
            throw MoveError("The destination display is disconnected or unavailable.")
        }
        guard let window = AX.inspect(id, app: apps[id.pid] ?? "App", displays: configuration.displays) else {
            throw MoveError("That window is no longer available.")
        }
        if let reason = window.restriction { throw MoveError(reason) }
        return (window, target)
    }

    private func place(_ id: WindowID, on targetID: String) throws -> Placement {
        let (window, target) = try check(id, targetID)
        guard window.minimized != true else { throw MoveError("That window is minimized. Use Restore & Move in the Window Ferry panel.") }
        guard let frame = window.frame else { throw MoveError("Window position unavailable.") }
        let source = configuration.displays.first { $0.id == window.displayID }
        let desired = Geometry.relocated(frame, from: source, to: target, resizable: AX.settable(id.element, kAXSizeAttribute))
        var actual = frame
        if desired.size != frame.size {
            var size = desired.size
            // Apps can impose a minimum size. Continue to move the title bar even if resize is refused.
            _ = AXUIElementSetAttributeValue(id.element, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
            actual = AX.frame(id.element) ?? frame
        }
        // Recalculate after resize so an app's actual minimum size is respected when positioning it.
        var point = Geometry.relocated(actual, from: source, to: target, resizable: false).origin
        let result = AXUIElementSetAttributeValue(id.element, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &point)!)
        guard result == .success else { throw MoveError(AX.errorText(result)) }
        return Placement(id: id, targetID: targetID, origin: point)
    }

    /// Re-reads the position. Returns whether the window is larger than the display's usable area.
    private func verify(_ placement: Placement) throws -> Bool {
        guard let target = configuration.displays.first(where: { $0.id == placement.targetID }),
              !configuration.ignored.contains(target.id) else { throw MoveError("Display configuration changed during the move.") }
        guard let frame = AX.frame(placement.id.element), Geometry.display(for: frame, in: configuration.displays)?.id == target.id,
              abs(frame.minX - placement.origin.x) < 8, abs(frame.minY - placement.origin.y) < 8 else {
            throw MoveError("The app did not keep the requested position. It may manage its own layout or be in another Space.")
        }
        return frame.width > target.usable.width + 2 || frame.height > target.usable.height + 2
    }
}
