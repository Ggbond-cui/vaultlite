import Foundation
import CryptoKit
import CommonCrypto

/// VaultLite 加密核心错误类型
public enum CryptoError: Error {
    /// 口令为空，或口令派生的密钥不正确（解包/解密失败）
    case invalidPassword
    /// 密文损坏（GCM 认证失败 / 长度不符）
    case corruptedFile
    /// 文件头不合法（魔数错误 / chunkSize 非法）
    case invalidHeader
    /// 请求的明文区间越界或参数范围非法
    case invalidRange
    /// PBKDF2 密钥派生失败
    case kdfFailed
    /// 文件读写失败
    case ioFailed
}

/// VaultLite 纯 Swift 加密核心（仅依赖 Foundation / CryptoKit / CommonCrypto，零第三方依赖）
///
/// .vlt 文件格式：
/// - 16 字节固定头：4 字节魔数 "VLT1" + 4 字节大端 UInt32 chunkSize + 8 字节大端 UInt64 plaintextSize
/// - 后续 N 个密文块，每块为 AES-256-GCM combined（12 字节 nonce + 密文 + 16 字节 tag），
///   AAD 绑定 fileId 与 chunkIndex
/// - 第 i 块在文件中的偏移恒为 `16 + i * (chunkSize + 28)`，因此支持随机区间解密
///   （大视频/音频零落盘的 HTTP 206 流式播放）
public enum CryptoEngine {

    /// 文件格式魔数
    public static let magic = "VLT1"
    /// 固定头长度：4 魔数 + 4 chunkSize + 8 plaintextSize
    public static let headerSize = 16
    /// 每块 GCM 附加开销：12 字节 nonce + 16 字节 tag
    public static let chunkOverhead = 28
    /// 主密钥长度（AES-256）
    public static let masterKeyLength = 32
    /// 默认分块大小 1 MiB
    public static let defaultChunkSize: UInt32 = 1 << 20

    // MARK: - 结果类型

    /// .vlt 文件头信息
    public struct EncryptedFileHeader {
        public let chunkSize: UInt32
        public let plaintextSize: UInt64

        public init(chunkSize: UInt32, plaintextSize: UInt64) {
            self.chunkSize = chunkSize
            self.plaintextSize = plaintextSize
        }
    }

    /// 加密产物统计
    public struct EncryptedFileStats {
        public let plaintextSize: UInt64
        public let chunkSize: UInt32
        public let totalChunks: UInt64
        /// 明文的 SHA-256 十六进制摘要（小写）
        public let sha256Hex: String

        public init(plaintextSize: UInt64, chunkSize: UInt32, totalChunks: UInt64, sha256Hex: String) {
            self.plaintextSize = plaintextSize
            self.chunkSize = chunkSize
            self.totalChunks = totalChunks
            self.sha256Hex = sha256Hex
        }
    }

    // MARK: - 密钥派生（PBKDF2-HMAC-SHA256，CommonCrypto）

