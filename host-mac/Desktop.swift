import AppKit
import ApplicationServices

// 桌面信息：屏幕几何（菜单栏 / 程序坞占用的边）、桌面图标、桌面小组件、"有窗口盖住整个桌面"的判断。
// 坐标约定（与 Windows 宿主相同）：发给页面的矩形是"相对主屏左上角的物理像素"，页面再除以 devicePixelRatio。
// macOS 的辅助功能 / AppleScript / CGWindowList 都用"主屏左上角为原点、单位为点"的全局坐标。

struct DesktopScreen: Equatable {
    var frame: NSRect        // Cocoa 坐标（左下角原点）
    var visible: NSRect      // 去掉菜单栏和程序坞
    var scale: CGFloat
    var safe: [Int]          // 上, 右, 下, 左（点 = CSS px）

    static func primary() -> DesktopScreen? {
        guard let s = NSScreen.screens.first else { return nil }       // 第一个屏幕 = 有菜单栏的主屏 = 全局坐标原点
        let f = s.frame, v = s.visibleFrame
        let safe = [f.maxY - v.maxY, f.maxX - v.maxX, v.minY - f.minY, v.minX - f.minX].map { max(0, Int($0.rounded())) }
        return DesktopScreen(frame: f, visible: v, scale: s.backingScaleFactor, safe: safe)
    }

    var pixelSize: (w: Int, h: Int) { (Int((frame.width * scale).rounded()), Int((frame.height * scale).rounded())) }

    /// 全局"左上角原点"的点坐标矩形 → 主屏物理像素 [l, t, r, b]
    func pixels(_ r: CGRect) -> [Int] {
        let x0 = r.minX - frame.minX, y0 = r.minY                     // 主屏左上角是 (0, 0)
        return [x0, y0, x0 + r.width, y0 + r.height].map { Int(($0 * scale).rounded()) }
    }

    /// 可用区域（去掉菜单栏和程序坞），左上角原点
    var visibleTopLeft: CGRect {
        CGRect(x: visible.minX, y: frame.maxY - visible.maxY, width: visible.width, height: visible.height)
    }
    var boundsTopLeft: CGRect { CGRect(x: frame.minX, y: 0, width: frame.width, height: frame.height) }
}

// 系统设置里"在桌面上显示项目 / 小组件"的开关（Finder、台前调度）
enum DesktopPrefs {
    private static func bool(_ domain: String, _ key: String) -> Bool? {
        CFPreferencesAppSynchronize(domain as CFString)
        guard let v = CFPreferencesCopyAppValue(key as CFString, domain as CFString) else { return nil }
        return (v as? NSNumber)?.boolValue
    }

    static var stageManager: Bool { bool("com.apple.WindowManager", "GloballyEnabled") ?? false }

    /// 桌面图标是否显示：Finder 的 CreateDesktop，以及 系统设置 → 桌面与程序坞 → "显示项目：在桌面上 / 在台前调度中"
    static var iconsShown: Bool {
        if bool("com.apple.finder", "CreateDesktop") == false { return false }
        if stageManager { return !(bool("com.apple.WindowManager", "HideDesktop") ?? false) }
        return !(bool("com.apple.WindowManager", "StandardHideDesktopIcons") ?? false)
    }

    /// 桌面小组件是否显示："显示小组件：在桌面上 / 在台前调度中"
    static var widgetsShown: Bool {
        if stageManager { return !(bool("com.apple.WindowManager", "StageManagerHideWidgets") ?? false) }
        return !(bool("com.apple.WindowManager", "StandardHideWidgets") ?? false)
    }

    /// 访达"使用叠放"：图标被收进叠放，AppleScript 读到的位置不可靠，只能靠辅助功能
    static var stacksOn: Bool {
        CFPreferencesAppSynchronize("com.apple.finder" as CFString)
        guard let d = CFPreferencesCopyAppValue("DesktopViewSettings" as CFString, "com.apple.finder" as CFString) as? [String: Any] else { return false }
        if let g = d["GroupBy"] as? String { return g != "None" }
        return false
    }
}

struct IconSample {
    var rects: [CGRect]          // 全局点坐标（左上角原点）
    var source: String           // "ax" / "script"
}

enum IconReadError: Error { case notAuthorized, unavailable(String) }

// ---------------------------------------------------------------- 读取桌面图标
// 首选辅助功能（访达的桌面是一个 AXScrollArea，每个图标是其中的一个元素，位置、大小准确，叠放也正确）；
// 没有辅助功能权限时退回 AppleScript（要"自动化 → 访达"权限，只有图标中心点，图标和文字的范围按访达的显示选项估算）。
// 所有调用都在后台串行队列里做，访达卡住时不会拖住主线程。
final class IconReader {
    private let queue = DispatchQueue(label: "deskland.icons", qos: .utility)
    private var desktopArea: AXUIElement?
    private var finderPid: pid_t = 0
    private var script: NSAppleScript?
    private var labelFont: (size: CGFloat, font: NSFont)?
    private(set) var lastSource = ""

