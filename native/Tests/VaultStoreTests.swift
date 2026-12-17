import Foundation
import CryptoKit

// VaultStore / AuthService 独立可执行测试入口（与 CryptoEngine.swift / VaultStore.swift /
// AuthService.swift 一起由 swiftc 编译执行，同模块因此无需额外 import）
//
// 编译运行：
//   swiftc -framework Foundation -framework CryptoKit -framework UniformTypeIdentifiers \
//     -framework LocalAuthentication \
//     ../Sources/VaultLite/CryptoEngine.swift ../Sources/VaultLite/VaultStore.swift \
//     ../Sources/VaultLite/AuthService.swift VaultStoreTests.swift -o VaultStoreTests
//   ./VaultStoreTests
@main
struct VaultStoreTests {

    static var failures = 0
    static var total = 0

    static func main() {
        var totalAll = 0
        var failuresAll = 0

        // 断言辅助：条件为真记 PASS，否则记 FAIL
        func check(_ name: String, _ condition: Bool) {
            totalAll += 1
            if condition {
                print("PASS  \(name)")
            } else {
                failuresAll += 1
                print("FAIL  \(name)")
            }
        }

        // 断言辅助：预期 body 抛错，未抛错记 FAIL
        func expectThrow(_ name: String, _ body: () throws -> Void) {
            totalAll += 1
            do {
                try body()
                failuresAll += 1
                print("FAIL  \(name)（预期抛错但未抛）")
            } catch {
                print("PASS  \(name)")
            }
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vaultlite-store-tests-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            print("无法创建临时目录: \(error)")
            exit(1)
        }
        defer { try? FileManager.default.removeItem(at: workDir) }

        func tempURL(_ name: String) -> URL {
            workDir.appendingPathComponent(name)
        }

        // 每组测试独立的注入式 configURL，确保不污染用户真实 ~/.vaultlite/config.json
        func configURL(_ slot: String) -> URL {
            workDir.appendingPathComponent("cfg-\(slot)", isDirectory: true)
                .appendingPathComponent("config.json")
        }

        /// 测试专用「移入废纸篓」处理器：重定向到临时回收目录，
        /// 绝不把测试文件扔进用户真实 macOS 废纸篓（隐私红线）
        func makeTrashHandler(_ slot: String) throws -> (URL) throws -> Void {
            let trashDir = workDir.appendingPathComponent("trash-\(slot)", isDirectory: true)
            try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
            return { url in
                let destination = trashDir.appendingPathComponent(
                    "\(UUID().uuidString)-\(url.lastPathComponent)")
                try FileManager.default.moveItem(at: url, to: destination)
            }
        }

        /// 读取指定槽位回收目录内的全部条目
        func trashedEntries(_ slot: String) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(
                at: workDir.appendingPathComponent("trash-\(slot)", isDirectory: true),
                includingPropertiesForKeys: nil)) ?? []
        }

        do {
            // ===== 1. createVault → lock → 错误密码 unlock 失败 → 正确密码 unlock 成功 =====
            do {
                let fm = FileManager.default
                let store = VaultStore(configURL: configURL("1"), trashHandler: try makeTrashHandler("1"))
                let vaultURL = tempURL("vault-basic")

                let summary = try store.createVault(at: vaultURL, name: "BasicVault", password: "correct-horse")
                check("createVault 返回解锁态 summary", summary.isUnlocked)
                check("新库计数为 0", summary.itemCount == 0 && summary.folderCount == 0)
                check("createVault 后 isUnlocked", store.isUnlocked)
                check(".vlt_meta 已落盘",
                      fm.fileExists(atPath: vaultURL.appendingPathComponent(".vlt_meta").path))
                check(".vlt_blobs 隐藏目录已创建",
                      fm.fileExists(atPath: vaultURL.appendingPathComponent(".vlt_blobs").path))
                check(".vlt_index 已落盘（加密索引）",
                      fm.fileExists(atPath: vaultURL.appendingPathComponent(".vlt_index").path))
                check("createVault 自动写入 .metadata_never_index",
                      fm.fileExists(atPath: vaultURL.appendingPathComponent(".metadata_never_index").path))

                // 硬断言：Finder 零可见文件（`ls` 正常列出为空，全部条目均为 "." 前缀隐藏项）
                let allEntries = try fm.contentsOfDirectory(at: vaultURL, includingPropertiesForKeys: nil)
                check("加密库目录零非隐藏可见文件（ls 列出为空）",
                      allEntries.allSatisfy { $0.lastPathComponent.hasPrefix(".") })

                // 硬断言：递归零 .json 文件
                var jsonCount = 0
                let jsonEnum = fm.enumerator(at: vaultURL, includingPropertiesForKeys: nil)
                while let url = jsonEnum?.nextObject() as? URL {
                    if url.pathExtension.lowercased() == "json" { jsonCount += 1 }
                }
                check("磁盘零 .json 文件", jsonCount == 0)

                // 硬断言：所有磁盘文件字节不含明文库名（库名只存在于加密索引）
                let vaultNameNeedle = Data("BasicVault".utf8)
                var nameLeaked = false
                let nameEnum = fm.enumerator(at: vaultURL, includingPropertiesForKeys: nil)
                while let url = nameEnum?.nextObject() as? URL {
                    var isDir: ObjCBool = false
                    fm.fileExists(atPath: url.path, isDirectory: &isDir)
                    if isDir.boolValue { continue }
                    if try Data(contentsOf: url).range(of: vaultNameNeedle) != nil { nameLeaked = true }
                }
                check("磁盘文件字节不含库名", !nameLeaked)

                expectThrow("重复 createVault 应抛错") {
                    _ = try store.createVault(at: vaultURL, name: "dup", password: "y")
                }

                let meta = store.inspectVault(at: vaultURL)
                check("inspectVault 读到元数据（name 取目录名占位）",
                      meta?.name == "vault-basic" && meta?.vaultId == summary.vaultId)
                check("meta 记录 KDF 迭代次数与版本",
                      meta?.iterations == 600_000 && meta?.version == 1)
                check("inspectVault 对无效路径返回 nil", store.inspectVault(at: tempURL("no-such-vault")) == nil)

                store.lock()
                check("lock 后 isUnlocked == false", !store.isUnlocked)
                check("lock 后 currentSummary 为 nil", store.currentSummary() == nil)
                expectThrow("锁定后取索引快照应抛错") {
                    _ = try store.currentIndexSnapshot()
                }

                expectThrow("错误密码 unlock 应失败") {
                    _ = try store.unlock(at: vaultURL, password: "wrong-password")
                }
                check("错误密码后仍锁定", !store.isUnlocked)

                // 删除标记文件验证 unlock 路径会自动补写
                try fm.removeItem(at: vaultURL.appendingPathComponent(".metadata_never_index"))
                let index = try store.unlock(at: vaultURL, password: "correct-horse")
                check("unlock 自动补写 .metadata_never_index",
                      fm.fileExists(atPath: vaultURL.appendingPathComponent(".metadata_never_index").path))
                check("正确密码 unlock 成功", store.isUnlocked)
                check("unlock 返回空索引", index.folders.isEmpty && index.items.isEmpty)
                check("解锁后索引内 vaultName 为建库名", index.vaultName == "BasicVault")
                let snap = try store.currentIndexSnapshot()
                check("解锁后索引快照可取", snap == index)
                check("currentSummary 反映解锁态", store.currentSummary()?.isUnlocked == true)
                check("解锁后库名以加密索引为准", store.currentSummary()?.name == "BasicVault")
            }

            // ===== 2. 多级目录、重命名、导入文件，磁盘零明文/零原文件名 =====
            do {
                let fm = FileManager.default
                let store = VaultStore(configURL: configURL("2"), trashHandler: try makeTrashHandler("2"))
                let vaultURL = tempURL("vault-privacy")
                _ = try store.createVault(at: vaultURL, name: "PrivacyVault", password: "pw-privacy")

                let photos = try store.createFolder(name: "Photos", parentId: nil)
                let trip = try store.createFolder(name: "2024", parentId: photos.id)
                try store.renameFolder(id: trip.id, newName: "2025")
                expectThrow("重命名不存在的目录应抛错") {
                    try store.renameFolder(id: "no-such-folder", newName: "x")
                }

                // canary 文件：唯一文件名 + 唯一明文内容，用于磁盘隐私扫描
                let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                let canaryName = "canary-\(nonce.prefix(8)).txt"
                let canaryBody = "CANARY-PLAINTEXT-\(nonce)"
                let src = tempURL(canaryName)
                try canaryBody.data(using: .utf8)!.write(to: src)

                let item = try store.importFile(from: src, folderId: trip.id, removeOriginal: false)
                check("条目保留原文件名（仅存于加密索引）", item.name == canaryName)
                check("mimeType 由 UTType 推断为 text/plain", item.mimeType == "text/plain")
                check("记录 SHA-256 摘要", item.sha256.count == 64)
                check("记录明文大小", item.size == UInt64(canaryBody.utf8.count))

                let meta2 = try store.itemMetadata(id: item.id)
                check("itemMetadata 返回正确归属", meta2.folderId == trip.id)

                try store.renameItem(id: item.id, newName: "renamed-\(nonce.prefix(4)).txt")
                try store.moveItem(id: item.id, toFolderId: photos.id)
                check("renameItem 生效", try store.itemMetadata(id: item.id).name == "renamed-\(nonce.prefix(4)).txt")
                check("moveItem 生效", try store.itemMetadata(id: item.id).folderId == photos.id)

                // 磁盘隐私检查：blob 文件名 = itemId.vlt
                let blobsURL = vaultURL.appendingPathComponent(".vlt_blobs", isDirectory: true)
                let blobFiles = try fm.contentsOfDirectory(at: blobsURL, includingPropertiesForKeys: nil)
                check("blob 路径只含内部 id", blobFiles.map(\.lastPathComponent) == ["\(item.id).vlt"])

                // 磁盘隐私检查：vault 目录下任何文件都不含库名、原文件名与明文内容
                let vaultNeedle = Data("PrivacyVault".utf8)
                let nameNeedle = canaryName.prefix(10).data(using: .utf8)!
                let bodyNeedle = canaryBody.prefix(16).data(using: .utf8)!
                var scanned = 0
                let enumerator = fm.enumerator(at: vaultURL, includingPropertiesForKeys: nil)
                while let url = enumerator?.nextObject() as? URL {
                    var isDir: ObjCBool = false
                    fm.fileExists(atPath: url.path, isDirectory: &isDir)
                    if isDir.boolValue { continue }
                    let data = try Data(contentsOf: url)
                    scanned += 1
                    check("磁盘文件 \(url.lastPathComponent) 不含库名", data.range(of: vaultNeedle) == nil)
                    check("磁盘文件 \(url.lastPathComponent) 不含原文件名", data.range(of: nameNeedle) == nil)
                    check("磁盘文件 \(url.lastPathComponent) 不含明文内容", data.range(of: bodyNeedle) == nil)
                }
                check("隐私扫描覆盖 meta/index/blobs", scanned >= 3)

                expectThrow("导入到不存在的目录应抛错") {
                    _ = try store.importFile(from: src, folderId: "no-such-folder", removeOriginal: false)
                }
            }

            // ===== 2b. importPath 递归导入目录：子目录树还原、系统文件跳过、防自导入、零明文落盘 =====
            do {
                let fm = FileManager.default
                let store = VaultStore(configURL: configURL("2b"), trashHandler: try makeTrashHandler("2b"))
                let vaultURL = tempURL("vault-recursion")

                // 构造源目录树：嵌套子文件夹 + .DS_Store + 隐藏文件 + 子目录内符号链接
                let srcRoot = tempURL("import-src")
                func mkSrc(_ relPath: String, _ content: String) throws {
                    let url = relPath.split(separator: "/").reduce(into: srcRoot) {
                        $0.appendPathComponent(String($1))
                    }
                    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(content.utf8).write(to: url)
                }
                let nonce = UUID().uuidString
                let canaryName = "canary-\(nonce.prefix(8)).bin"
                let canaryBody = "RECURSIVE-CANARY-\(nonce)"
                try mkSrc(".DS_Store", "junk-desktop-services")
                try mkSrc("a.txt", "alpha")
                try mkSrc("sub1/b.txt", "bravo")
                try mkSrc("sub1/deep/\(canaryName)", canaryBody)
                try mkSrc("sub2/.hidden.txt", "should-be-skipped")
                try mkSrc("sub2/d.txt", "delta")
                try fm.createSymbolicLink(
                    atPath: srcRoot.appendingPathComponent("sub1").appendingPathComponent("link-to-a.txt").path,
                    withDestinationPath: "../a.txt"
                )

                _ = try store.createVault(at: vaultURL, name: "RecVault", password: "pw-rec")
                let target = try store.createFolder(name: "target", parentId: nil)

                // 防自导入：导入保险箱根目录自身返回 0，且不建子目录
                let foldersBefore = try store.currentIndexSnapshot().folders.count
                let selfCount = try store.importPath(from: vaultURL, folderId: target.id)
                check("导入保险箱根目录自身返回 0（防自导入）", selfCount == 0)
                check("防自导入不建同名子目录",
                      try store.currentIndexSnapshot().folders.count == foldersBefore)
                check("导入 .vlt_meta 系统文件被拦截",
                      try store.importPath(from: vaultURL.appendingPathComponent(".vlt_meta"), folderId: target.id) == 0)
                check("导入 .vlt_index 系统文件被拦截",
                      try store.importPath(from: vaultURL.appendingPathComponent(".vlt_index"), folderId: target.id) == 0)
                check("导入 .vlt_blobs 密文目录被拦截",
                      try store.importPath(
                          from: vaultURL.appendingPathComponent(".vlt_blobs"), folderId: target.id) == 0)

                // 不误拦不相关子路径：库根下的普通文件（如用户手动放入）正常导入
                let looseURL = vaultURL.appendingPathComponent("loose-note.txt")
                try Data("loose-file-in-vault-root".utf8).write(to: looseURL)
                check("库根下普通文件不被防自导入守卫误拦",
                      try store.importPath(from: looseURL, folderId: target.id, removeOriginal: false) == 1)

                // 指向目录的符号链接整体跳过
                let linkURL = tempURL("import-link")
                try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: srcRoot.path)
                check("顶层符号链接跳过不导入", try store.importPath(from: linkURL, folderId: target.id) == 0)

                // 普通文件路径直接导入返回 1
                check("importPath 对普通文件返回 1",
                      try store.importPath(
                          from: srcRoot.appendingPathComponent("a.txt"), folderId: nil, removeOriginal: false) == 1)

                let imported = try store.importPath(from: srcRoot, folderId: target.id, removeOriginal: false)
                check("递归导入返回累计文件数（4 个普通文件）", imported == 4)

                let index = try store.currentIndexSnapshot()
                // a.txt 已由上一行单独导入过一次，loose-note.txt 亦已导入，共 6 个条目
                check("条目共 6 个（含单独导入的 a.txt 与 loose-note.txt）", index.items.count == 6)
                let names = Set(index.items.map(\.name))
                check(".DS_Store 被跳过", !names.contains(".DS_Store"))
                check("隐藏文件 .hidden.txt 被跳过", !names.contains(".hidden.txt"))
                check("目录内符号链接被跳过", !names.contains("link-to-a.txt"))
                check("canary 嵌套文件已导入", names.contains(canaryName))

                // 子目录树还原：import-src → sub1/sub2 → deep
                func findFolder(_ name: String, _ parent: String?) -> VaultFolder? {
                    index.folders.first { $0.name == name && $0.parentId == parent }
                }
                let srcFolder = findFolder("import-src", target.id)
                let sub1 = findFolder("sub1", srcFolder?.id)
                let sub2 = findFolder("sub2", srcFolder?.id)
                let deep = findFolder("deep", sub1?.id)
                check("源根目录建为同名子目录", srcFolder != nil)
                check("一级子目录归属源根", sub1 != nil && sub2 != nil)
                check("嵌套二级子目录归属正确", deep != nil)

                func findItem(_ name: String) -> VaultItem? {
                    index.items.first { $0.name == name }
                }
                // a.txt 有两份（先单独导入到根层级，后随目录树递归导入）：分别验证归属
                check("a.txt（单独份）位于根层级",
                      index.items.contains { $0.name == "a.txt" && $0.folderId == nil })
                check("a.txt（递归份）位于源根子目录",
                      index.items.contains { $0.name == "a.txt" && $0.folderId == srcFolder?.id })
                check("b.txt 位于 sub1", findItem("b.txt")?.folderId == sub1?.id)
                check("canary 位于 deep", findItem(canaryName)?.folderId == deep?.id)
                check("d.txt 位于 sub2", findItem("d.txt")?.folderId == sub2?.id)

                // 所有普通文件成功加密：可解密回原文
                let canaryItem = findItem(canaryName)!
                let (plain, _) = try store.decryptItemRange(
                    id: canaryItem.id, range: 0..<UInt64(canaryBody.utf8.count))
                check("嵌套 canary 解密回原文", plain == Data(canaryBody.utf8))
                check("b.txt 解密回原文",
                      try store.decryptItemRange(id: findItem("b.txt")!.id, range: 0..<5).0 == Data("bravo".utf8))

                // 磁盘隐私：vault 目录任何文件不含库名、原文件名与明文内容
                let recVaultNeedle = Data("RecVault".utf8)
                let nameNeedle = canaryName.prefix(10).data(using: .utf8)!
                let bodyNeedle = canaryBody.prefix(16).data(using: .utf8)!
                var leaked = false
                let enumerator = fm.enumerator(at: vaultURL, includingPropertiesForKeys: nil)
                while let url = enumerator?.nextObject() as? URL {
                    var isDir: ObjCBool = false
                    fm.fileExists(atPath: url.path, isDirectory: &isDir)
                    if isDir.boolValue { continue }
                    let data = try Data(contentsOf: url)
                    if data.range(of: recVaultNeedle) != nil
                        || data.range(of: nameNeedle) != nil || data.range(of: bodyNeedle) != nil {
                        leaked = true
                    }
                }
                check("递归导入后磁盘零库名/零原文件名/零明文", !leaked)
            }

            // ===== 3. decryptItemRange 与原文切片一致、exportItem 与原文逐字节一致 =====
            do {
                let store = VaultStore(configURL: configURL("3"), trashHandler: try makeTrashHandler("3"))
                let vaultURL = tempURL("vault-range")
                _ = try store.createVault(at: vaultURL, name: "RangeVault", password: "pw-range")

                // 约 2.5 MiB 随机数据（默认 chunk 1 MiB → 3 块，覆盖跨块边界）
                let chunk: UInt64 = 1 << 20
                let total = chunk + chunk / 2
                var rng = SystemRandomNumberGenerator()
                var plain = Data()
                plain.reserveCapacity(Int(total))
                while plain.count < Int(total) {
                    var v = rng.next()
                    withUnsafeBytes(of: &v) { plain.append(contentsOf: $0) }
                }
                let src = tempURL("big-random.bin")
                try plain.write(to: src)

                let item = try store.importFile(from: src, folderId: nil)
                check("记录明文大小（多块文件）", item.size == total)

                // 层 2 防丢：导入成功（含层 1 回读校验）后，原文件被移入隔离回收目录而非硬删
                check("导入后原文件已移出原位", !FileManager.default.fileExists(atPath: src.path))
                let slot3 = trashedEntries("3")
                check("原文件出现在隔离回收目录",
                      slot3.contains { $0.lastPathComponent.hasSuffix("big-random.bin") })
                if let trashed = slot3.first(where: { $0.lastPathComponent.hasSuffix("big-random.bin") }) {
                    check("回收目录中的原文件内容完好", (try? Data(contentsOf: trashed)) == plain)
                }

                func slice(_ r: Range<UInt64>) -> Data {
                    plain.subdata(in: Int(r.lowerBound)..<Int(r.upperBound))
                }

                // 块内 / 跨块边界 / 中段 / 尾部 / 全量
                let ranges: [Range<UInt64>] = [
                    0..<128,
                    (chunk - 64)..<(chunk + 64),
                    (chunk + 100)..<(chunk + 5100),
                    (total - 256)..<total,
                    0..<total,
                ]
                for r in ranges {
                    let (data, meta) = try store.decryptItemRange(id: item.id, range: r)
                    check("decryptItemRange \(r) 与原文切片一致", data == slice(r))
                    check("decryptItemRange 返回条目元数据", meta.id == item.id)
                }

                expectThrow("越界 range 应抛错") {
                    _ = try store.decryptItemRange(id: item.id, range: total..<(total + 10))
                }

                let exportURL = tempURL("export-out.bin")
                try store.exportItem(id: item.id, to: exportURL)
                let exported = try Data(contentsOf: exportURL)
                check("exportItem 与原文逐字节一致", exported == plain)

                expectThrow("导出不存在条目应抛错") {
                    try store.exportItem(id: "no-such-item", to: exportURL)
                }
            }

            // ===== 4. changePassword：旧密码失败、新密码成功、旧数据仍可解 =====
            do {
                let store = VaultStore(configURL: configURL("4"), trashHandler: try makeTrashHandler("4"))
                let vaultURL = tempURL("vault-pw")
                _ = try store.createVault(at: vaultURL, name: "PwVault", password: "old-pass")

                let body = Data("change-password-canary".utf8)
                let src = tempURL("pw-canary.txt")
                try body.write(to: src)
                let item = try store.importFile(from: src, folderId: nil)

                let oldMeta = store.inspectVault(at: vaultURL)!

                expectThrow("旧密码错误时 changePassword 应失败") {
                    try store.changePassword(oldPassword: "bad-pass", newPassword: "new-pass")
                }
                let (still, _) = try store.decryptItemRange(id: item.id, range: 0..<UInt64(body.count))
                check("失败的改密不影响数据可读性", still == body)

                try store.changePassword(oldPassword: "old-pass", newPassword: "new-pass")

                let newMeta = store.inspectVault(at: vaultURL)!
                check("改密使用新盐", newMeta.salt != oldMeta.salt)
                check("主密钥被新口令重新包装", newMeta.wrappedMasterKey != oldMeta.wrappedMasterKey)
                check("vaultId 不变", newMeta.vaultId == oldMeta.vaultId)

                store.lock()
                expectThrow("改密后旧密码 unlock 应失败") {
                    _ = try store.unlock(at: vaultURL, password: "old-pass")
                }
                _ = try store.unlock(at: vaultURL, password: "new-pass")
                check("新密码 unlock 成功", store.isUnlocked)

                // 主密钥不变：改密前导入的数据仍可解
                let (again, _) = try store.decryptItemRange(id: item.id, range: 0..<UInt64(body.count))
                check("改密后旧数据仍可解密", again == body)
            }

            // ===== 5. deleteFolder 递归删空子目录及磁盘密文 blob =====
            do {
                let fm = FileManager.default
                let store = VaultStore(configURL: configURL("5"), trashHandler: try makeTrashHandler("5"))
                let vaultURL = tempURL("vault-del")
                _ = try store.createVault(at: vaultURL, name: "DelVault", password: "pw-del")
                let blobsURL = vaultURL.appendingPathComponent(".vlt_blobs", isDirectory: true)

                func writeSource(_ name: String, _ content: String) throws -> URL {
                    let url = tempURL(name)
                    try Data(content.utf8).write(to: url)
                    return url
                }

                let photos = try store.createFolder(name: "Photos", parentId: nil)
                let sub2025 = try store.createFolder(name: "2025", parentId: photos.id)
                let sub2026 = try store.createFolder(name: "2026", parentId: photos.id)

                let inSub = try store.importFile(from: writeSource("d1.txt", "in-sub-2025"), folderId: sub2025.id)
                _ = try store.importFile(from: writeSource("d2.txt", "in-sub-2026"), folderId: sub2026.id)
                let inRoot = try store.importFile(from: writeSource("d3.txt", "at-root"), folderId: nil)

                try store.deleteFolder(id: photos.id)

                let index = try store.currentIndexSnapshot()
                check("递归删除全部子目录", index.folders.isEmpty)
                check("仅剩根级条目", index.items.map(\.id) == [inRoot.id])

                let remaining = try fm.contentsOfDirectory(at: blobsURL, includingPropertiesForKeys: nil)
                    .map(\.lastPathComponent).sorted()
                check("磁盘密文 blob 同步删除", remaining == ["\(inRoot.id).vlt"])

                expectThrow("删除已消失条目应抛错") {
                    try store.deleteItem(id: inSub.id)
                }
                expectThrow("删除已消失目录应抛错") {
                    try store.deleteFolder(id: sub2026.id)
                }
            }

            // ===== 6. 无痕配置：recentVaults 仅内存生效、磁盘 config.json 零路径落盘 =====
            do {
                let fm = FileManager.default
                let injected = configURL("6")
                let store = VaultStore(configURL: injected, trashHandler: try makeTrashHandler("6"))

                let def = store.loadConfig()
                check("默认配置正确",
                      def.autoLockMinutes == 5 && def.blurOnResignActive && def.recentVaults.isEmpty)

                try store.recordRecentVault(path: "/tmp/a.vault", name: "A")
                try store.recordRecentVault(path: "/tmp/b.vault", name: "B")
                try store.recordRecentVault(path: "/tmp/a.vault", name: "A2")
                let cfg = store.loadConfig()
                check("recentVaults 内存同路径去重", cfg.recentVaults.count == 2)
                check("最近记录置顶并刷新名称（仅内存）",
                      cfg.recentVaults.first?.path == "/tmp/a.vault" && cfg.recentVaults.first?.name == "A2")
                check("recordRecentVault 不落盘（config.json 未生成）", !fm.fileExists(atPath: injected.path))

                var edited = store.loadConfig()
                edited.autoLockMinutes = 30
                edited.blurOnResignActive = false
                try store.saveConfig(edited)
                let reread = store.loadConfig()
                check("saveConfig 往返一致", reread.autoLockMinutes == 30 && !reread.blurOnResignActive)
                check("saveConfig 后内存最近列表保留", reread.recentVaults.count == 2)

                check("配置写入注入的 configURL", fm.fileExists(atPath: injected.path))
                let raw = try String(contentsOf: injected, encoding: .utf8)
                check("配置文件不含口令/密钥字段", !raw.contains("password") && !raw.contains("masterKey"))
                check("磁盘 config.json 原文不含任何库路径",
                      !raw.contains("/tmp/a.vault") && !raw.contains("/tmp/b.vault"))
                if let disk = try? JSONDecoder().decode(VaultAppConfig.self, from: Data(raw.utf8)) {
                    check("磁盘 config.json 的 recentVaults 为空", disk.recentVaults.isEmpty)
                }

                // 确认没有污染用户真实 ~/.vaultlite/config.json
                let realConfig = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".vaultlite", isDirectory: true)
                    .appendingPathComponent("config.json")
                if let data = try? Data(contentsOf: realConfig),
                   let text = String(data: data, encoding: .utf8) {
                    check("未污染用户真实 ~/.vaultlite/config.json", !text.contains("/tmp/a.vault"))
                }
            }

            // ===== 6b. 跨重启恢复：.recent.dat 密文落盘、新实例自动恢复有效库、失效路径被过滤 =====
            do {
                let fm = FileManager.default
                let injected = configURL("6b")
                let vaultURL = tempURL("vault-recent")
                let store = VaultStore(configURL: injected, trashHandler: try makeTrashHandler("6b"))
                _ = try store.createVault(at: vaultURL, name: "RecentVault", password: "pw-recent")

                // 记录一个假路径（从未创建过真实库）+ 一个真实有效库（有效库最后置顶）
                let gonePath = tempURL("vault-gone").path
                try store.recordRecentVault(path: gonePath, name: "GoneVault")
                try store.recordRecentVault(path: vaultURL.path, name: "RecentVault")
                // 模拟 WebBridge updateConfig 回环：生成 config.json（recentVaults 强制置空）
                try store.saveConfig(store.loadConfig())

                // 模拟重启 APP：全新实例内存最近列表为空，冷启动从 .recent.dat 解密恢复
                let reopened = VaultStore(configURL: injected)
                let cfg = reopened.loadConfig()
                check("新实例冷启动恢复最近列表并置顶有效库",
                      cfg.recentVaults.first?.path == vaultURL.path
                          && cfg.recentVaults.first?.name == "RecentVault")
                check("失效路径（无 .vlt_meta）被过滤", !cfg.recentVaults.contains { $0.path == gonePath })

                // 隐私硬断言：.recent.dat 密文与 config.json 原文均不含明文库路径 / 库名
                let recentDatURL = injected.deletingLastPathComponent().appendingPathComponent(".recent.dat")
                check(".recent.dat 已落盘（与 config.json 同目录隐藏文件）",
                      fm.fileExists(atPath: recentDatURL.path))
                let sealed = try Data(contentsOf: recentDatURL)
                check(".recent.dat 密文不含明文库路径",
                      sealed.range(of: Data(vaultURL.path.utf8)) == nil
                          && sealed.range(of: Data(gonePath.utf8)) == nil)
                check(".recent.dat 密文不含明文库名",
                      sealed.range(of: Data("RecentVault".utf8)) == nil
                          && sealed.range(of: Data("GoneVault".utf8)) == nil)
                let rawConfig = try String(contentsOf: injected, encoding: .utf8)
                check("config.json 原文不含任何库路径",
                      !rawConfig.contains(vaultURL.path) && !rawConfig.contains(gonePath))
            }

            // ===== 8. 三层防丢 + 恢复原位：trash 隔离回收 / .vlt_index.bak 兜底 / restoreItem =====
            do {
                let fm = FileManager.default
                let store = VaultStore(configURL: configURL("8"), trashHandler: try makeTrashHandler("8"))
                let vaultURL = tempURL("vault-safe")
                _ = try store.createVault(at: vaultURL, name: "SafeVault", password: "pw-safe")
                let blobsURL = vaultURL.appendingPathComponent(".vlt_blobs", isDirectory: true)

                // --- 层 2：目录树整树回收（干净目录，无符号链接/无导入失败残留）---
                let treeRoot = tempURL("clean-tree")
                try fm.createDirectory(
                    at: treeRoot.appendingPathComponent("inner", isDirectory: true),
                    withIntermediateDirectories: true
                )
                try Data("leaf-1".utf8).write(to: treeRoot.appendingPathComponent("f1.txt"))
                try Data("leaf-2".utf8).write(to: treeRoot.appendingPathComponent("inner").appendingPathComponent("f2.txt"))
                try Data("junk".utf8).write(to: treeRoot.appendingPathComponent(".DS_Store"))
                check("干净目录递归导入 2 个文件",
                      try store.importPath(from: treeRoot, folderId: nil) == 2)
                check("整树已移入回收目录（含隐藏 .DS_Store 随目录带走）",
                      !fm.fileExists(atPath: treeRoot.path)
                          && trashedEntries("8").contains { $0.lastPathComponent.hasSuffix("clean-tree") })

                // 残留目录不回收：目录内放置符号链接 → 文件导入成功但目录保留
                let stickyRoot = tempURL("sticky-tree")
                try fm.createDirectory(at: stickyRoot, withIntermediateDirectories: true)
                try Data("s-1".utf8).write(to: stickyRoot.appendingPathComponent("s1.txt"))
                try fm.createSymbolicLink(
                    atPath: stickyRoot.appendingPathComponent("alias.txt").path,
                    withDestinationPath: "s1.txt"
                )
                check("含符号链接目录导入 1 个文件",
                      try store.importPath(from: stickyRoot, folderId: nil) == 1)
                check("符号链接残留时目录原样保留", fm.fileExists(atPath: stickyRoot.path))

                // --- 恢复原位：父目录已删重建 + 同名避让 + 逐字节校验 + 默认移出保险箱 ---
                let origDir = workDir.appendingPathComponent(
                    "restore-origin/nested/deep", isDirectory: true)
                try fm.createDirectory(at: origDir, withIntermediateDirectories: true)
                let origFile = origDir.appendingPathComponent("precious.bin")
                var rng = SystemRandomNumberGenerator()
                var payload = Data()
                payload.reserveCapacity(65_536)
                while payload.count < 65_536 {
                    var v = rng.next()
                    withUnsafeBytes(of: &v) { payload.append(contentsOf: $0) }
                }
                try payload.write(to: origFile)
                let precious = try store.importFile(from: origFile, folderId: nil)
                check("条目加密记录 originalPath（仅存于加密索引）",
                      precious.originalPath == origFile.standardizedFileURL.path)

                // 模拟用户已删除原父目录，且原位出现同名占用文件
                try fm.removeItem(at: workDir.appendingPathComponent("restore-origin", isDirectory: true))
                try fm.createDirectory(at: origDir, withIntermediateDirectories: true)
                try Data("occupied".utf8).write(to: origFile)

                let restored = try store.restoreItem(id: precious.id, removeFromVault: false)
                check("同名占用自动避让为「precious (恢复 1).bin」",
                      restored.lastPathComponent == "precious (恢复 1).bin")
                check("原有同名文件未被覆盖", (try? Data(contentsOf: origFile)) == Data("occupied".utf8))
                check("恢复文件与原文逐字节一致（含 SHA-256 校验）",
                      (try? Data(contentsOf: restored)) == payload)

                // removeFromVault: false 保留条目，可再次恢复；原位占用持续时避让编号递增
                try payload.write(to: origFile) // 确保原位持续被占用，验证避让编号递增
                let restored2 = try store.restoreItem(id: precious.id, removeFromVault: false)
                check("removeFromVault=false 时条目保留",
                      (try? store.itemMetadata(id: precious.id)) != nil)
                check("再次恢复继续避让编号递增",
                      restored2.lastPathComponent == "precious (恢复 2).bin")

                // 默认 removeFromVault: true：第三次恢复后条目与磁盘 blob 一并移出
                let restored3 = try store.restoreItem(id: precious.id)
                check("第三次恢复避让编号为 3",
                      restored3.lastPathComponent == "precious (恢复 3).bin"
                          && (try? Data(contentsOf: restored3)) == payload)
                check("默认恢复后条目已移出保险箱",
                      (try? store.itemMetadata(id: precious.id)) == nil)
                check("默认恢复后磁盘 blob 已删除",
                      !fm.fileExists(atPath: blobsURL.appendingPathComponent("\(precious.id).vlt").path))

                // 篡改密文 blob 后恢复被完整性校验拦截
                let guardedSrc = tempURL("guarded.txt")
                try Data("guard-me".utf8).write(to: guardedSrc)
                let guarded = try store.importFile(from: guardedSrc, folderId: nil)
                let guardedBlob = blobsURL.appendingPathComponent("\(guarded.id).vlt")
                var blobBytes = try Data(contentsOf: guardedBlob)
                blobBytes[blobBytes.count / 2] ^= 0xFF
                try blobBytes.write(to: guardedBlob)
                expectThrow("篡改 blob 后恢复必须抛错") {
                    _ = try store.restoreItem(id: guarded.id)
                }

                // --- 层 3：损坏 .vlt_index 后 unlock 自动从 .vlt_index.bak 兜底恢复 ---
                // 建库（v1）→ 导入 treeRoot 相关条目（v2 起 bak 开始滚动更新）；
                // 此处最后两次持久化：导入 guarded 与之前的操作，bak 为上一版完整索引
                store.lock()
                let indexURL = vaultURL.appendingPathComponent(".vlt_index")
                check("层 3 备份 .vlt_index.bak 已存在（隐藏密文文件）",
                      fm.fileExists(atPath: vaultURL.appendingPathComponent(".vlt_index.bak").path))
                var corrupted = try Data(contentsOf: indexURL)
                corrupted[corrupted.count / 2] ^= 0xFF // 破坏主索引密文中部
                try corrupted.write(to: indexURL)

                let recovered = try store.unlock(at: vaultURL, password: "pw-safe")
                check("主索引损坏后 unlock 从备份兜底成功", store.isUnlocked)
                check("兜底恢复的索引条目可读", !recovered.items.isEmpty)

                // unlock 顺手修复主索引：再锁再解走主索引仍成功
                store.lock()
                let secondUnlock = try store.unlock(at: vaultURL, password: "pw-safe")
                check("修复后的主索引可再次正常解锁", store.isUnlocked && !secondUnlock.items.isEmpty)

                // 主索引与备份同时损坏 → 才判定索引损坏
                store.lock()
                var corruptedAgain = try Data(contentsOf: indexURL)
                corruptedAgain[corruptedAgain.count / 2] ^= 0xFF
                try corruptedAgain.write(to: indexURL)
                var corruptedBak = try Data(contentsOf: vaultURL.appendingPathComponent(".vlt_index.bak"))
                corruptedBak[corruptedBak.count / 2] ^= 0xFF
                try corruptedBak.write(to: vaultURL.appendingPathComponent(".vlt_index.bak"))
                expectThrow("主索引与备份双损坏时 unlock 抛错") {
                    _ = try store.unlock(at: vaultURL, password: "pw-safe")
                }

                // 旧版索引兼容：JSON 缺 originalPath 键解码回落 nil（此类条目恢复时抛 noOriginalPath）
                let legacyJSON = """
                {"id":"legacy-1","name":"old.txt","folderId":null,"mimeType":"text/plain","size":3,
                "createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z","sha256":"aabb"}
                """
                let legacyDecoder = JSONDecoder()
                legacyDecoder.dateDecodingStrategy = .iso8601
                if let legacy = try? legacyDecoder.decode(VaultItem.self, from: Data(legacyJSON.utf8)) {
                    check("旧索引缺 originalPath 键解码回落 nil", legacy.originalPath == nil)
                } else {
                    check("旧索引缺 originalPath 键解码回落 nil（解码失败）", false)
                }

                // 恢复不存在条目抛 itemNotFound
                expectThrow("恢复不存在条目应抛错") {
                    _ = try store.restoreItem(id: "no-such-item")
                }
            }

            // ===== 9. updateItemData：内存明文加密写回（零明文落盘 + 回读校验 + 原子替换 + bak 滚动）=====
            do {
                let fm = FileManager.default
                let store = VaultStore(configURL: configURL("9"), trashHandler: try makeTrashHandler("9"))
                let vaultURL = tempURL("vault-update")
                _ = try store.createVault(at: vaultURL, name: "UpdateVault", password: "pw-update")
                let blobsURL = vaultURL.appendingPathComponent(".vlt_blobs", isDirectory: true)

                // 导入旧内容（约 2.5 MiB 随机数据，覆盖多分块路径）
                var rng = SystemRandomNumberGenerator()
                var oldBody = Data()
                oldBody.reserveCapacity(65_536)
                while oldBody.count < 65_536 {
                    var v = rng.next()
                    withUnsafeBytes(of: &v) { oldBody.append(contentsOf: $0) }
                }
                let src = tempURL("update-src.bin")
                try oldBody.write(to: src)
                let imported = try store.importFile(from: src, folderId: nil)

                // 新内容：唯一明文标记 + 随机填充至约 2.5 MiB（跨多个 1 MiB 分块）
                let marker = "UPDATED-PLAINTEXT-\(UUID().uuidString)"
                var newBody = Data(marker.utf8)
                while newBody.count < (2 << 20) + (1 << 19) {
                    var v = rng.next()
                    withUnsafeBytes(of: &v) { newBody.append(contentsOf: $0) }
                }
                let expectedHex = SHA256.hash(data: newBody).map { String(format: "%02x", $0) }.joined()

                // 更新前 bak 已存在（导入时第二次 persistIndex 滚动产生）
                let bakURL = vaultURL.appendingPathComponent(".vlt_index.bak")
                check("更新前 .vlt_index.bak 已存在", fm.fileExists(atPath: bakURL.path))

                let updated = try store.updateItemData(id: imported.id, plaintext: newBody)
                check("返回条目 size 更新为新明文大小", updated.size == UInt64(newBody.count))
                check("返回条目 sha256 更新为新明文摘要", updated.sha256 == expectedHex)
                check("返回条目 updatedAt 不早于导入时间", updated.updatedAt >= imported.updatedAt)
                check("内存索引同步为新记录",
                      try store.itemMetadata(id: imported.id).sha256 == expectedHex)

                // decryptItemRange / exportItem 均读出新内容（含跨块边界切片）
                let mid = newBody.subdata(in: (1 << 20)..<((1 << 20) + 512))
                let (full, _) = try store.decryptItemRange(id: imported.id, range: 0..<UInt64(newBody.count))
                check("decryptItemRange 全量读出新内容", full == newBody)
                let (cross, _) = try store.decryptItemRange(
                    id: imported.id,
                    range: UInt64(1 << 20)..<UInt64((1 << 20) + 512))
                check("decryptItemRange 跨块切片读出新内容", cross == mid)

                let exportURL = tempURL("update-export.bin")
                try store.exportItem(id: imported.id, to: exportURL)
                check("exportItem 读出新内容（逐字节一致）", (try? Data(contentsOf: exportURL)) == newBody)

                // 磁盘零明文：vault 目录任何文件都不含新明文标记；blob 目录无 .tmp 残留
                let markerNeedle = Data(marker.utf8.prefix(16))
                var leaked = false
                let leakEnum = fm.enumerator(at: vaultURL, includingPropertiesForKeys: nil)
                while let url = leakEnum?.nextObject() as? URL {
                    var isDir: ObjCBool = false
                    fm.fileExists(atPath: url.path, isDirectory: &isDir)
                    if isDir.boolValue { continue }
                    if try Data(contentsOf: url).range(of: markerNeedle) != nil { leaked = true }
                }
                check("更新后磁盘零新明文", !leaked)
                let blobNames = try fm.contentsOfDirectory(at: blobsURL, includingPropertiesForKeys: nil)
                    .map(\.lastPathComponent)
                check("blob 目录仅剩正式密文（零 .tmp 残留）", blobNames == ["\(imported.id).vlt"])

                // 主索引已持久化新记录：重新解锁后元数据与数据均为新内容
                store.lock()
                _ = try store.unlock(at: vaultURL, password: "pw-update")
                check("重新解锁后索引为新记录",
                      try store.itemMetadata(id: imported.id).sha256 == expectedHex)
                check("重新解锁后仍读出新内容",
                      try store.decryptItemRange(
                          id: imported.id, range: 0..<UInt64(newBody.count)).0 == newBody)

                // .vlt_index.bak 留有上一版备份：篡改主索引后 unlock 从 bak 兜底，
                // 恢复出的该条目仍是导入时的旧记录（证明 bak 是更新前版本）
                let indexURL = vaultURL.appendingPathComponent(".vlt_index")
                check("bak 与主索引为不同密文（已滚动更新）",
                      (try? Data(contentsOf: bakURL)) != (try? Data(contentsOf: indexURL)))
                store.lock()
                var corrupted = try Data(contentsOf: indexURL)
                corrupted[corrupted.count / 2] ^= 0xFF
                try corrupted.write(to: indexURL)
                let recovered = try store.unlock(at: vaultURL, password: "pw-update")
                let recoveredItem = recovered.items.first { $0.id == imported.id }
                check("bak 兜底恢复出上一版条目记录",
                      recoveredItem?.sha256 == imported.sha256 && recoveredItem?.size == imported.size)

                // 负向：条目不存在抛 itemNotFound；锁定态抛 vaultLocked
                expectThrow("更新不存在条目应抛错") {
                    _ = try store.updateItemData(id: "no-such-item", plaintext: Data("x".utf8))
                }
                store.lock()
                expectThrow("锁定态更新条目应抛错") {
                    _ = try store.updateItemData(id: imported.id, plaintext: Data("y".utf8))
                }
            }

            // ===== 7. AuthService：能力探测 + step1Token 一次性消费 + invalidateAllTokens =====
            do {
                let auth = AuthService()

                // 能力探测在任何硬件配置下都返回合法结构（纯查询不弹 UI）
                let bio = auth.biometricCapability()
                check("biometryType 取值合法（实际 \(bio.biometryType)）",
                      ["touchID", "faceID", "opticID", "none"].contains(bio.biometryType))
                if bio.biometryType == "none" {
                    check("无生物识别时 available == false", !bio.available)
                }

                // 一次性令牌：首次消费成功、二次消费失败
                let t1 = auth.issueTokenForTesting()
                check("首次消费 step1Token 成功", auth.consumeStep1Token(t1))
                check("二次消费同一 step1Token 返回 false", !auth.consumeStep1Token(t1))
                check("伪造令牌消费返回 false", !auth.consumeStep1Token("forged-token"))

                // invalidateAllTokens 清空全部未消费令牌
                let t2 = auth.issueTokenForTesting()
                let t3 = auth.issueTokenForTesting()
                auth.invalidateAllTokens()
                check("invalidateAllTokens 后全部失效",
                      !auth.consumeStep1Token(t2) && !auth.consumeStep1Token(t3))

                // 注：authenticateStep1 依赖系统 UI（Touch ID/密码弹窗），不适合无交互自动化，
                // 其降级与令牌签发逻辑由 issueTokenForTesting + consume 路径覆盖
            }
        } catch {
            failuresAll += 1
            print("FAIL  测试意外抛错: \(error)")
        }

        failures = failuresAll
        total = totalAll
        print("")
        if failuresAll == 0 {
            print("PASS: \(totalAll) 项断言全部通过")
        } else {
            print("FAIL: \(failuresAll)/\(totalAll) 项断言失败")
            exit(1)
        }
    }
}
