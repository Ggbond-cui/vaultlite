import Foundation
import CryptoKit

// VaultLite CryptoEngine 独立可执行测试入口（与 CryptoEngine.swift 一起由 swiftc 编译执行）
//
// 编译运行：
//   swiftc -framework Foundation -framework CryptoKit \
//     ../Sources/VaultLite/CryptoEngine.swift CryptoEngineTests.swift -o CryptoEngineTests
//   ./CryptoEngineTests
@main
struct CryptoEngineTests {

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

        // 明文 SHA-256 十六进制摘要（小写），用于对照 encryptFile 返回值
        func sha256Hex(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vaultlite-tests-\(UUID().uuidString)", isDirectory: true)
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

        do {
            // ===== 1. PBKDF2 =====
            let salt = CryptoEngine.randomBytes(count: 16)
            check("randomBytes 生成指定长度", salt.count == 16)
            check("randomBytes 两次结果不同", CryptoEngine.randomBytes(count: 16) != salt)

            let kekA1 = try CryptoEngine.deriveKEK(password: "正确马电池订书钉", salt: salt, iterations: 2_000)
            let kekA2 = try CryptoEngine.deriveKEK(password: "正确马电池订书钉", salt: salt, iterations: 2_000)
            check("PBKDF2 确定性（同口令同盐同迭代）", kekA1 == kekA2)

            let kekWrong = try CryptoEngine.deriveKEK(password: "错误口令", salt: salt, iterations: 2_000)
            check("PBKDF2 不同口令派生不同密钥", kekA1 != kekWrong)
            let kekOtherSalt = try CryptoEngine.deriveKEK(
                password: "正确马电池订书钉", salt: CryptoEngine.randomBytes(count: 16), iterations: 2_000
            )
            check("PBKDF2 不同盐派生不同密钥", kekA1 != kekOtherSalt)

            _ = try CryptoEngine.deriveKEK(password: "默认迭代参数", salt: salt)
            check("PBKDF2 默认 600000 迭代可用", true)

            expectThrow("空口令派生必须抛错") {
                _ = try CryptoEngine.deriveKEK(password: "", salt: salt, iterations: 100)
            }

            // ===== 2. 主密钥 wrap / unwrap =====
            let masterKey = CryptoEngine.generateMasterKey()
            check("主密钥为 256 位", masterKey.withUnsafeBytes { $0.count } == CryptoEngine.masterKeyLength)

            let wrapped = try CryptoEngine.wrapMasterKey(masterKey, with: kekA1)
            let unwrapped = try CryptoEngine.unwrapMasterKey(wrapped, with: kekA1)
            check("正确口令解包主密钥一致", unwrapped == masterKey)

            expectThrow("错误口令解包主密钥必须抛错") {
                _ = try CryptoEngine.unwrapMasterKey(wrapped, with: kekWrong)
            }
            expectThrow("篡改 wrapped 数据解包必须抛错") {
                var broken = wrapped
                broken[broken.count - 1] ^= 0xFF
                _ = try CryptoEngine.unwrapMasterKey(broken, with: kekA1)
            }

            // ===== 3. 通用字节加解密 =====
            let message = Data("VaultLite 通用字节加密 — AES-256-GCM".utf8)
            let sealedMessage = try CryptoEngine.encryptData(message, key: masterKey)
            check("通用字节加解密 roundtrip", try CryptoEngine.decryptData(sealedMessage, key: masterKey) == message)
            expectThrow("错误密钥解密必须抛错") {
                _ = try CryptoEngine.decryptData(sealedMessage, key: CryptoEngine.generateMasterKey())
            }
            let aad = Data("bind-context-1".utf8)
            let sealedWithAad = try CryptoEngine.encryptData(message, key: masterKey, aad: aad)
            check("带 AAD 加解密 roundtrip", try CryptoEngine.decryptData(sealedWithAad, key: masterKey, aad: aad) == message)
            expectThrow("AAD 不匹配解密必须抛错") {
                _ = try CryptoEngine.decryptData(sealedWithAad, key: masterKey, aad: Data("bind-context-2".utf8))
            }

            // ===== 4. 分块文件加解密 roundtrip =====
            func roundtripFile(label: String, size: Int, chunkSize: UInt32) throws {
                let plain = CryptoEngine.randomBytes(count: size)
                let src = tempURL("\(label).bin")
                let enc = tempURL("\(label).vlt")
                let dec = tempURL("\(label).dec")
                try plain.write(to: src)

                let stats = try CryptoEngine.encryptFile(
                    from: src, to: enc, fileId: "file-\(label)", key: masterKey, chunkSize: chunkSize
                )
                let expectChunks: UInt64 = size == 0 ? 0 : UInt64((size + Int(chunkSize) - 1) / Int(chunkSize))
                check("[\(label)] plaintextSize 正确", stats.plaintextSize == UInt64(size))
                check("[\(label)] chunkSize 正确", stats.chunkSize == chunkSize)
                check("[\(label)] totalChunks=\(stats.totalChunks)", stats.totalChunks == expectChunks)
                check("[\(label)] 明文 SHA256 校验", stats.sha256Hex == sha256Hex(plain))

                let header = try CryptoEngine.readHeader(from: enc)
                check("[\(label)] readHeader 解析", header.chunkSize == chunkSize && header.plaintextSize == UInt64(size))

                // 按块偏移公式 16 + i*(chunkSize+28) 推导期望密文总长
                let encSize = (try FileManager.default.attributesOfItem(atPath: enc.path)[.size] as? NSNumber)?.uint64Value ?? 0
                let expectEncSize: UInt64 = size == 0
                    ? UInt64(CryptoEngine.headerSize)
                    : UInt64(CryptoEngine.headerSize)
                        + (expectChunks - 1) * (UInt64(chunkSize) + UInt64(CryptoEngine.chunkOverhead))
                        + UInt64(size) - UInt64(chunkSize) * (expectChunks - 1)
                        + UInt64(CryptoEngine.chunkOverhead)
                check("[\(label)] 密文长度符合块偏移公式", encSize == expectEncSize)

                try CryptoEngine.decryptFile(from: enc, to: dec, fileId: "file-\(label)", key: masterKey)
                check("[\(label)] 解密结果与原文一致", try Data(contentsOf: dec) == plain)
            }

            try roundtripFile(label: "small", size: 100, chunkSize: 4096)
            try roundtripFile(label: "empty", size: 0, chunkSize: 4096)
            try roundtripFile(label: "multi", size: 10_000, chunkSize: 4096)
            try roundtripFile(label: "exact", size: 4_096, chunkSize: 4096)

            // ===== 5. decryptRange 随机区间解密 =====
            let plain = CryptoEngine.randomBytes(count: 10_000)
            let rangeSrc = tempURL("range.bin")
            let rangeEnc = tempURL("range.vlt")
            try plain.write(to: rangeSrc)
            _ = try CryptoEngine.encryptFile(from: rangeSrc, to: rangeEnc, fileId: "range-file", key: masterKey, chunkSize: 4096)

            func sliceOf(_ range: Range<UInt64>) -> Data {
                plain.subdata(in: Int(range.lowerBound)..<Int(range.upperBound))
            }

            check("range 单块内", try CryptoEngine.decryptRange(from: rangeEnc, fileId: "range-file", key: masterKey, range: 100..<200) == sliceOf(100..<200))
            check("range 跨块边界", try CryptoEngine.decryptRange(from: rangeEnc, fileId: "range-file", key: masterKey, range: 4_050..<4_150) == sliceOf(4_050..<4_150))
            check("range 块边界单字节", try CryptoEngine.decryptRange(from: rangeEnc, fileId: "range-file", key: masterKey, range: 4_095..<4_096) == sliceOf(4_095..<4_096))
            check("range 尾部切片", try CryptoEngine.decryptRange(from: rangeEnc, fileId: "range-file", key: masterKey, range: 9_950..<10_000) == sliceOf(9_950..<10_000))
            check("range 全量区间", try CryptoEngine.decryptRange(from: rangeEnc, fileId: "range-file", key: masterKey, range: 0..<10_000) == plain)
            check("range 空区间返回空", try CryptoEngine.decryptRange(from: rangeEnc, fileId: "range-file", key: masterKey, range: 5..<5).isEmpty)
            expectThrow("range 越界必须抛错") {
                _ = try CryptoEngine.decryptRange(from: rangeEnc, fileId: "range-file", key: masterKey, range: 0..<10_001)
            }

            let emptySrc = tempURL("range-empty.bin")
            let emptyEnc = tempURL("range-empty.vlt")
            try Data().write(to: emptySrc)
            _ = try CryptoEngine.encryptFile(from: emptySrc, to: emptyEnc, fileId: "empty-file", key: masterKey, chunkSize: 4096)
            check("0 字节文件 range 0..<0 返回空", try CryptoEngine.decryptRange(from: emptyEnc, fileId: "empty-file", key: masterKey, range: 0..<0).isEmpty)
            expectThrow("0 字节文件 range 越界必须抛错") {
                _ = try CryptoEngine.decryptRange(from: emptyEnc, fileId: "empty-file", key: masterKey, range: 0..<1)
            }

            // ===== 6. 完整性与 fileId 绑定 =====
            let tampered = tempURL("tampered.vlt")
            var tamperedData = try Data(contentsOf: rangeEnc)
            tamperedData[CryptoEngine.headerSize + 4] ^= 0xFF
            try tamperedData.write(to: tampered)
            expectThrow("篡改密文 decryptFile 必须抛错") {
                try CryptoEngine.decryptFile(from: tampered, to: tempURL("tampered.dec"), fileId: "range-file", key: masterKey)
            }
            expectThrow("篡改密文 decryptRange 必须抛错") {
                _ = try CryptoEngine.decryptRange(from: tampered, fileId: "range-file", key: masterKey, range: 0..<10)
            }

            expectThrow("错误 fileId decryptFile 必须抛错") {
                try CryptoEngine.decryptFile(from: rangeEnc, to: tempURL("wrongid.dec"), fileId: "other-file", key: masterKey)
            }
            expectThrow("错误 fileId decryptRange 必须抛错") {
                _ = try CryptoEngine.decryptRange(from: rangeEnc, fileId: "other-file", key: masterKey, range: 0..<10)
            }

            var badMagic = try Data(contentsOf: rangeEnc)
            badMagic[0] = 0x58
            try badMagic.write(to: tempURL("badmagic.vlt"))
            expectThrow("魔数错误 readHeader 必须抛错") {
                _ = try CryptoEngine.readHeader(from: tempURL("badmagic.vlt"))
            }

            // ===== 6b. verifyEncryptedFile 回读校验（层 1 防丢：拦截落盘即损坏/被篡改的密文）=====
            check("verifyEncryptedFile 正常密文通过",
                  (try? CryptoEngine.verifyEncryptedFile(
                      at: rangeEnc, fileId: "range-file", key: masterKey,
                      expectedSHA256: sha256Hex(plain), expectedSize: UInt64(plain.count))) != nil)

            // 篡改密文中部一个字节（GCM 认证失败 → corruptedFile）
            var midTampered = try Data(contentsOf: rangeEnc)
            midTampered[midTampered.count / 2] ^= 0xFF
            try midTampered.write(to: tempURL("mid-tampered.vlt"))
            expectThrow("verifyEncryptedFile 篡改密文必须抛错") {
                try CryptoEngine.verifyEncryptedFile(
                    at: tempURL("mid-tampered.vlt"), fileId: "range-file", key: masterKey,
                    expectedSHA256: sha256Hex(plain), expectedSize: UInt64(plain.count))
            }

            // 期望大小不符（头部 plaintextSize 与期望不一致）
            expectThrow("verifyEncryptedFile 大小不符必须抛错") {
                try CryptoEngine.verifyEncryptedFile(
                    at: rangeEnc, fileId: "range-file", key: masterKey,
                    expectedSHA256: sha256Hex(plain), expectedSize: UInt64(plain.count) + 1)
            }

            // 期望 SHA-256 不符（内容指纹校验）：翻转首字符确保与真实摘要不同
            let realSha = sha256Hex(plain)
            let flipped = realSha.hasPrefix("0") ? "1" : "0"
            let wrongSha = flipped + realSha.dropFirst()
            expectThrow("verifyEncryptedFile SHA-256 不符必须抛错") {
                try CryptoEngine.verifyEncryptedFile(
                    at: rangeEnc, fileId: "range-file", key: masterKey,
                    expectedSHA256: wrongSha, expectedSize: UInt64(plain.count))
            }

            // 错误 fileId / 错误密钥同样被拒（AAD 绑定 + 认证失败）
            expectThrow("verifyEncryptedFile 错误 fileId 必须抛错") {
                try CryptoEngine.verifyEncryptedFile(
                    at: rangeEnc, fileId: "other-file", key: masterKey,
                    expectedSHA256: sha256Hex(plain), expectedSize: UInt64(plain.count))
            }
            expectThrow("verifyEncryptedFile 错误密钥必须抛错") {
                try CryptoEngine.verifyEncryptedFile(
                    at: rangeEnc, fileId: "range-file", key: CryptoEngine.generateMasterKey(),
                    expectedSHA256: sha256Hex(plain), expectedSize: UInt64(plain.count))
            }

            // 0 字节文件：期望空摘要 + 0 字节通过
            check("verifyEncryptedFile 0 字节文件通过",
                  (try? CryptoEngine.verifyEncryptedFile(
                      at: emptyEnc, fileId: "empty-file", key: masterKey,
                      expectedSHA256: sha256Hex(Data()), expectedSize: 0)) != nil)
        } catch {
            total += 1
            failures += 1
            print("FAIL  测试过程意外抛错: \(error)")
        }

        print("")
        if failures == 0 {
            print("全部 \(total) 项断言通过 PASS")
        } else {
            print("\(failures)/\(total) 项断言失败")
            exit(1)
        }
    }
}
