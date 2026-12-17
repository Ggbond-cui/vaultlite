// 浏览器 Mock 通道 — 完整模拟 WebBridge.swift 的 23 个 RPC，供 Vitest / Playwright 无头实测。
// 安全语义与原生严格一致：
//   1. vault.unlock 必须先通过 auth.step1 拿一次性 step1Token，否则直接拒绝；
//   2. token 消费即作废（一次性），且 120 秒后过期；
//   3. vault.lock 清空解锁状态并作废全部 token，广播 locked 事件；
//   4. item.restore 恢复原位并默认从保险箱移除（对齐原生三层防丢语义）。
// 本文件所有 salt / wrappedKey / sha256 均为随机生成的演示数据，不承载真实密钥。

import * as XLSX from 'xlsx'
import type {
  AppConfig,
  VaultFolder,
  VaultIndex,
  VaultItem,
  VaultMeta,
  VaultSummary,
} from '../types'

/** step1Token 有效期（与锁屏倒计时一致） */
const TOKEN_TTL_MS = 120_000

/** 预置最近列表（仅展示条目，无对应库数据；对其解锁会得到 vaultNotFound） */
const PRESET_RECENTS: Array<{ path: string; name: string }> = [
  { path: '/mock-vaults/演示保险箱', name: '演示保险箱' },
  { path: '/mock-vaults/工作资料库', name: '工作资料库' },
]

/** pickDirectory 默认返回的路径（Mock 无法弹出系统面板，固定返回该路径） */
const DEFAULT_PICK_PATH = '/mock-vaults/demo-vault'

/** Mock 层内部错误：handleMockRpc 抛出后由 bridge 包装成 BridgeRpcError */
export class MockRpcFailure extends Error {
  constructor(readonly code: string, message: string) {
    super(message)
    this.name = 'MockRpcFailure'
  }
}

interface MockPreview {
  /** mediaUrl 返回的 data: URL（文本/图片预览数据） */
  dataUrl: string
  /** readText 返回的文本内容；null 表示二进制条目（readText 会报 notUtf8Text） */
  text: string | null
  /** readBase64 返回的二进制内容（表格条目为真实工作簿字节）；null 表示无二进制预览数据 */
  bytes: Uint8Array | null
}

interface MockVault {
  path: string
  meta: VaultMeta
  /** 内存中保存的口令（仅 Mock 演示；真实口令永不落盘） */
  password: string
  index: VaultIndex
  previews: Map<string, MockPreview>
}

// ============ Mock 全局状态（resetMockState 可整体重置）============

let vaults = new Map<string, MockVault>()
let unlockedPath: string | null = null
let tokens = new Map<string, number>() // token -> 过期时间戳
let config: AppConfig = freshConfig()
let pickDirectoryResult: { path: string; existingMeta: VaultMeta | null } | null = {
  path: DEFAULT_PICK_PATH,
  existingMeta: null,
}

function freshConfig(): AppConfig {
  return {
    recentVaults: PRESET_RECENTS.map((r) => ({ ...r })),
    autoLockMinutes: 5,
    blurOnResignActive: true,
  }
}

/** 重置 Mock 全部状态（仅供测试 beforeEach 使用） */
export function resetMockState(): void {
  vaults = new Map()
  unlockedPath = null
  tokens = new Map()
  config = freshConfig()
  pickDirectoryResult = { path: DEFAULT_PICK_PATH, existingMeta: null }
}

/** 注入 pickDirectory 结果：null 模拟用户取消（仅供测试使用） */
export function setMockPickDirectoryResult(result: { path: string; existingMeta: VaultMeta | null } | null): void {
  pickDirectoryResult = result
}

// ============ 事件出口（由 bridge 注入，避免循环依赖）============

let eventSink: (name: string, detail: unknown) => void = () => {}
export function setMockEventSink(sink: (name: string, detail: unknown) => void): void {
  eventSink = sink
}
function emit(name: string, detail: unknown): void {
  eventSink(name, detail)
}

// ============ 内部工具 ============

let seq = 0
function nextId(prefix: string): string {
  seq += 1
  return `${prefix}-${seq}-${Math.random().toString(36).slice(2, 8)}`
}

