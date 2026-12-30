<p align="center"><img src="Design/AppIcon.png" width="128" alt="Window Ferry icon"></p>

<h1 align="center">Window Ferry</h1>

A free, native macOS menu-bar utility for moving windows between displays — including
from a monitor you can't currently see (for example, one switched to another input
while macOS still treats it as connected). It also opens any single window directly,
from the panel or by pointing at an app in the Dock.

SwiftUI + AppKit, public Accessibility APIs only, no dependencies, MIT license.

![Window Ferry panel](Design/UI-preview.png)

## Features

- Move any window from the panel: one click with two displays, a **Move to…** menu with more. **Move All to…** moves a whole display. Apps don't need focus.
- Click a window to bring that exact one to the front, even when it is minimized or its app has several windows open. The up and down arrow keys pick a window, and Return opens it.
- Optional, off by default: point at an app in the Dock to see its windows, minimized ones included, and click the one you want. Choose names or previews in Settings; it works the same for every app with a window.
- Instant search across window titles and app names; the panel opens ready to type.
- **Mark as Unavailable** on a display: new windows that appear there are routed to an available display (best effort). Existing windows stay until you move them.
- Global shortcuts (defaults below) to move the focused window to the previous/next display or the display under the pointer.
- Minimized windows can be restored and moved explicitly; fullscreen-like windows are detected and skipped.
- Optional **Open at login** in Settings.
- A floating Liquid Glass panel on macOS 26 and later, with a translucent material fallback on macOS 13–15.
- No network access, analytics, accounts, or private APIs.

## Requirements

macOS 13 or later. Building needs Xcode or the Command Line Tools with Swift 5.9+.

## Build and run

```sh
git clone https://github.com/Satournine/window-ferry.git
cd window-ferry
./scripts/build.sh   # packages and signs "Window Ferry.app" in the project root
open "Window Ferry.app"
```

- Intermediates go in `Build/` (override with `FERRY_BUILD_ROOT`); an optional first argument to `build.sh` selects another output folder.
- Builds are signed ad hoc, or with a certificate named **Window Ferry Local** if your keychain has one. `FERRY_SIGN_IDENTITY` overrides both. The app is signed with the hardened runtime.
- If you build inside another sandbox (some CI or agent environments), pass `FERRY_SWIFTPM_FLAGS=--disable-sandbox`.

The binary follows the build machine's architecture. Builds are not notarized; to distribute
binaries, sign with a Developer ID and notarize.

## Permissions

- **Accessibility** is required. macOS asks when you first open the app: click **Open System Settings**, then turn on Window Ferry. The panel opens by itself once access is on. macOS may ask for your password or Touch ID.
- **Screen Recording** is needed only for Dock previews, which are off by default. The app asks if you turn them on.

The app never resets privacy databases or modifies permissions itself.

## Updating

Choose **Options → Quit Window Ferry**, then:

```sh
git pull
./scripts/build.sh
open "Window Ferry.app"
```

Each build normally gets a new ad-hoc signature, so macOS treats an update as a different app. The old entry in
System Settings can still look on but no longer works: remove it with **−**, then add the new app with **+** and turn it on.
Do the same under Screen Recording if you use previews.

To keep permissions across updates, create a certificate once: Keychain Access → Certificate Assistant →
Create a Certificate, name it `Window Ferry Local`, and choose **Self-Signed Root** and **Code Signing**. The build script
finds it by name. It is free, needs no Apple account, and stays on your Mac. macOS may ask for your password the first time it signs;
choose **Always Allow**. Switching to it means granting access one more time.

## Keyboard shortcuts

| Default | Action |
| --- | --- |
| ⌃⌥⇧ ← | Move the focused window to the previous available display |
| ⌃⌥⇧ → | Move the focused window to the next available display |
| ⌃⌥⇧ H | Bring the focused window to the display under the pointer |
| Not set | Open or close the panel |

Change them in **Options → Settings…**. Click a shortcut, then press Control or Command
with a letter, number, or arrow. Escape cancels; Delete disables. Shortcuts use physical key codes.
If a shortcut can't move a window, it beeps and the panel shows why; without Accessibility access it
opens the panel instead. Previous/next order is display centers left-to-right, then top-to-bottom, wrapping and skipping
unavailable displays.

