# Desktopia: notes for coding agents

Desktopia is a public, macOS-first fork of Deskland (GPL-3.0). It's a live wallpaper whose scenery forms around desktop icons and widgets.

## Layout

| Path | What it is |
| --- | --- |
| `host-mac/` | The macOS app (Swift/AppKit). See `host-mac/README.md` for internals. Build with `host-mac/build.sh` (`--dev` links pages to `prototype/`, `--universal --dmg` for sharing). |
| `prototype/` | Theme pages (WebGL), `settings.html`, shared engine `scape-*.js`, `themes.json`, `i18n/en.json` + `i18n/zh-CN.json`, thumbnails in `thumbs/` |
| `host/`, `tools/` | Deskland's original Windows host and installer, kept from upstream. Not renamed or maintained here. |
| `docs/images/` | README artwork, including the animated `desktopia-hero.svg` and `desktopia-icon.png` (a 256 px copy of `host-mac/AppIcon.png`) |

## Rules

- **Identity:** the user-facing name is **Desktopia**, the bundle ID is `app.desktopia.mac` and the data folder is `~/Library/Application Support/Desktopia`. Don't reintroduce "Deskland" in anything user-facing. Internal identifiers such as the `deskland://` scheme, `__desklandOS` and `DESKLAND_*` environment variables stay as they are.
- **Credit:** keep crediting Deskland by BLEZZ0102 (README, `Info.plist` copyright) and keep `LICENSE`, `NOTICE`, `TRADEMARKS.md` and `THIRD_PARTY_NOTICES.md`.
- **Paid themes:** never recreate or unhide the original author's paid Wallpaper-edition themes. Their entries stay hidden. New themes must be original, and must not use trademarked characters.
- **Themes and translations:** keep `themes.json`, theme parameter defaults and the en/zh-CN strings consistent. User-facing text exists in English and Simplified Chinese; Mac-specific wording uses an `xxxMac` key.
- **Theme pages must:**
  - adapt to `icons` messages (`r` icon rects, `w` widget rects, physical pixels)
  - honour `?safe=top,right,bottom,left`
  - support `settings`, `reset` and `pause`
  - use the pause-aware animation clock (no wall-clock jumps after a pause)
  - support Night mode (Auto by default) and the `widgetLand` parameter (0–2×, widgets only; 0 = no widget land)
  - accept the optional `cursor` message (`{t:"cursor", x, y}`, where `-10000` means off-screen)
  - keep to the stable 30 fps frame grid on integrated graphics
- **Shared engine:** `prototype/scape-core.js` (weather, time of day, cursor, `widgetLand`) serves most themes. Meadow (`meadow.html`) and Beach (`flat.html`) are standalone and implement the same contract themselves.
- **Thumbnails** in `prototype/thumbs/` are designed by hand. Don't overwrite them unless asked.
- **Don't commit** `host-mac/build/`, `host/bin/`, `host/lib/`, personal data, credentials or machine paths. The updater's source path is written into the built `Info.plist` only, never into the repo.

## Workflow

- **Browser preview:** `node prototype/serve.mjs`, then open `http://localhost:5178/<page>.html?preview=1&safe=33,0,0,79` and post `icons`/`settings` messages.
- **Mac app:** `host-mac/build.sh`, then `ditto host-mac/build/Desktopia.app /Applications/Desktopia.app`. Logs (page errors and frame stalls longer than 150 ms) go to `~/Library/Application Support/Desktopia/host.log`.
- **Repository:** the public remote is `desktopia` (`amrit-dash/desktopia`, branch `main`), and the local branch `macos-host` tracks it. `origin` is the upstream Deskland repository: never push there.
- **Updates:** the installed app updates itself from the tracked branch. It refuses to pull while the working tree has uncommitted changes.
