import Foundation
import WebKit
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

// MARK: - vaultmedia 流式解密协议处理器

/// WKURLSchemeHandler：把加密库内条目按 HTTP 语义流给 WebKit，明文只存在于内存
///
/// URL 格式：
/// - `vaultmedia://blob/<itemId>`：原始条目（query 仅用于防缓存，不参与解析）
///   - 无 Range 头 → 200 OK，全量响应按 2 MiB 分片解密投递（恒定内存）；
///     小图片（image/* 且 ≤ 16 MiB）改走一次性内存缓存快速路径
///   - 有效 Range 头 → 206 Partial Content，单次响应同样截断到 2 MiB，
///     Content-Range 如实回报实际投递区间，播放器会自动继续请求后续区间
/// - `vaultmedia://thumb/<itemId>`：原生内存缩略图通道，ImageIO 解码为
///   ≤ 320px 轻量 JPEG（质量 0.78），解码失败回退原图字节
/// - 未解锁 → 403；条目不存在 / URL 不合法 → 404；Range 不合法或越界 → 416
///
/// 线程与取消约定：
/// - start/stop 在主线程回调；解密在后台并发队列执行（缩略图不阻塞主预览图，
///   VaultStore 内部锁保证并发解密安全；单个任务的分块链仍保持先后顺序）
/// - 已 stop 的任务绝不再回调任何 WKURLSchemeTask 方法，否则 WebKit 会崩溃
/// - 所有 task 交互统一回到主线程执行，与 stop 天然串行，复查取消标志后即安全
/// - 全部缓存均为内存 NSCache（上锁即清空），磁盘上永不出现任何明文
final class VaultSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {

    /// 注册的 URL 协议名
    static let scheme = "vaultmedia"
    /// 单次响应体上限：开放式/超大区间一律截断，保证大视频拖拽与流式播放不爆 RAM
    private static let maxResponseBytes: UInt64 = 2 * 1024 * 1024
    /// 原图内存缓存的条目大小上限：超过的图片仍走分片流式，防一次性解密爆 RAM
    private static let imageCacheLimitBytes: UInt64 = 16 * 1024 * 1024
    /// 缩略图最长边像素（kCGImageSourceThumbnailMaxPixelSize）
    private static let thumbnailMaxPixelSize: CGFloat = 320
    /// 缩略图 JPEG 压缩质量
    private static let thumbnailJpegQuality: Double = 0.78
    /// request.url 缺失时的兜底地址（HTTPURLResponse 必须要一个 URL）
    private static let fallbackURL = URL(string: "vaultmedia://blob/unknown")!

    private let store: VaultStore
    /// 后台并发解密队列：缩略图 / 预览图 / 视频区间互不阻塞（store 内部锁保证安全）
    private let queue = DispatchQueue(label: "com.vaultlite.schemehandler", qos: .userInitiated, attributes: .concurrent)
    /// 缩略图内存缓存（itemId → JPEG 字节，约 32 MiB 上限）：上锁即清空，绝不落盘
    private let thumbCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    /// 原图内存缓存（itemId → 明文字节，约 64 MiB 上限，仅 image/* 且 ≤ 16 MiB 条目）：
    /// 命中直接 0ms 返回；上锁即清空，绝不落盘
    private let imageCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    /// 活动任务表：任务身份 → 记录（finish/stop 后移除，防止泄漏）
    private var records: [ObjectIdentifier: TaskRecord] = [:]
    private let recordsLock = NSLock()

    /// 清空全部内存明文缓存（上锁时由 MainWindowController 经 WebBridge 回调立即调用）
    func clearCaches() {
        thumbCache.removeAllObjects()
        imageCache.removeAllObjects()
    }

    init(store: VaultStore) {
        self.store = store
        super.init()
    }

    // MARK: - 单任务记录

    /// 持有一个加载任务及其取消标志
    /// （@unchecked Sendable：stopped 由独立 NSLock 保护；task 只在主线程触碰）
    private final class TaskRecord: @unchecked Sendable {
        let task: WKURLSchemeTask
        private let lock = NSLock()
        private var stopped = false

        init(task: WKURLSchemeTask) {
            self.task = task
        }

        func markStopped() {
            lock.lock()
            defer { lock.unlock() }
            stopped = true
        }

