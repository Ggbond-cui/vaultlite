// VaultLite 前端协议类型 — 与 native/Sources/VaultLite/WebBridge.swift 1:1 对应
// 约定：所有日期字段均为 iso8601 格式字符串；回包信封为
//   成功 { ok: true, data } / 失败 { ok: false, error: { code, message } }

// ============ 基础数据结构（对应 Swift Codable）============

/** 保险箱元数据（vault.inspect 返回；磁盘为紧凑二进制 .vlt_meta，此处仅展示字段，不含密钥材料） */
export interface VaultMeta {
  version: number
  vaultId: string
  /** 展示占位：锁定态取目录名；解锁后以加密索引内 vaultName 为准 */
  name: string
  /** PBKDF2 迭代次数 */
  iterations: number
}

/** 目录节点 */
export interface VaultFolder {
  id: string
  name: string
  /** 父目录 id；null 表示根层级 */
  parentId: string | null
  createdAt: string
}

/** 媒体条目（原文件名只保存在内存索引，不进入磁盘路径） */
export interface VaultItem {
  id: string
  name: string
  /** 所属目录 id；null 表示根层级 */
  folderId: string | null
  mimeType: string
  /** 明文大小（字节） */
  size: number
  createdAt: string
  updatedAt: string
  /** 明文 SHA-256 十六进制摘要（小写） */
  sha256: string
  /** 导入时的原文件绝对路径（加密存于 .vlt_index，供「恢复原位」使用；旧条目可能缺失或为 null） */
  originalPath?: string | null
}

/** 内存索引快照 */
export interface VaultIndex {
  version: number
  /** 库名（只加密保存在磁盘 .vlt_index 中） */
  vaultName: string
  folders: VaultFolder[]
  items: VaultItem[]
}

/** 保险箱概要（列表 / 最近使用展示用，不含敏感数据） */
export interface VaultSummary {
  path: string
  vaultId: string
  name: string
  isUnlocked: boolean
  itemCount: number
  folderCount: number
}

/** 最近使用记录（~/.vaultlite/config.json 内，无敏感字段） */
export interface RecentVaultEntry {
  path: string
  name: string
}

/** 应用配置 */
export interface AppConfig {
  recentVaults: RecentVaultEntry[]
  /** 无操作自动上锁分钟数 */
  autoLockMinutes: number
  /** 失焦时模糊界面 */
  blurOnResignActive: boolean
}

/** 生物识别能力探测结果 */
export interface BiometricInfo {
  available: boolean
  /** "touchID" | "faceID" | "opticID" | "none" */
  biometryType: string
  /** 生物识别不可用时能否降级为系统密码认证 */
  fallbackAvailable: boolean
}

/** app.getState 返回 */
export interface AppState {
  isUnlocked: boolean
  summary: VaultSummary | null
  biometric: BiometricInfo
  config: AppConfig
}

/** auth.step1 结果：一次性 step1Token */
export interface Step1Token {
  token: string
  method: string
}

/** vault.pickDirectory 参数与结果（用户取消返回 null） */
export interface PickDirectoryParams {
  mode?: 'open' | 'create'
}
export interface PickDirectoryResult {
  path: string
  existingMeta: VaultMeta | null
}

/** item.importPaths / item.pickAndImport 成功结果 */
export interface ImportResult {
  imported: number
  index: VaultIndex
}

/** item.restore 成功结果 */
export interface RestoreResult {
  path: string
  index: VaultIndex
}

/** item.readText 结果 */
export interface ReadTextResult {
  text: string
  truncated: boolean
  size: number
}

/** item.readBase64 结果（表格等二进制零落盘预览） */
export interface ReadBase64Result {
  base64: string
  truncated: boolean
  size: number
}

// ============ RPC 方法映射（23 个，与 WebBridge.swift 一一对应）============

