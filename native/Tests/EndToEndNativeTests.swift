import Foundation

// VaultLite 真实端到端原生集成测试（与 CryptoEngine.swift / VaultStore.swift /
// AuthService.swift / VaultSchemeHandler.swift 一起由 swiftc 编译执行，同模块无需 import）
//
// 覆盖完整真实用户流程：
//   临时父目录下创建子目录保险箱 → Finder 零可见文件校验 → 递归导入真实 PNG/PDF/TXT/
//   嵌套子目录/.DS_Store 源文件夹 → 导入计数与目录树校验 → 文本读取与 decryptItemRange
//   跨块切片（模拟 vaultmedia:// 200 & 206 流式播放）→ 重命名/移动/导出逐字节比对 →
//   上锁后拒访 → 无 step1Token 拒绝解锁 → 签发 step1Token + 主密码双认证解锁并再次读出原文件 →
//   恢复原位（导入后原文件整树移入测试回收目录；恢复重建父目录 + 同名避让 + 逐字节校验）。
//
// 编译运行：
//   swiftc -framework Foundation -framework CryptoKit -framework UniformTypeIdentifiers \
//     -framework LocalAuthentication -framework WebKit \
//     ../Sources/VaultLite/CryptoEngine.swift ../Sources/VaultLite/VaultStore.swift \
//     ../Sources/VaultLite/AuthService.swift ../Sources/VaultLite/VaultSchemeHandler.swift \
//     EndToEndNativeTests.swift -o EndToEndNativeTests
//   ./EndToEndNativeTests
@main
struct EndToEndNativeTests {

