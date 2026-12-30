import AppKit
import SwiftUI
import FerryCore

struct FerryMenu: View {
    @ObservedObject var model: FerryModel
    let size: CGSize
    @State private var query = ""
    /// Picked with the arrow keys; nil until they are used.
    @State private var selection: WindowID?
    @AppStorage("showUnsupported") private var showUnsupported = false

    /// What the panel shows, worked out once per render rather than once per row.
    private struct Listing {
        let displays: [Display]
        let windows: [ManagedWindow]
        let unknown: [ManagedWindow]
        /// Every reachable row, top to bottom.
        let order: [ManagedWindow]
        /// What Return opens: the arrow-key pick, or else the first result of a search.
        let target: ManagedWindow?
    }
    private func listing() -> Listing {
        let terms = searchTerms
        let windows = model.windows.filter { window in
            guard showUnsupported || !window.unsupported else { return false }
            let text = window.app + " " + window.title
            return terms.allSatisfy { text.localizedStandardContains($0) }
        }
        // Searching hides displays without a match, so results are never buried in empty sections.
        let displays = terms.isEmpty ? model.displays : model.displays.filter { display in windows.contains { $0.displayID == display.id } }
        let unknown = windows.filter { $0.displayID == nil }
        let order = displays.filter { !terms.isEmpty || !model.collapsed.contains($0.id) }
            .flatMap { display in windows.filter { $0.displayID == display.id } } + unknown
        return Listing(displays: displays, windows: windows, unknown: unknown, order: order,
                       target: order.first { $0.id == selection } ?? (terms.isEmpty ? nil : order.first))
    }
    private func moveSelection(_ step: Int) {
        let list = listing()
        guard !list.order.isEmpty else { return }
        let last = list.order.count - 1
        let index = list.order.firstIndex { $0.id == list.target?.id }.map { min(max($0 + step, 0), last) } ?? (step > 0 ? 0 : last)
        let window = list.order[index]
        selection = window.id
        model.announce("\(window.title), \(window.app), \(index + 1) of \(last + 1)")
    }

    private var searchTerms: [String] { query.split(whereSeparator: \.isWhitespace).map(String.init) }
    private var hiddenCount: Int { showUnsupported ? 0 : model.windows.filter(\.unsupported).count }
    private func countLabel(_ count: Int) -> String { "\(count) " + (count == 1 ? "window" : "windows") }

