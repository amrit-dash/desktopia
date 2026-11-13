import AppKit
import ServiceManagement

// 命令行参数（与 Windows 版一致）：
//   无参数        启动壁纸并打开设置；已运行时打开设置
//   --autostart   后台启动，不弹设置
//   --settings    打开设置
//   --menu        打开菜单栏菜单
//   --exit        正常退出（系统壁纸自然露出来）
//   --share-image / --share-video  让正在运行的实例生成一张分享图 / 录一段分享动画（测试用）

let args = Set(CommandLine.arguments.dropFirst())
let me = NSRunningApplication.current
let others = NSRunningApplication.runningApplications(withBundleIdentifier: AppInfo.bundleID).filter { $0.processIdentifier != me.processIdentifier }

func send(_ c: Command) {
    DistributedNotificationCenter.default().postNotificationName(AppController.commandNote, object: c.rawValue, userInfo: nil, deliverImmediately: true)
}

if args.contains("--exit") {
    if !others.isEmpty { send(.exit) }
    exit(0)
}
if !others.isEmpty {                                       // 已在运行：把命令交给正在运行的实例
    send(args.contains("--share-image") ? .shareImage : args.contains("--share-video") ? .shareVideo : args.contains("--menu") ? .menu : .settings)
    exit(0)
}

// 登录时由系统拉起（SMAppService 不带参数）：登录窗口进程刚启动不久、且登录时打开已开启 → 当作自动启动，不弹设置
func launchedAtLogin() -> Bool {
    if args.contains("--autostart") { return true }
    guard Bundle.main.bundleURL.pathExtension == "app", SMAppService.mainApp.status == .enabled else { return false }
    let login = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.loginwindow").first?.launchDate
    if let login, Date().timeIntervalSince(login) < 120 { return true }
    return ProcessInfo.processInfo.systemUptime < 180
}

let showSettings = !launchedAtLogin() || args.contains("--settings")
let app = NSApplication.shared
app.setActivationPolicy(.accessory)                        // 不占程序坞、不出现在 ⌘Tab
let controller = AppController(showSettings: showSettings)
app.delegate = controller
if args.contains("--menu") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { send(.menu) } }
app.run()
