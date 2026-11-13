# Deskland macOS host

A native Swift/AppKit host that puts the same theme pages (`prototype/`) behind the macOS desktop icons. It mirrors the Windows host in `host/DesktopHost.cs`: same pages, same message protocol, same settings format.

## Build and run

Requires macOS 13 or later and the Xcode command line tools (`xcode-select --install`). No Xcode project is needed.

```bash
host-mac/build.sh
open "host-mac/build/Deskland Preview.app"
```

- `host-mac/build.sh --dev` symlinks the bundle's pages to `prototype/`. After editing a theme, use **Reload** in the menu bar menu. You don't need to rebuild.
- `host-mac/build.sh --universal` builds for both Apple silicon and Intel.

Build output goes to `host-mac/build/`, which isn't committed.

## Permissions

| What | Why | Where to allow it |
| --- | --- | --- |
| Accessibility (recommended) | Reads the exact frame of every desktop icon from Finder, including Stacks. | System Settings → Privacy & Security → Accessibility → Deskland Preview |
| Automation → Finder (fallback) | Without Accessibility, reads icon centres via AppleScript and estimates the label area from Finder's view options. | Asked automatically on first use. Also under Privacy & Security → Automation |

Desktop widgets need no permission: only their window positions are read, never their content. The settings page shows a banner, and the menu shows **Allow icon tracking…**, until icon tracking is fully allowed.

The build is ad-hoc signed with a fixed designated requirement (`identifier "app.deskland.preview.mac"`), so the grants usually survive a rebuild. If tracking stops after a rebuild, turn Deskland Preview off and on again in Accessibility.

## Command line

```bash
"host-mac/build/Deskland Preview.app/Contents/MacOS/Deskland" --exit
```

| Argument | Behaviour |
| --- | --- |
| none | Start the wallpaper and open Settings; if already running, open Settings |
| `--autostart` | Start in the background without Settings |
| `--settings` / `--menu` | Open Settings / the menu bar menu in the running instance |
| `--exit` | Quit. The normal macOS wallpaper shows again, since it's never changed. |
| `--share-image` / `--share-video` | Ask the running instance to save a share image or record a share clip (for testing) |

## How it maps to Windows

| Windows host | macOS host |
| --- | --- |
| WebView2 parented under `Progman`/`WorkerW` | Borderless `NSWindow` at `kCGDesktopWindowLevel`: above the system wallpaper, below Finder icons and widgets, on every Space, ignoring the mouse |
| `LVM_GETITEMRECT` in Explorer | Accessibility (`AXScrollArea` "desktop" in Finder), falling back to Finder AppleScript |
| — | Desktop widgets (Notification Centre windows on the desktop layer) are sent to pages as `w` rects; the scenery forms around them like icons |
| Taskbar fixed at the bottom (48 px) | Menu bar and Dock (left, right, or bottom; auto-hide aware) passed to pages as `?safe=top,right,bottom,left` from `NSScreen.visibleFrame`; the page reloads when they change |
| Pause on maximised/full-screen foreground | Pause when the window is occluded (full-screen Spaces, other Spaces), a window fills the usable area, the display sleeps, or the screen locks |
| Tray icon, Ctrl+Alt+H | Menu bar icon, ⌃⌥H |
| Run key / Startup shortcut | `SMAppService.mainApp` (Login Items) |
| `%LOCALAPPDATA%\DesklandPreview` | `~/Library/Application Support/DesklandPreview` (`settings.json`, `host.log`); shares in `~/Pictures/Deskland Preview` |
| `https://app.local/`, `https://share.local/` | `deskland://app/`, `deskland://share/` (custom scheme handler with Range support) |
| `window.chrome.webview` | The same API, injected before page scripts. Pages need no Mac-specific messaging code. |

Set `DESKLAND_PROFILE_DIR=/absolute/path` to isolate settings and logs for testing. That mode never changes Login Items. Set `DESKLAND_DEBUG_RECTS=1` to log every icon and widget rectangle (in points) to `host.log`.

## Known limitations

- Only the main display (the one with the menu bar) is covered.
- With **Stacks** turned on and no Accessibility permission, icons can't be placed reliably, so only widgets shape the scene until Accessibility is allowed.
- "Click wallpaper to reveal desktop" and Stage Manager work, but icons hidden by Stage Manager settings are treated as hidden.