    var body: some View {
        let list = listing()
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 28, height: 28).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Window Ferry").font(.headline)
                        Text(model.here.map { "Opened on \($0.name)" } ?? "No display").font(.caption).foregroundStyle(.subtle)
                    }
                    Spacer()
                    circleButton("arrow.clockwise", "Refresh Windows") { model.refresh() }
                        .keyboardShortcut("r").disabled(model.moving)
                    circleButton("xmark", "Close") { model.closeMenu?() }
                }
                NativeWindowSearch(text: Binding(get: { query }, set: { query = $0; selection = nil }),
                                   onSubmit: { if let target = listing().target { model.focus(target) } },
                                   onMove: moveSelection, onCancel: { model.closeMenu?() }).frame(height: 28)
            }.padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 10)
            ScrollViewReader { proxy in ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !model.trusted { permissionCard }
                    else {
                        ForEach(list.displays) { display in displaySection(display, list) }
                        if !searchTerms.isEmpty && list.windows.isEmpty {
                            Text("No windows match “\(query)”").font(.callout).foregroundStyle(.subtle)
                                .frame(maxWidth: .infinity).padding(.vertical, 40)
                        }
                    }
                    if !list.unknown.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Display Unknown").font(.subheadline.bold())
                            ForEach(list.unknown) { windowRow($0, selected: $0.id == list.target?.id) }
                        }.padding(12).background(card, in: cardShape)
                    }
                    if model.displays.isEmpty {
                        Label("No connected display is available.", systemImage: "display.trianglebadge.exclamationmark")
                            .font(.subheadline).foregroundStyle(.subtle).padding(12)
                    }
                    if !model.unavailableApps.isEmpty {
                        Label("Couldn’t read: " + model.unavailableApps.joined(separator: ", "), systemImage: "exclamationmark.circle")
                            .font(.caption).foregroundStyle(.subtle).padding(.horizontal, 2)
                    }
                }.padding(.horizontal, 12).padding(.vertical, 4)
            }.onChange(of: selection) { if let id = $0 { proxy.scrollTo(id) } } }
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if model.status.isProblem { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Text(model.status.text).foregroundStyle(model.status.isProblem ? Color.primary : .subtle).lineLimit(2)
                }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    .help(model.status.text).accessibilityElement(children: .ignore)
                    .accessibilityLabel("Status: \(model.status.text)").accessibilityAddTraits(.isStaticText)
                HStack(spacing: 10) {
                    Menu {
                        Button("Settings…") { model.closeMenu?(); model.showSettings?() }
                        Toggle("Show Unsupported Windows", isOn: $showUnsupported)
                        Divider()
                        Button("Quit Window Ferry") { NSApp.terminate(nil) }
                    } label: { Label("Options", systemImage: "gearshape") }
                        .menuStyle(.borderlessButton).fixedSize().font(.caption)
                    if hiddenCount > 0 {
                        Button("\(hiddenCount) unsupported hidden") { showUnsupported = true }
                            .buttonStyle(.link).font(.caption)
                            .help("Show auxiliary or read-only windows that apps don’t let Window Ferry move.")
                    }
                    Spacer(minLength: 0)
                }
            }.padding(.horizontal, 16).padding(.vertical, 12)
        }.frame(width: size.width, height: size.height)
            .task(id: query) {
                // Wait for a pause in typing, so VoiceOver isn't interrupted on every letter.
                guard !searchTerms.isEmpty, (try? await Task.sleep(nanoseconds: 600_000_000)) != nil else { return }
                let list = listing()
                model.announce(list.target.map { "\(countLabel(list.order.count)). Return opens \($0.title), \($0.app)." } ?? "No windows match.")
            }
    }

    // Content sits on the panel's glass as soft tinted cards; glass is reserved for the panel and its controls.
    private var card: some ShapeStyle { Color.primary.opacity(0.06) }
    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }

    @ViewBuilder private func circleButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        let button = Button(action: action) { Image(systemName: symbol).frame(width: 16, height: 16) }
            .help(label).accessibilityLabel(label)
        if #available(macOS 26, *) { button.buttonStyle(.glass).buttonBorderShape(.circle) }
        else { button.buttonStyle(.borderless) }
    }

    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            Label("Accessibility Access Required", systemImage: "hand.raised").font(.subheadline.bold())
            Text("Window Ferry needs Accessibility access to list and move windows. Turn it on in System Settings → Privacy & Security → Accessibility.")
                .font(.subheadline).foregroundStyle(.subtle).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open System Settings…") { model.requestAccessibility() }.buttonStyle(.borderedProminent)
                Button("Check Again") { model.checkAccessibility() }
            }.controlSize(.small)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(card, in: cardShape)
    }

    private func displaySection(_ display: Display, _ list: Listing) -> some View {
        let all = model.windows.filter { $0.displayID == display.id }
        let listed = list.windows.filter { $0.displayID == display.id }
        let count = all.filter { showUnsupported || !$0.unsupported }.count
        let unavailable = model.ignored.contains(display.id)
        let index = (model.displays.firstIndex(where: { $0.id == display.id }) ?? 0) + 1
        return DisclosureGroup(isExpanded: Binding(
            get: { !searchTerms.isEmpty || !model.collapsed.contains(display.id) },
            set: { if $0 { model.collapsed.remove(display.id) } else { model.collapsed.insert(display.id) } }
        )) {
            LazyVStack(spacing: 0) {
                if unavailable {
                    Text(model.routingEnabled ? "New windows will avoid this display when possible." : "New-window routing is paused.")
                        .font(.caption).foregroundStyle(.subtle)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
                }
                if listed.isEmpty {
                    Text(model.loading ? "Loading windows…" : "No windows to move")
                        .font(.caption).foregroundStyle(.subtle).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 10)
                }
                ForEach(Array(listed.enumerated()), id: \.element.id) { item, window in
                    VStack(spacing: 0) {
                        if item > 0 { Divider().padding(.leading, 36) }
                        windowRow(window, selected: window.id == list.target?.id)
                    }
                }
            }.padding(.top, 7)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "display").font(.system(size: 15)).foregroundStyle(.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text("\(index). \(display.name)").font(.callout.weight(.semibold)).lineLimit(1).accessibilityAddTraits(.isHeader)
                        if display.id == model.hereID { pill("This Display") }
                        if unavailable { pill("Unavailable", tint: .orange) }
                    }
                    Text(searchTerms.isEmpty ? countLabel(count) : "\(listed.count) of \(countLabel(count))")
                        .font(.caption2).foregroundStyle(.subtle)
                }
                Spacer(minLength: 3)
                Menu("Move All to…") {
                    ForEach(model.displays.filter { $0.id != display.id }) { destination in
                        Button(model.destinationLabel(destination)) { model.moveAll(from: display, to: destination) }
                            .disabled(!model.canMove(to: destination))
                    }
                }.fixedSize().controlSize(.small)
                    .disabled(!searchTerms.isEmpty || !all.contains(where: \.ready) || !model.displays.contains { $0.id != display.id && model.canMove(to: $0) })
                    .help(searchTerms.isEmpty ? "Move all normal windows from this display. Minimized and fullscreen-like windows are skipped." : "Clear search before moving all windows on a display.")
                Menu {
                    Button(unavailable ? "Mark as Available" : "Mark as Unavailable") { model.toggleIgnored(display) }
                } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24).contentShape(Rectangle()) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()  // The borderless style ignores the label’s size.
                    .accessibilityLabel("Options for \(display.name)")
                    .help("Display Availability")
            }
        }.padding(12).background(card, in: cardShape)
    }

    private func windowRow(_ window: ManagedWindow, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Button { model.focus(window) } label: { windowLabel(window) }
                .buttonStyle(WindowRowStyle(selected: selected))
                .help("\(window.title)\nClick to bring this window to the front.")
                .accessibilityHint("Brings this window to the front").accessibilityAddTraits(selected ? .isSelected : [])
            moveControl(window).fixedSize().controlSize(.small)
        }.padding(.vertical, 3)
    }

    private func windowLabel(_ window: ManagedWindow) -> some View {
        HStack(spacing: 10) {
            Group {
                if let icon = model.icon(for: window.id.pid) {
                    Image(nsImage: icon).resizable()
                } else { Image(systemName: "macwindow").resizable().scaledToFit().foregroundStyle(.secondary) }
            }.frame(width: 20, height: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(window.title)
                    .font(.callout).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 5) {
                    Text(window.app).font(.caption).foregroundStyle(.subtle)
                    if window.minimized == true { pill("Minimized") }
                    if window.screenSized { pill("May Be Fullscreen") }
                    else if window.restriction != nil { pill("Can’t Be Moved") }
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// One possible destination needs one click; several get a menu.
    @ViewBuilder private func moveControl(_ window: ManagedWindow) -> some View {
        let destinations = model.displays.filter { $0.id != window.displayID || window.minimized == true }
        if destinations.count == 1, let only = destinations.first {
            let ignored = model.ignored.contains(only.id)
            Button { model.move(window, to: only) } label: {
                Text("\(window.minimized == true ? "Restore on" : "Move to") \(only.name)").lineLimit(1).frame(maxWidth: 170)
            }.disabled(window.restriction != nil || !model.canMove(to: only))
                .help(window.restriction ?? (ignored ? "\(only.name) is marked unavailable." : "Move to \(only.name)"))
                .accessibilityLabel("Move \(window.title) from \(window.app) to \(only.name)")
        } else {
            Menu(window.minimized == true ? "Restore & Move to…" : "Move to…") {
                ForEach(destinations) { destination in
                    Button(model.destinationLabel(destination)) { model.move(window, to: destination) }
                        .disabled(!model.canMove(to: destination))
                }
            }.disabled(model.moving || window.restriction != nil || destinations.isEmpty)
                .help(window.restriction ?? "Choose an available destination display.")
                .accessibilityLabel("Move \(window.title) from \(window.app) to a display")
        }
    }
}

extension ShapeStyle where Self == Color {
    /// Secondary text that stays above 4.5:1 in light mode, where the system’s `.secondary` falls short.
    static var subtle: Color { .primary.opacity(0.8) }
}

/// The tint colors only the capsule; text stays a label color so it is readable in light mode.
func pill(_ text: String, tint: Color? = nil) -> some View {
    Text(text).font(.caption2.weight(.medium)).foregroundStyle(Color.primary.opacity(tint == nil ? 0.8 : 1))
        .lineLimit(1).fixedSize()
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background((tint ?? .secondary).opacity(tint == nil ? 0.14 : 0.3), in: Capsule())
}

/// A plain list row that lights up on hover and press, like a menu item.
struct WindowRowStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration, selected: selected) }

    private struct Row: View {
        let configuration: Configuration
        let selected: Bool
        @State private var hovering = false
        @Environment(\.isFocused) private var focused
        var body: some View {
            configuration.label
                .padding(.horizontal, 6).padding(.vertical, 6)
                .background(Color.primary.opacity(configuration.isPressed ? 0.16 : hovering || selected ? 0.09 : 0),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                // The tint alone is too faint to show what the keyboard will open.
                .overlay { if selected || focused { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.65), lineWidth: 1.5) } }
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

struct FerrySettings: View {
    @ObservedObject var model: FerryModel
    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Window Ferry").font(.title3.bold())
                        Text("Version \(AppVersion.current)").foregroundStyle(.subtle)
                    }
                }
            }
            Section {
                Toggle("Open at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                if let note = model.launchAtLoginNote { problem(note) }
            } footer: {
                Text("Window Ferry must be running for shortcuts, Dock lists, and display routing to work.")
                    .font(.caption).foregroundStyle(.subtle).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                ForEach(ShortcutAction.allCases) { action in
                    LabeledContent {
                        ShortcutRecorder(name: action.title, shortcut: model.shortcuts[action], onChange: { model.setShortcut(action, $0) }, onRecording: model.recording)
                            .frame(width: 150, height: 24)
                    } label: {
                        Text(action.title)
                        if let error = model.shortcutErrors[action] { problem(error) }
                    }
                }
                Button("Restore Defaults") { model.resetShortcuts() }
            } header: { Text("Keyboard Shortcuts") } footer: {
                Text("Move shortcuts act on the focused window. Click a shortcut, then press a new combination that includes ⌃ or ⌘.")
                    .font(.caption).foregroundStyle(.subtle).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Picker("When pointing at an app’s icon", selection: $model.dockMode) {
                    Text("Do nothing").tag(DockMode.off)
                    Text("List window names").tag(DockMode.names)
                    if #available(macOS 14, *) { Text("Show window previews").tag(DockMode.previews) }
                }.pickerStyle(.radioGroup)
                if model.dockMode == .previews && !model.canCapture {
                    LabeledContent {
                        Button("Allow…") { model.requestCapture() }
                    } label: { problem("Previews need Screen Recording access. If Window Ferry isn’t listed there, click + and choose it. Until then, names are shown.") }
                }
            } header: { Text("Dock") } footer: {
                Text(model.dockMode == .off ? "Leaves the Dock exactly as macOS made it."
                     : "Works the same for every app with a window. Click one to open it."
                     + (model.dockMode == .previews ? " Pictures stay in memory and are never saved or sent." : ""))
                    .font(.caption).foregroundStyle(.subtle).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Toggle("Move new windows off unavailable displays", isOn: $model.routingEnabled)
            } header: { Text("Display Routing") } footer: {
                Text("Mark a display unavailable from its ⋯ menu in the Window Ferry panel.")
                    .font(.caption).foregroundStyle(.subtle).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                LabeledContent("Accessibility") {
                    HStack(spacing: 10) {
                        Label { Text(model.trusted ? "Allowed" : "Not Allowed") } icon: {
                            Image(systemName: model.trusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(model.trusted ? .green : .orange)
                        }
                        Button("Open Settings…") { model.trusted ? model.openAccessibilitySettings() : model.requestAccessibility() }
                    }
                }
            } header: { Text("Permissions") } footer: {
                Text("Accessibility is used only to read and move windows. Nothing leaves your Mac.")
                    .font(.caption).foregroundStyle(.subtle).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.formStyle(.grouped).frame(width: 520, height: 640)
    }

    private func problem(_ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }.font(.caption)
    }
}
