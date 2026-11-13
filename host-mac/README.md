# Desktopia macOS host

A native Swift/AppKit host that puts the same theme pages (`prototype/`) behind the macOS desktop icons. It mirrors the Windows host in `host/DesktopHost.cs`: same pages, same message protocol, same settings format.

## Build and run

Requires macOS 13 or later and the Xcode command line tools (`xcode-select --install`). No Xcode project is needed.

```bash
host-mac/build.sh
open "host-mac/build/Desktopia.app"
```

- `host-mac/build.sh --dev` symlinks the bundle's pages to `prototype/`. After editing a theme, use **Reload** in the menu bar menu. You don't need to rebuild.
- `host-mac/build.sh --universal` builds for both Apple silicon and Intel.

Build output goes to `host-mac/build/`, which isn't committed.

## Permissions

| What | Why | Where to allow it |
| --- | --- | --- |
| Accessibility (recommended) | Reads the exact frame of every desktop icon from Finder, including Stacks. | System Settings → Privacy & Security → Accessibility → Desktopia |
| Automation → Finder (fallback) | Without Accessibility, reads icon centres via AppleScript and estimates the label area from Finder's view options. | Asked automatically on first use. Also under Privacy & Security → Automation |

Desktop widgets need no permission: only their window positions are read, never their content. The settings page shows a banner, and the menu shows **Allow icon tracking…**, until icon tracking is fully allowed.

The build is ad-hoc signed with a fixed designated requirement (`identifier "app.desktopia.mac"`), so the grants usually survive a rebuild. If tracking stops after a rebuild, turn Desktopia off and on again in Accessibility, or reset only this app's grant:

```bash
tccutil reset Accessibility app.desktopia.mac
```

## Desktops, widgets and the macOS wallpaper

- **One desktop or all.** By default the scene lives on one desktop (Space), and the others keep their own wallpapers. Use the menu bar items **Use this desktop for Desktopia** and **Show on all desktops**.
- **Why the window sits at Finder's icon level.** While a desktop widget is being dragged, macOS hides every third-party window at the desktop level. Only windows at Finder's icon level stay, so the scene is ordered just behind Finder's icons there and keeps animating under a lifted widget. If macOS covers the icons for click-to-reveal, the scene moves above that cover instead.
- **Match system wallpaper** (menu, on by default). Mission Control's desktop thumbnails always draw the macOS wallpaper picture, never a live window. Desktopia keeps that picture set to a still frame of the scene, on the Desktopia desktop only. Your original wallpaper settings are journaled first and restored on disable, on quit, or on the next launch after a crash. This is adapted from Jeremy Day's port.
- **Widget look.** macOS draws the widgets themselves. For see-through glass, choose System Settings → Appearance → Icon & widget style → **Clear**. The Dark style is opaque navy.
- **Night mode** (Settings → theme → Night) uses a moonlit grade. Auto follows the clock. Meadow adds the boy's lantern and a fireflies slider.

## Distribution builds

```bash
DESKLAND_SIGN_IDENTITY="Developer ID Application: …" DESKLAND_NOTARY_PROFILE=<profile> host-mac/build.sh --universal --dmg
```

With a Developer ID, the build signs with the hardened runtime and a timestamp. `--dmg` writes `build/Desktopia-<version>.dmg` plus a `.sha256`. With a notary profile (`xcrun notarytool store-credentials`), it submits, waits, staples, and checks with `spctl`. Without these variables, the build is ad-hoc signed for local use.

## Command line

```bash
"host-mac/build/Desktopia.app/Contents/MacOS/Desktopia" --exit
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
| Pause on maximised/full-screen foreground | Pause when the window is occluded (full-screen Spaces, other Spaces), when one or several windows cover at least 94% of the usable area, or on display sleep, lock, screensaver or user switch. Each of these is tracked separately, so waking the display can't clear a lock. |
| Tray icon, Ctrl+Alt+H | Menu bar icon, ⌃⌥H |
| Run key / Startup shortcut | `SMAppService.mainApp` (Login Items) |
| `%LOCALAPPDATA%\Desktopia` | `~/Library/Application Support/Desktopia` (`settings.json`, `host.log`); shares in `~/Pictures/Desktopia` |
| `https://app.local/`, `https://share.local/` | `deskland://app/`, `deskland://share/` (custom scheme handler with Range support) |
| `window.chrome.webview` | The same API, injected before page scripts. Pages need no Mac-specific messaging code. |

Set `DESKLAND_PROFILE_DIR=/absolute/path` to isolate settings and logs for testing. That mode never changes Login Items. Set `DESKLAND_DEBUG_RECTS=1` to log every icon and widget rectangle (in points) to `host.log`.

## Credits

This host takes ideas and code from the other community Mac ports:
- Jeremy Day (`JeremyADay/Desktopia`, branch `macos-next`): wallpaper match and restore journal, mouse-up refresh, hidden-icon detection, separate pause reasons, and terrain transition fixes in the pages.
- tmhoule: one window per display, and icon assignment by largest overlap.
- pythoninthegrass: the signing and notarisation pipeline, a single-instance lock, and exact login-item detection.
- willi: the coverage grid and drag-time refresh.

## Known limitations
- Mission Control thumbnails show a still frame of the scene plus the windows open on that desktop. macOS composes them and apps can't change that.
- With **Stacks** turned on and no Accessibility permission, icons can't be placed reliably, so only widgets shape the scene until Accessibility is allowed.
- "Click wallpaper to reveal desktop" and Stage Manager work, but icons hidden by Stage Manager settings are treated as hidden.