        var isStopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopped
        }
    }

    // MARK: - WKURLSchemeHandler

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let record = TaskRecord(task: urlSchemeTask)
        recordsLock.lock()
        defer { recordsLock.unlock() }
        records[ObjectIdentifier(urlSchemeTask)] = record
        // request 必须在主线程先取好，绝不跨线程触碰 WebKit 对象
        let request = urlSchemeTask.request
        queue.async { [weak self] in
            self?.handle(record: record, request: request)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        recordsLock.lock()
        defer { recordsLock.unlock() }
        records.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.markStopped()
    }

    // MARK: - 请求处理（后台队列）

    private func handle(record: TaskRecord, request: URLRequest) {
        guard !record.isStopped else { return }
        guard let url = request.url,
              let host = url.host, host == "blob" || host == "thumb",
              let itemId = Self.itemId(from: url) else {
            finishPlain(record, url: request.url ?? Self.fallbackURL, status: 404, headers: [:])
            return
        }
        guard store.isUnlocked else {
            finishPlain(record, url: url, status: 403, headers: [:])
            return
        }
        let item: VaultItem
        do {
            item = try store.itemMetadata(id: itemId)
        } catch VaultError.itemNotFound {
            finishPlain(record, url: url, status: 404, headers: [:])
            return
        } catch VaultError.vaultLocked {
            finishPlain(record, url: url, status: 403, headers: [:])
            return
        } catch {
            finishPlain(record, url: url, status: 500, headers: [:])
            return
        }

        // 缩略图通道：不解析 Range（始终 200 全量小 JPEG）
        if host == "thumb" {
            sendThumb(record: record, url: url, item: item)
            return
        }

        switch Self.parseRange(header: Self.rangeHeader(of: request), total: item.size) {
        case .unsatisfiable:
            finishPlain(record, url: url, status: 416, headers: ["Content-Range": "bytes */\(item.size)"])
        case .full:
            sendFullBody(record: record, url: url, item: item)
        case .slice(let range):
            sendSlice(record: record, url: url, item: item, range: range)
        }
    }

    /// 缩略图通道：命中缓存 0ms 返回；未命中全量解密一次 → ImageIO 内存缩放为
    /// ≤ 320px 轻量 JPEG → 写入缓存；ImageIO 解码失败回退原图字节（不缓存）
    private func sendThumb(record: TaskRecord, url: URL, item: VaultItem) {
        if let cached = thumbCache.object(forKey: item.id as NSString) {
            sendBuffered(record: record, url: url, status: 200, mimeType: "image/jpeg", data: cached as Data)
            return
        }
        guard item.size > 0 else {
            // 空条目无从缩放：按原图语义回 200 空 body（对齐 blob 通道的 0 字节处理）
            sendBuffered(record: record, url: url, status: 200, mimeType: item.mimeType, data: Data())
            return
        }
        let plain: Data
        do {
            plain = try store.decryptItemRange(id: item.id, range: 0..<item.size).data
        } catch {
            finishPlain(record, url: url, status: 500, headers: [:])
            return
        }
        if let jpeg = Self.makeThumbnail(from: plain) {
            thumbCache.setObject(jpeg as NSData, forKey: item.id as NSString, cost: jpeg.count)
            sendBuffered(record: record, url: url, status: 200, mimeType: "image/jpeg", data: jpeg)
        } else {
            // 解码失败：回退原图字节（Content-Type 用原始 MIME，避免错误标注）
            sendBuffered(record: record, url: url, status: 200, mimeType: item.mimeType, data: plain)
        }
    }

    /// ImageIO 内存缩略图：解码 → 最长边 320px 重采样 → JPEG(0.78)；失败返回 nil
    private static func makeThumbnail(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: thumbnailMaxPixelSize,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, [
            kCGImageDestinationLossyCompressionQuality: thumbnailJpegQuality,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// 200 全量响应入口：小图片（image/* 且 ≤ 16 MiB）走一次性内存缓存快速路径
    /// （命中 0ms 返回；未命中整读一次并缓存），其余按 2 MiB 分片流式解密
    private func sendFullBody(record: TaskRecord, url: URL, item: VaultItem) {
        if item.mimeType.hasPrefix("image/"), item.size > 0, item.size <= Self.imageCacheLimitBytes {
            if let cached = imageCache.object(forKey: item.id as NSString) {
                sendBuffered(record: record, url: url, status: 200, mimeType: item.mimeType, data: cached as Data)
                return
            }
            do {
                let data = try store.decryptItemRange(id: item.id, range: 0..<item.size).data
                imageCache.setObject(data as NSData, forKey: item.id as NSString, cost: data.count)
                sendBuffered(record: record, url: url, status: 200, mimeType: item.mimeType, data: data)
            } catch {
                // 响应头尚未发出，可以用普通错误响应收尾
                finishPlain(record, url: url, status: 500, headers: [:])
            }
            return
        }
        streamEntire(record: record, url: url, item: item)
    }

    /// 一次性内存响应：头 + 完整数据一并发回（缓存命中 / 缩略图 / 小图片快速路径专用）
    private func sendBuffered(record: TaskRecord, url: URL, status: Int, mimeType: String, data: Data) {
        let response = Self.makeResponse(url: url, status: status, headers: [
            "Content-Type": mimeType,
            "Content-Length": String(data.count),
            "Accept-Ranges": "bytes",
        ])
        DispatchQueue.main.async { [weak self] in
            guard !record.isStopped else { return }
            record.task.didReceive(response)
            record.task.didReceive(data)
            record.task.didFinish()
            self?.deregister(record)
        }
    }

    /// 206 单区间响应：一次解密、一次投递
    private func sendSlice(record: TaskRecord, url: URL, item: VaultItem, range: Range<UInt64>) {
        let data: Data
        do {
            data = try store.decryptItemRange(id: item.id, range: range).data
        } catch {
            // 响应头尚未发出，可以用普通错误响应收尾
            finishPlain(record, url: url, status: 500, headers: [:])
            return
        }
        let response = Self.makeResponse(url: url, status: 206, headers: [
            "Content-Type": item.mimeType,
            "Content-Length": String(data.count),
            "Accept-Ranges": "bytes",
            "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(item.size)",
        ])
        DispatchQueue.main.async { [weak self] in
            guard !record.isStopped else { return }
            record.task.didReceive(response)
            record.task.didReceive(data)
            record.task.didFinish()
            self?.deregister(record)
        }
    }

    /// 200 全量响应：先发响应头，再按 2 MiB 分片解密；
    /// 片与片之间回主线程投递并复查取消，任意时刻内存只有单片在途
    private func streamEntire(record: TaskRecord, url: URL, item: VaultItem) {
        let total = item.size
        let response = Self.makeResponse(url: url, status: 200, headers: [
            "Content-Type": item.mimeType,
            "Content-Length": String(total),
            "Accept-Ranges": "bytes",
        ])
        DispatchQueue.main.async { [weak self] in
            guard !record.isStopped else { return }
            record.task.didReceive(response)
            if total == 0 {
                record.task.didFinish()
                self?.deregister(record)
            } else if let self {
                self.queue.async {
                    self.decryptChunk(record: record, url: url, item: item, offset: 0, total: total)
                }
            }
        }
    }

    /// 200 分片解密（后台队列）：解一片 → 主线程投一片 → 再排下一片
    private func decryptChunk(record: TaskRecord, url: URL, item: VaultItem, offset: UInt64, total: UInt64) {
        guard !record.isStopped else { return }
        let end = min(offset + Self.maxResponseBytes, total)
        let data: Data
        do {
            data = try store.decryptItemRange(id: item.id, range: offset..<end).data
        } catch {
            // 响应头已发出：不能再发第二个响应，只能走 didFailWithError 收尾
            DispatchQueue.main.async { [weak self] in
                guard !record.isStopped else { return }
                record.task.didFailWithError(error)
                self?.deregister(record)
            }
            return
        }
        let isLast = end >= total
        DispatchQueue.main.async { [weak self] in
            guard !record.isStopped else { return }
            record.task.didReceive(data)
            if isLast {
                record.task.didFinish()
                self?.deregister(record)
            } else if let self {
                self.queue.async {
                    self.decryptChunk(record: record, url: url, item: item, offset: end, total: total)
                }
            }
        }
    }

    /// 错误/空响应统一收尾（主线程投递）
    private func finishPlain(_ record: TaskRecord, url: URL, status: Int, headers: [String: String]) {
        let response = Self.makeResponse(url: url, status: status, headers: headers)
        DispatchQueue.main.async { [weak self] in
            guard !record.isStopped else { return }
            record.task.didReceive(response)
            record.task.didFinish()
            self?.deregister(record)
        }
    }

    /// 任务完成后从活动表移除（stop 只负责取消，WebKit 完成后不保证回调 stop）
    private func deregister(_ record: TaskRecord) {
        recordsLock.lock()
        defer { recordsLock.unlock() }
        records.removeValue(forKey: ObjectIdentifier(record.task))
    }

    // MARK: - URL / Range 解析

    /// 从 vaultmedia://blob/<itemId> 提取条目 id（host 固定 "blob"，path 首段即 id）
    private static func itemId(from url: URL) -> String? {
        let path = url.path
        guard path.count > 1 else { return nil }
        let raw = String(path.dropFirst())
        guard !raw.isEmpty, !raw.contains("/") else { return nil }
        return raw.removingPercentEncoding ?? raw
    }

    /// 大小写不敏感地取 Range 请求头
    private static func rangeHeader(of request: URLRequest) -> String? {
        guard let fields = request.allHTTPHeaderFields else { return nil }
        for (name, value) in fields where name.lowercased() == "range" {
            return value
        }
        return nil
    }

    /// Range 解析结果
    private enum ParsedRange {
        /// 无 Range 头 → 200 全量
        case full
        /// 有效区间（半开），已截断到 2 MiB 上限
        case slice(Range<UInt64>)
        /// 不合法或不可满足 → 416
        case unsatisfiable
    }

    /// 解析 Range 请求头，支持 bytes=start-end / bytes=start- / bytes=-suffix
    private static func parseRange(header: String?, total: UInt64) -> ParsedRange {
        guard let header, !header.isEmpty else { return .full }
        // 只支持单区间；多区间（逗号分隔）按不可满足处理
        guard header.lowercased().hasPrefix("bytes="), !header.contains(",") else { return .unsatisfiable }
        let spec = header.dropFirst("bytes=".count).trimmingCharacters(in: .whitespaces)
        guard let dash = spec.firstIndex(of: "-") else { return .unsatisfiable }
        let startPart = spec[spec.startIndex..<dash].trimmingCharacters(in: .whitespaces)
        let endPart = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)

        if startPart.isEmpty {
            // 后缀式 bytes=-suffix：取文件末尾 suffix 字节；suffix 超过文件长则取整文件
            guard let suffix = UInt64(endPart), suffix > 0, total > 0 else { return .unsatisfiable }
            let start = suffix >= total ? 0 : total - suffix
            return .slice(cap(start..<total))
        }
        guard total > 0, let start = UInt64(startPart), start < total else { return .unsatisfiable }
        if endPart.isEmpty {
            // 开放式 bytes=start-
            return .slice(cap(start..<total))
        }
        guard let endInclusive = UInt64(endPart), endInclusive >= start else { return .unsatisfiable }
        // end 超过文件末尾按文件末尾处理（HTTP 规范允许）
        let endExclusive = min(endInclusive + 1, total)
        return .slice(cap(start..<endExclusive))
    }

    /// 区间长度截断到 maxResponseBytes，保持 Content-Range 与实际响应体一致
    private static func cap(_ range: Range<UInt64>) -> Range<UInt64> {
        let length = range.upperBound - range.lowerBound
        guard length > maxResponseBytes else { return range }
        return range.lowerBound..<(range.lowerBound + maxResponseBytes)
    }

    /// 构造 HTTP 响应（统一带 Cache-Control: no-store，密文内容绝不允许被中间层缓存；
    /// 另带跨协议放行头：vaultapp:// 页面加载 vaultmedia:// 媒体资源属于跨源请求，缺 ACAO 会被 WebKit 拦截）
    private static func makeResponse(url: URL, status: Int, headers: [String: String]) -> URLResponse {
        var all = [
            "Cache-Control": "no-store",
            "Access-Control-Allow-Origin": "*",
        ]
        for (key, value) in headers {
            all[key] = value
        }
        return HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: all)
            ?? URLResponse(url: url, mimeType: nil, expectedContentLength: -1, textEncodingName: nil)
    }
}
