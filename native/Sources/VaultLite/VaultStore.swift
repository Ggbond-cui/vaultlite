import Foundation
import CryptoKit
import UniformTypeIdentifiers

// MARK: - 错误

/// 存储引擎业务错误（底层加密原语错误见 CryptoError）
public enum VaultError: Error {
    /// 口令为空
    case invalidPassword
    /// 目标位置已存在 .vlt_meta
    case vaultAlreadyExists
    /// 指定位置不是有效 vault（缺少或损坏 .vlt_meta）
    case vaultNotFound
    /// 当前没有已解锁的 vault
    case vaultLocked
    /// 名称（目录/条目）为空
    case invalidName
    /// 指定目录不存在
    case folderNotFound
    /// 指定条目不存在
    case itemNotFound
    /// 条目未记录导入时的原路径（旧版索引），无法恢复原位
    case noOriginalPath
    /// 磁盘读写失败
    case ioFailed
}

// MARK: - 磁盘与索引模型（均 Codable）

/// vault 元数据（.vlt_meta）的内存表示：磁盘为紧凑二进制格式
/// （4B 魔数 "VLM1" + 16B vaultId UUID 原始字节 + 4B 大端 iterations + 32B salt +
///  4B 大端 wrappedMasterKey 长度 + wrappedMasterKey 原始密文字节），
/// 零 JSON、零可读文本、不含明文库名 / KDF 名称 / 创建时间，Finder 打开看不到任何可见文件。
///
/// `name` 仅为展示占位：`inspectVault` 时取目录名，解锁后以加密索引内的 `vaultName` 为准；
/// `salt` / `wrappedMasterKey` 是密钥材料，只存在于原生层内存，绝不参与桥接 JSON 序列化。
public struct VaultMeta: Codable, Equatable {
    public let version: Int
    public let vaultId: String
    public let name: String
    /// PBKDF2 迭代次数
    public let iterations: UInt32
    /// 随机盐（仅内存）
    public let salt: Data
    /// 被包装的主密钥密文（仅内存）
    public let wrappedMasterKey: Data

    public init(
        version: Int,
        vaultId: String,
        name: String,
        iterations: UInt32,
        salt: Data,
        wrappedMasterKey: Data
    ) {
        self.version = version
        self.vaultId = vaultId
        self.name = name
        self.iterations = iterations
        self.salt = salt
        self.wrappedMasterKey = wrappedMasterKey
    }

    private enum CodingKeys: String, CodingKey {
        case version, vaultId, name, iterations
    }

    /// 桥接 JSON 不含盐与包装密钥（密钥材料不出原生层），解码时回落空字节
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        vaultId = try c.decode(String.self, forKey: .vaultId)
        name = try c.decode(String.self, forKey: .name)
        iterations = try c.decode(UInt32.self, forKey: .iterations)
        salt = Data()
        wrappedMasterKey = Data()
    }
}

/// vault 内的逻辑目录（仅存在于加密索引中）
public struct VaultFolder: Codable, Equatable {
    public let id: String
    public var name: String
    /// 父目录 id；nil 表示根层级
    public let parentId: String?
    public let createdAt: Date

    public init(id: String, name: String, parentId: String?, createdAt: Date) {
        self.id = id
        self.name = name
        self.parentId = parentId
        self.createdAt = createdAt
    }
}

/// vault 内的媒体条目（原文件名只保存在这里，不进入磁盘路径）
public struct VaultItem: Codable, Equatable {
    public let id: String
    public var name: String
    /// 所属目录 id；nil 表示根层级
    public var folderId: String?
    public let mimeType: String
    /// 明文大小（字节）
    public let size: UInt64
    public let createdAt: Date
    public var updatedAt: Date
    /// 明文 SHA-256 十六进制摘要（小写），导入时由 CryptoEngine 计算
    public let sha256: String
    /// 导入时的原文件绝对路径（只加密保存于 .vlt_index，供「恢复原位」使用；
    /// 旧版索引缺失该键时解码回落 nil）
    public var originalPath: String?

    public init(
        id: String,
        name: String,
        folderId: String?,
        mimeType: String,
        size: UInt64,
        createdAt: Date,
        updatedAt: Date,
        sha256: String,
        originalPath: String? = nil
    ) {
        self.id = id
        self.name = name
        self.folderId = folderId
        self.mimeType = mimeType
        self.size = size
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.sha256 = sha256
        self.originalPath = originalPath
    }
}

/// .vlt_index 的明文结构（磁盘上为 AES-256-GCM 密文）：库名与全部目录/条目信息
public struct VaultIndex: Codable, Equatable {
    public let version: Int
    /// 库名（只加密保存在 .vlt_index 中；解码兼容旧索引缺失字段，回落空字符串）
    public var vaultName: String
    public var folders: [VaultFolder]
    public var items: [VaultItem]

    public init(
        version: Int = 1,
        vaultName: String = "",
        folders: [VaultFolder] = [],
        items: [VaultItem] = []
    ) {
        self.version = version
        self.vaultName = vaultName
        self.folders = folders
        self.items = items
    }

    private enum CodingKeys: String, CodingKey {
        case version, vaultName, folders, items
    }

    /// 兼容旧版索引缺 vaultName 字段：缺失项回落默认值
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        vaultName = try c.decodeIfPresent(String.self, forKey: .vaultName) ?? ""
        folders = try c.decodeIfPresent([VaultFolder].self, forKey: .folders) ?? []
        items = try c.decodeIfPresent([VaultItem].self, forKey: .items) ?? []
    }
}

/// vault 概要信息（列表/最近使用展示用，不含敏感数据）
public struct VaultSummary: Codable, Equatable {
    public let path: String
    public let vaultId: String
    public let name: String
    public let isUnlocked: Bool
    public let itemCount: Int
    public let folderCount: Int

    public init(
        path: String,
        vaultId: String,
        name: String,
        isUnlocked: Bool,
        itemCount: Int,
        folderCount: Int
    ) {
        self.path = path
        self.vaultId = vaultId
        self.name = name
        self.isUnlocked = isUnlocked
        self.itemCount = itemCount
        self.folderCount = folderCount
    }
}

/// 最近打开的 vault 条目（只记录路径与名称）
public struct RecentVaultEntry: Codable, Equatable {
    public let path: String
    public let name: String

    public init(path: String, name: String) {
        self.path = path
        self.name = name
    }
}