    /// 由口令派生 KEK（密钥加密密钥）
    ///
    /// - Parameters:
    ///   - password: 用户口令（不允许为空）
    ///   - salt: 随机盐（建议至少 16 字节）
    ///   - iterations: 迭代次数，默认 600_000（OWASP 2023 建议）
    /// - Throws: `CryptoError.invalidPassword`（空口令）、`CryptoError.kdfFailed`（派生失败）
    /// - Returns: 256 位对称密钥
    public static func deriveKEK(password: String, salt: Data, iterations: UInt32 = 600_000) throws -> SymmetricKey {
        guard !password.isEmpty else { throw CryptoError.invalidPassword }
        let pw = password.utf8.map { Int8(bitPattern: $0) }
        var derived = Data(repeating: 0, count: masterKeyLength)
        let status: Int32 = pw.withUnsafeBufferPointer { pwBuf in
            salt.withUnsafeBytes { saltBuf in
                derived.withUnsafeMutableBytes { derivedBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwBuf.baseAddress,
                        pw.count,
                        saltBuf.bindMemory(to: UInt8.self).baseAddress,
                        saltBuf.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        derivedBuf.bindMemory(to: UInt8.self).baseAddress,
                        derivedBuf.count
                    )
                }
            }
        }
        guard status == kCCSuccess else { throw CryptoError.kdfFailed }
        return SymmetricKey(data: derived)
    }

    // MARK: - 随机字节与主密钥管理

    /// 生成加密安全随机字节（基于 CryptoKit 系统安全随机源）
    public static func randomBytes(count: Int) -> Data {
        guard count > 0 else { return Data() }
        let key = SymmetricKey(size: SymmetricKeySize(bitCount: count * 8))
        return key.withUnsafeBytes { Data($0) }
    }

    /// 生成 256 位主密钥（MEK，用于文件内容加密）
    public static func generateMasterKey() -> SymmetricKey {
        SymmetricKey(size: .bits256)
    }

    /// 用 KEK 包装主密钥（AES-256-GCM，AAD 绑定用途域，防止跨协议重用）
    public static func wrapMasterKey(_ masterKey: SymmetricKey, with kek: SymmetricKey) throws -> Data {
        let raw = masterKey.withUnsafeBytes { Data($0) }
        return try encryptData(raw, key: kek, aad: Data("VLT1|wrappedMEK|v1".utf8))
    }

    /// 用 KEK 解包主密钥；口令错误（KEK 不对）时抛 `CryptoError.invalidPassword`
    public static func unwrapMasterKey(_ wrapped: Data, with kek: SymmetricKey) throws -> SymmetricKey {
        guard let raw = try? decryptData(wrapped, key: kek, aad: Data("VLT1|wrappedMEK|v1".utf8)) else {
            throw CryptoError.invalidPassword
        }
        guard raw.count == masterKeyLength else { throw CryptoError.corruptedFile }
        return SymmetricKey(data: raw)
    }

    // MARK: - 通用字节加解密（AES-256-GCM combined）

    /// 加密任意字节，返回 combined 密文（12 字节 nonce + 密文 + 16 字节 tag）
    public static func encryptData(_ plaintext: Data, key: SymmetricKey, aad: Data? = nil) throws -> Data {
        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(plaintext, using: key, authenticating: aad ?? Data())
        } catch {
            throw CryptoError.corruptedFile
        }
        guard let combined = sealed.combined else { throw CryptoError.corruptedFile }
        return combined
    }

    /// 解密 `encryptData` 产出的 combined 密文；认证失败抛 `CryptoError.corruptedFile`
    public static func decryptData(_ ciphertext: Data, key: SymmetricKey, aad: Data? = nil) throws -> Data {
        guard ciphertext.count > chunkOverhead else {
            throw CryptoError.corruptedFile
        }
        do {
            let box = try AES.GCM.SealedBox(combined: ciphertext)
            return try AES.GCM.open(box, using: key, authenticating: aad ?? Data())
        } catch {
            throw CryptoError.corruptedFile
        }
    }

    // MARK: - 分块文件加密

    /// 流式分块加密文件（逐块读入内存，内存占用约一个分块）
    ///
    /// - Parameters:
    ///   - source: 明文源文件
    ///   - destination: 密文目标文件（.vlt）
    ///   - fileId: 文件逻辑标识，绑定到每块 AAD，防跨文件密文替换
    ///   - key: 主密钥
    ///   - chunkSize: 分块大小，默认 1 MiB
    /// - Returns: 加密统计（明文大小 / 分块大小 / 总块数 / 明文 SHA-256）
    @discardableResult
    public static func encryptFile(
        from source: URL,
        to destination: URL,
        fileId: String,
        key: SymmetricKey,
        chunkSize: UInt32 = defaultChunkSize
    ) throws -> EncryptedFileStats {
        guard chunkSize > 0 else { throw CryptoError.invalidRange }

        let attrs: [FileAttributeKey: Any]
        do { attrs = try FileManager.default.attributesOfItem(atPath: source.path) }
        catch { throw CryptoError.ioFailed }
        guard let fileSize = (attrs[.size] as? NSNumber)?.uint64Value else { throw CryptoError.ioFailed }

        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CryptoError.ioFailed
        }
        guard let input = try? FileHandle(forReadingFrom: source),
              let output = try? FileHandle(forWritingTo: destination) else {
            throw CryptoError.ioFailed
        }
        defer { try? input.close(); try? output.close() }

        // 写 16 字节固定头：魔数 + 大端 chunkSize + 大端 plaintextSize
        var header = Data(magic.utf8)
        header.append(contentsOf: bigEndianBytes(chunkSize))
        header.append(contentsOf: bigEndianBytes(fileSize))
        do { try output.write(contentsOf: header) } catch { throw CryptoError.ioFailed }

        var hasher = SHA256()
        var chunkIndex: UInt64 = 0
        var actualSize: UInt64 = 0
        do {
            while true {
                let chunk = try input.read(upToCount: Int(chunkSize)) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
                actualSize += UInt64(chunk.count)
                try output.write(contentsOf: try sealChunk(chunk, key: key, fileId: fileId, chunkIndex: chunkIndex))
                chunkIndex += 1
            }
        } catch let error as CryptoError {
            throw error
        } catch {
            throw CryptoError.ioFailed
        }

        // 加密期间源文件被改动导致头部长度与实际不符，视为 IO 失败
        guard actualSize == fileSize else { throw CryptoError.ioFailed }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return EncryptedFileStats(
            plaintextSize: actualSize,
            chunkSize: chunkSize,
            totalChunks: chunkIndex,
            sha256Hex: hex
        )
    }

    /// 把内存明文分块加密写入 .vlt 文件（供表格编辑等"从内存直接写回"场景使用）：
    /// 与 `encryptFile` 产出完全一致的 VLT1 格式（同一分块、同一 AAD、同一固定头），
    /// 全程只在内存持有明文，磁盘上自始至终只有密文，绝不产生任何明文临时文件
    /// - Returns: 加密统计（明文大小 / 分块大小 / 总块数 / 明文 SHA-256）
    @discardableResult
    public static func encryptDataToFile(
        _ plaintext: Data,
        to destination: URL,
        fileId: String,
        key: SymmetricKey,
        chunkSize: UInt32 = defaultChunkSize
    ) throws -> EncryptedFileStats {
        guard chunkSize > 0 else { throw CryptoError.invalidRange }

        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CryptoError.ioFailed
        }
        guard let output = try? FileHandle(forWritingTo: destination) else {
            throw CryptoError.ioFailed
        }
        defer { try? output.close() }

        // 写 16 字节固定头：魔数 + 大端 chunkSize + 大端 plaintextSize
        var header = Data(magic.utf8)
        header.append(contentsOf: bigEndianBytes(chunkSize))
        header.append(contentsOf: bigEndianBytes(UInt64(plaintext.count)))
        do { try output.write(contentsOf: header) } catch { throw CryptoError.ioFailed }

        var hasher = SHA256()
        var chunkIndex: UInt64 = 0
        var offset = plaintext.startIndex
        while offset < plaintext.endIndex {
            let end = plaintext.index(offset, offsetBy: Int(chunkSize), limitedBy: plaintext.endIndex)
                ?? plaintext.endIndex
            let chunk = plaintext.subdata(in: offset..<end)
            hasher.update(data: chunk)
            do {
                try output.write(contentsOf: try sealChunk(chunk, key: key, fileId: fileId, chunkIndex: chunkIndex))
            } catch let error as CryptoError {
                throw error
            } catch {
                throw CryptoError.ioFailed
            }
            chunkIndex += 1
            offset = end
        }

        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return EncryptedFileStats(
            plaintextSize: UInt64(plaintext.count),
            chunkSize: chunkSize,
            totalChunks: chunkIndex,
            sha256Hex: hex
        )
    }

    // MARK: - 分块文件解密

    /// 流式分块解密 .vlt 文件（逐块读入内存，内存占用约一个分块）
    public static func decryptFile(
        from source: URL,
        to destination: URL,
        fileId: String,
        key: SymmetricKey
    ) throws {
        let header = try readHeader(from: source)
        let chunks = totalChunks(plaintextSize: header.plaintextSize, chunkSize: header.chunkSize)

        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CryptoError.ioFailed
        }
        guard let input = try? FileHandle(forReadingFrom: source),
              let output = try? FileHandle(forWritingTo: destination) else {
            throw CryptoError.ioFailed
        }
        defer { try? input.close(); try? output.close() }

        do { try input.seek(toOffset: UInt64(headerSize)) } catch { throw CryptoError.ioFailed }
        for index in 0..<chunks {
            let sealed = try readSealedChunk(from: input, index: index, header: header)
            let plain = try openChunk(sealed, key: key, fileId: fileId, chunkIndex: index)
            do { try output.write(contentsOf: plain) } catch { throw CryptoError.ioFailed }
        }
    }

    /// 逐块流式解密并校验 .vlt 文件（恒定约一个分块的内存）：
    /// 实时累加明文字节数并计算 SHA-256，与期望值不符抛 `CryptoError.corruptedFile`。
    /// 供导入写入后强制回读校验使用——确认落盘密文可完整解密且内容与源文件逐字节一致，
    /// 校验不过绝不进入后续流程（更不触碰原文件）。
    public static func verifyEncryptedFile(
        at source: URL,
        fileId: String,
        key: SymmetricKey,
        expectedSHA256: String,
        expectedSize: UInt64
    ) throws {
        let header = try readHeader(from: source)
        guard header.plaintextSize == expectedSize else { throw CryptoError.corruptedFile }
        let chunks = totalChunks(plaintextSize: header.plaintextSize, chunkSize: header.chunkSize)

        guard let input = try? FileHandle(forReadingFrom: source) else { throw CryptoError.ioFailed }
        defer { try? input.close() }
        do { try input.seek(toOffset: UInt64(headerSize)) } catch { throw CryptoError.ioFailed }

        var hasher = SHA256()
        var actualSize: UInt64 = 0
        for index in 0..<chunks {
            let sealed = try readSealedChunk(from: input, index: index, header: header)
            let plain = try openChunk(sealed, key: key, fileId: fileId, chunkIndex: index)
            hasher.update(data: plain)
            actualSize += UInt64(plain.count)
        }
        guard actualSize == expectedSize else { throw CryptoError.corruptedFile }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard hex == expectedSHA256.lowercased() else { throw CryptoError.corruptedFile }
    }

    /// 读取并校验 .vlt 文件头
    public static func readHeader(from source: URL) throws -> EncryptedFileHeader {
        guard let input = try? FileHandle(forReadingFrom: source) else { throw CryptoError.ioFailed }
        defer { try? input.close() }
        let head: Data
        do { head = try input.read(upToCount: headerSize) ?? Data() } catch { throw CryptoError.ioFailed }
        guard head.count == headerSize else { throw CryptoError.corruptedFile }
        guard String(data: head.prefix(4), encoding: .ascii) == magic else { throw CryptoError.invalidHeader }
        let chunkSize = bigEndianUInt32(head.subdata(in: 4..<8))
        let plaintextSize = bigEndianUInt64(head.subdata(in: 8..<16))
        guard chunkSize > 0 else { throw CryptoError.invalidHeader }
        return EncryptedFileHeader(chunkSize: chunkSize, plaintextSize: plaintextSize)
    }

    // MARK: - 随机区间解密（HTTP 206 流式播放）

    /// 仅解密与 range 重叠的分块，返回 range 对应的明文精确切片
    ///
    /// 支持单块内、跨块边界、尾部切片与全量区间；0 字节文件仅允许空区间（0..<0）。
    ///
    /// - Parameters:
    ///   - source: .vlt 密文文件
    ///   - fileId: 加密时使用的文件逻辑标识
    ///   - key: 主密钥
    ///   - range: 明文字节区间，必须满足 upperBound <= plaintextSize
    /// - Throws: `CryptoError.invalidRange`（越界）、`CryptoError.corruptedFile`（认证失败）
    public static func decryptRange(
        from source: URL,
        fileId: String,
        key: SymmetricKey,
        range: Range<UInt64>
    ) throws -> Data {
        let header = try readHeader(from: source)
        if range.isEmpty { return Data() }
        guard range.upperBound <= header.plaintextSize else { throw CryptoError.invalidRange }

        let cs = UInt64(header.chunkSize)
        let first = range.lowerBound / cs
        let last = (range.upperBound - 1) / cs

        guard let input = try? FileHandle(forReadingFrom: source) else { throw CryptoError.ioFailed }
        defer { try? input.close() }
        // 第 first 块的确定性偏移：16 + first * (chunkSize + 28)
        let offset = UInt64(headerSize) + first * (cs + UInt64(chunkOverhead))
        do { try input.seek(toOffset: offset) } catch { throw CryptoError.ioFailed }

        var buffer = Data()
        for index in first...last {
            let sealed = try readSealedChunk(from: input, index: index, header: header)
            buffer.append(try openChunk(sealed, key: key, fileId: fileId, chunkIndex: index))
        }

        let start = range.lowerBound - first * cs   // 必然 < cs，Int 转换安全
        let length = range.upperBound - range.lowerBound
        guard length <= UInt64(Int.max) else { throw CryptoError.invalidRange }
        return buffer.subdata(in: Int(start)..<Int(start + length))
    }

    // MARK: - 内部工具

    /// 加密单个分块，返回 AES-GCM combined；无法生成 combined 时抛错，绝不静默写空块
    private static func sealChunk(_ chunk: Data, key: SymmetricKey, fileId: String, chunkIndex: UInt64) throws -> Data {
        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(chunk, using: key, authenticating: chunkAAD(fileId: fileId, chunkIndex: chunkIndex))
        } catch {
            throw CryptoError.corruptedFile
        }
        guard let combined = sealed.combined else { throw CryptoError.corruptedFile }
        return combined
    }

    /// 解密单个分块；认证失败抛 `CryptoError.corruptedFile`
    private static func openChunk(_ combined: Data, key: SymmetricKey, fileId: String, chunkIndex: UInt64) throws -> Data {
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key, authenticating: chunkAAD(fileId: fileId, chunkIndex: chunkIndex))
        } catch {
            throw CryptoError.corruptedFile
        }
    }

    /// 分块 AAD：版本前缀 + fileId + 大端 chunkIndex，把每块绑定到所属文件与位置
    private static func chunkAAD(fileId: String, chunkIndex: UInt64) -> Data {
        var aad = Data("VLT1|chunk|".utf8)
        aad.append(contentsOf: fileId.utf8)
        aad.append(contentsOf: bigEndianBytes(chunkIndex))
        return aad
    }

    /// 从当前偏移读取第 index 块的 combined 密文（含长度校验）
    private static func readSealedChunk(from input: FileHandle, index: UInt64, header: EncryptedFileHeader) throws -> Data {
        let cs = UInt64(header.chunkSize)
        let plainLen = min(cs, header.plaintextSize - index * cs)
        guard plainLen <= UInt64(Int.max) else { throw CryptoError.invalidHeader }
        let sealedLen = Int(plainLen) + chunkOverhead
        let sealed: Data
        do { sealed = try input.read(upToCount: sealedLen) ?? Data() } catch { throw CryptoError.ioFailed }
        guard sealed.count == sealedLen else { throw CryptoError.corruptedFile }
        return sealed
    }

    /// 明文大小换算总块数（0 字节文件为 0 块）
    private static func totalChunks(plaintextSize: UInt64, chunkSize: UInt32) -> UInt64 {
        guard plaintextSize > 0 else { return 0 }
        return (plaintextSize - 1) / UInt64(chunkSize) + 1
    }

    /// 整数转大端字节
    private static func bigEndianBytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }

    /// 大端字节（Data）转 UInt32
    private static func bigEndianUInt32(_ bytes: Data) -> UInt32 {
        bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    /// 大端字节（Data）转 UInt64
    private static func bigEndianUInt64(_ bytes: Data) -> UInt64 {
        bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
}
