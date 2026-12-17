// 纯展示逻辑：条目分类、类型筛选、大小/日期格式化
// 不依赖 DOM 与桥接层，便于 Vitest 直接做单元测试。

export type ItemKind = 'image' | 'video' | 'audio' | 'pdf' | 'text' | 'sheet' | 'other'

export type FilterKey = 'all' | 'image' | 'video' | 'audio' | 'doc' | 'other'

/** mimeType 缺失或为通用二进制时，按后缀兜底识别的文本/源码扩展名 */
const TEXT_EXTENSIONS = new Set([
  'txt', 'md', 'markdown', 'json', 'csv', 'tsv', 'log', 'ini', 'toml', 'yaml', 'yml',
  'xml', 'html', 'htm', 'css', 'js', 'mjs', 'cjs', 'ts', 'tsx', 'jsx', 'py', 'rb',
  'rs', 'go', 'java', 'kt', 'swift', 'c', 'h', 'cpp', 'hpp', 'cs', 'sh', 'bash', 'zsh',
  'sql', 'conf', 'env',
])

function extensionOf(name: string): string {
  const dot = name.lastIndexOf('.')
  // dot <= 0 排除无后缀与 ".gitignore" 这类前置点文件
  if (dot <= 0 || dot === name.length - 1) return ''
  return name.slice(dot + 1).toLowerCase()
}

/** 是否按文本渲染：text/* 、application/json，或通用二进制但后缀命中文本/源码扩展名 */
export function isTextLike(mimeType: string, name: string): boolean {
  if (mimeType.startsWith('text/') || mimeType === 'application/json') return true
  if (mimeType === 'application/octet-stream' || mimeType === '') {
    return TEXT_EXTENSIONS.has(extensionOf(name))
  }
  return false
}

/** 是否按表格渲染：spreadsheet/csv MIME，或通用二进制但后缀命中表格扩展名 */
const SHEET_EXTENSIONS = new Set(['xlsx', 'xls', 'csv'])
const SHEET_MIME_TYPES = new Set([
  'application/vnd.ms-excel',
  'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'text/csv',
])

export function isSheetLike(mimeType: string, name: string): boolean {
  if (SHEET_MIME_TYPES.has(mimeType)) return true
  if (mimeType === 'application/octet-stream' || mimeType === '') {
    return SHEET_EXTENSIONS.has(extensionOf(name))
  }
  return false
}

/** 按 mimeType / 后缀推导预览分类 */
export function kindOf(mimeType: string, name: string): ItemKind {
  if (mimeType.startsWith('image/')) return 'image'
  if (mimeType.startsWith('video/')) return 'video'
  if (mimeType.startsWith('audio/')) return 'audio'
  if (mimeType === 'application/pdf') return 'pdf'
  if (isSheetLike(mimeType, name)) return 'sheet'
  if (isTextLike(mimeType, name)) return 'text'
  return 'other'
}

/** 分类是否落入筛选桶（doc 桶涵盖 pdf、text 与 sheet） */
export function matchesFilter(kind: ItemKind, filter: FilterKey): boolean {
  if (filter === 'all') return true
  if (filter === 'doc') return kind === 'pdf' || kind === 'text' || kind === 'sheet'
  return kind === filter
}

/** 各分类在列表中的图标 */
export function iconForKind(kind: ItemKind): string {
  switch (kind) {
    case 'image':
      return '🖼️'
    case 'video':
      return '🎬'
    case 'audio':
      return '🎵'
    case 'pdf':
      return '📕'
    case 'text':
      return '📄'
    case 'sheet':
      return '📊'
    default:
      return '📦'
  }
}

/** 字节数 → 人类可读（保留 1 位小数并去掉尾随 .0；非法输入返回 —） */
export function formatBytes(size: number): string {
  if (!Number.isFinite(size) || size < 0) return '—'
  if (size < 1024) return `${Math.round(size)} B`
  const units = ['KB', 'MB', 'GB', 'TB', 'PB']
  let value = size / 1024
  let unit = 0
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024
    unit += 1
  }
  return `${value.toFixed(1).replace(/\.0$/, '')} ${units[unit]}`
}

/** ISO 时间 → 本地时区 yyyy-MM-dd HH:mm；无效输入返回 — */
export function formatDateTime(iso: string): string {
  const date = new Date(iso)
  if (Number.isNaN(date.getTime())) return '—'
  const pad = (n: number): string => String(n).padStart(2, '0')
  return (
    `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ` +
    `${pad(date.getHours())}:${pad(date.getMinutes())}`
  )
}
