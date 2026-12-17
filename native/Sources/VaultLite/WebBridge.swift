import Foundation
import AppKit
import WebKit

// MARK: - 桥接错误信封

/// RPC 统一错误（code + 人类可读 message）
private struct BridgeError: Error {
    let code: String
    let message: String
}

// MARK: - 前后端通信桥

/// WKScriptMessageHandler：前端统一入口
/// `window.webkit.messageHandlers.vaultlite.postMessage({ id, method, params })`
///
/// 回包：主线程执行 `window.__vlCallback(id, resultJson)`，
/// resultJson 为 JSON 文本（前端自行 JSON.parse）：
/// - 成功：`{"ok":true,"data":...}`（data 为 null 表示用户取消等空结果）
/// - 失败：`{"ok":false,"error":{"code":"...","message":"..."}}`
///
/// 事件：`window.__vlEvent(name, detailJson)`，detailJson 同为 JSON 文本；
/// 事件名：`locked`（detail.reason）| `privacyBlur`（detail.on）| `filesDropped`（detail.paths）
///
/// 支持的 RPC 方法一览：
/// - app.getState / app.updateConfig
/// - vault.pickDirectory / vault.inspect / vault.create / vault.unlock / vault.lock
/// - vault.getIndex / vault.changePassword
/// - auth.step1（第一关系统认证，签发一次性 step1Token）
/// - folder.create / folder.rename / folder.delete
/// - item.pickAndImport / item.importPaths / item.rename / item.move / item.delete
/// - item.export / item.readText / item.readBase64 / item.updateBase64 / item.restore
///
/// 线程约定：入口在主线程；KDF、导入、导出、解密等耗时操作放后台串行队列执行，
/// 回包与事件一律回主线程 evaluateJavaScript（自身无可变状态，依赖 store/authService 内部锁）
final class WebBridge: NSObject, WKScriptMessageHandler, @unchecked Sendable {

    /// 注册到 userContentController 的消息处理器名
    static let handlerName = "vaultlite"
    /// item.readText 默认读取字节数
    private static let defaultReadTextBytes = 524_288
    /// item.readBase64 默认读取字节数（20 MiB，表格等二进制预览的内存上限）
    private static let defaultReadBase64Bytes = 20 * 1024 * 1024
    /// 第一关认证默认文案
    private static let defaultAuthReason = "解锁 VaultLite 加密保险箱"

    private let store: VaultStore
    private let authService: AuthService
    /// 耗时 RPC 后台串行队列：解锁/建库/导入/导出/KDF 绝不卡主线程
    private let workerQueue = DispatchQueue(label: "com.vaultlite.bridge.rpc", qos: .userInitiated)
    /// 回包/事件目标（userContentController 持有 self，这里必须 weak 防循环引用）
    weak var webView: WKWebView?
    /// 上锁附带动作（MainWindowController 注入：立即清空协议层全部内存明文缓存）；
    /// lockVault 在主线程执行，回调同线程调用
    var onVaultLocked: (() -> Void)?

    /// Codable → JSON 对象字典的统一编码器（iso8601 日期）
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    init(store: VaultStore, authService: AuthService) {
        self.store = store
        self.authService = authService
        super.init()
    }

