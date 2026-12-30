import AppKit
import ApplicationServices
import FerryCore

/// An AXUIElement is an immutable reference to another process’s element, so it is safe to pass between threads.
struct WindowID: Hashable, @unchecked Sendable {
    let pid: pid_t
    let element: AXUIElement
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.pid == rhs.pid && CFEqual(lhs.element, rhs.element) }
    func hash(into hasher: inout Hasher) { hasher.combine(pid); hasher.combine(CFHash(element)) }
}

struct ManagedWindow: Identifiable, Equatable {
    let id: WindowID
    let app: String
    let title: String
    let frame: CGRect?
    let displayID: String?
    let minimized: Bool?
    let movable: Bool
    let restorable: Bool
    let screenSized: Bool

    /// Movable right now, without restoring it first.
    var ready: Bool { restriction == nil && minimized == false }

    /// Auxiliary or read-only, so not worth listing by default.
    var unsupported: Bool { !movable && !restorable && !screenSized }

    var restriction: String? {
        if frame == nil { return "Position unavailable" }
        if screenSized { return "Screen-sized / may be fullscreen — exit fullscreen or resize first" }
        if !movable && !(minimized == true && restorable) { return "App does not expose a movable window" }
        if minimized == nil { return "Window state unavailable" }
        return nil
    }
}

enum AX {
    static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    /// One round trip for several attributes. Missing ones come back as AXError values or CFNull, which fail the caller's casts.
    static func values(_ element: AXUIElement, _ names: [String]) -> [CFTypeRef]? {
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(), &result) == .success,
              let values = result as? [CFTypeRef], values.count == names.count else { return nil }
        return values
    }

    static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = value(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func settable(_ element: AXUIElement, _ name: String) -> Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &result) == .success && result.boolValue
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let p = value(element, kAXPositionAttribute), let s = value(element, kAXSizeAttribute) else { return nil }
        return frame(position: p, size: s)
    }

    private static func frame(position p: CFTypeRef, size s: CFTypeRef) -> CGRect? {
        guard CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size),
              point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: point, size: size)
    }

    static func windows(pid: pid_t) -> [AXUIElement]? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        return value(app, kAXWindowsAttribute) as? [AXUIElement]
    }

    static func inspect(_ id: WindowID, app: String, displays: [Display]) -> ManagedWindow? {
        let element = id.element
        AXUIElementSetMessagingTimeout(element, 0.2)
        guard let v = values(element, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXMinimizedAttribute,
                                       kAXPositionAttribute, kAXSizeAttribute]),
              v[0] as? String == kAXWindowRole else { return nil }
        // Include dialogs for visibility, but never detach a sheet or move an auxiliary panel automatically.
        // AppKit reports a standard window as a dialog while it is minimized; moves re-check it once restored.
        let minimized = v[3] as? Bool, subrole = v[1] as? String
        let standard = subrole == kAXStandardWindowSubrole || (minimized == true && subrole == kAXDialogSubrole)
        let rect = frame(position: v[4], size: v[5])
        let title = v[2] as? String ?? ""
        let display = rect.flatMap { Geometry.display(for: $0, in: displays) }
        return ManagedWindow(id: id, app: app, title: title.isEmpty ? "Untitled Window" : title,
                             frame: rect, displayID: display?.id, minimized: minimized,
                             movable: standard && settable(element, kAXPositionAttribute),
                             restorable: standard && settable(element, kAXMinimizedAttribute),
                             screenSized: rect.map { r in display.map { Geometry.isScreenSized(r, on: $0) } ?? false } ?? false)
    }

    static func errorText(_ error: AXError) -> String {
        switch error {
        case .apiDisabled: return "Accessibility permission is unavailable."
        case .cannotComplete: return "The app did not respond in time. Try again."
        case .invalidUIElement: return "That window has closed or changed."
        case .attributeUnsupported, .notImplemented: return "The app does not support this operation."
        default: return "The app refused the change (Accessibility error \(error.rawValue))."
        }
    }
}