function randomHex(byteCount: number): string {
  const bytes = new Uint8Array(byteCount)
  crypto.getRandomValues(bytes)
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('')
}

function makeMockMeta(name: string): VaultMeta {
  return {
    version: 1,
    vaultId: randomHex(16),
    name,
    iterations: 600_000,
  }
}

function currentVault(): MockVault | null {
  if (unlockedPath === null) return null
  return vaults.get(unlockedPath) ?? null
}

function requireUnlocked(): MockVault {
  const vault = currentVault()
  if (!vault) throw new MockRpcFailure('vaultLocked', '保险箱处于锁定状态')
  return vault
}

function summaryOf(vault: MockVault): VaultSummary {
  return {
    path: vault.path,
    vaultId: vault.meta.vaultId,
    name: vault.meta.name,
    isUnlocked: vault.path === unlockedPath,
    itemCount: vault.index.items.length,
    folderCount: vault.index.folders.length,
  }
}

function recordRecent(path: string, name: string): void {
  config.recentVaults = [{ path, name }, ...config.recentVaults.filter((r) => r.path !== path)].slice(0, 10)
}

function cloneIndex(index: VaultIndex): VaultIndex {
  return JSON.parse(JSON.stringify(index)) as VaultIndex
}

function cloneConfig(): AppConfig {
  return JSON.parse(JSON.stringify(config)) as AppConfig
}

// ============ 参数提取（对齐 WebBridge.swift 的 stringParam 等辅助）============

function requireString(params: Record<string, unknown>, key: string): string {
  const raw = params[key]
  if (typeof raw !== 'string') throw new MockRpcFailure('invalidParams', '参数缺失或类型不正确')
  return raw
}

function optionalString(params: Record<string, unknown>, key: string): string | undefined {
  const raw = params[key]
  return typeof raw === 'string' ? raw : undefined
}

function requireStringArray(params: Record<string, unknown>, key: string): string[] {
  const raw = params[key]
  if (!Array.isArray(raw) || raw.some((v) => typeof v !== 'string') || raw.length === 0) {
    throw new MockRpcFailure('invalidParams', '参数缺失或类型不正确')
  }
  return raw as string[]
}

function optionalNumber(params: Record<string, unknown>, key: string): number | undefined {
  const raw = params[key]
  return typeof raw === 'number' && Number.isFinite(raw) ? raw : undefined
}

// ============ 导入辅助：按扩展名造 mimeType 与预览数据 ============

const MIME_BY_EXT: Record<string, string> = {
  txt: 'text/plain',
  md: 'text/markdown',
  json: 'application/json',
  csv: 'text/csv',
  png: 'image/png',
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  gif: 'image/gif',
  webp: 'image/webp',
  svg: 'image/svg+xml',
  mp4: 'video/mp4',
  mov: 'video/quicktime',
  mp3: 'audio/mpeg',
  m4a: 'audio/mp4',
  pdf: 'application/pdf',
  xlsx: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  xls: 'application/vnd.ms-excel',
}

/** 表格条目的扩展名与 MIME（与 lib/format.ts 的 sheet 分类保持一致） */
const SHEET_EXTENSIONS = new Set(['xlsx', 'xls', 'csv'])
const SHEET_MIME_TYPES = new Set([
  'text/csv',
  'application/vnd.ms-excel',
  'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
])

function mimeFromName(name: string): string {
  const ext = name.includes('.') ? name.split('.').pop()!.toLowerCase() : ''
  return MIME_BY_EXT[ext] ?? 'application/octet-stream'
}

function extOf(name: string): string {
  return name.includes('.') ? name.split('.').pop()!.toLowerCase() : ''
}

function mockTextFor(name: string): string {
  return (
    `这是 VaultLite Mock 通道生成的示例文本。\n来源文件：${name}\n` +
    '用于验证文本预览与解密播放链路，内容不涉及任何真实数据。'
  )
}

/** XML 文本转义：文件名拼入 Mock SVG 前剥离标签结构，杜绝任何注入向量 */
function escapeXmlText(text: string): string {
  return text
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&apos;')
}