    var axTrusted: Bool { AXIsProcessTrusted() }

    func read(completion: @escaping (Result<IconSample, IconReadError>) -> Void) {
        queue.async {
            let r = self.readSync()
            DispatchQueue.main.async { completion(r) }
        }
    }

    private func readSync() -> Result<IconSample, IconReadError> {
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
            return .failure(.unavailable("访达没有运行"))
        }
        if finder.processIdentifier != finderPid { finderPid = finder.processIdentifier; desktopArea = nil }
        if AXIsProcessTrusted() {
            if let rects = readAX() { lastSource = "ax"; return .success(IconSample(rects: rects, source: "ax")) }
        }
        let r = readScript()
        if case .success = r { lastSource = "script" }
        return r
    }

    // ---- 辅助功能 ----
    private func attr(_ e: AXUIElement, _ a: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }
    private func frame(_ e: AXUIElement) -> CGRect? {
        var p = CGPoint.zero, s = CGSize.zero
        guard let pv = attr(e, kAXPositionAttribute), let sv = attr(e, kAXSizeAttribute),
              CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        AXValueGetValue(sv as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }
    private func children(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
    private func role(_ e: AXUIElement) -> String { attr(e, kAXRoleAttribute) as? String ?? "" }

    private func findDesktopArea() -> AXUIElement? {
        let app = AXUIElementCreateApplication(finderPid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let screen = NSScreen.screens.first?.frame.size ?? .zero
        var level = [app], best: AXUIElement?
        for _ in 0..<3 {
            var next: [AXUIElement] = []
            for e in level {
                for c in children(e) {
                    if role(c) == kAXScrollAreaRole {
                        let desc = (attr(c, kAXDescriptionAttribute) as? String ?? "").lowercased()
                        if desc == "desktop" { return c }
                        // 描述可能被本地化：退而求其次，找和主屏一样大的滚动区域
                        if let f = frame(c), abs(f.width - screen.width) < 2, abs(f.height - screen.height) < 2 { best = c }
                    }
                    next.append(c)
                }
            }
            if best != nil { return best }
            level = next
        }
        return nil
    }

    private static let containerRoles: Set<String> = [kAXGroupRole, kAXListRole, kAXScrollAreaRole, "AXLayoutArea", "AXOutline"]

    private func readAX() -> [CGRect]? {
        if desktopArea == nil { desktopArea = findDesktopArea() }
        guard let area = desktopArea else { return nil }
        if attr(area, kAXRoleAttribute) == nil { desktopArea = nil; return nil }   // 访达重启后元素失效
        var out: [CGRect] = []
        var level = children(area)
        for _ in 0..<3 {
            var next: [AXUIElement] = []
            for e in level {
                let r = role(e)
                if IconReader.containerRoles.contains(r) { next.append(contentsOf: children(e)); continue }
                // 访达给的是"图标 + 文件名"的整体范围（实测与 AppleScript 中心点 + 显示选项推算的结果一致）
                guard let f = frame(e), f.width > 8, f.height > 8 else { continue }
                out.append(f)
            }
            level = next
            if level.isEmpty { break }
        }
        return out
    }

    // ---- AppleScript（访达） ----
    private static let source = """
    with timeout of 3 seconds
      tell application "Finder"
        set opts to icon view options of window of desktop
        set lp to "bottom"
        if label position of opts is right then set lp to "right"
        set n to count of items of desktop
        if n is 0 then return {{}, {}, icon size of opts, text size of opts, lp}
        return {desktop position of every item of desktop, name of every item of desktop, icon size of opts, text size of opts, lp}
      end tell
    end timeout
    """

    private func readScript() -> Result<IconSample, IconReadError> {
        if script == nil {
            script = NSAppleScript(source: IconReader.source)
            var err: NSDictionary?
            script?.compileAndReturnError(&err)
            if let err { return .failure(.unavailable("编译 AppleScript 失败：\(err)")) }
        }
        var err: NSDictionary?
        guard let res = script?.executeAndReturnError(&err) else {
            let num = (err?[NSAppleScript.errorNumber] as? Int) ?? 0
            if num == -1743 || num == -1744 { return .failure(.notAuthorized) }        // errAEEventNotPermitted
            return .failure(.unavailable("AppleScript 出错 \(num)：\(err?[NSAppleScript.errorMessage] ?? "")"))
        }
        guard res.numberOfItems >= 5 else { return .failure(.unavailable("AppleScript 结果不完整")) }
        let posList = res.atIndex(1)!, nameList = res.atIndex(2)!
        let iconSize = CGFloat(res.atIndex(3)!.int32Value), textSize = CGFloat(res.atIndex(4)!.int32Value)
        let labelRight = res.atIndex(5)!.stringValue == "right"
        var points: [CGPoint] = []
        // 只有一个图标时 desktop position 可能直接是 {x, y}，不是 {{x, y}}
        if posList.numberOfItems == 2, posList.atIndex(1)?.numberOfItems == 0 {
            points.append(CGPoint(x: CGFloat(posList.atIndex(1)!.int32Value), y: CGFloat(posList.atIndex(2)!.int32Value)))
        } else if posList.numberOfItems > 0 {
            for i in 1...posList.numberOfItems {
                guard let p = posList.atIndex(i), p.numberOfItems >= 2 else { continue }
                points.append(CGPoint(x: CGFloat(p.atIndex(1)!.int32Value), y: CGFloat(p.atIndex(2)!.int32Value)))
            }
        }
        var rects: [CGRect] = []
        for (i, c) in points.enumerated() {
            let name = nameList.numberOfItems > i ? (nameList.atIndex(i + 1)?.stringValue ?? "") : ""
            rects.append(withLabel(center: c, icon: iconSize > 0 ? iconSize : 64, name: name, textSize: textSize > 0 ? textSize : 12, labelRight: labelRight))
        }
        return .success(IconSample(rects: rects, source: "script"))
    }

    /// 访达桌面的一格：图标图片（以 center 为中心）+ 文件名（下方最多两行，或右侧）
    private func withLabel(center c: CGPoint, icon: CGFloat, name: String, textSize: CGFloat, labelRight: Bool) -> CGRect {
        if labelFont?.size != textSize { labelFont = (textSize, NSFont.systemFont(ofSize: textSize)) }
        let font = labelFont!.font
        let textW = (name as NSString).size(withAttributes: [.font: font]).width + 8
        let lineH = ceil(textSize * 1.25)
        if labelRight {
            let maxW = max(120, icon * 2.2)
            let lines = min(2, max(1, Int(ceil(textW / maxW))))
            let w = icon + 6 + min(textW, maxW), h = max(icon, CGFloat(lines) * lineH + 4)
            return CGRect(x: c.x - icon / 2 - 2, y: c.y - h / 2, width: w + 4, height: h)
        }
        let maxW = max(icon + 40, 100)
        let lines = min(2, max(1, Int(ceil(textW / maxW))))
        let w = max(icon + 8, min(textW, maxW)), h = icon + 6 + CGFloat(lines) * lineH + 4
        return CGRect(x: c.x - w / 2, y: c.y - icon / 2 - 2, width: w, height: h)
    }
}

// ---------------------------------------------------------------- 桌面小组件
// macOS 14 起，桌面小组件是"通知中心"进程的窗口，层级在桌面图标之上一点（-2147483601 左右）。
// 只读窗口的位置和大小，不需要任何权限（不读窗口名字和内容）。
enum WidgetReader {
    private static var ncPids: Set<pid_t> = []
    private static var ncCheckedAt = Date.distantPast

    private static func notificationCenterPids() -> Set<pid_t> {
        if Date().timeIntervalSince(ncCheckedAt) > 5 || ncPids.isEmpty {
            ncPids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").map { $0.processIdentifier })
            ncCheckedAt = Date()
        }
        return ncPids
    }

    static func read(screen: DesktopScreen) -> [CGRect] {
        let pids = notificationCenterPids()
        guard !pids.isEmpty, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let desktopLevel = Int(CGWindowLevelForKey(.desktopWindow)), normal = Int(CGWindowLevelForKey(.normalWindow))
        let bounds = screen.boundsTopLeft
        var out: [CGRect] = []
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pids.contains(pid),
                  let layer = w[kCGWindowLayer as String] as? Int, layer > desktopLevel, layer < normal,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { continue }
            if (w[kCGWindowAlpha as String] as? Double ?? 1) <= 0.01 { continue }
            if r.width >= bounds.width - 2 && r.height >= bounds.height - 2 { continue }   // 整屏的通知中心面板
            if r.width < 40 || r.height < 40 || !bounds.intersects(r) { continue }
            out.append(r)
        }
        return out.sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
    }
}

// ---------------------------------------------------------------- 有窗口最大化 / 铺满可用区域时暂停
enum CoverCheck {
    /// 返回盖住整个可用区域的普通窗口所属程序名；没有返回 nil
    static func coveringApp(screen: DesktopScreen) -> String? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        let target = screen.visibleTopLeft.insetBy(dx: 2, dy: 2)
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowOwnerPID as String] as? Int32) != me,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.5,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { continue }
            if r.contains(target) { return w[kCGWindowOwnerName as String] as? String ?? "?" }
        }
        return nil
    }
}
