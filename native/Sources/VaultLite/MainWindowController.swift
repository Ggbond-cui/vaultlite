import AppKit
import WebKit
import CoreGraphics

// MARK: - 拖拽接收 WebView

/// 窗口级拖拽接收：拖入文件路径收集后回调，由桥推送 filesDropped 事件
final class VaultWebView: WKWebView {

    /// 旧式整表文件名类型（等价 NSFilenamesPboardType；用原始值构造，避免直接使用已废弃符号产生编译告警）
    private static let legacyFilenamesType = NSPasteboard.PasteboardType(rawValue: "NSFilenamesPboardType")

    var onFilesDropped: (([String]) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            registerForDraggedTypes([.fileURL, Self.legacyFilenamesType])
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggedFilePaths(from: sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let paths = draggedFilePaths(from: sender)
        guard !paths.isEmpty else { return false }
        onFilesDropped?(paths)
        return true
    }

    /// 优先按现代 .fileURL 读取，读不到再回落旧式 NSFilenamesPboardType 属性列表
    private func draggedFilePaths(from sender: NSDraggingInfo) -> [String] {
        let pasteboard = sender.draggingPasteboard
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            return urls.map(\.path)
        }
        if let names = pasteboard.propertyList(forType: Self.legacyFilenamesType) as? [String], !names.isEmpty {
            return names
        }
        return []
    }
}

// MARK: - vaultapp 前端静态资源协议处理器

/// 拦截 `vaultapp://app/...` 请求，从 Bundle 内置 web/ 目录读取静态资源返回。
/// WKWebView 在 file:// 协议下会按 CORS 策略拦截 Vite 产出的
/// `<script type="module" crossorigin>`，导致页面黑屏；改走自定义协议后全部资源同源。
private final class VaultAppSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {

    /// 注册的 URL 协议名
    static let scheme = "vaultapp"

    private let webRoot: URL

    init(webRoot: URL) {
        self.webRoot = webRoot.standardizedFileURL
        super.init()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(NSError(domain: "VaultLite", code: 400))
            return
        }
        // 空路径映射到 index.html；先标准化再校验前缀，杜绝 ../ 目录穿越
        var relPath = url.path
        if relPath.isEmpty || relPath == "/" { relPath = "/index.html" }
        let candidate = webRoot.appendingPathComponent(String(relPath.dropFirst())).standardizedFileURL
        let rootPrefix = webRoot.path.hasSuffix("/") ? webRoot.path : webRoot.path + "/"
        guard candidate.path.hasPrefix(rootPrefix) else {
            respond(urlSchemeTask, url: url, statusCode: 403, contentType: "text/plain; charset=utf-8", body: Data())
            return
        }
        guard let data = try? Data(contentsOf: candidate) else {
            respond(urlSchemeTask, url: url, statusCode: 404, contentType: "text/plain; charset=utf-8", body: Data())
            return
        }
        respond(
            urlSchemeTask,
            url: url,
            statusCode: 200,
            contentType: Self.mimeType(for: candidate.pathExtension.lowercased()),
            body: data
        )
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    /// 统一以 HTTP 语义应答（错误状态码也走 HTTPURLResponse，便于前端诊断）
    private func respond(
        _ task: WKURLSchemeTask,
        url: URL,
        statusCode: Int,
        contentType: String,
        body: Data
    ) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": contentType,
                "Content-Length": String(body.count),
                "Cache-Control": "no-store",
            ]
        )!
        task.didReceive(response)
        task.didReceive(body)
        task.didFinish()
    }

    private static func mimeType(for ext: String) -> String {
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "map": return "application/json"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "bmp": return "image/bmp"
        case "ico": return "image/x-icon"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "mp4": return "video/mp4"
        case "mp3": return "audio/mpeg"
        default: return "application/octet-stream"
        }
    }
}

// MARK: - 主窗口控制器

/// 主窗口：装配 WKWebView（vaultmedia 协议 + vaultlite 消息桥），并承担全部安全锁屏监听
///
/// 安全策略（任何一条触发即清空主密钥并作废 step1 令牌）：
/// - 系统睡眠 / 屏幕睡眠 → 立即上锁（reason: "sleep"）
/// - 失焦/聚焦 → 按 config.blurOnResignActive 推送 privacyBlur 事件（前端叠隐私遮罩）
/// - 空闲 → 每 15 秒查 CGEventSource 输入空闲时长，达到 autoLockMinutes 上锁（reason: "idle"）
final class MainWindowController: NSWindowController {

    /// 空闲检查周期（秒）
    private static let idleCheckInterval: TimeInterval = 15

    let store: VaultStore
    private let authService: AuthService
    private let bridge: WebBridge
    /// 协议处理器引用：上锁时经回调清空其内存明文缓存（缩略图 / 原图）
    private let schemeHandler: VaultSchemeHandler
    private var webView: VaultWebView!
    private var idleCheckTimer: Timer?
    private var observers: [NSObjectProtocol] = []