function mockImageFor(name: string): string {
  const svg =
    `<svg xmlns="http://www.w3.org/2000/svg" width="320" height="200">` +
    `<rect width="100%" height="100%" fill="#10b981" opacity="0.14"/>` +
    `<text x="50%" y="52%" fill="#10b981" font-size="15" text-anchor="middle">VaultLite Mock 预览 · ${escapeXmlText(name)}</text>` +
    `</svg>`
  return `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`
}

/** 运行时生成两张 Sheet 的真实 .xlsx 工作簿字节（Mock 表格预览 / 单测 / E2E 实测数据源） */
function makeWorkbookBytes(): Uint8Array {
  const workbook = XLSX.utils.book_new()
  const deviceSheet = XLSX.utils.aoa_to_sheet([
    ['设备', '类型', '数量', '单价'],
    ['加密硬盘', '存储', 2, 599],
    ['硬件密钥', '配件', 5, 39],
    ['防火墙', '网络', 1, 1299],
  ])
  XLSX.utils.book_append_sheet(workbook, deviceSheet, '设备清单')
  const statSheet = XLSX.utils.aoa_to_sheet([
    ['月份', '加密流量', '告警次数'],
    ['一月', 1024, 3],
    ['二月', 2048, 1],
    ['三月', 4096, 5],
  ])
  XLSX.utils.book_append_sheet(workbook, statSheet, '安全统计')
  const buffer = XLSX.write(workbook, { type: 'array', bookType: 'xlsx' }) as ArrayBuffer
  return new Uint8Array(buffer)
}

/** 生成真实 CSV 文本字节（XLSX.read 对数组形态的 CSV 同样可解析） */
function makeCsvBytes(): Uint8Array {
  const csv = XLSX.utils.sheet_to_csv(
    XLSX.utils.aoa_to_sheet([
      ['月份', '加密流量'],
      ['一月', 1024],
      ['二月', 2048],
    ]),
  )
  return new TextEncoder().encode(csv)
}

/** Uint8Array → base64（分块拼接避免 String.fromCharCode 参数上限） */
function bytesToBase64(bytes: Uint8Array): string {
  let binary = ''
  const chunkSize = 0x8000
  for (let i = 0; i < bytes.length; i += chunkSize) {
    binary += String.fromCharCode(...bytes.subarray(i, i + chunkSize))
  }
  return btoa(binary)
}

function makePreview(name: string, mimeType: string): MockPreview {
  if (SHEET_MIME_TYPES.has(mimeType) || SHEET_EXTENSIONS.has(extOf(name))) {
    const bytes = extOf(name) === 'csv' ? makeCsvBytes() : makeWorkbookBytes()
    return { dataUrl: '', text: null, bytes }
  }
  if (mimeType.startsWith('text/') || mimeType === 'application/json') {
    const text = mockTextFor(name)
    return { dataUrl: `data:text/plain;charset=utf-8,${encodeURIComponent(text)}`, text, bytes: null }
  }
  if (mimeType.startsWith('image/')) {
    return { dataUrl: mockImageFor(name), text: null, bytes: null }
  }
  // 二进制条目：mediaUrl 为空，readText 报 notUtf8Text（对齐原生解码行为）
  return { dataUrl: '', text: null, bytes: null }
}

/** 导入单个文件：失败跳过由调用方继续（对齐原生"单个失败跳过并继续"语义） */
function importOne(vault: MockVault, path: string, folderId: string | null): void {
  const name = path.split('/').pop() || '未命名文件'
  const mimeType = mimeFromName(name)
  const preview = makePreview(name, mimeType)
  const byteSize = preview.bytes
    ? preview.bytes.length
    : preview.text
      ? new TextEncoder().encode(preview.text).length
      : 20_480 // 二进制演示尺寸
  const now = new Date().toISOString()
  const item: VaultItem = {
    id: nextId('item'),
    name,
    folderId,
    mimeType,
    size: byteSize,
    createdAt: now,
    updatedAt: now,
    sha256: randomHex(32),
    // 对齐原生：导入时把原路径加密记录进索引（Mock 仅内存），供「恢复原位」使用
    originalPath: path,
  }
  vault.index.items.push(item)
  vault.previews.set(item.id, preview)
}