/// 应用级配置：autoLockMinutes / blurOnResignActive 持久化于 ~/.vaultlite/config.json；
/// recentVaults 仅保留在进程内存中，加密落盘于隐藏文件 .recent.dat
/// （config.json 恒为空数组，磁盘上无任何可读路径文本）
public struct VaultAppConfig: Codable, Equatable {
    public var recentVaults: [RecentVaultEntry]
    /// 无操作自动上锁分钟数
    public var autoLockMinutes: Int
    /// 失焦时模糊界面
    public var blurOnResignActive: Bool

    public init(recentVaults: [RecentVaultEntry] = [], autoLockMinutes: Int = 5, blurOnResignActive: Bool = true) {
        self.recentVaults = recentVaults
        self.autoLockMinutes = autoLockMinutes
        self.blurOnResignActive = blurOnResignActive
    }

    private enum CodingKeys: String, CodingKey {
        case recentVaults
        case autoLockMinutes
        case blurOnResignActive
    }

    /// 兼容旧配置文件缺字段：缺失项回落默认值
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        recentVaults = try c.decodeIfPresent([RecentVaultEntry].self, forKey: .recentVaults) ?? []
        autoLockMinutes = try c.decodeIfPresent(Int.self, forKey: .autoLockMinutes) ?? 5
        blurOnResignActive = try c.decodeIfPresent(Bool.self, forKey: .blurOnResignActive) ?? true
    }
}

// MARK: - 存储引擎

/// VaultLite 加密库存储引擎
///
/// 磁盘布局（零明文落盘、Finder 零可见文件——全部为 "." 前缀隐藏项）：
/// ```
/// <vaultDir>/
///   .vlt_meta             # 紧凑二进制元数据：魔数+UUID+KDF 参数+wrapped masterKey（零 JSON 零可读文本）
///   .vlt_index            # VaultIndex JSON 的 AES-256-GCM 密文，AAD 绑定 vaultId（库名只存在这里）
///   .vlt_index.bak        # 索引上一版密文备份（层 3 防丢：主索引损坏时 unlock 自动兜底恢复）
///   .vlt_blobs/<itemId>.vlt  # 每个条目一个分块加密 blob，磁盘路径不含原文件名
///   .metadata_never_index # 隐藏标记文件，阻止 Spotlight 索引该目录
/// ```
///
/// 解锁态（masterKey / 索引 / 元数据）只存在于内存，`lock()` 立即清空；
/// 所有公开方法通过内部 NSLock 保证线程安全。
public final class VaultStore {

    // MARK: 常量

    /// 元数据文件名（隐藏文件，紧凑二进制格式）
    private static let metaFileName = ".vlt_meta"
    /// 加密索引文件名（隐藏文件）
    private static let indexFileName = ".vlt_index"
    /// 索引备份文件名（隐藏密文文件，层 3 防丢：主索引损坏时的兜底副本）
    private static let indexBackupFileName = ".vlt_index.bak"
    /// 密文 blob 目录名（隐藏目录）
    private static let blobsDirectoryName = ".vlt_blobs"
    /// .vlt_meta 二进制格式魔数
    private static let metaMagic = "VLM1"
    /// .vlt_meta 固定前缀长度：4 魔数 + 16 UUID + 4 iterations + 32 salt + 4 wrappedKey 长度
    private static let metaPrefixSize = 60
    /// PBKDF2 迭代次数（OWASP 2023 建议）
    private static let kdfIterations: UInt32 = 600_000
    /// 随机盐长度（字节）
    private static let saltLength = 32
    /// recentVaults 记录上限
    private static let recentVaultsLimit = 10
    /// 最近列表加密文件名（隐藏文件，AES-256-GCM 密文，零可读路径文本）
    private static let recentFileName = ".recent.dat"
    /// .recent.dat 加密的 AAD：与索引加密风格一致，绑定用途域防密文挪用
    private static let recentAAD = Data("VLT1|recent".utf8)
    /// Spotlight 禁索引标记文件名：存在于目录即阻止 Spotlight 与系统扫描索引该目录
    private static let neverIndexFileName = ".metadata_never_index"
    /// 递归导入时跳过的保险箱系统文件名（以 "." 前缀的隐藏文件另行跳过）
    private static let skippedImportFileNames: Set<String> = [
        metaFileName, indexFileName, blobsDirectoryName,
    ]

    /// 统一 JSON 编码：iso8601 日期 + 排序键，meta/config 人类可读且字节稳定
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    /// 统一 JSON 解码：与 encoder 的日期策略配对
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    // MARK: 状态

    /// 保护下方全部可变状态的锁（NSLock 非重入：私有辅助方法一律要求调用方已持锁）
    private let stateLock = NSLock()
    private let fileManager = FileManager.default
    /// 应用配置文件路径（默认 ~/.vaultlite/config.json；单测可注入临时路径隔离）
    private let configURL: URL
    /// 「移入废纸篓」处理器（层 2 防丢：用可逆回收替代不可逆硬删）。
    /// 生产默认走 FileManager.trashItem 进系统废纸篓；单测注入移动到临时回收目录，
    /// 绝不把测试文件扔进用户真实废纸篓
    private let trashHandler: (URL) throws -> Void

    /// 解锁后的主密钥（仅内存）
    private var masterKey: SymmetricKey?
    /// 当前 vault 元数据（仅内存）
    private var currentMeta: VaultMeta?
    /// 当前 vault 目录（仅内存）
    private var currentVaultURL: URL?
    /// 当前加密索引的内存副本（仅内存）
    private var currentIndex: VaultIndex?
    /// 最近打开的 vault 列表（进程内存态；磁盘仅存 .recent.dat 密文，config.json 恒为空数组）
    private var recentVaults: [RecentVaultEntry] = []

    public init(
        configURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".vaultlite", isDirectory: true)
            .appendingPathComponent("config.json"),
        trashHandler: @escaping (URL) throws -> Void = { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    ) {
        self.configURL = configURL
        self.trashHandler = trashHandler
    }

    // MARK: - vault 级操作