    init() {
        let store = VaultStore()
        let authService = AuthService()
        let bridge = WebBridge(store: store, authService: authService)
        let schemeHandler = VaultSchemeHandler(store: store)

        // 协议处理器与消息桥必须在 WKWebView 初始化前装配进 configuration（注册后不可更改）
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(
            schemeHandler,
            forURLScheme: VaultSchemeHandler.scheme
        )
        // 前端静态资源走 vaultapp:// 自定义协议（file:// 下 ES Module 会被 CORS 拦截而黑屏）
        let webRoot = Bundle.main.resourceURL?
            .appendingPathComponent("web", isDirectory: true)
            ?? URL(fileURLWithPath: "/nonexistent-web-root")
        configuration.setURLSchemeHandler(
            VaultAppSchemeHandler(webRoot: webRoot),
            forURLScheme: VaultAppSchemeHandler.scheme
        )
        configuration.userContentController.add(bridge, name: WebBridge.handlerName)

        let contentRect = NSRect(x: 0, y: 0, width: 1180, height: 760)
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "VaultLite"
        window.minSize = NSSize(width: 900, height: 600)
        window.appearance = NSAppearance(named: .darkAqua)
        window.center()
        // 防截屏/防录屏：窗口画面不共享给截屏、录屏与屏幕共享工具（API 需 macOS 14+）
        if #available(macOS 14.0, *) {
            window.sharingType = .none
        }

        let webView = VaultWebView(frame: contentRect, configuration: configuration)
        webView.autoresizingMask = [.width, .height]
        webView.onFilesDropped = { [weak bridge] paths in
            bridge?.pushEvent(name: "filesDropped", detail: ["paths": paths])
        }
        window.contentView = webView

        self.store = store
        self.authService = authService
        self.bridge = bridge
        self.schemeHandler = schemeHandler
        self.webView = webView
        super.init(window: window)

        bridge.webView = webView
        // 每次上锁（手动 / 睡眠 / 空闲）立即清空协议层全部内存明文缓存，与主密钥同生共死
        bridge.onVaultLocked = { [weak schemeHandler] in
            schemeHandler?.clearCaches()
        }
        loadInitialPage()
        installSecurityMonitors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - 菜单动作

    /// 应用菜单「锁定保险箱」（Cmd+L）
    func lockVault() {
        bridge.lockVault(reason: "menu")
    }

    // MARK: - 页面加载

    private func loadInitialPage() {
        // 开发模式：VAULTLITE_DEV_URL 指向本地开发服务器时优先加载
        if let devString = ProcessInfo.processInfo.environment["VAULTLITE_DEV_URL"],
           let devURL = URL(string: devString) {
            webView.load(URLRequest(url: devURL))
            return
        }
        // 生产模式：经 vaultapp:// 自定义协议加载 Bundle 内置 web/ 目录
        // （file:// 协议下 WKWebView 对 <script type="module"> 的 CORS 拦截会导致黑屏）
        webView.load(URLRequest(url: URL(string: "vaultapp://app/index.html")!))
    }

    // MARK: - 安全监听

    private func installSecurityMonitors() {
        // 系统睡眠 / 屏幕睡眠：立即上锁
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            observers.append(
                workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.bridge.lockVault(reason: "sleep")
                }
            )
        }

        // 失焦/聚焦：按配置推送隐私模糊事件（前端负责叠加/移除遮罩）
        observers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.pushPrivacyBlur(on: true)
            }
        )
        observers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.pushPrivacyBlur(on: false)
            }
        )

        // 空闲自动上锁：每 15 秒检查最近一次输入事件距今多久
        idleCheckTimer = Timer.scheduledTimer(
            withTimeInterval: Self.idleCheckInterval,
            repeats: true
        ) { [weak self] _ in
            self?.checkIdleAutoLock()
        }
    }

    private func pushPrivacyBlur(on: Bool) {
        // 解除遮罩必须无条件推送：开关中途被关闭时，已叠上的遮罩不能悬在界面无法解除
        if on {
            guard store.loadConfig().blurOnResignActive else { return }
        }
        bridge.pushEvent(name: "privacyBlur", detail: ["on": on])
    }

    private func checkIdleAutoLock() {
        guard store.isUnlocked else { return }
        let config = store.loadConfig()
        guard config.autoLockMinutes > 0 else { return }
        // kCGAnyInputEventType 是 C 宏 ((CGEventType)(~0))，不导入 Swift，用 rawValue 构造（已实测非 nil）
        guard let anyInputEventType = CGEventType(rawValue: ~0) else { return }
        let idleSeconds = CGEventSource.secondsSinceLastEventType(
            .combinedSessionState,
            eventType: anyInputEventType
        )
        guard idleSeconds >= Double(config.autoLockMinutes) * 60 else { return }
        bridge.lockVault(reason: "idle")
    }
}
