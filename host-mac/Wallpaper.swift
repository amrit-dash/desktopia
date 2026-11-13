import AppKit
import WebKit

// 壁纸窗口：主屏大小、无边框、放在"桌面层"（系统壁纸之上、访达桌面图标和小组件之下），所有空间都显示，不接收鼠标。
// 对应 Windows 版的 WallpaperForm：轮询图标（含小组件）、判断暂停、转发分享请求。

final class DesktopWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // 不让系统把窗口"挪进可用区域"：壁纸要盖住整个屏幕，包括菜单栏和程序坞后面
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class WallpaperController: NSObject, WKScriptMessageHandler, WKNavigationDelegate, NSWindowDelegate {
    private(set) var window: DesktopWindow!
    private(set) var web: WKWebView!
    private let scheme = PageSchemeHandler()
    private let reader = IconReader()
    private var screen: DesktopScreen
    private var page: String
    private var iconTimer: Timer?, pauseTimer: Timer?
    private var lastIcons = "", lastPause = -1
    private var reading = false, lastIconRead = Date.distantPast
    private var manualPause: Bool
    private var systemAsleep = false
    private var shuttingDown = false
    private var lastPauseReason = ""
    private var lastIconRects: [CGRect] = []
    private var lastReadError = ""

    var settingsJSON: (() -> String)?
    var onIconsChanged: ((String) -> Void)?
    var onRecordProgress: ((String) -> Void)?
    var onPermission: ((String) -> Void)?                // "accessibility" / "automation" / ""
    var onGone: (() -> Void)?
    var lastIconsMessage: String { lastIcons }
    private(set) var permissionNeed = ""

    init(page: String, manualPause: Bool, screen: DesktopScreen) {
        self.page = page
        self.manualPause = manualPause
        self.screen = screen
        super.init()
        build()
    }

    private func build() {
        let w = DesktopWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        w.ignoresMouseEvents = true
        w.isOpaque = true
        w.hasShadow = false
        w.isReleasedWhenClosed = false
        w.animationBehavior = .none
        w.backgroundColor = NSColor(red: 26 / 255, green: 163 / 255, blue: 196 / 255, alpha: 1)
        w.title = "DesklandWindow"
        w.delegate = self
        w.setFrame(screen.frame, display: false)

        let cfg = WebBridge.makeConfiguration(handler: self, scheme: scheme)
        let v = WKWebView(frame: NSRect(origin: .zero, size: screen.frame.size), configuration: cfg)
        v.autoresizingMask = [.width, .height]
        v.navigationDelegate = self
        v.setValue(false, forKey: "drawsBackground")
        if #available(macOS 13.3, *) { v.isInspectable = true }
        w.contentView = v
        window = w
        web = v
    }

    func show() {
        guard FileManager.default.fileExists(atPath: Paths.pageDir.appendingPathComponent(page).path) else {
            Log.write(I18n.t("errNoPage", ["path": Paths.pageDir.appendingPathComponent(page).path]))
            return
        }
        window.orderFrontRegardless()
        load()
        iconTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in self?.pollIcons() }
        pauseTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.pollPause() }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(asleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(asleep), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        ws.addObserver(self, selector: #selector(awake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(awake), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        ws.addObserver(self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(asleep), name: .init("com.apple.screenIsLocked"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(awake), name: .init("com.apple.screenIsUnlocked"), object: nil)
        Log.write("壁纸窗口已放到桌面层（level \(window.level.rawValue)），屏幕 \(Int(screen.frame.width))×\(Int(screen.frame.height)) 点，缩放 \(screen.scale)，可用区域边距 上右下左 \(screen.safe)")
    }

    private var pageURL: URL {
        WebBridge.url(page, query: [URLQueryItem(name: "wallpaper", value: "1"),
                                    URLQueryItem(name: "safe", value: screen.safe.map(String.init).joined(separator: ","))])
    }

    private func load() { web.load(URLRequest(url: pageURL)) }

    func loadPage(_ newPage: String) { page = newPage; load() }

    func reload() { load() }

    /// 屏幕变了（分辨率、程序坞位置 / 自动隐藏、菜单栏自动隐藏）：窗口跟着改，可用区域变了就重新载入页面
    func updateScreen(_ s: DesktopScreen) {
        let safeChanged = s.safe != screen.safe
        screen = s
        window.setFrame(s.frame, display: true)
        lastIcons = ""
        if safeChanged { Log.write("屏幕可用区域变化 \(s.safe)，重新载入页面"); load() } else { pollIcons(force: true) }
    }

    func post(_ json: String) { WebBridge.post(web, json) }

    func setManualPause(_ v: Bool) { manualPause = v; pollPause() }

    // ---------------------------------------------------------------- 页面消息
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let msg = m.body as? String else { return }
        if msg.hasPrefix("__log|") { Log.write("壁纸页面：" + msg.dropFirst(6)); return }
        if msg.hasPrefix("snapshot|") { onSnapshot(msg); return }
        if msg.hasPrefix("recprogress|") { onRecordProgress?(String(msg.dropFirst(12))); return }
        if msg.hasPrefix("record|") { onRecord(msg); return }
        // "ready"：先发设置，再发图标和暂停状态（岸线按设置里的离岸距离来算）
        if let s = settingsJSON?() { post(s) }
        lastIcons = ""; lastPause = -1
        pollIcons(force: true)
        pollPause()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Log.write("页面进程退出，重新载入")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.load() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { Log.write("页面加载失败：\(error)") }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { Log.write("页面加载失败：\(error)") }

    // ---------------------------------------------------------------- 图标 + 小组件
    private var systemPaused: Bool { lastPause == 1 && !manualPause }

    private func pollIcons(force: Bool = false) {
        if shuttingDown || reading { return }
        // 被盖住 / 睡眠时不读（省访达的事件）；AppleScript 比辅助功能贵，放慢到 1 秒一次
        if !force && systemPaused { return }
        let interval: TimeInterval = reader.lastSource == "script" ? 1.0 : 0.4
        if !force && Date().timeIntervalSince(lastIconRead) < interval - 0.05 { return }
        lastIconRead = Date()
        let iconsShown = DesktopPrefs.iconsShown, widgetsShown = DesktopPrefs.widgetsShown
        let widgets = widgetsShown ? WidgetReader.read(screen: screen) : []
        if !iconsShown { return publish(visible: false, icons: [], widgets: widgets) }
        reading = true
        reader.read { [weak self] result in
            guard let self else { return }
            self.reading = false
            switch result {
            case .success(let s):
                self.setPermission(s.source == "ax" ? "" : "accessibility")
                self.lastReadError = ""
                // 叠放开着时 AppleScript 的位置不可信：只发小组件，图标等辅助功能权限
                self.lastIconRects = s.source == "script" && DesktopPrefs.stacksOn ? [] : s.rects
                self.publish(visible: true, icons: self.lastIconRects, widgets: widgets)
            case .failure(.notAuthorized):
                self.setPermission("automation")
                self.publish(visible: true, icons: [], widgets: widgets, quiet: true)
            case .failure(.unavailable(let why)):
                // 访达暂时没响应（系统授权提示还开着、访达重启中）：图标保持上一次的，小组件照常更新
                if why != self.lastReadError { Log.write("读取图标失败：\(why)"); self.lastReadError = why }
                self.publish(visible: true, icons: self.lastIconRects, widgets: widgets)
            }
        }
    }

    private func setPermission(_ need: String) {
        if need == permissionNeed { return }
        permissionNeed = need
        Log.write(need.isEmpty ? "图标位置：使用辅助功能" : need == "accessibility" ? "图标位置：没有辅助功能权限，改用访达 AppleScript" : "图标位置：没有权限（辅助功能 / 自动化）")
        onPermission?(need)
    }

    private func publish(visible: Bool, icons: [CGRect], widgets: [CGRect], quiet: Bool = false) {
        func arr(_ rs: [CGRect]) -> String { rs.map { "[" + screen.pixels($0).map(String.init).joined(separator: ",") + "]" }.joined(separator: ",") }
        let json = "{\"t\":\"icons\",\"vis\":\(visible),\"r\":[\(arr(icons))],\"w\":[\(arr(widgets))]}"
        if json == lastIcons { return }
        lastIcons = json
        onIconsChanged?(json)
        post(json)
        if !quiet { Log.write("图标变化：\(icons.count) 个，小组件 \(widgets.count) 个，可见=\(visible)，来源 \(reader.lastSource)") }
        if ProcessInfo.processInfo.environment["DESKLAND_DEBUG_RECTS"] != nil {
            Log.write("图标矩形（点）：" + icons.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" }.joined(separator: " | "))
            Log.write("小组件矩形（点）：" + widgets.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" }.joined(separator: " | "))
        }
    }

    // ---------------------------------------------------------------- 暂停
    @objc private func asleep() { systemAsleep = true; pollPause() }
    @objc private func awake() { systemAsleep = false; pollPause() }
    @objc private func spaceChanged() { pollPause() }
    func windowDidChangeOcclusionState(_ notification: Notification) { pollPause() }

    private func pollPause() {
        if shuttingDown { return }
        var reason = ""
        if manualPause { reason = "手动暂停" }
        else if systemAsleep { reason = "屏幕睡眠 / 锁屏" }
        else if !window.occlusionState.contains(.visible) { reason = "桌面被完全遮住（全屏程序或其他空间）" }
        else if let app = CoverCheck.coveringApp(screen: screen) { reason = "窗口铺满屏幕：\(app)" }
        let p = reason.isEmpty ? 0 : 1
        if p == lastPause { return }
        let wasSystemPaused = systemPaused
        lastPause = p
        post("{\"t\":\"pause\",\"v\":\(p == 1)}")
        Log.write(p == 1 ? "暂停（\(reason)）" : "继续播放")
        lastPauseReason = reason
        if wasSystemPaused && p == 0 { pollIcons(force: true) }      // 恢复时马上同步图标
    }

    // ---------------------------------------------------------------- 分享
    private var snapshotDone: ((String?, String?, String?) -> Void)?
    private var snapshotTimeout: Timer?
    func requestSnapshot(_ done: @escaping (String?, String?, String?) -> Void) {
        if snapshotDone != nil { return done(nil, nil, I18n.t("errBusyImage")) }
        snapshotDone = done
        snapshotTimeout = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
            self?.finishSnapshot(nil, nil, I18n.t("errImageTimeout"))
        }
        post("{\"t\":\"snapshot\"}")
    }
    private func onSnapshot(_ msg: String) {
        let p = msg.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        if p.count < 3 { finishSnapshot(nil, nil, I18n.t("errBadData")) }
        else if p[1] == "error" { finishSnapshot(nil, nil, p[2]) }
        else { finishSnapshot(p[1], p[2], nil) }
    }
    private func finishSnapshot(_ thumb: String?, _ png: String?, _ err: String?) {
        snapshotTimeout?.invalidate(); snapshotTimeout = nil
        let d = snapshotDone; snapshotDone = nil
        d?(thumb, png, err)
    }

    private var recordDone: ((String?, String?, String?, String?) -> Void)?
    private var recordTimeout: Timer?
    func requestRecording(_ done: @escaping (String?, String?, String?, String?) -> Void) {
        if recordDone != nil { return done(nil, nil, nil, I18n.t("errBusyVideo")) }
        recordDone = done
        recordTimeout = Timer.scheduledTimer(withTimeInterval: 45, repeats: false) { [weak self] _ in
            self?.finishRecord(nil, nil, nil, I18n.t("errVideoTimeout"))
        }
        post("{\"t\":\"record\"}")
    }
    private func onRecord(_ msg: String) {
        let p = msg.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        if p.count >= 3 && p[1] == "error" { finishRecord(nil, nil, nil, String(msg.dropFirst(13))) }
        else if p.count < 4 { finishRecord(nil, nil, nil, I18n.t("errBadData")) }
        else { finishRecord(p[1], p[2], p[3], nil) }
    }
    private func finishRecord(_ mime: String?, _ poster: String?, _ video: String?, _ err: String?) {
        recordTimeout?.invalidate(); recordTimeout = nil
        let d = recordDone; recordDone = nil
        d?(mime, poster, video, err)
    }

    // ---------------------------------------------------------------- 退出：关窗口，系统壁纸自然露出来（从没改过系统壁纸）
    func shutdown() {
        if shuttingDown { return }
        shuttingDown = true
        iconTimer?.invalidate(); pauseTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        web.stopLoading()
        web.configuration.userContentController.removeScriptMessageHandler(forName: WebBridge.handlerName)
        window.orderOut(nil)
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        if !shuttingDown { Log.write("壁纸窗口被关闭"); onGone?() }
    }
}