    /// 只读探测某个位置的 vault 元数据：检查 .vlt_meta 是否存在且魔数合法；
    /// 不是有效 vault（或不可读）时返回 nil，不改变内存状态。
    /// 返回的 `name` 取目录名作展示占位，真实库名解锁后以加密索引内的 vaultName 为准。
    public func inspectVault(at url: URL) -> VaultMeta? {
        let metaURL = url.appendingPathComponent(Self.metaFileName)
        guard let data = try? Data(contentsOf: metaURL),
              let bin = Self.decodeMetaBinary(data) else { return nil }
        return VaultMeta(
            version: 1,
            vaultId: bin.vaultId.uuidString,
            name: url.lastPathComponent,
            iterations: bin.iterations,
            salt: bin.salt,
            wrappedMasterKey: bin.wrappedMasterKey
        )
    }

    /// 在指定目录创建新 vault 并进入解锁态
    ///
    /// - Throws: `VaultError.vaultAlreadyExists`（已存在 meta）、`VaultError.invalidPassword`（空口令）、
    ///   `VaultError.ioFailed`（建目录/写文件失败）及 CryptoEngine 的 KDF/加密错误
    @discardableResult
    public func createVault(at url: URL, name: String, password: String) throws -> VaultSummary {
        guard !password.isEmpty else { throw VaultError.invalidPassword }
        let metaURL = url.appendingPathComponent(Self.metaFileName)
        if fileManager.fileExists(atPath: metaURL.path) { throw VaultError.vaultAlreadyExists }
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            try fileManager.createDirectory(
                at: url.appendingPathComponent(Self.blobsDirectoryName, isDirectory: true),
                withIntermediateDirectories: true
            )
        } catch {
            throw VaultError.ioFailed
        }
        // 阻止 Spotlight 与系统扫描索引加密库（尽力而为，失败不阻断建库主流程）
        try? disableSpotlightIndexing(at: url)

        // 生成密钥材料：随机盐 + 随机主密钥，口令只用来派生 KEK 包装主密钥
        let salt = CryptoEngine.randomBytes(count: Self.saltLength)
        let master = CryptoEngine.generateMasterKey()
        let kek = try CryptoEngine.deriveKEK(password: password, salt: salt, iterations: Self.kdfIterations)
        let wrapped = try CryptoEngine.wrapMasterKey(master, with: kek)
        let meta = VaultMeta(
            version: 1,
            vaultId: UUID().uuidString,
            name: name,
            iterations: Self.kdfIterations,
            salt: salt,
            wrappedMasterKey: wrapped
        )
        // 库名只进入加密索引，绝不写入 .vlt_meta（磁盘零库名明文）
        let index = VaultIndex(version: 1, vaultName: name)

        try persistMeta(meta, at: metaURL)
        do {
            try persistIndex(index, meta: meta, key: master, vaultURL: url)
        } catch {
            // 索引写入失败则移除半成品 meta，避免留下不可用 vault
            try? fileManager.removeItem(at: metaURL)
            throw error
        }