// ============ RPC 分发（对齐 WebBridge.swift 的 switch）============

export async function handleMockRpc(method: string, params: Record<string, unknown>): Promise<unknown> {
  switch (method) {
    case 'app.getState': {
      const vault = currentVault()
      return {
        isUnlocked: vault !== null,
        summary: vault ? summaryOf(vault) : null,
        biometric: { available: true, biometryType: 'touchID', fallbackAvailable: true },
        config: cloneConfig(),
      }
    }

    case 'app.updateConfig': {
      const minutes = optionalNumber(params, 'autoLockMinutes')
      if (minutes !== undefined) config.autoLockMinutes = Math.max(0, Math.floor(minutes))
      const blur = params['blurOnResignActive']
      if (typeof blur === 'boolean') config.blurOnResignActive = blur
      return cloneConfig()
    }

    case 'vault.pickDirectory': {
      const mode = optionalString(params, 'mode') ?? 'open'
      if (mode !== 'open' && mode !== 'create') {
        throw new MockRpcFailure('invalidParams', 'mode 仅支持 open / create')
      }
      return pickDirectoryResult // null = 用户取消
    }

    case 'vault.inspect': {
      const path = requireString(params, 'path')
      const vault = vaults.get(path)
      return { exists: vault !== undefined, meta: vault ? vault.meta : null }
    }

    case 'vault.create': {
      const path = requireString(params, 'path')
      const name = requireString(params, 'name')
      const password = requireString(params, 'password')
      if (vaults.has(path)) throw new MockRpcFailure('vaultAlreadyExists', '目标位置已存在保险箱')
      if (!name) throw new MockRpcFailure('invalidName', '名称不能为空')
      const vault: MockVault = {
        path,
        meta: makeMockMeta(name),
        password,
        index: { version: 1, vaultName: name, folders: [], items: [] },
        previews: new Map(),
      }
      vaults.set(path, vault)
      unlockedPath = path // 原生建库后即处于解锁态，Mock 对齐
      recordRecent(path, name)
      return { summary: summaryOf(vault), index: cloneIndex(vault.index) }
    }

    case 'auth.step1': {
      const token = `step1-${nextId('tk')}`
      tokens.set(token, Date.now() + TOKEN_TTL_MS)
      return { token, method: 'touchID' }
    }

    case 'vault.unlock': {
      const path = requireString(params, 'path')
      const password = requireString(params, 'password')
      const token = requireString(params, 'step1Token')
      // 第一关强制校验：令牌不存在 / 已过期 → 直接拒绝，绝不进入第二关
      const expiry = tokens.get(token)
      if (expiry === undefined || expiry < Date.now()) {
        tokens.delete(token)
        throw new MockRpcFailure('step1TokenInvalid', '请先完成第一关系统认证（Touch ID / 系统密码）')
      }
      tokens.delete(token) // 一次性消费：无论后续成败均作废
      const vault = vaults.get(path)
      if (!vault) throw new MockRpcFailure('vaultNotFound', '指定位置不是有效的保险箱')
      if (vault.password !== password) throw new MockRpcFailure('invalidPassword', '口令为空或不正确')
      unlockedPath = path
      recordRecent(path, vault.meta.name)
      return { summary: summaryOf(vault), index: cloneIndex(vault.index) }
    }

    case 'vault.lock': {
      unlockedPath = null
      tokens.clear()
      emit('locked', { reason: 'manual' })
      return { ok: true as const }
    }

    case 'vault.getIndex': {
      return cloneIndex(requireUnlocked().index)
    }

    case 'vault.changePassword': {
      const vault = requireUnlocked()
      const oldPassword = requireString(params, 'oldPassword')
      const newPassword = requireString(params, 'newPassword')
      if (vault.password !== oldPassword) throw new MockRpcFailure('invalidPassword', '口令为空或不正确')
      vault.password = newPassword
      return { ok: true as const }
    }

    case 'folder.create': {
      const vault = requireUnlocked()
      const name = requireString(params, 'name')
      const parentId = optionalString(params, 'parentId') ?? null
      if (!name) throw new MockRpcFailure('invalidName', '名称不能为空')
      if (parentId && !vault.index.folders.some((f) => f.id === parentId)) {
        throw new MockRpcFailure('folderNotFound', '目录不存在')
      }
      const folder: VaultFolder = { id: nextId('folder'), name, parentId, createdAt: new Date().toISOString() }
      vault.index.folders.push(folder)
      return { folder: { ...folder }, index: cloneIndex(vault.index) }
    }

    case 'folder.rename': {
      const vault = requireUnlocked()
      const id = requireString(params, 'id')
      const newName = requireString(params, 'newName')
      if (!newName) throw new MockRpcFailure('invalidName', '名称不能为空')
      const folder = vault.index.folders.find((f) => f.id === id)
      if (!folder) throw new MockRpcFailure('folderNotFound', '目录不存在')
      folder.name = newName
      return { index: cloneIndex(vault.index) }
    }

    case 'folder.delete': {
      const vault = requireUnlocked()
      const id = requireString(params, 'id')
      if (!vault.index.folders.some((f) => f.id === id)) {
        throw new MockRpcFailure('folderNotFound', '目录不存在')
      }
      // 递归收集 id 及其全部后代目录（对齐原生 deleteFolder 的级联语义）
      const doomed = new Set<string>([id])
      const frontier = [id]
      while (frontier.length > 0) {
        const current = frontier.pop()!
        for (const f of vault.index.folders) {
          if (f.parentId === current && !doomed.has(f.id)) {
            doomed.add(f.id)
            frontier.push(f.id)
          }
        }
      }
      const inDoomed = (fid: string | null): boolean => (fid !== null ? doomed.has(fid) : false)
      const removedItemIds = vault.index.items.filter((it) => inDoomed(it.folderId)).map((it) => it.id)
      vault.index.items = vault.index.items.filter((it) => !inDoomed(it.folderId))
      for (const itemId of removedItemIds) vault.previews.delete(itemId)
      vault.index.folders = vault.index.folders.filter((f) => !doomed.has(f.id))
      return { index: cloneIndex(vault.index) }
    }

    case 'item.pickAndImport': {
      return null // Mock 无系统文件面板，固定模拟"用户取消"
    }

    case 'item.importPaths': {
      const vault = requireUnlocked()
      const paths = requireStringArray(params, 'paths')
      const folderId = optionalString(params, 'folderId') ?? null
      if (folderId && !vault.index.folders.some((f) => f.id === folderId)) {
        throw new MockRpcFailure('folderNotFound', '目录不存在')
      }
      let imported = 0
      for (const p of paths) {
        try {
          importOne(vault, p, folderId)
          imported += 1
        } catch {
          // 单个文件失败跳过并继续（对齐原生语义）
        }
      }
      return { imported, index: cloneIndex(vault.index) }
    }

    case 'item.rename': {
      const vault = requireUnlocked()
      const id = requireString(params, 'id')
      const newName = requireString(params, 'newName')
      if (!newName) throw new MockRpcFailure('invalidName', '名称不能为空')
      const item = vault.index.items.find((it) => it.id === id)
      if (!item) throw new MockRpcFailure('itemNotFound', '条目不存在')
      item.name = newName
      item.updatedAt = new Date().toISOString()
      return { index: cloneIndex(vault.index) }
    }

    case 'item.move': {
      const vault = requireUnlocked()
      const id = requireString(params, 'id')
      const toFolderId = optionalString(params, 'toFolderId') ?? null
      const item = vault.index.items.find((it) => it.id === id)
      if (!item) throw new MockRpcFailure('itemNotFound', '条目不存在')
      if (toFolderId && !vault.index.folders.some((f) => f.id === toFolderId)) {
        throw new MockRpcFailure('folderNotFound', '目录不存在')
      }
      item.folderId = toFolderId
      item.updatedAt = new Date().toISOString()
      return { index: cloneIndex(vault.index) }
    }

    case 'item.delete': {
      const vault = requireUnlocked()
      const id = requireString(params, 'id')
      const item = vault.index.items.find((it) => it.id === id)
      if (!item) throw new MockRpcFailure('itemNotFound', '条目不存在')
      vault.index.items = vault.index.items.filter((it) => it.id !== id)
      vault.previews.delete(id)
      return { index: cloneIndex(vault.index) }
    }

    case 'item.export': {
      const vault = requireUnlocked()
      const id = requireString(params, 'id')
      if (!vault.index.items.some((it) => it.id === id)) {
        throw new MockRpcFailure('itemNotFound', '条目不存在或保险箱未解锁')
      }
      return null // Mock 无保存面板，固定模拟"用户取消"
    }

    case 'item.readText': {
      const vault = requireUnlocked()
      const id = requireString(params, 'id')
      const maxBytes = optionalNumber(params, 'maxBytes') ?? 524_288
      const item = vault.index.items.find((it) => it.id === id)
      if (!item) throw new MockRpcFailure('itemNotFound', '条目不存在')
      const preview = vault.previews.get(id)
      if (!preview || preview.text === null) {
        throw new MockRpcFailure('notUtf8Text', '内容不是合法的 UTF-8 文本')
      }
      return { text: preview.text, truncated: item.size > maxBytes, size: item.size }
    }

    case 'item.readBase64': {
      const vault = requireUnlocked()
      const id = requireString(params, 'id')
      const maxBytes = optionalNumber(params, 'maxBytes') ?? 20 * 1024 * 1024
      const item = vault.index.items.find((it) => it.id === id)
      if (!item) throw new MockRpcFailure('itemNotFound', '条目不存在')
      const preview = vault.previews.get(id)
      const bytes = preview?.bytes ?? new Uint8Array(0)
      const sliced = bytes.subarray(0, Math.max(0, Math.floor(maxBytes)))
      return { base64: bytesToBase64(sliced), truncated: item.size > maxBytes, size: item.size }
    }

    case 'item.updateBase64': {
      const vault = requireUnlocked()
      const id = requireString(params, 'id')
      const base64 = requireString(params, 'base64')
      const item = vault.index.items.find((it) => it.id === id)
      if (!item) throw new MockRpcFailure('itemNotFound', '条目不存在')
      // base64 → 内存字节（对齐原生：明文只经过内存，Mock 同样不落任何盘）
      let bytes: Uint8Array
      try {
        const binary = atob(base64)
        bytes = new Uint8Array(binary.length)
        for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i)
      } catch {
        throw new MockRpcFailure('invalidParams', 'base64 解码失败')
      }
      const preview = vault.previews.get(id)
      if (preview) preview.bytes = bytes
      item.size = bytes.length
      item.updatedAt = new Date().toISOString()
      item.sha256 = randomHex(32) // Mock 演示摘要（真实层为明文 SHA-256 实时计算）
      return { item: { ...item }, index: cloneIndex(vault.index) }
    }

    case 'item.restore': {
      const vault = requireUnlocked()
      const id = requireString(params, 'id')
      const item = vault.index.items.find((it) => it.id === id)
      if (!item) throw new MockRpcFailure('itemNotFound', '条目不存在')
      if (!item.originalPath) {
        throw new MockRpcFailure('noOriginalPath', '该条目未记录原路径，无法恢复原位')
      }
      const rawRemove = params['removeFromVault']
      const removeFromVault = typeof rawRemove === 'boolean' ? rawRemove : true
      const path = item.originalPath
      if (removeFromVault) {
        vault.index.items = vault.index.items.filter((it) => it.id !== id)
        vault.previews.delete(id)
      }
      return { path, index: cloneIndex(vault.index) }
    }

    default:
      throw new MockRpcFailure('unknownMethod', `未知方法：${method}`)
  }
}

/** Mock 模式下的 mediaUrl：返回条目对应的 data: URL（不存在返回空串） */
export function mockMediaUrl(itemId: string): string {
  const vault = currentVault()
  return vault?.previews.get(itemId)?.dataUrl ?? ''
}