export interface RpcMap {
  'app.getState': { params: void; result: AppState }
  'app.updateConfig': {
    params: { autoLockMinutes?: number; blurOnResignActive?: boolean }
    result: AppConfig
  }
  'vault.pickDirectory': { params: PickDirectoryParams; result: PickDirectoryResult | null }
  'vault.inspect': { params: { path: string }; result: { exists: boolean; meta: VaultMeta | null } }
  'vault.create': {
    params: { path: string; name: string; password: string }
    result: { summary: VaultSummary; index: VaultIndex }
  }
  /** 第一关系统认证，签发一次性 step1Token */
  'auth.step1': { params: { reason?: string }; result: Step1Token }
  'vault.unlock': {
    params: { path: string; password: string; step1Token: string }
    result: { summary: VaultSummary; index: VaultIndex }
  }
  'vault.lock': { params: void; result: { ok: true } }
  'vault.getIndex': { params: void; result: VaultIndex }
  'vault.changePassword': {
    params: { oldPassword: string; newPassword: string }
    result: { ok: true }
  }
  'folder.create': {
    params: { name: string; parentId?: string }
    result: { folder: VaultFolder; index: VaultIndex }
  }
  'folder.rename': { params: { id: string; newName: string }; result: { index: VaultIndex } }
  'folder.delete': { params: { id: string }; result: { index: VaultIndex } }
  'item.pickAndImport': { params: { folderId?: string }; result: ImportResult | null }
  'item.importPaths': { params: { paths: string[]; folderId?: string }; result: ImportResult }
  'item.rename': { params: { id: string; newName: string }; result: { index: VaultIndex } }
  'item.move': { params: { id: string; toFolderId?: string | null }; result: { index: VaultIndex } }
  'item.delete': { params: { id: string }; result: { index: VaultIndex } }
  'item.export': { params: { id: string }; result: { exported: true; path: string } | null }
  'item.readText': { params: { id: string; maxBytes?: number }; result: ReadTextResult }
  'item.readBase64': { params: { id: string; maxBytes?: number }; result: ReadBase64Result }
  /** 表格在线编辑保存：内存二进制加密写回，返回更新后的条目与索引 */
  'item.updateBase64': {
    params: { id: string; base64: string }
    result: { item: VaultItem; index: VaultIndex }
  }
  'item.restore': { params: { id: string; removeFromVault?: boolean }; result: RestoreResult }
}

export type RpcMethod = keyof RpcMap

/** 无参数方法集合（调用时不需要传 params） */
export type VoidParamsMethod = {
  [K in RpcMethod]: RpcMap[K]['params'] extends void ? K : never
}[RpcMethod]

// ============ 原生事件（window.__vlEvent）============

export interface EventMap {
  /** 上锁广播（手动 / 自动锁定均触发） */
  locked: { reason: string }
  /** 失焦防偷窥遮罩开关 */
  privacyBlur: { on: boolean }
  /** 拖拽文件进入窗口 */
  filesDropped: { paths: string[] }
}

export type EventName = keyof EventMap

// ============ 错误码（对应 WebBridge.swift bridgeError 映射）============

export type BridgeErrorCode =
  | 'unknownMethod'
  | 'invalidParams'
  | 'vaultLocked'
  | 'invalidPassword'
  | 'vaultAlreadyExists'
  | 'vaultNotFound'
  | 'invalidName'
  | 'folderNotFound'
  | 'itemNotFound'
  | 'noOriginalPath'
  | 'ioFailed'
  | 'corruptedFile'
  | 'invalidRange'
  | 'cryptoFailed'
  | 'authUnavailable'
  | 'authFailed'
  | 'step1TokenInvalid'
  | 'notUtf8Text'
  | 'internalError'

/** 失败信封：{ ok: false, error: { code, message } } */
export interface ErrorEnvelope {
  ok: false
  error: { code: string; message: string }
}

/** 成功信封：{ ok: true, data }，data 为 null 表示用户取消等空结果 */
export interface OkEnvelope<T> {
  ok: true
  data: T
}

export type Envelope<T> = OkEnvelope<T> | ErrorEnvelope