        stateLock.lock()
        defer { stateLock.unlock() }
        masterKey = master
        currentMeta = meta
        currentVaultURL = url
        currentIndex = index
        return VaultSummary(
            path: url.path,
            vaultId: meta.vaultId,
            name: meta.name,
            isUnlocked: true,
            itemCount: 0,
            folderCount: 0
        )
    }

    /// 用口令解锁 vault：解析 .vlt_meta → 派生 KEK → 解包主密钥 → 解密索引；成功后进入解锁态并返回索引
    ///
    /// 若此前已解锁（无论是否同一 vault），先清空旧状态再解锁，等效于隐式 `lock()`
    /// - Throws: `VaultError.vaultNotFound`、`VaultError.invalidPassword`（口令错误）、
    ///   `CryptoError.corruptedFile`（索引损坏）
    @discardableResult
    public func unlock(at url: URL, password: String) throws -> VaultIndex {
        guard !password.isEmpty else { throw VaultError.invalidPassword }
        let metaURL = url.appendingPathComponent(Self.metaFileName)
        guard let metaData = try? Data(contentsOf: metaURL),
              let bin = Self.decodeMetaBinary(metaData) else {
            throw VaultError.vaultNotFound
        }
        let meta = VaultMeta(
            version: 1,
            vaultId: bin.vaultId.uuidString,
            name: url.lastPathComponent,
            iterations: bin.iterations,
            salt: bin.salt,
            wrappedMasterKey: bin.wrappedMasterKey
        )

        let kek = try CryptoEngine.deriveKEK(password: password, salt: bin.salt, iterations: bin.iterations)
        let master: SymmetricKey
        do {
            master = try CryptoEngine.unwrapMasterKey(bin.wrappedMasterKey, with: kek)
        } catch CryptoError.invalidPassword {
            throw VaultError.invalidPassword
        }

        let indexURL = url.appendingPathComponent(Self.indexFileName)
        let backupURL = url.appendingPathComponent(Self.indexBackupFileName)
        guard let rawIndex = try? Data(contentsOf: indexURL) else { throw VaultError.vaultNotFound }
        // 层 3 兜底：主索引解密或解码失败时，自动尝试 .vlt_index.bak 备份恢复；
        // 备份可用则顺手用它修复主索引，两者均失败才判定索引损坏
        let index: VaultIndex
        do {
            let plainIndex = try CryptoEngine.decryptData(
                rawIndex, key: master, aad: indexAAD(vaultId: meta.vaultId)
            )
            index = try Self.decoder.decode(VaultIndex.self, from: plainIndex)
        } catch {
            guard let rawBackup = try? Data(contentsOf: backupURL),
                  let plainBackup = try? CryptoEngine.decryptData(
                      rawBackup, key: master, aad: indexAAD(vaultId: meta.vaultId)
                  ),
                  let recovered = try? Self.decoder.decode(VaultIndex.self, from: plainBackup) else {
                throw CryptoError.corruptedFile
            }
            index = recovered
            try? rawBackup.write(to: indexURL, options: .atomic)
        }

        // 解锁后库名以加密索引内的 vaultName 为准（占位目录名仅限锁定态展示）
        var effectiveMeta = meta
        if !index.vaultName.isEmpty {
            effectiveMeta = VaultMeta(
                version: meta.version,
                vaultId: meta.vaultId,
                name: index.vaultName,
                iterations: meta.iterations,
                salt: meta.salt,
                wrappedMasterKey: meta.wrappedMasterKey
            )
        }

        // 旧版本建的库可能缺少标记文件：解锁时自动补写（尽力而为，失败不阻断解锁）
        try? disableSpotlightIndexing(at: url)

        stateLock.lock()
        defer { stateLock.unlock() }
        masterKey = master
        currentMeta = effectiveMeta
        currentVaultURL = url
        currentIndex = index
        return index
    }

    /// 立即上锁：清空内存中的 masterKey / currentIndex / currentMeta / currentVaultURL
    public func lock() {
        stateLock.lock()
        defer { stateLock.unlock() }
        masterKey = nil
        currentMeta = nil
        currentVaultURL = nil
        currentIndex = nil
    }

    /// 是否处于解锁态
    public var isUnlocked: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return masterKey != nil && currentMeta != nil
    }

    /// 当前 vault 概要；未解锁时返回 nil
    public func currentSummary() -> VaultSummary? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let meta = currentMeta else { return nil }
        return VaultSummary(
            path: currentVaultURL?.path ?? "",
            vaultId: meta.vaultId,
            name: meta.name,
            isUnlocked: masterKey != nil,
            itemCount: currentIndex?.items.count ?? 0,
            folderCount: currentIndex?.folders.count ?? 0
        )
    }

    /// 当前索引快照（值类型副本，外部修改不影响引擎内部状态）；未解锁抛 `VaultError.vaultLocked`
    public func currentIndexSnapshot() throws -> VaultIndex {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let index = currentIndex else { throw VaultError.vaultLocked }
        return index
    }

    // MARK: - 目录操作

    /// 创建目录；parentId 为 nil 表示根层级
    @discardableResult
    public func createFolder(name: String, parentId: String?) throws -> VaultFolder {
        guard !name.isEmpty else { throw VaultError.invalidName }
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        var index = state.index
        if let pid = parentId, !index.folders.contains(where: { $0.id == pid }) {
            throw VaultError.folderNotFound
        }
        let folder = VaultFolder(id: UUID().uuidString, name: name, parentId: parentId, createdAt: Date())
        index.folders.append(folder)
        try persistIndex(index, meta: state.meta, key: state.key, vaultURL: state.vaultURL)
        currentIndex = index
        return folder
    }

    /// 重命名目录
    public func renameFolder(id: String, newName: String) throws {
        guard !newName.isEmpty else { throw VaultError.invalidName }
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        var index = state.index
        guard let i = index.folders.firstIndex(where: { $0.id == id }) else {
            throw VaultError.folderNotFound
        }
        index.folders[i].name = newName
        try persistIndex(index, meta: state.meta, key: state.key, vaultURL: state.vaultURL)
        currentIndex = index
    }

    /// 删除目录：递归删除全部子孙目录、其中条目的索引记录与磁盘上的密文 blob
    public func deleteFolder(id: String) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        var index = state.index
        guard index.folders.contains(where: { $0.id == id }) else { throw VaultError.folderNotFound }

        // 自底向上收集 id 及其全部后代目录
        var doomed: Set<String> = [id]
        var frontier = [id]
        while let current = frontier.popLast() {
            for folder in index.folders where folder.parentId == current {
                if doomed.insert(folder.id).inserted { frontier.append(folder.id) }
            }
        }

        let inDoomed: (String?) -> Bool = { $0.map { doomed.contains($0) } ?? false }
        for item in index.items where inDoomed(item.folderId) {
            try? fileManager.removeItem(at: blobURL(for: item.id, vaultURL: state.vaultURL))
        }
        index.items.removeAll { inDoomed($0.folderId) }
        index.folders.removeAll { doomed.contains($0.id) }
        try persistIndex(index, meta: state.meta, key: state.key, vaultURL: state.vaultURL)
        currentIndex = index
    }

    // MARK: - 条目操作

    /// 导入文件：分块加密为 blobs/<itemId>.vlt（原文件名只进入加密索引，绝不进入磁盘路径），
    /// 通过 UTType 扩展名推断 mimeType，兜底 application/octet-stream。
    ///
    /// 三层防丢的前两层在此生效：
    /// - 层 1（写入后强制回读校验）：密文落盘后立即流式解密校验 SHA-256 与大小，
    ///   任何一步失败立刻清理残缺 blob 并抛错，绝不触碰原文件；
    /// - 层 2（安全移入废纸篓）：blob 与索引全部成功后才通过 trashHandler 把原文件
    ///   移入废纸篓（可逆回收，非硬删）；移除失败抛错让上层感知，已校验数据不回滚。
    @discardableResult
    public func importFile(from source: URL, folderId: String?, removeOriginal: Bool = true) throws -> VaultItem {
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        var index = state.index
        if let fid = folderId, !index.folders.contains(where: { $0.id == fid }) {
            throw VaultError.folderNotFound
        }

        let id = UUID().uuidString
        let destination = blobURL(for: id, vaultURL: state.vaultURL)
        let stats = try CryptoEngine.encryptFile(from: source, to: destination, fileId: id, key: state.key)
        do {
            try CryptoEngine.verifyEncryptedFile(
                at: destination,
                fileId: id,
                key: state.key,
                expectedSHA256: stats.sha256Hex,
                expectedSize: stats.plaintextSize
            )
        } catch {
            try? fileManager.removeItem(at: destination) // 回读校验失败：清理残缺 blob，原文件原封不动
            throw error
        }

        let mimeType = UTType(filenameExtension: source.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        let now = Date()
        let item = VaultItem(
            id: id,
            name: source.lastPathComponent,
            folderId: folderId,
            mimeType: mimeType,
            size: stats.plaintextSize,
            createdAt: now,
            updatedAt: now,
            sha256: stats.sha256Hex,
            originalPath: source.standardizedFileURL.path
        )
        index.items.append(item)
        do {
            try persistIndex(index, meta: state.meta, key: state.key, vaultURL: state.vaultURL)
        } catch {
            try? fileManager.removeItem(at: destination) // 索引失败则回滚 blob
            throw error
        }
        currentIndex = index
        if removeOriginal {
            try trashHandler(source)
        }
        return item
    }

    /// 递归导入文件或整个目录：
    /// - 普通文件 → 走 `importFile(from:folderId:removeOriginal:)`，返回 1；
    /// - 目录 → 在 folderId 下建同名子目录，再按名称序递归导入子项，返回累计导入的文件数。
    ///
    /// 安全约定：防自导入守卫仅拦截保险箱系统文件（.vlt_meta / .vlt_index / .vlt_blobs 及其内部）
    /// 与保险箱根目录本身，不误拦其他子路径；跳过符号链接（防绕回自身）与隐藏文件（"." 前缀）；
    /// 目录内单个子项导入失败跳过并继续。
    ///
    /// 层 2 收尾：removeOriginal 为 true 时，仅当目录（含子目录）内全部非隐藏普通文件
    /// 均成功导入移出、且无残留非隐藏文件/符号链接时，才把已清空的目录树一并移入废纸篓；
    /// 任何残留（导入失败的文件 / 符号链接）都会让目录原样保留。
    @discardableResult
    public func importPath(from sourceURL: URL, folderId: String?, removeOriginal: Bool = true) throws -> Int {
        // 防自导入：把库自身的系统文件导回库会造成无限递归与密文再加密
        if let vaultRoot = importGuardRoot() {
            if Self.isVaultSystemPath(sourceURL.standardizedFileURL, vaultRoot: vaultRoot) { return 0 }
        }
        let values = try sourceURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        if values.isSymbolicLink == true { return 0 }
        guard values.isDirectory == true else {
            _ = try importFile(from: sourceURL, folderId: folderId, removeOriginal: removeOriginal)
            return 1
        }
        let subFolder = try createFolder(name: sourceURL.lastPathComponent, parentId: folderId)
        guard let children = try? fileManager.contentsOfDirectory(
            at: sourceURL.standardizedFileURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey]
        ) else {
            return 0
        }
        var imported = 0
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = child.lastPathComponent
            if name.hasPrefix(".") || Self.skippedImportFileNames.contains(name) { continue }
            if (try? child.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { continue }
            imported += (try? importPath(from: child, folderId: subFolder.id, removeOriginal: removeOriginal)) ?? 0
        }
        if removeOriginal {
            try trashDirectoryTreeIfCleared(sourceURL)
        }
        return imported
    }

    /// 目录导入完成后的回收检查（调用方已确认走 removeOriginal 流程）：
    /// 目录内不再有任何非隐藏残留（普通文件 / 符号链接 / 因残留而保留的子目录）时，
    /// 把整个目录连同内部隐藏文件（如 .DS_Store）移入废纸篓；否则原样保留。
    /// 子目录已在各自的递归导入里处理过回收，这里只需确认其是否仍存在。
    private func trashDirectoryTreeIfCleared(_ directory: URL) throws {
        guard let children = try? fileManager.contentsOfDirectory(
            at: directory.standardizedFileURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]
        ) else { return }
        for child in children {
            let name = child.lastPathComponent
            if name.hasPrefix(".") || Self.skippedImportFileNames.contains(name) { continue }
            let childValues = try? child.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if childValues?.isSymbolicLink == true { return } // 符号链接残留：目录保留
            if childValues?.isDirectory == true {
                // 子目录仍存在即其内部有残留（空目录树已被各自递归回收）：父目录一并保留
                if fileManager.fileExists(atPath: child.path) { return }
            } else {
                return // 非隐藏普通文件残留（导入失败被跳过）：目录保留
            }
        }
        try trashHandler(directory)
    }

    /// 重命名条目（只改加密索引，不动磁盘密文）
    public func renameItem(id: String, newName: String) throws {
        guard !newName.isEmpty else { throw VaultError.invalidName }
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        var index = state.index
        guard let i = index.items.firstIndex(where: { $0.id == id }) else { throw VaultError.itemNotFound }
        index.items[i].name = newName
        index.items[i].updatedAt = Date()
        try persistIndex(index, meta: state.meta, key: state.key, vaultURL: state.vaultURL)
        currentIndex = index
    }

    /// 用内存中的新明文整体替换条目密文（表格在线编辑等"内存写回"场景）：
    /// 全程零明文落盘——明文只存在于调用方传入的内存 `Data`，磁盘自始至终只有密文。
    ///
    /// 三层防丢与导入路径一致：
    /// - 先分块加密写入临时密文 `.vlt_blobs/<id>.vlt.tmp`（VLT1 格式，与导入 blob 完全同构）；
    /// - 立即 `verifyEncryptedFile` 回读校验字节数与 SHA-256 100% 一致，
    ///   校验失败立刻删 `.tmp` 抛错，原密文毫发无损；
    /// - 校验通过后原子替换原密文块，更新索引 size / sha256 / updatedAt 并 `persistIndex`
    ///   （自动滚动 `.vlt_index.bak` 备份，主索引损坏时可兜底恢复）。
    ///
    /// - Throws: `VaultError.vaultLocked`（未解锁）、`VaultError.itemNotFound`（条目不存在）、
    ///   `VaultError.ioFailed`（磁盘读写失败）及 CryptoError 校验/加密错误
    /// - Returns: 更新后的条目元数据
    @discardableResult
    public func updateItemData(id: String, plaintext: Data) throws -> VaultItem {
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        var index = state.index
        guard let i = index.items.firstIndex(where: { $0.id == id }) else { throw VaultError.itemNotFound }

        let destination = blobURL(for: id, vaultURL: state.vaultURL)
        let stagingURL = destination.appendingPathExtension("tmp") // .vlt_blobs/<id>.vlt.tmp
        let stats: CryptoEngine.EncryptedFileStats
        do {
            stats = try CryptoEngine.encryptDataToFile(plaintext, to: stagingURL, fileId: id, key: state.key)
            try CryptoEngine.verifyEncryptedFile(
                at: stagingURL,
                fileId: id,
                key: state.key,
                expectedSHA256: stats.sha256Hex,
                expectedSize: stats.plaintextSize
            )
        } catch {
            try? fileManager.removeItem(at: stagingURL) // 半成品密文不可信：清理后抛错，原密文不动
            throw error
        }
        // 回读校验通过才原子替换原密文块；替换失败同样只清理临时文件
        do {
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: stagingURL, backupItemName: nil)
            } else {
                try fileManager.moveItem(at: stagingURL, to: destination)
            }
        } catch {
            try? fileManager.removeItem(at: stagingURL)
            throw VaultError.ioFailed
        }

        let old = index.items[i]
        index.items[i] = VaultItem(
            id: old.id,
            name: old.name,
            folderId: old.folderId,
            mimeType: old.mimeType,
            size: stats.plaintextSize,
            createdAt: old.createdAt,
            updatedAt: Date(),
            sha256: stats.sha256Hex,
            originalPath: old.originalPath
        )
        try persistIndex(index, meta: state.meta, key: state.key, vaultURL: state.vaultURL)
        currentIndex = index
        return index.items[i]
    }

    /// 移动条目到另一目录；toFolderId 为 nil 表示移到根层级
    public func moveItem(id: String, toFolderId: String?) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        var index = state.index
        guard let i = index.items.firstIndex(where: { $0.id == id }) else { throw VaultError.itemNotFound }
        if let fid = toFolderId, !index.folders.contains(where: { $0.id == fid }) {
            throw VaultError.folderNotFound
        }
        index.items[i].folderId = toFolderId
        index.items[i].updatedAt = Date()
        try persistIndex(index, meta: state.meta, key: state.key, vaultURL: state.vaultURL)
        currentIndex = index
    }

    /// 删除条目：移除索引记录并删除磁盘密文 blob
    public func deleteItem(id: String) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        var index = state.index
        guard index.items.contains(where: { $0.id == id }) else { throw VaultError.itemNotFound }
        index.items.removeAll { $0.id == id }
        try? fileManager.removeItem(at: blobURL(for: id, vaultURL: state.vaultURL))
        try persistIndex(index, meta: state.meta, key: state.key, vaultURL: state.vaultURL)
        currentIndex = index
    }

    /// 导出条目为明文文件（用户显式指定的目标路径）
    public func exportItem(id: String, to destination: URL) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        guard state.index.items.contains(where: { $0.id == id }) else { throw VaultError.itemNotFound }
        try CryptoEngine.decryptFile(
            from: blobURL(for: id, vaultURL: state.vaultURL),
            to: destination,
            fileId: id,
            key: state.key
        )
    }

    /// 一键恢复条目到导入时的原位置（防丢链路的兜底出口）：
    /// - 条目未记录原路径（旧版索引）抛 `VaultError.noOriginalPath`；
    /// - 原父目录已被删除时自动逐级重建；
    /// - 目标路径已存在同名文件时自动避让重命名为 `name (恢复 N).ext`，绝不覆盖现有文件；
    /// - 流式解密写出后校验大小与 SHA-256 与导入时记录一致，校验失败清理半成品并抛错；
    /// - 校验通过且 removeFromVault 为 true 时才删除索引条目与磁盘密文 blob。
    /// - Returns: 最终恢复落盘的完整路径
    @discardableResult
    public func restoreItem(id: String, removeFromVault: Bool = true) throws -> URL {
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        var index = state.index
        guard let itemIndex = index.items.firstIndex(where: { $0.id == id }) else {
            throw VaultError.itemNotFound
        }
        let item = index.items[itemIndex]
        guard let originalPath = item.originalPath, !originalPath.isEmpty else {
            throw VaultError.noOriginalPath
        }

        let target = URL(fileURLWithPath: originalPath)
        let destination = Self.avoidingRestoreURL(for: target, fileManager: fileManager)
        let parent = destination.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: parent.path) {
            do {
                try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            } catch {
                throw VaultError.ioFailed
            }
        }
        try CryptoEngine.decryptFile(
            from: blobURL(for: id, vaultURL: state.vaultURL),
            to: destination,
            fileId: id,
            key: state.key
        )

        // 写出后完整性校验：大小与 SHA-256 必须与导入时记录完全一致
        let digest = try Self.fileDigest(at: destination)
        guard digest.size == item.size, digest.sha256Hex == item.sha256 else {
            try? fileManager.removeItem(at: destination) // 半成品不可信：清理后抛错，绝不留坏文件
            throw CryptoError.corruptedFile
        }

        if removeFromVault {
            index.items.remove(at: itemIndex)
            try? fileManager.removeItem(at: blobURL(for: id, vaultURL: state.vaultURL))
            try persistIndex(index, meta: state.meta, key: state.key, vaultURL: state.vaultURL)
            currentIndex = index
        }
        return destination
    }

    /// 查询单个条目元数据
    public func itemMetadata(id: String) throws -> VaultItem {
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        guard let item = state.index.items.first(where: { $0.id == id }) else { throw VaultError.itemNotFound }
        return item
    }

    /// 随机区间解密：只解密与 range 重叠的分块，供 WKURLSchemeHandler 零落盘流式播放（HTTP 206）使用
    /// - Throws: `VaultError.itemNotFound`、`CryptoError.invalidRange`（越界）、`CryptoError.corruptedFile`
    public func decryptItemRange(id: String, range: Range<UInt64>) throws -> (data: Data, item: VaultItem) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        guard let item = state.index.items.first(where: { $0.id == id }) else { throw VaultError.itemNotFound }
        let data = try CryptoEngine.decryptRange(
            from: blobURL(for: id, vaultURL: state.vaultURL),
            fileId: id,
            key: state.key,
            range: range
        )
        return (data, item)
    }

    // MARK: - 口令变更

    /// 更换口令：校验旧口令后，用新盐重新包装当前主密钥并原子写入 .vlt_meta；
    /// 主密钥与 vaultId 不变，已有密文 blob 与索引无需重加密
    public func changePassword(oldPassword: String, newPassword: String) throws {
        guard !oldPassword.isEmpty, !newPassword.isEmpty else { throw VaultError.invalidPassword }
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = try unlockedState()
        let meta = state.meta

        // 校验旧口令：必须能解开当前 wrapped masterKey，且解出的主密钥与内存一致
        let oldKEK = try CryptoEngine.deriveKEK(password: oldPassword, salt: meta.salt, iterations: meta.iterations)
        do {
            let unwrapped = try CryptoEngine.unwrapMasterKey(meta.wrappedMasterKey, with: oldKEK)
            guard rawKeyBytes(unwrapped) == rawKeyBytes(state.key) else { throw VaultError.invalidPassword }
        } catch CryptoError.invalidPassword {
            throw VaultError.invalidPassword
        }

        let newSalt = CryptoEngine.randomBytes(count: Self.saltLength)
        let newKEK = try CryptoEngine.deriveKEK(password: newPassword, salt: newSalt, iterations: meta.iterations)
        let newWrapped = try CryptoEngine.wrapMasterKey(state.key, with: newKEK)
        let newMeta = VaultMeta(
            version: meta.version,
            vaultId: meta.vaultId,
            name: meta.name,
            iterations: meta.iterations,
            salt: newSalt,
            wrappedMasterKey: newWrapped
        )
        try persistMeta(newMeta, at: state.vaultURL.appendingPathComponent(Self.metaFileName))
        currentMeta = newMeta
    }

    // MARK: - 应用配置（~/.vaultlite/config.json，绝不存密码或密钥）

    /// 读取配置；文件不存在或损坏时返回默认值
    ///
    /// 磁盘 config.json 只存 autoLockMinutes / blurOnResignActive；
    /// recentVaults 一律取进程内存态（冷启动时先从 .recent.dat 密文恢复）
    public func loadConfig() -> VaultAppConfig {
        stateLock.lock()
        defer { stateLock.unlock() }
        if recentVaults.isEmpty {
            restoreRecentVaultsFromDisk()
        }
        guard let data = try? Data(contentsOf: configURL),
              let config = try? Self.decoder.decode(VaultAppConfig.self, from: data) else {
            return VaultAppConfig(recentVaults: recentVaults)
        }
        var merged = config
        merged.recentVaults = recentVaults
        return merged
    }

    /// 保存配置（原子写入，必要时创建父目录）
    ///
    /// 无痕配置：磁盘 config.json 仅存 autoLockMinutes / blurOnResignActive，recentVaults 强制置空 `[]`；
    /// 库路径只以 AES-256-GCM 密文形式写入 .recent.dat，任何磁盘文件均不含可读路径文本；
    /// 传入的 recentVaults 同时更新进程内存
    public func saveConfig(_ config: VaultAppConfig) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        recentVaults = config.recentVaults
        persistRecentVaults(recentVaults)
        do {
            try fileManager.createDirectory(
                at: configURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            var diskOnly = config
            diskOnly.recentVaults = []
            let data = try Self.encoder.encode(diskOnly)
            try data.write(to: configURL, options: .atomic)
        } catch {
            throw VaultError.ioFailed
        }
    }

    /// 记录最近打开的 vault：同路径去重并置顶，超出上限截断；
    /// 更新进程内存并加密写入 .recent.dat（config.json 不存任何路径）
    public func recordRecentVault(path: String, name: String) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        recentVaults.removeAll { $0.path == path }
        recentVaults.insert(RecentVaultEntry(path: path, name: name), at: 0)
        if recentVaults.count > Self.recentVaultsLimit {
            recentVaults = Array(recentVaults.prefix(Self.recentVaultsLimit))
        }
        persistRecentVaults(recentVaults)
    }

    // MARK: - 最近列表加密持久化（.recent.dat）

    /// .recent.dat 路径：与 configURL 同目录（单测注入 configURL 即天然隔离，不污染真实 ~/.vaultlite）
    private var recentVaultsURL: URL {
        configURL.deletingLastPathComponent().appendingPathComponent(Self.recentFileName)
    }

    /// 最近列表加密密钥：SHA-256("VLT1|recent|<用户名>") 派生 256 位对称密钥，
    /// 零 Keychain 弹窗；磁盘上只有随机密文字节，不含可读路径
    private static let recentVaultsKey = SymmetricKey(
        data: SHA256.hash(data: Data("VLT1|recent|\(NSUserName())".utf8))
    )

    /// 加密并原子写入 .recent.dat（尽力而为：IO/加密失败不影响调用方主流程）
    private func persistRecentVaults(_ entries: [RecentVaultEntry]) {
        guard let plain = try? Self.encoder.encode(entries),
              let sealed = try? CryptoEngine.encryptData(plain, key: Self.recentVaultsKey, aad: Self.recentAAD)
        else { return }
        do {
            try fileManager.createDirectory(
                at: configURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try sealed.write(to: recentVaultsURL, options: .atomic)
        } catch {
            // 隐私优先：落盘失败只损失"跨重启记住"体验，绝不降级为明文写入
        }
    }

    /// 冷启动恢复：从 .recent.dat 解密最近列表并入内存；
    /// 过滤掉已不再是有效 vault（.vlt_meta 缺失或损坏）的失效路径
    private func restoreRecentVaultsFromDisk() {
        guard let sealed = try? Data(contentsOf: recentVaultsURL),
              let plain = try? CryptoEngine.decryptData(sealed, key: Self.recentVaultsKey, aad: Self.recentAAD),
              let entries = try? Self.decoder.decode([RecentVaultEntry].self, from: plain) else {
            return
        }
        recentVaults = entries.filter { entry in
            inspectVault(at: URL(fileURLWithPath: entry.path)) != nil
        }
    }

    // MARK: - 内部工具（调用方必须已持 stateLock）

    /// 取解锁态四元组，未解锁抛 `VaultError.vaultLocked`
    private func unlockedState() throws
        -> (meta: VaultMeta, key: SymmetricKey, index: VaultIndex, vaultURL: URL) {
        guard let meta = currentMeta,
              let key = masterKey,
              let index = currentIndex,
              let vaultURL = currentVaultURL else {
            throw VaultError.vaultLocked
        }
        return (meta, key, index, vaultURL)
    }

    /// 递归导入的防自导入检查基准：当前保险箱根目录（标准化路径；未解锁返回 nil）
    private func importGuardRoot() -> URL? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentVaultURL?.standardizedFileURL
    }

    /// 防自导入守卫：仅当 src 是保险箱根目录本身、.vlt_blobs（或其内部）、
    /// 或库根下的 .vlt_meta / .vlt_index 系统文件时才拦截，不误拦其他子路径
    private static func isVaultSystemPath(_ src: URL, vaultRoot: URL) -> Bool {
        if src.path == vaultRoot.path { return true }
        let blobsRoot = vaultRoot.appendingPathComponent(blobsDirectoryName, isDirectory: true).path
        if src.path == blobsRoot || src.path.hasPrefix(blobsRoot + "/") { return true }
        if src.deletingLastPathComponent().path == vaultRoot.path {
            let name = src.lastPathComponent
            if name == metaFileName || name == indexFileName { return true }
        }
        return false
    }

    /// 原子写入 .vlt_meta（紧凑二进制：魔数 + UUID 原始字节 + KDF 参数 + wrapped masterKey，
    /// 零 JSON、零可读文本、不含明文库名）
    private func persistMeta(_ meta: VaultMeta, at url: URL) throws {
        guard let uuid = UUID(uuidString: meta.vaultId) else { throw VaultError.ioFailed }
        do {
            let data = Self.encodeMetaBinary(
                vaultId: uuid,
                iterations: meta.iterations,
                salt: meta.salt,
                wrappedMasterKey: meta.wrappedMasterKey
            )
            try data.write(to: url, options: .atomic)
        } catch {
            throw VaultError.ioFailed
        }
    }

    /// 加密并原子写入 .vlt_index（AAD 绑定 vaultId，防跨库密文替换）。
    /// 层 3 防丢：写新索引前，若旧 .vlt_index 存在，先原子写入一份 .vlt_index.bak
    /// （同为隐藏密文文件），供主索引损坏时 unlock 自动兜底恢复
    private func persistIndex(_ index: VaultIndex, meta: VaultMeta, key: SymmetricKey, vaultURL: URL) throws {
        do {
            let indexURL = vaultURL.appendingPathComponent(Self.indexFileName)
            let backupURL = vaultURL.appendingPathComponent(Self.indexBackupFileName)
            if fileManager.fileExists(atPath: indexURL.path),
               let previous = try? Data(contentsOf: indexURL) {
                do {
                    try previous.write(to: backupURL, options: .atomic)
                } catch {
                    throw VaultError.ioFailed
                }
            }
            let plain = try Self.encoder.encode(index)
            let sealed = try CryptoEngine.encryptData(plain, key: key, aad: indexAAD(vaultId: meta.vaultId))
            try sealed.write(to: indexURL, options: .atomic)
        } catch let error as CryptoError {
            throw error
        } catch {
            throw VaultError.ioFailed
        }
    }

    // MARK: - .vlt_meta 二进制编解码

    /// .vlt_meta 解析结果（紧凑二进制 → 内存字段）
    private struct MetaBinary {
        let vaultId: UUID
        let iterations: UInt32
        let salt: Data
        let wrappedMasterKey: Data
    }

    /// 序列化 .vlt_meta：
    /// 4B 魔数 "VLM1" + 16B vaultId UUID 原始字节 + 4B 大端 iterations + 32B salt +
    /// 4B 大端 wrappedMasterKey 长度 + wrappedMasterKey 原始密文字节
    private static func encodeMetaBinary(
        vaultId: UUID,
        iterations: UInt32,
        salt: Data,
        wrappedMasterKey: Data
    ) -> Data {
        var data = Data(metaMagic.utf8)
        withUnsafeBytes(of: vaultId.uuid) { data.append(contentsOf: $0) }
        data.append(contentsOf: bigEndianBytes(iterations))
        data.append(salt)
        data.append(contentsOf: bigEndianBytes(UInt32(wrappedMasterKey.count)))
        data.append(wrappedMasterKey)
        return data
    }

    /// 解析 .vlt_meta：魔数非法、长度不符、盐长不符即返回 nil
    private static func decodeMetaBinary(_ data: Data) -> MetaBinary? {
        guard data.count >= metaPrefixSize else { return nil }
        guard String(data: data.prefix(4), encoding: .ascii) == metaMagic else { return nil }
        var bytes = uuid_t(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        _ = withUnsafeMutableBytes(of: &bytes) { dest in
            data.subdata(in: 4..<20).copyBytes(to: dest.bindMemory(to: UInt8.self))
        }
        let iterations = bigEndianUInt32(data.subdata(in: 20..<24))
        let salt = data.subdata(in: 24..<56)
        let keyLength = Int(bigEndianUInt32(data.subdata(in: 56..<60)))
        guard keyLength > 0, data.count == metaPrefixSize + keyLength else { return nil }
        let wrapped = data.subdata(in: 60..<data.count)
        return MetaBinary(vaultId: UUID(uuid: bytes), iterations: iterations, salt: salt, wrappedMasterKey: wrapped)
    }

    /// 整数转大端字节
    private static func bigEndianBytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }

    /// 大端字节（Data）转 UInt32
    private static func bigEndianUInt32(_ bytes: Data) -> UInt32 {
        bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    /// 索引加密的 AAD：版本前缀 + vaultId
    private func indexAAD(vaultId: String) -> Data {
        Data("VLT1|index|\(vaultId)".utf8)
    }

    /// 在库根目录写入空 .metadata_never_index（已存在则跳过），阻止 Spotlight 索引加密库
    private func disableSpotlightIndexing(at url: URL) throws {
        let markerURL = url.appendingPathComponent(Self.neverIndexFileName)
        guard !fileManager.fileExists(atPath: markerURL.path) else { return }
        try Data().write(to: markerURL, options: .atomic)
    }

    /// 条目密文 blob 路径：blobs/<itemId>.vlt（路径只含内部 id，不含原文件名）
    private func blobURL(for itemId: String, vaultURL: URL) -> URL {
        vaultURL
            .appendingPathComponent(Self.blobsDirectoryName, isDirectory: true)
            .appendingPathComponent("\(itemId).vlt")
    }

    /// 恢复原位时的同名避让：目标已存在则改用 `name (恢复 N).ext`（N 从 1 递增），绝不覆盖
    private static func avoidingRestoreURL(for target: URL, fileManager: FileManager) -> URL {
        guard fileManager.fileExists(atPath: target.path) else { return target }
        let baseName = target.deletingPathExtension().lastPathComponent
        let ext = target.pathExtension
        var n = 1
        while true {
            let candidate = ext.isEmpty ? "\(baseName) (恢复 \(n))" : "\(baseName) (恢复 \(n)).\(ext)"
            let url = target.deletingLastPathComponent().appendingPathComponent(candidate)
            if !fileManager.fileExists(atPath: url.path) { return url }
            n += 1
        }
    }

    /// 流式计算文件大小与 SHA-256 十六进制摘要（逐块读入约一个分块内存，供恢复后校验）
    private static func fileDigest(at url: URL) throws -> (size: UInt64, sha256Hex: String) {
        guard let input = try? FileHandle(forReadingFrom: url) else { throw CryptoError.ioFailed }
        defer { try? input.close() }
        var hasher = SHA256()
        var total: UInt64 = 0
        let chunkSize = 1 << 20
        while true {
            let chunk: Data
            do { chunk = try input.read(upToCount: chunkSize) ?? Data() } catch { throw CryptoError.ioFailed }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            total += UInt64(chunk.count)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (total, hex)
    }

    /// 主密钥裸字节（仅用于一致性比较）
    private func rawKeyBytes(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data($0) }
    }
}
