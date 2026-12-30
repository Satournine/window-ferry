import AppKit
import ScreenCaptureKit

/// Small pictures of windows for the Dock. Held in memory only; the last one stands in once a window is minimized.
@MainActor
final class WindowPreviews: ObservableObject {
    @Published var images: [WindowID: CGImage] = [:]
    static let size = CGSize(width: 168, height: 100)
    private var ready: (@MainActor () -> Void)?
    private var round = 0
    /// Windows whose stored picture is from an earlier hover.
    private var stale: Set<WindowID> = []

    /// Checks without prompting. Single-window screenshots need macOS 14.
    static var allowed: Bool {
        guard #available(macOS 14, *) else { return false }
        return CGPreflightScreenCaptureAccess()
    }

    /// A real capture request also lists the app under Screen Recording, which the permission call alone may not.
    static func register() {
        if #available(macOS 14, *) { Task { _ = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) } }
    }

    /// Calls `ready` once the new pictures are in, or after 0.3 s without the missing ones, so an old picture is never swapped in view.
    func refresh(_ windows: [ManagedWindow], ready: @escaping @MainActor () -> Void) {
        let open = Set(windows.map(\.id)), pids = Set(windows.map(\.id.pid))
        images = images.filter { id, _ in
            open.contains(id) || (!pids.contains(id.pid) && NSRunningApplication(processIdentifier: id.pid) != nil)
        }
        round += 1
        self.ready = ready
        stale = Set(windows.filter { $0.minimized != true }.map(\.id))
        let current = round
        guard #available(macOS 14, *) else { finish(current, late: false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { self.finish(current, late: true) } }
        Task { await capture(windows, pids); finish(current, late: false) }
    }

    private func finish(_ finished: Int, late: Bool) {
        guard finished == round, let ready else { return }
        self.ready = nil
        if late { images = images.filter { !stale.contains($0.key) } }
        ready()
    }

    private func store(_ image: CGImage, for id: WindowID) {
        images[id] = image
        stale.remove(id)
    }

    @available(macOS 14, *)
    private func capture(_ windows: [ManagedWindow], _ pids: Set<pid_t>) async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return }
        let candidates = content.windows.filter { $0.owningApplication.map { pids.contains($0.processID) } ?? false }
        let pairs = Self.match(windows, candidates.map { ($0.owningApplication?.processID ?? 0, $0.frame, $0.title ?? "") })
        let tasks = pairs.map { id, index in
            let window = candidates[index]
            return Task { @MainActor in
                guard window.frame.width >= 1, window.frame.height >= 1 else { return }
                let scale = min(Self.size.width / window.frame.width, Self.size.height / window.frame.height) * 2  // Retina pixels.
                let configuration = SCStreamConfiguration()
                configuration.width = max(1, Int(window.frame.width * scale))
                configuration.height = max(1, Int(window.frame.height * scale))
                configuration.showsCursor = false
                configuration.ignoreShadowsSingleWindow = true
                let filter = SCContentFilter(desktopIndependentWindow: window)
                if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { self.store(image, for: id) }
            }
        }
        for task in tasks { await task.value }
    }

    /// Accessibility and screen capture share no public window identifier, so pair them by app, frame, and title.
    /// Maximized windows share a frame: without a title match, only an unambiguous frame counts. No picture beats a wrong one.
    nonisolated static func match(_ windows: [ManagedWindow], _ candidates: [(pid: pid_t, frame: CGRect, title: String)]) -> [(WindowID, Int)] {
        var free = Set(candidates.indices), pairs: [(WindowID, Int)] = [], rest: [ManagedWindow] = []
        func sameFrame(_ window: ManagedWindow) -> [Int] {
            guard let a = window.frame, window.minimized != true else { return [] }
            return free.sorted().filter {
                let b = candidates[$0].frame
                return candidates[$0].pid == window.id.pid && abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2
                    && abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
            }
        }
        for window in windows {
            if let index = sameFrame(window).first(where: { candidates[$0].title == window.title }) { free.remove(index); pairs.append((window.id, index)) }
            else { rest.append(window) }
        }
        for window in rest {
            let options = sameFrame(window)
            // Two unmatched windows on one frame are just as ambiguous as two candidates.
            guard options.count == 1, !rest.contains(where: { $0.id != window.id && sameFrame($0) == options }) else { continue }
            pairs.append((window.id, options[0]))
        }
        return pairs
    }
}
