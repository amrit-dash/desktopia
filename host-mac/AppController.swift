import AppKit
import Carbon.HIToolbox
import ServiceManagement
import ApplicationServices

// 整个程序的生命周期（对应 Windows 版 HostContext）：菜单栏图标常驻；壁纸窗口没了就重建；设置窗口；分享；登录时打开；单实例命令。
// 打开菜单：点菜单栏图标、快捷键 ⌃⌥H（或 --menu）。打开设置：再次打开程序、菜单 → 设置…（或 --settings）。

enum Command: String { case settings, menu, exit, shareImage, shareVideo }

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static let commandNote = Notification.Name("app.deskland.preview.mac.command")

    private let showSettingsOnStart: Bool
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var pauseItem: NSMenuItem!, reloadItem: NSMenuItem!, autoStartItem: NSMenuItem!, settingsItem: NSMenuItem!, exitItem: NSMenuItem!, permItem: NSMenuItem!
    private var wallpaper: WallpaperController?
    private var settingsWin: SettingsWindowController?
    private var watch: Timer?
    private var saveDue: Date?
    private var restarts: [Date] = []
    private var nextStart: Date?
    private var manualPause = false
    private var exiting = false
    private var hotKeyRef: EventHotKeyRef?
    private var lastShare: URL?
    private var screen: DesktopScreen?
    private var axWasTrusted = AXIsProcessTrusted()
    private var autostartWarn = false

    init(showSettings: Bool) { showSettingsOnStart = showSettings }

    func applicationDidFinishLaunching(_ n: Notification) {
        Paths.ensureDataDir()
        Log.write("启动 \(AppInfo.name) \(AppInfo.version)，页面目录：\(Paths.pageDir.path)" + (showSettingsOnStart ? "" : "（登录时自动启动）"))
        Settings.load()
        I18n.load(Settings.lang)
        buildMenu()
        let hotkeyOK = registerHotKey()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(onCommand(_:)), name: AppController.commandNote, object: nil, suspensionBehavior: .deliverImmediately)
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // 程序坞位置 / 自动隐藏改了不一定触发上面的通知：轮询里比较可用区域
        watch = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        startWallpaper()
        if firstRun() {
            showWelcome(hotkeyOK: hotkeyOK)
            if !AXIsProcessTrusted() {                       // 第一次运行：请求辅助功能权限（系统会弹提示）
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opts)
            }
        }
        if showSettingsOnStart { openSettings() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()                                       // 程序已在运行时再次打开（访达 / 启动台 / open 命令）
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !exiting { exit(); return .terminateCancel }
        return .terminateNow
    }

    @objc private func onCommand(_ n: Notification) {
        guard let c = (n.object as? String).flatMap(Command.init(rawValue:)) else { return }
        switch c {
        case .settings: openSettings()
        case .menu: showMenu()
        case .exit: exit()
        case .shareImage:                                    // --share-image：不开设置页直接生成一张分享图（测试用）
            wallpaper?.requestSnapshot { [weak self] thumb, png, err in self?.onShareImage(thumb, png, err) }
        case .shareVideo:                                    // --share-video：直接录一段分享动画（测试用）
            wallpaper?.requestRecording { [weak self] mime, poster, video, err in self?.onShareVideo(mime, poster, video, err) }
        }
    }

    // ---------------------------------------------------------------- 菜单栏
    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let b = statusItem.button {
            let img = NSImage(systemSymbolName: "beach.umbrella", accessibilityDescription: AppInfo.name)
                ?? NSImage(systemSymbolName: "sun.horizon", accessibilityDescription: AppInfo.name)
            img?.isTemplate = true
            b.image = img
            b.toolTip = AppInfo.name
        }
        menu = NSMenu()
        menu.delegate = self
        settingsItem = NSMenuItem(title: "", action: #selector(openSettings), keyEquivalent: ",")
        pauseItem = NSMenuItem(title: "", action: #selector(togglePause), keyEquivalent: "")
        reloadItem = NSMenuItem(title: "", action: #selector(reloadPage), keyEquivalent: "r")
        autoStartItem = NSMenuItem(title: "", action: #selector(toggleAutoStart), keyEquivalent: "")
        permItem = NSMenuItem(title: "", action: #selector(openPermission), keyEquivalent: "")
        exitItem = NSMenuItem(title: "", action: #selector(exit), keyEquivalent: "q")
        for i in [settingsItem, pauseItem, reloadItem, autoStartItem, permItem, exitItem] { i!.target = self }
        menu.items = [settingsItem, pauseItem, reloadItem, autoStartItem, permItem, .separator(), exitItem]
        statusItem.menu = menu
        applyMenuTexts()
    }

    private func applyMenuTexts() {
        settingsItem.title = I18n.t("traySettings")
        pauseItem.title = I18n.t("trayPause")
        reloadItem.title = I18n.t("trayReload")
        autoStartItem.title = I18n.t("trayAutostart")
        permItem.title = I18n.t("trayPermission")
        exitItem.title = I18n.t("trayExit")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        autoStartItem.state = isAutoStart ? .on : .off
        pauseItem.state = manualPause ? .on : .off
        permItem.isHidden = (wallpaper?.permissionNeed ?? "").isEmpty
    }

    private func showMenu() {
        if exiting { return }
        statusItem.button?.performClick(nil)
    }

    @objc private func togglePause() {
        manualPause.toggle()
        wallpaper?.setManualPause(manualPause)
    }

    @objc private func reloadPage() { wallpaper?.reload() }

    // ⌃⌥H：在菜单栏图标下弹出菜单（Carbon 全局快捷键，不需要辅助功能权限）
    private func registerHotKey() -> Bool {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, ctx in
            guard let ctx else { return noErr }
            let c = Unmanaged<AppController>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { c.showMenu() }
            return noErr
        }, 1, &spec, me, nil)
        let id = EventHotKeyID(signature: OSType(0x44534B4C), id: 1)    // 'DSKL'
        let st = RegisterEventHotKey(UInt32(kVK_ANSI_H), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKeyRef)
        Log.write(st == noErr ? "快捷键 ⌃⌥H 已注册" : "快捷键 ⌃⌥H 注册失败（\(st)）")
        return st == noErr
    }

    private func firstRun() -> Bool {
        let flag = Paths.dataDir.appendingPathComponent("welcome.shown")
        if FileManager.default.fileExists(atPath: flag.path) { return false }
        try? Date().description.data(using: .utf8)?.write(to: flag)
        return true
    }

    // 第一次运行：从菜单栏图标下弹一个小气泡，告诉用户菜单在哪
    private func showWelcome(hotkeyOK: Bool) {
        guard let button = statusItem.button else { return }
        let pop = NSPopover()
        pop.behavior = .transient
        let vc = NSViewController()
        let title = NSTextField(labelWithString: I18n.t("welcomeTitle"))
        title.font = .boldSystemFont(ofSize: 13)
        let body = NSTextField(wrappingLabelWithString: I18n.t("welcomeBody", ["hotkey": hotkeyOK ? I18n.t("welcomeHotkey") : ""]))
        body.preferredMaxLayoutWidth = 260
        let stack = NSStackView(views: [title, body])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        vc.view = stack
        pop.contentViewController = vc
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { pop.close() }
        }
    }

    // ---------------------------------------------------------------- 壁纸窗口
    private func startWallpaper() {
        nextStart = nil
        if !Themes.allowed(Settings.theme) { Settings.theme = Themes.allowed("beach") ? "beach" : "meadow" }
        guard let page = Themes.allowed(Settings.theme) ? Themes.page(for: Settings.theme) : nil, let s = DesktopScreen.primary() else {
            Log.write("没有可加载的主题或屏幕，5 秒后重试")
            nextStart = Date().addingTimeInterval(5)
            return
        }
        screen = s
        let w = WallpaperController(page: page, manualPause: manualPause, screen: s)
        w.settingsJSON = { [weak self] in self?.settingsMessage() ?? "{}" }
        w.onIconsChanged = { [weak self] json in self?.settingsWin?.post(json) }
        w.onRecordProgress = { [weak self] p in self?.settingsWin?.post("{\"t\":\"recProgress\",\"p\":\(p)}") }
        w.onPermission = { [weak self] need in self?.settingsWin?.post(JSON.stringify(["t": "perm", "need": need])) }
        w.onGone = { [weak self, weak w] in self?.wallpaperGone(w) }
        wallpaper = w
        w.show()
    }

    private func wallpaperGone(_ w: WallpaperController?) {
        guard let w, w === wallpaper, !exiting else { return }
        wallpaper = nil
        restarts.append(Date())
        restarts = restarts.filter { Date().timeIntervalSince($0) < 60 }
        if restarts.count > 5 {
            Log.write("壁纸窗口 1 分钟内被关闭超过 5 次，停止重试")
            alert(I18n.t("errRebuilt") + "\n\n" + I18n.t("errSeeLog", ["path": Log.fileURL.path]))
            exit()
            return
        }
        nextStart = Date().addingTimeInterval(1)
    }

    @objc private func screenChanged() { checkScreen() }

    private func checkScreen() {
        guard let s = DesktopScreen.primary(), s != screen else { return }
        Log.write("屏幕变化：\(Int(s.frame.width))×\(Int(s.frame.height))，边距 \(s.safe)")
        screen = s
        wallpaper?.updateScreen(s)
        settingsWin?.post(JSON.stringify(["t": "screen", "screen": screenInfo()]))
    }

    private func tick() {
        if exiting { return }
        if let d = saveDue, Date() >= d { saveDue = nil; Settings.save() }
        if wallpaper == nil, let n = nextStart, Date() >= n { startWallpaper() }
        checkScreen()
        let trusted = AXIsProcessTrusted()
        if trusted != axWasTrusted {
            axWasTrusted = trusted
            Log.write(trusted ? "已获得辅助功能权限" : "辅助功能权限被关闭")
        }
    }

    // ---------------------------------------------------------------- 设置窗口
    @objc func openSettings() {
        if exiting { return }
        if settingsWin == nil {
            let s = SettingsWindowController()
            s.onMessage = { [weak self] m in self?.onSettingsMessage(m) }
            s.onClose = { [weak self] in self?.settingsWin = nil }
            settingsWin = s
        }
        settingsWin?.show()
    }

    private func settingsMessage() -> String {
        JSON.stringify(["t": "settings", "v": Settings.forTheme(Settings.theme)])
    }

    private func screenInfo() -> [String: Any] {
        guard let s = screen ?? DesktopScreen.primary() else { return ["w": 1920, "h": 1080] }
        let px = s.pixelSize
        return ["w": px.w, "h": px.h, "safe": s.safe]
    }

    private func saveSoon() { saveDue = Date().addingTimeInterval(0.6) }

    private func onSettingsMessage(_ s: String) {
        guard let m = JSON.parse(s) as? [String: Any], let t = m["t"] as? String, let win = settingsWin else { return }
        switch t {
        case "hello":
            Log.write("设置页已连接")
            win.post(JSON.stringify([
                "t": "init", "theme": Settings.theme, "params": Settings.params, "screen": screenInfo(),
                "autostart": isAutoStart, "autostartWarn": autostartWarn, "autostartSw": "",
                "lang": Settings.lang, "langEff": I18n.code, "langSys": I18n.sys, "os": "mac",
            ]))
            if let w = wallpaper {
                win.post(JSON.stringify(["t": "perm", "need": w.permissionNeed]))
                if !w.lastIconsMessage.isEmpty { win.post(w.lastIconsMessage) }
            }
        case "set":
            guard let theme = m["theme"] as? String, let key = m["key"] as? String else { return }
            var p = Settings.forTheme(theme)
            p[key] = m["value"] ?? NSNull()
            Settings.params[theme] = p
            if theme == Settings.theme { wallpaper?.post(JSON.stringify(["t": "settings", "v": [key: m["value"] ?? NSNull()]])) }
            saveSoon()
        case "reset":
            guard let theme = m["theme"] as? String else { return }
            Settings.params.removeValue(forKey: theme)
            if theme == Settings.theme { wallpaper?.post("{\"t\":\"reset\"}") }
            saveSoon()
            Log.write("恢复默认设置：\(theme)")
        case "theme":
            guard let id = m["id"] as? String, Themes.allowed(id) else {
                win.post(JSON.stringify(["t": "themeChanged", "id": Settings.theme]))
                Log.write("拒绝未授权或未知主题切换：\(m["id"] ?? "null")")
                return
            }
            guard let page = Themes.page(for: id), id != Settings.theme else { return }
            Settings.theme = id
            saveSoon()
            wallpaper?.loadPage(page)
            Log.write("切换主题：\(id)")
        case "autostartWarnSeen":
            autostartWarn = false
        case "lang":
            guard let v = m["v"] as? String else { return }
            Settings.lang = v
            saveSoon()
            I18n.load(v)
            applyMenuTexts()
            win.post(JSON.stringify(["t": "lang", "v": v, "eff": I18n.code, "sys": I18n.sys]))
        case "share":
            guard let w = wallpaper else { return postShareResult(false, nil, I18n.t("errNotReady")) }
            w.requestSnapshot { [weak self] thumb, png, err in self?.onShareImage(thumb, png, err) }
        case "shareVideo":
            guard let w = wallpaper else { return postShareResult(false, nil, I18n.t("errNotReady")) }
            w.requestRecording { [weak self] mime, poster, video, err in self?.onShareVideo(mime, poster, video, err) }
        case "openShare":
            if let u = lastShare, FileManager.default.fileExists(atPath: u.path) { NSWorkspace.shared.open(u) }
        case "revealShare":
            if let u = lastShare, FileManager.default.fileExists(atPath: u.path) { NSWorkspace.shared.activateFileViewerSelecting([u]) }
        case "openWebsite":
            NSWorkspace.shared.open(URL(string: "https://deskland.app/")!)
        case "openPermission":
            openPermission()
        case "autostart":
            setAutoStart((m["v"] as? Bool) ?? false)
            win.post(JSON.stringify(["t": "autostart", "v": isAutoStart]))
        default:
            break
        }
    }

    // ---------------------------------------------------------------- 权限
    @objc private func openPermission() {
        let need = wallpaper?.permissionNeed ?? "accessibility"
        if need != "automation" {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        let anchor = need == "automation" ? "Privacy_Automation" : "Privacy_Accessibility"
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") { NSWorkspace.shared.open(u) }
    }

    // ---------------------------------------------------------------- 分享：保存到"图片/Deskland Preview"，放进剪贴板，预览发回设置页
    private func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HHmmss"
        return f.string(from: Date())
    }

    private func decodeDataURL(_ s: String) -> Data? {
        let b64 = s.firstIndex(of: ",").map { String(s[s.index(after: $0)...]) } ?? s
        return Data(base64Encoded: b64, options: .ignoreUnknownCharacters)
    }

    private func onShareImage(_ thumb: String?, _ png: String?, _ err: String?) {
        guard err == nil, let png, let bytes = decodeDataURL(png) else {
            Log.write("生成分享图失败：\(err ?? "")")
            return postShareResult(false, nil, err ?? I18n.t("errNoImage"))
        }
        do {
            try FileManager.default.createDirectory(at: Paths.shareDir, withIntermediateDirectories: true)
            let url = Paths.shareDir.appendingPathComponent("Deskland \(timestamp()).png")
            try bytes.write(to: url)
            lastShare = url
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setData(bytes, forType: .png)
            if let img = NSImage(data: bytes), let tiff = img.tiffRepresentation { pb.setData(tiff, forType: .tiff) }
            Log.write("已生成分享图：\(url.path)")
            settingsWin?.post(JSON.stringify(["t": "shareResult", "ok": true, "thumb": thumb ?? "", "path": url.path]))
        } catch {
            Log.write("保存分享图失败：\(error)")
            postShareResult(false, nil, error.localizedDescription)
        }
    }

    private func onShareVideo(_ mime: String?, _ poster: String?, _ video: String?, _ err: String?) {
        guard err == nil, let video, let bytes = decodeDataURL(video) else {
            Log.write("录分享动画失败：\(err ?? "")")
            return postShareResult(false, nil, err ?? I18n.t("errNoVideo"))
        }
        do {
            try FileManager.default.createDirectory(at: Paths.shareDir, withIntermediateDirectories: true)
            let name = "Deskland \(timestamp())" + (mime == "video/webm" ? ".webm" : ".mp4")
            let url = Paths.shareDir.appendingPathComponent(name)
            try bytes.write(to: url)
            lastShare = url
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([url as NSURL])
            Log.write("已录好分享动画：\(url.path)（\(bytes.count / 1024) KB）")
            let enc = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
            settingsWin?.post(JSON.stringify(["t": "shareResult", "ok": true, "kind": "video", "thumb": poster ?? "", "path": url.path,
                                              "url": "\(PageSchemeHandler.scheme)://share/\(enc)"]))
        } catch {
            Log.write("保存分享动画失败：\(error)")
            postShareResult(false, nil, error.localizedDescription)
        }
    }

    private func postShareResult(_ ok: Bool, _ path: String?, _ msg: String) {
        settingsWin?.post(JSON.stringify(["t": "shareResult", "ok": ok, "path": path.map { $0 as Any } ?? NSNull(), "msg": msg]))
    }

    // ---------------------------------------------------------------- 登录时打开（系统设置 → 通用 → 登录项）
    private var isAutoStart: Bool {
        if Paths.isolated { return false }
        return SMAppService.mainApp.status == .enabled
    }

    @objc private func toggleAutoStart() { setAutoStart(!isAutoStart) }

    private func setAutoStart(_ on: Bool) {
        if Paths.isolated { Log.write("隔离测试模式：不改登录项"); return }
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            Log.write(on ? "已打开登录时打开" : "已关闭登录时打开")
        } catch {
            Log.write("设置登录时打开失败：\(error)")
            if on && SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        }
        if on && SMAppService.mainApp.status == .requiresApproval { autostartWarn = true; SMAppService.openSystemSettingsLoginItems() }
        autoStartItem.state = isAutoStart ? .on : .off
    }

    // ---------------------------------------------------------------- 退出
    private func alert(_ text: String) {
        let a = NSAlert()
        a.messageText = AppInfo.name
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    @objc func exit() {
        if exiting { return }
        exiting = true
        watch?.invalidate()
        if saveDue != nil { Settings.save() }
        settingsWin?.window.close()
        if let r = hotKeyRef { UnregisterEventHotKey(r) }
        if let s = statusItem { NSStatusBar.system.removeStatusItem(s) }
        wallpaper?.shutdown()
        Log.write("退出")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
    }
}