With the panel open: the up and down arrows pick a window, Return opens the outlined one, ⌘R refreshes, ⌘, opens Settings, and Escape, ⌘W, or a click anywhere outside closes it. Any key or click closes an open Dock list.

## How it behaves

- **Inventory:** each regular app's `AXWindows`, grouped by largest overlap with a display (offscreen windows use the nearest display). Unreadable apps are reported, never guessed.
- **Moves:** preserve window size and relative position. Oversized windows shrink only if resizable; otherwise the title bar is kept reachable. Every move is verified by re-reading the position.
- **Opening a window:** restores it if minimized, raises it on its current display, and activates its app. The panel then closes; if the app refuses, it stays open and says why.
- **Dock list:** follows the Dock’s own selection-changed Accessibility notification, so it costs nothing while the pointer is elsewhere, and reconnects if the Dock restarts. It never takes keyboard focus and usually lists only windows on the current Space.
- **Dock previews:** need macOS 14 and Screen Recording access; without either, names are shown, as they are for more than six windows. Pictures are taken once each time the list opens, never in between. A minimized window shows its last picture, or the app icon if it has none.
- **Bulk moves:** skip minimized, screen-sized, read-only, and dialog/panel windows, and report moved/skipped/failed counts. All windows are placed first, then confirmed together.
- **Fullscreen:** detected with a conservative geometry check (no private APIs). Exit fullscreen before moving.
- **Routing:** only active while a display is marked unavailable. A baseline of existing windows is taken first, so enabling it never sweeps your desktop. New windows are detected through `AXObserver` window-created notifications plus a 4-second fallback scan, and checked at about 0.25, 0.9, and 2 seconds. A routed window may briefly appear on the unavailable display, and apps that restore their own position can win.
- **Destination for routing:** the pointer's available display, then the last available display where you opened the panel, then the first available display.
- **Displays:** unavailable choices are stored by display UUID, which adapters or reconfiguration can change. At least one connected display always stays available; if only unavailable ones remain connected, one is used temporarily and your choice returns with the others. Mirrored displays share one desktop.
- **Spaces:** Window Ferry does not enumerate or reassign Spaces. Moving a window from another Space may switch Spaces or fail.
- **Threading:** all Accessibility calls to apps run on one serial worker queue with 200 ms timeouts, so a hung app can delay results but never blocks the panel. The Dock has its own queue. Each window is read in one batched request.
- **Idle cost:** the app polls every second while the panel is open or access is missing, every 4 seconds while routing, and otherwise not at all. An open Dock list follows the pointer ten times a second until it closes.

## Privacy

Window titles are read in memory only. `UserDefaults` stores display UUIDs, the routing,
Dock, and list preferences, and shortcuts. Dock previews, if you turn them on, are small pictures
held in memory only, never saved or sent; otherwise Screen Recording is not used. No Input Monitoring or event taps are used; global
shortcuts use Carbon `RegisterEventHotKey`, which only receives the registered combinations.

## Project layout

| Path | Responsibility |
| --- | --- |
| `Sources/FerryCore/` | Pure geometry: coordinate conversion, display assignment, placement, destination choice, menu placement |
| `Sources/WindowFerry/Accessibility.swift` | AX inspection and window identity |
| `Sources/WindowFerry/WindowService.swift` | Worker queue, observers, routing, verified moves |
| `Sources/WindowFerry/FerryModel.swift` | UI state, permissions, preferences, lifecycle |
| `Sources/WindowFerry/Shortcuts.swift` | Hotkey registration and shortcut recorder |
| `Sources/WindowFerry/Views.swift`, `MenuPanel.swift` | Panel and settings UI |
| `Sources/WindowFerry/DockHover.swift` | Dock hover detection, window list, and preview strip |
| `Sources/WindowFerry/WindowPreviews.swift` | Window pictures for the preview strip |
| `Sources/WindowFerry/main.swift` | Status item, key-equivalent menu, settings window, single-copy check |

## License

[MIT](LICENSE)