    // MARK: - 消息入口（主线程）

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let id = body["id"] as? String,
              let method = body["method"] as? String else {
            // 消息格式不合法且拿不到回包 id，只能丢弃
            return
        }
        let params = (body["params"] as? [String: Any]) ?? [:]
        switch method {
        case "app.getState":
            reply(id, data: stateData())
        case "app.updateConfig":
            updateConfig(id, params)
        case "vault.pickDirectory":
            pickDirectory(id, params)
        case "vault.inspect":
            inspectVault(id, params)
        case "vault.create":
            createVault(id, params)
        case "auth.step1":
            authStep1(id, params)
        case "vault.unlock":
            unlockVault(id, params)
        case "vault.lock":
            lockVault(reason: "manual")
            reply(id, data: ["ok": true])
        case "vault.getIndex":
            do {
                reply(id, data: Self.encodeDict(try store.currentIndexSnapshot()))
            } catch {
                replyError(id, error: error)
            }
        case "folder.create":
            folderCreate(id, params)
        case "folder.rename":
            folderRename(id, params)
        case "folder.delete":
            folderDelete(id, params)
        case "item.pickAndImport":
            pickAndImport(id, params)
        case "item.importPaths":
            importPaths(id, params)
        case "item.rename":
            itemRename(id, params)
        case "item.move":
            itemMove(id, params)
        case "item.delete":
            itemDelete(id, params)
        case "item.export":
            exportItem(id, params)
        case "item.readText":
            readText(id, params)
        case "item.readBase64":
            readBase64(id, params)
        case "item.updateBase64":
            itemUpdateBase64(id, params)
        case "item.restore":
            itemRestore(id, params)
        case "vault.changePassword":
            changePassword(id, params)
        default:
            replyError(id, code: "unknownMethod", message: "未知方法：\(method)")
        }
    }

    // MARK: - 供 MainWindowController 调用的接口

    /// 上锁（清空主密钥 + 作废全部 step1 令牌 + 清空协议层内存明文缓存）并广播 locked 事件
    func lockVault(reason: String) {
        store.lock()
        authService.invalidateAllTokens()
        onVaultLocked?()
        pushEvent(name: "locked", detail: ["reason": reason])
    }

    /// 推送原生事件：window.__vlEvent(name, detailJson)；可从任意线程调用
    func pushEvent(name: String, detail: Any) {
        guard let json = try? JSONSerialization.data(withJSONObject: detail, options: [.sortedKeys]),
              let jsonText = String(data: json, encoding: .utf8) else {
            return
        }
        evaluateJavaScript(
            "window.__vlEvent && window.__vlEvent(\(Self.jsQuoted(name)), \(Self.jsQuoted(jsonText)))"
        )
    }

    // MARK: - app.*

    private func stateData() -> [String: Any] {
        [
            "isUnlocked": store.isUnlocked,
            "summary": store.currentSummary().map { Self.encodeDict($0) } ?? NSNull(),
            "biometric": Self.encodeDict(authService.biometricCapability()),
            "config": Self.encodeDict(store.loadConfig()),
        ]
    }

    private func updateConfig(_ id: String, _ params: [String: Any]) {
        var config = store.loadConfig()
        if let minutes = intParam(params, "autoLockMinutes") {
            config.autoLockMinutes = max(0, minutes)
        }
        if let blur = boolParam(params, "blurOnResignActive") {
            config.blurOnResignActive = blur
        }
        do {
            try store.saveConfig(config)
            reply(id, data: Self.encodeDict(config))
        } catch {
            replyError(id, error: error)
        }
    }

    // MARK: - vault.* 与 auth.*

    private func pickDirectory(_ id: String, _ params: [String: Any]) {
        let mode = stringParam(params, "mode") ?? "open"
        guard mode == "open" || mode == "create" else {
            replyError(id, code: "invalidParams", message: "mode 仅支持 open / create")
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = mode == "create"
            ? "选择新保险箱的存放位置（将在其中创建以库名命名的子目录）"
            : "选择要打开的保险箱目录"
        if panel.runModal() == .OK, let url = panel.url {
            let meta = store.inspectVault(at: url)
            reply(id, data: [
                "path": url.path,
                "existingMeta": (meta.map { Self.encodeDict($0) } ?? NSNull()) as Any,
            ])
        } else {
            reply(id, data: NSNull()) // 用户取消
        }
    }

    private func inspectVault(_ id: String, _ params: [String: Any]) {
        guard let path = stringParam(params, "path") else {
            invalidParams(id)
            return
        }
        let meta = store.inspectVault(at: URL(fileURLWithPath: path))
        reply(id, data: [
            "exists": meta != nil,
            "meta": (meta.map { Self.encodeDict($0) } ?? NSNull()) as Any,
        ])
    }

    private func createVault(_ id: String, _ params: [String: Any]) {
        guard let path = stringParam(params, "path"),
              let name = stringParam(params, "name"),
              let password = stringParam(params, "password") else {
            invalidParams(id)
            return
        }
        let url = URL(fileURLWithPath: path)
        runHeavy(id) {
            let summary = try self.store.createVault(at: url, name: name, password: password)
            try? self.store.recordRecentVault(path: url.path, name: name)
            let index = try self.store.currentIndexSnapshot()
            return ["summary": Self.encodeDict(summary), "index": Self.encodeDict(index)]
        }
    }

    private func authStep1(_ id: String, _ params: [String: Any]) {
        let reason = stringParam(params, "reason") ?? Self.defaultAuthReason
        authService.authenticateStep1(reason: reason) { result in
            switch result {
            case .success(let value):
                self.resolve(id, result: .success(["token": value.token, "method": value.method]))
            case .failure(.policyUnavailable(let message)):
                self.resolve(id, result: .failure(BridgeError(code: "authUnavailable", message: message)))
            case .failure(.authenticationFailed(let message)):
                self.resolve(
                    id,
                    result: .failure(BridgeError(code: "authFailed", message: message ?? "系统认证失败或被取消"))
                )
            }
        }
    }

    private func unlockVault(_ id: String, _ params: [String: Any]) {
        guard let path = stringParam(params, "path"),
              let password = stringParam(params, "password"),
              let token = stringParam(params, "step1Token") else {
            invalidParams(id)
            return
        }
        // 第一关强制校验：一次性令牌不存在/已过期/已消费 → 直接拒绝，绝不进入第二关
        guard authService.consumeStep1Token(token) else {
            replyError(id, code: "step1TokenInvalid", message: "请先完成第一关系统认证（Touch ID / 系统密码）")
            return
        }
        let url = URL(fileURLWithPath: path)
        runHeavy(id) {
            let index = try self.store.unlock(at: url, password: password)
            let summary = self.store.currentSummary()
            if let s = summary {
                try? self.store.recordRecentVault(path: url.path, name: s.name)
            }
            return [
                "summary": (summary.map { Self.encodeDict($0) } ?? NSNull()) as Any,
                "index": Self.encodeDict(index),
            ]
        }
    }

    private func changePassword(_ id: String, _ params: [String: Any]) {
        guard let oldPassword = stringParam(params, "oldPassword"),
              let newPassword = stringParam(params, "newPassword") else {
            invalidParams(id)
            return
        }
        runHeavy(id) {
            try self.store.changePassword(oldPassword: oldPassword, newPassword: newPassword)
            return ["ok": true]
        }
    }

    // MARK: - folder.*

    private func folderCreate(_ id: String, _ params: [String: Any]) {
        guard let name = stringParam(params, "name") else {
            invalidParams(id)
            return
        }
        do {
            let folder = try store.createFolder(name: name, parentId: stringParam(params, "parentId"))
            reply(id, data: [
                "folder": Self.encodeDict(folder),
                "index": Self.encodeDict(try store.currentIndexSnapshot()),
            ])
        } catch {
            replyError(id, error: error)
        }
    }

    private func folderRename(_ id: String, _ params: [String: Any]) {
        guard let folderId = stringParam(params, "id"),
              let newName = stringParam(params, "newName") else {
            invalidParams(id)
            return
        }
        do {
            try store.renameFolder(id: folderId, newName: newName)
            reply(id, data: ["index": Self.encodeDict(try store.currentIndexSnapshot())])
        } catch {
            replyError(id, error: error)
        }
    }

    private func folderDelete(_ id: String, _ params: [String: Any]) {
        guard let folderId = stringParam(params, "id") else {
            invalidParams(id)
            return
        }
        do {
            try store.deleteFolder(id: folderId)
            reply(id, data: ["index": Self.encodeDict(try store.currentIndexSnapshot())])
        } catch {
            replyError(id, error: error)
        }
    }

    // MARK: - item.*

    private func pickAndImport(_ id: String, _ params: [String: Any]) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "选择要导入 VaultLite 的文件或文件夹"
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            importPathsInternal(id, paths: panel.urls.map(\.path), folderId: stringParam(params, "folderId"))
        } else {
            reply(id, data: NSNull()) // 用户取消
        }
    }

    private func importPaths(_ id: String, _ params: [String: Any]) {
        guard let paths = stringArrayParam(params, "paths"), !paths.isEmpty else {
            invalidParams(id)
            return
        }
        importPathsInternal(id, paths: paths, folderId: stringParam(params, "folderId"))
    }

    /// 逐个导入（文件与文件夹均可，目录递归还原子目录树）；
    /// 单个路径失败跳过并继续，imported 为累计成功导入的文件数
    private func importPathsInternal(_ id: String, paths: [String], folderId: String?) {
        runHeavy(id) {
            var imported = 0
            for path in paths {
                let source = URL(fileURLWithPath: path)
                imported += (try? self.store.importPath(from: source, folderId: folderId)) ?? 0
            }
            let index = try self.store.currentIndexSnapshot()
            return ["imported": imported, "index": Self.encodeDict(index)]
        }
    }

    private func itemRename(_ id: String, _ params: [String: Any]) {
        guard let itemId = stringParam(params, "id"),
              let newName = stringParam(params, "newName") else {
            invalidParams(id)
            return
        }
        do {
            try store.renameItem(id: itemId, newName: newName)
            reply(id, data: ["index": Self.encodeDict(try store.currentIndexSnapshot())])
        } catch {
            replyError(id, error: error)
        }
    }

    private func itemMove(_ id: String, _ params: [String: Any]) {
        guard let itemId = stringParam(params, "id") else {
            invalidParams(id)
            return
        }
        do {
            try store.moveItem(id: itemId, toFolderId: stringParam(params, "toFolderId"))
            reply(id, data: ["index": Self.encodeDict(try store.currentIndexSnapshot())])
        } catch {
            replyError(id, error: error)
        }
    }

    private func itemDelete(_ id: String, _ params: [String: Any]) {
        guard let itemId = stringParam(params, "id") else {
            invalidParams(id)
            return
        }
        do {
            try store.deleteItem(id: itemId)
            reply(id, data: ["index": Self.encodeDict(try store.currentIndexSnapshot())])
        } catch {
            replyError(id, error: error)
        }
    }

    private func exportItem(_ id: String, _ params: [String: Any]) {
        guard let itemId = stringParam(params, "id") else {
            invalidParams(id)
            return
        }
        // 先查元数据拿原文件名填入保存面板（内存索引查询，不耗时）
        guard let item = try? store.itemMetadata(id: itemId) else {
            replyError(id, code: "itemNotFound", message: "条目不存在或保险箱未解锁")
            return
        }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = item.name
        panel.message = "导出解密文件"
        if panel.runModal() == .OK, let destination = panel.url {
            runHeavy(id) {
                try self.store.exportItem(id: itemId, to: destination)
                return ["exported": true, "path": destination.path]
            }
        } else {
            reply(id, data: NSNull()) // 用户取消
        }
    }

    private func readText(_ id: String, _ params: [String: Any]) {
        guard let itemId = stringParam(params, "id") else {
            invalidParams(id)
            return
        }
        let requested = max(0, intParam(params, "maxBytes") ?? Self.defaultReadTextBytes)
        runHeavy(id) {
            let item = try self.store.itemMetadata(id: itemId)
            let cap = min(UInt64(requested), item.size)
            let data = try self.store.decryptItemRange(id: itemId, range: 0..<cap).data
            guard let text = Self.decodeUTF8Prefix(data) else {
                throw BridgeError(code: "notUtf8Text", message: "内容不是合法的 UTF-8 文本")
            }
            return [
                "text": text,
                "truncated": item.size > UInt64(requested),
                "size": item.size,
            ]
        }
    }

    /// 零落盘读取二进制前缀并 base64 编码（表格预览用）：全程内存完成，绝不写盘
    private func readBase64(_ id: String, _ params: [String: Any]) {
        guard let itemId = stringParam(params, "id") else {
            invalidParams(id)
            return
        }
        let requested = max(0, intParam(params, "maxBytes") ?? Self.defaultReadBase64Bytes)
        runHeavy(id) {
            let item = try self.store.itemMetadata(id: itemId)
            let cap = min(UInt64(requested), item.size)
            let data = try self.store.decryptItemRange(id: itemId, range: 0..<cap).data
            return [
                "base64": data.base64EncodedString(),
                "size": item.size,
                "truncated": item.size > cap,
            ]
        }
    }

    /// 零落盘写回条目内容（表格在线编辑保存用）：base64 内存解码 → 分块加密替换原密文块，
    /// 原生层全程不产生任何明文临时文件；返回更新后的条目与最新索引
    private func itemUpdateBase64(_ id: String, _ params: [String: Any]) {
        guard let itemId = stringParam(params, "id"),
              let base64 = stringParam(params, "base64") else {
            invalidParams(id)
            return
        }
        runHeavy(id) {
            guard let plaintext = Data(base64Encoded: base64) else {
                throw BridgeError(code: "invalidParams", message: "base64 解码失败")
            }
            let item = try self.store.updateItemData(id: itemId, plaintext: plaintext)
            let index = try self.store.currentIndexSnapshot()
            return ["item": Self.encodeDict(item), "index": Self.encodeDict(index)]
        }
    }

    /// 一键恢复原位：解密写回条目的原路径（同名避让 + 完整性校验在 store 内完成），
    /// 默认恢复后从保险箱移除；返回最终恢复路径与最新索引
    private func itemRestore(_ id: String, _ params: [String: Any]) {
        guard let itemId = stringParam(params, "id") else {
            invalidParams(id)
            return
        }
        let removeFromVault = boolParam(params, "removeFromVault") ?? true
        runHeavy(id) {
            let restoredURL = try self.store.restoreItem(id: itemId, removeFromVault: removeFromVault)
            let index = try self.store.currentIndexSnapshot()
            return ["path": restoredURL.path, "index": Self.encodeDict(index)]
        }
    }

    // MARK: - 参数提取

    private func stringParam(_ params: [String: Any], _ key: String) -> String? {
        params[key] as? String
    }

    private func intParam(_ params: [String: Any], _ key: String) -> Int? {
        guard let raw = params[key] else { return nil }
        if let value = raw as? Int { return value }
        if let value = raw as? NSNumber { return value.intValue } // JS 数字一律桥接为 NSNumber
        return nil
    }

    private func boolParam(_ params: [String: Any], _ key: String) -> Bool? {
        guard let raw = params[key] else { return nil }
        if let value = raw as? Bool { return value }
        if let value = raw as? NSNumber { return value.boolValue }
        return nil
    }

    private func stringArrayParam(_ params: [String: Any], _ key: String) -> [String]? {
        params[key] as? [String]
    }

    private func invalidParams(_ id: String) {
        replyError(id, code: "invalidParams", message: "参数缺失或类型不正确")
    }

    // MARK: - 回包与事件

    /// 成功回包（data 传 NSNull 时前端拿到 null）
    private func reply(_ id: String, data: Any) {
        resolve(id, result: .success(data))
    }

    private func replyError(_ id: String, code: String, message: String) {
        resolve(id, result: .failure(BridgeError(code: code, message: message)))
    }

    private func replyError(_ id: String, error: Error) {
        resolve(id, result: .failure(bridgeError(error)))
    }

    /// 组装 { ok, data | error } 信封并在主线程回包
    private func resolve(_ id: String, result: Result<Any, BridgeError>) {
        let envelope: [String: Any]
        switch result {
        case .success(let data):
            envelope = ["ok": true, "data": data]
        case .failure(let error):
            envelope = ["ok": false, "error": ["code": error.code, "message": error.message]]
        }
        guard let json = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]),
              let jsonText = String(data: json, encoding: .utf8) else {
            return
        }
        evaluateJavaScript(
            "window.__vlCallback && window.__vlCallback(\(Self.jsQuoted(id)), \(Self.jsQuoted(jsonText)))"
        )
    }

    /// 主线程执行 JS（webView 未就绪时静默丢弃）
    private func evaluateJavaScript(_ script: String) {
        DispatchQueue.main.async { [weak self] in
            guard let webView = self?.webView else { return }
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
    }

    /// 耗时操作放 workerQueue，回包统一回主线程
    private func runHeavy(_ id: String, _ work: @escaping () throws -> Any) {
        workerQueue.async { [weak self] in
            guard let self else { return }
            do {
                self.resolve(id, result: .success(try work()))
            } catch {
                self.resolve(id, result: .failure(self.bridgeError(error)))
            }
        }
    }

    /// 把引擎错误映射为 { code, message }
    private func bridgeError(_ error: Error) -> BridgeError {
        switch error {
        case let error as BridgeError:
            return error
        case VaultError.vaultLocked:
            return BridgeError(code: "vaultLocked", message: "保险箱处于锁定状态")
        case VaultError.invalidPassword:
            return BridgeError(code: "invalidPassword", message: "口令为空或不正确")
        case VaultError.vaultAlreadyExists:
            return BridgeError(code: "vaultAlreadyExists", message: "目标位置已存在保险箱")
        case VaultError.vaultNotFound:
            return BridgeError(code: "vaultNotFound", message: "指定位置不是有效的保险箱")
        case VaultError.invalidName:
            return BridgeError(code: "invalidName", message: "名称不能为空")
        case VaultError.folderNotFound:
            return BridgeError(code: "folderNotFound", message: "目录不存在")
        case VaultError.itemNotFound:
            return BridgeError(code: "itemNotFound", message: "条目不存在")
        case VaultError.noOriginalPath:
            return BridgeError(code: "noOriginalPath", message: "该条目未记录原路径，无法恢复原位")
        case VaultError.ioFailed:
            return BridgeError(code: "ioFailed", message: "磁盘读写失败")
        case CryptoError.corruptedFile:
            return BridgeError(code: "corruptedFile", message: "密文损坏，解密失败")
        case CryptoError.invalidRange:
            return BridgeError(code: "invalidRange", message: "读取区间越界")
        case CryptoError.invalidHeader, CryptoError.invalidPassword, CryptoError.kdfFailed, CryptoError.ioFailed:
            return BridgeError(code: "cryptoFailed", message: "加密引擎错误")
        case let error as AuthError:
            switch error {
            case .policyUnavailable(let message):
                return BridgeError(code: "authUnavailable", message: message)
            case .authenticationFailed(let message):
                return BridgeError(code: "authFailed", message: message ?? "系统认证失败或被取消")
            }
        default:
            return BridgeError(code: "internalError", message: error.localizedDescription)
        }
    }

    // MARK: - JSON 工具

    /// Codable → JSON 对象字典（iso8601 日期）
    private static func encodeDict<T: Encodable>(_ value: T) -> [String: Any] {
        guard let data = try? encoder.encode(value),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            return [:]
        }
        return dict
    }

    /// 解码 UTF-8 前缀；截断处可能切断多字节字符，逐次回退至多 4 字节找合法边界
    private static func decodeUTF8Prefix(_ data: Data) -> String? {
        for drop in 0...4 {
            guard data.count >= drop else { break }
            if let text = String(data: data.prefix(data.count - drop), encoding: .utf8) {
                return text
            }
        }
        return nil
    }

    /// 转义为合法 JS 字符串字面量（含首尾双引号）——所有跨边界内容一律走引号包裹，杜绝注入
    private static func jsQuoted(_ raw: String) -> String {
        var out = "\""
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }
}