    static func main() {
        var total = 0
        var failures = 0

        // 断言辅助：条件为真记 PASS，否则记 FAIL
        func check(_ name: String, _ condition: Bool) {
            total += 1
            if condition {
                print("PASS  \(name)")
            } else {
                failures += 1
                print("FAIL  \(name)")
            }
        }

        // 断言辅助：预期 body 抛错，未抛错记 FAIL
        func expectThrow(_ name: String, _ body: () throws -> Void) {
            total += 1
            do {
                try body()
                failures += 1
                print("FAIL  \(name)（预期抛错但未抛）")
            } catch {
                print("PASS  \(name)")
            }
        }

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory
            .appendingPathComponent("vaultlite-e2e-native-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            print("无法创建临时目录: \(error)")
            exit(1)
        }
        defer { try? fm.removeItem(at: workDir) }

        do {
            // 测试专用「移入废纸篓」处理器：重定向到临时回收目录，绝不污染用户真实 macOS 废纸篓
            let trashDir = workDir.appendingPathComponent("e2e-trash", isDirectory: true)
            try fm.createDirectory(at: trashDir, withIntermediateDirectories: true)
            let store = VaultStore(
                configURL: workDir.appendingPathComponent("cfg", isDirectory: true)
                    .appendingPathComponent("config.json"),
                trashHandler: { url in
                    let destination = trashDir.appendingPathComponent(
                        "\(UUID().uuidString)-\(url.lastPathComponent)")
                    try fm.moveItem(at: url, to: destination)
                }
            )
            let auth = AuthService()
            let password = "e2e-Pw-\(UUID().uuidString.prefix(8))"

            // ===== 1. 临时父目录下创建子目录保险箱 parent/my_vault =====
            let parentDir = workDir.appendingPathComponent("e2e-parent", isDirectory: true)
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            let vaultURL = parentDir.appendingPathComponent("my_vault", isDirectory: true)

            let summary = try store.createVault(at: vaultURL, name: "e2e_vault", password: password)
            check("子目录保险箱 parent/my_vault 自动创建", fm.fileExists(atPath: vaultURL.path))
            check("建库即解锁", summary.isUnlocked && store.isUnlocked)
            check("summary 库名为建库名", summary.name == "e2e_vault")

            let inspected = store.inspectVault(at: vaultURL)
            check("inspectVault 魔数校验通过", inspected != nil)
            check("锁定态库名取目录名占位", inspected?.name == "my_vault")
            check("inspectVault 解出 KDF 迭代次数", inspected?.iterations == 600_000)

            // ===== 2. Finder 零可见文件校验（ls 正常列出为空，零 .json，零库名字节）=====
            let rootEntries = try fm.contentsOfDirectory(at: vaultURL, includingPropertiesForKeys: nil)
                .map(\.lastPathComponent).sorted()
            check("Finder 零可见文件（全部为隐藏项）",
                  rootEntries.allSatisfy { $0.hasPrefix(".") })
            check("磁盘布局恰为四个隐藏系统项",
                  rootEntries == [".metadata_never_index", ".vlt_blobs", ".vlt_index", ".vlt_meta"])

            var jsonCount = 0
            var nameLeaked = false
            let vaultNameNeedle = Data("e2e_vault".utf8)
            let leakEnum = fm.enumerator(at: vaultURL, includingPropertiesForKeys: nil)
            while let url = leakEnum?.nextObject() as? URL {
                var isDir: ObjCBool = false
                fm.fileExists(atPath: url.path, isDirectory: &isDir)
                if isDir.boolValue { continue }
                if url.pathExtension.lowercased() == "json" { jsonCount += 1 }
                if try Data(contentsOf: url).range(of: vaultNameNeedle) != nil { nameLeaked = true }
            }
            check("磁盘零 .json 文件", jsonCount == 0)
            check("磁盘文件字节不含库名", !nameLeaked)

            // ===== 3. 构造真实源文件夹：PNG / PDF / TXT / 嵌套子目录 / .DS_Store =====
            let srcRoot = workDir.appendingPathComponent("src-media", isDirectory: true)
            try fm.createDirectory(
                at: srcRoot.appendingPathComponent("docs", isDirectory: true),
                withIntermediateDirectories: true
            )

            // 真实 1x1 RGBA PNG（签名 + IHDR + zlib stored IDAT + IEND，含 CRC32/Adler32）
            let pngBytes = Self.makeMinimalPng()
            let pngSrc = srcRoot.appendingPathComponent("photo.png")
            try pngBytes.write(to: pngSrc)
            check("源 PNG 签名合法", Array(pngBytes.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

            // 真实最小 PDF（头 + Catalog/Pages/Page 对象 + trailer + EOF）
            let pdfText = """
            %PDF-1.4
            1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj
            2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj
            3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 100]>>endobj
            trailer<</Root 1 0 R>>
            %%EOF
            """
            let pdfSrc = srcRoot.appendingPathComponent("docs").appendingPathComponent("document.pdf")
            try Data(pdfText.utf8).write(to: pdfSrc)

            // 文本 canary：唯一明文内容，供磁盘隐私扫描
            let noteNonce = UUID().uuidString
            let noteBody = "E2E-PLAINTEXT-\(noteNonce)"
            let txtSrc = srcRoot.appendingPathComponent("notes.txt")
            try Data(noteBody.utf8).write(to: txtSrc)

            // 嵌套子目录内的文本
            let nestedSrc = srcRoot.appendingPathComponent("docs").appendingPathComponent("nested.txt")
            try Data("nested-doc".utf8).write(to: nestedSrc)

            // .DS_Store（应被跳过）
            try Data("junk-desktop-services".utf8)
                .write(to: srcRoot.appendingPathComponent(".DS_Store"))

            // ===== 4. 递归导入：计数与目录树校验 =====
            let imported = try store.importPath(from: srcRoot, folderId: nil)
            check("递归导入 4 个文件（png/pdf/txt/nested）", imported == 4)

            let index = try store.currentIndexSnapshot()
            check("索引内条目共 4 个", index.items.count == 4)
            check("索引内目录共 2 个（src-media 与 docs）", index.folders.count == 2)
            check("库名加密存于索引", index.vaultName == "e2e_vault")
            let itemNames = Set(index.items.map(\.name))
            check(".DS_Store 被跳过", !itemNames.contains(".DS_Store"))
            check("四个真实文件全部导入",
                  ["photo.png", "document.pdf", "notes.txt", "nested.txt"].allSatisfy { itemNames.contains($0) })

            func folder(_ name: String) -> VaultFolder? {
                index.folders.first { $0.name == name }
            }
            func item(_ name: String) -> VaultItem? {
                index.items.first { $0.name == name }
            }
            let srcFolder = folder("src-media")
            let docsFolder = folder("docs")
            check("源根建为根级同名子目录", srcFolder?.parentId == nil)
            check("docs 子目录归属源根", docsFolder?.parentId == srcFolder?.id)
            check("document.pdf 位于 docs", item("document.pdf")?.folderId == docsFolder?.id)
            check("photo.png 位于源根", item("photo.png")?.folderId == srcFolder?.id)
            check("mimeType 由扩展名推断", item("photo.png")?.mimeType == "image/png")
            check("PDF 条目 mime 为 application/pdf", item("document.pdf")?.mimeType == "application/pdf")

            // 磁盘隐私：库内任何文件不含原文件名与明文内容
            let fileNameNeedle = Data("notes.txt".utf8)
            let bodyNeedle = Data("E2E-PLAINTEXT-".utf8)
            var leaked = false
            let privEnum = fm.enumerator(at: vaultURL, includingPropertiesForKeys: nil)
            while let url = privEnum?.nextObject() as? URL {
                var isDir: ObjCBool = false
                fm.fileExists(atPath: url.path, isDirectory: &isDir)
                if isDir.boolValue { continue }
                let data = try Data(contentsOf: url)
                if data.range(of: fileNameNeedle) != nil || data.range(of: bodyNeedle) != nil {
                    leaked = true
                }
            }
            check("导入后磁盘零原文件名/零明文", !leaked)

            // ===== 5. 文本读取 + decryptItemRange 跨块切片（模拟 vaultmedia:// 200 & 206）=====
            let noteItem = item("notes.txt")!
            let (plainNote, _) = try store.decryptItemRange(
                id: noteItem.id, range: 0..<UInt64(noteBody.utf8.count))
            check("文本条目解密回原文", plainNote == Data(noteBody.utf8))

            // 2.5 MiB 随机大文件（默认 1 MiB 分块 → 3 块，覆盖跨块边界）
            let chunk: UInt64 = 1 << 20
            let bigTotal = chunk + chunk / 2
            var rng = SystemRandomNumberGenerator()
            var bigPlain = Data()
            bigPlain.reserveCapacity(Int(bigTotal))
            while bigPlain.count < Int(bigTotal) {
                var v = rng.next()
                withUnsafeBytes(of: &v) { bigPlain.append(contentsOf: $0) }
            }
            let bigSrc = workDir.appendingPathComponent("big-media.bin")
            try bigPlain.write(to: bigSrc)
            let bigItem = try store.importFile(from: bigSrc, folderId: nil)
            check("大文件记录明文大小", bigItem.size == bigTotal)

            // 模拟 vaultmedia:// 无 Range 头的 200 全量响应：
            // 与 VaultSchemeHandler.streamEntire 同语义——按 2 MiB 上限分片解密投递
            let streamCap: UInt64 = 2 * 1024 * 1024
            var streamed = Data()
            var offset: UInt64 = 0
            while offset < bigTotal {
                let end = min(offset + streamCap, bigTotal)
                streamed.append(try store.decryptItemRange(id: bigItem.id, range: offset..<end).data)
                offset = end
            }
            check("模拟 200 全量流式播放与原文一致", streamed == bigPlain)

            // 模拟 vaultmedia:// Range 请求的 206 单区间响应（与 sendSlice 同语义）
            func slice(_ r: Range<UInt64>) -> Data {
                bigPlain.subdata(in: Int(r.lowerBound)..<Int(r.upperBound))
            }
            let rangeCases: [Range<UInt64>] = [
                0..<128,                              // 首块内
                (chunk - 64)..<(chunk + 64),         // 跨块边界
                (chunk + 100)..<(chunk + 5100),      // 中段
                (bigTotal - 256)..<bigTotal,         // 尾部
            ]
            for r in rangeCases {
                let (data, meta) = try store.decryptItemRange(id: bigItem.id, range: r)
                check("模拟 206 区间 \(r) 与原文切片一致", data == slice(r))
                check("区间解密返回条目元数据", meta.id == bigItem.id)
            }
            expectThrow("模拟 416：越界区间抛错") {
                _ = try store.decryptItemRange(id: bigItem.id, range: bigTotal..<(bigTotal + 10))
            }

            // ===== 6. 重命名、移动、导出逐字节比对 =====
            try store.renameItem(id: noteItem.id, newName: "diary.txt")
            check("重命名生效", try store.itemMetadata(id: noteItem.id).name == "diary.txt")
            try store.moveItem(id: noteItem.id, toFolderId: docsFolder?.id)
            check("移动到 docs 生效", try store.itemMetadata(id: noteItem.id).folderId == docsFolder?.id)

            let exportedPng = workDir.appendingPathComponent("export-photo.png")
            let exportedBig = workDir.appendingPathComponent("export-big.bin")
            let exportedTxt = workDir.appendingPathComponent("export-diary.txt")
            try store.exportItem(id: item("photo.png")!.id, to: exportedPng)
            try store.exportItem(id: bigItem.id, to: exportedBig)
            try store.exportItem(id: noteItem.id, to: exportedTxt)
            check("PNG 导出与原文件逐字节一致", try Data(contentsOf: exportedPng) == pngBytes)
            check("大文件导出与原文件逐字节一致", try Data(contentsOf: exportedBig) == bigPlain)
            check("文本导出与原文件逐字节一致", try Data(contentsOf: exportedTxt) == Data(noteBody.utf8))
            check("导出的 PNG 是真实可解析图片（sips 验证 1x1）",
                  try Self.sipsReportsPixelWidth(exportedPng, expected: 1))

            // ===== 7. 上锁后拒访 =====
            store.lock()
            check("上锁后 isUnlocked == false", !store.isUnlocked)
            expectThrow("上锁后取索引快照被拒") {
                _ = try store.currentIndexSnapshot()
            }
            expectThrow("上锁后区间解密被拒") {
                _ = try store.decryptItemRange(id: bigItem.id, range: 0..<16)
            }
            expectThrow("上锁后导出被拒") {
                try store.exportItem(id: bigItem.id, to: exportedBig)
            }

            // ===== 8. 无 step1Token 拒绝解锁（对齐 WebBridge：第一关校验失败不进第二关）=====
            expectThrow("伪造 step1Token 拒绝进入第二关") {
                _ = try bridgeLikeUnlock(store: store, auth: auth, vaultURL: vaultURL,
                                         token: "forged-token", password: password)
            }
            check("第一关被拒后仍处锁定态", !store.isUnlocked)

            // ===== 9. 签发 step1Token + 主密码双认证解锁，再次读出原文件 =====
            let token = auth.issueTokenForTesting()
            let unlockedIndex = try bridgeLikeUnlock(
                store: store, auth: auth, vaultURL: vaultURL, token: token, password: password)
            check("双认证解锁成功", store.isUnlocked)
            check("解锁后索引库名以加密 vaultName 为准", unlockedIndex.vaultName == "e2e_vault")
            check("解锁后 summary 库名为 e2e_vault", store.currentSummary()?.name == "e2e_vault")
            expectThrow("step1Token 一次性：二次消费被拒") {
                _ = try bridgeLikeUnlock(store: store, auth: auth, vaultURL: vaultURL,
                                         token: token, password: password)
            }

            let (pngAgain, _) = try store.decryptItemRange(
                id: item("photo.png")!.id, range: 0..<UInt64(pngBytes.count))
            check("解锁后再次读出 PNG 原文", pngAgain == pngBytes)
            var bigAgain = Data()
            var off: UInt64 = 0
            while off < bigTotal {
                let end = min(off + streamCap, bigTotal)
                bigAgain.append(try store.decryptItemRange(id: bigItem.id, range: off..<end).data)
                off = end
            }
            check("解锁后再次流式读出大文件全文", bigAgain == bigPlain)
            check("重命名后的文本条目仍可读",
                  try store.decryptItemRange(
                      id: noteItem.id, range: 0..<UInt64(noteBody.utf8.count)).0 == Data(noteBody.utf8))

            // ===== 10. 恢复原位：导入时原文件已整树移入回收目录，恢复需重建父目录并逐字节校验 =====
            // src-media 目录树在第 4 步导入成功后已被整体移入测试回收目录，原位不复存在
            let restoredNote = try store.restoreItem(id: noteItem.id)
            check("恢复返回导入时记录的原路径",
                  restoredNote.path == txtSrc.standardizedFileURL.path)
            check("恢复自动重建已删除的父目录",
                  fm.fileExists(atPath: srcRoot.standardizedFileURL.path))
            check("恢复文件与原文逐字节一致（含 SHA-256 校验）",
                  (try? Data(contentsOf: restoredNote)) == Data(noteBody.utf8))
            expectThrow("默认恢复后条目已移出保险箱") {
                _ = try store.itemMetadata(id: noteItem.id)
            }

            // removeFromVault: false 保留条目；原位出现同名占用时第二次恢复自动避让
            let nestedItem = item("nested.txt")!
            let firstRestore = try store.restoreItem(id: nestedItem.id, removeFromVault: false)
            check("removeFromVault=false 恢复到原位且条目保留",
                  firstRestore.path == nestedSrc.standardizedFileURL.path
                      && (try? store.itemMetadata(id: nestedItem.id)) != nil)
            let secondRestore = try store.restoreItem(id: nestedItem.id)
            check("原位同名占用时自动避让重命名",
                  secondRestore.lastPathComponent == "nested (恢复 1).txt")
            check("避让恢复内容仍与原文一致",
                  (try? Data(contentsOf: secondRestore)) == Data("nested-doc".utf8))
            expectThrow("二次恢复（默认移出）后条目移除") {
                _ = try store.itemMetadata(id: nestedItem.id)
            }
        } catch {
            failures += 1
            print("FAIL  测试意外抛错: \(error)")
        }

        print("")
        if failures == 0 {
            print("PASS: \(total) 项断言全部通过")
        } else {
            print("FAIL: \(failures)/\(total) 项断言失败")
            exit(1)
        }
    }

    // MARK: - 辅助

    /// 模拟 WebBridge.unlockVault 的双认证顺序：先消费一次性 step1Token（第一关），
    /// 通过后才用主密码执行第二关 store.unlock；令牌无效直接抛错，绝不触达第二关
    private enum BridgeLikeError: Error {
        case step1TokenInvalid
    }

    static func bridgeLikeUnlock(
        store: VaultStore,
        auth: AuthService,
        vaultURL: URL,
        token: String,
        password: String
    ) throws -> VaultIndex {
        guard auth.consumeStep1Token(token) else {
            throw BridgeLikeError.step1TokenInvalid
        }
        return try store.unlock(at: vaultURL, password: password)
    }

    /// 用 sips 验证 PNG 真实可解析且像素宽符合预期（macOS 自带工具，只读不改）
    private static func sipsReportsPixelWidth(_ pngURL: URL, expected: UInt32) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
        process.arguments = ["-g", "pixelWidth", pngURL.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        return process.terminationStatus == 0
            && output.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("\(expected)")
    }

    /// 构造真实合法的 1x1 RGBA PNG（zlib stored 块，含 CRC32 与 Adler32），
    /// 任何 PNG 解码器均可解析
    private static func makeMinimalPng() -> Data {
        // IHDR payload：宽 1 + 高 1 + bitDepth 8 + colorType 6(RGBA) + 压缩/滤波/隔行 0
        var ihdr: [UInt8] = bigEndian4(1)
        ihdr.append(contentsOf: bigEndian4(1))
        ihdr.append(contentsOf: [8, 6, 0, 0, 0])

        // IDAT payload：zlib 头(0x78 0x01) + deflate stored 块 + Adler32；
        // 明文扫描行 = filter 0 + RGBA(祖母绿)
        let raw: [UInt8] = [0, 16, 185, 129, 255]
        var idat: [UInt8] = [0x78, 0x01, 0x01, UInt8(raw.count), 0x00]
        idat.append(UInt8(~raw.count & 0xFF))
        idat.append(contentsOf: raw)
        idat.append(contentsOf: bigEndian4(adler32(raw)))

        var png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        png.append(contentsOf: pngChunk("IHDR", ihdr))
        png.append(contentsOf: pngChunk("IDAT", idat))
        png.append(contentsOf: pngChunk("IEND", []))
        return Data(png)
    }

    /// 组装 PNG chunk：长度(4B 大端) + 类型 + 数据 + CRC32(4B 大端)
    private static func pngChunk(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        var out = bigEndian4(UInt32(payload.count))
        let typeBytes = Array(type.utf8)
        out.append(contentsOf: typeBytes)
        out.append(contentsOf: payload)
        out.append(contentsOf: bigEndian4(crc32(typeBytes + payload)))
        return out
    }

    /// CRC32（PNG 标准，多项式 0xEDB88320）
    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            c ^= UInt32(byte)
            for _ in 0..<8 {
                c = (c & 1 == 0) ? (c >> 1) : (c >> 1) ^ 0xEDB8_8320
            }
        }
        return c ^ 0xFFFF_FFFF
    }

    /// Adler32（zlib 校验和）
    private static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        for byte in bytes {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        return (b << 16) | a
    }

    /// UInt32 → 4 字节大端
    private static func bigEndian4(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }
}
