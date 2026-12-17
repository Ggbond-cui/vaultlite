// WorkspaceView — 三栏加密文件管理器工作区
// 左栏：保险箱信息 + 嵌套目录树 + 类型筛选 + 底部安全操作；
// 中栏：搜索 / 排序 / 导入 + 文件列表（列表 / 缩略图双视图，选中即在右栏预览）；
// 右栏：PreviewPane 零落盘预览器。
// 布局：前两栏可一键折叠归 0（预览区自动占满），resizer 手柄拖拽经 CSS 变量
// （--sidebar-w / --list-w）实时调宽，宽度以纯数字像素记入 localStorage（无任何隐私路径）。
// 拖拽导入监听原生 filesDropped 事件（WKWebView 原生层送达文件路径）；
// 上锁（手动 / 自动）由 main.ts 收到 locked 事件后调用 destroy() 清场。

import { BridgeRpcError, invoke, on, thumbUrl } from '../bridge'
import { el, must } from '../lib/dom'
import { formatBytes, formatDateTime, iconForKind, kindOf, matchesFilter } from '../lib/format'
import type { FilterKey } from '../lib/format'
import type { VaultFolder, VaultIndex, VaultItem, VaultSummary } from '../types'
import { createPreviewPane } from './PreviewPane'
import { openSettingsModal } from './SettingsModal'

export interface WorkspaceOptions {
  container: HTMLElement
  summary: VaultSummary
  index: VaultIndex
}

export interface WorkspaceHandle {
  destroy(): void
}

type SortKey = 'name' | 'size' | 'time'

const FILTERS: Array<{ key: FilterKey; label: string }> = [
  { key: 'all', label: '全部' },
  { key: 'image', label: '图片' },
  { key: 'video', label: '视频' },
  { key: 'audio', label: '音频' },
  { key: 'doc', label: '文档' },
  { key: 'other', label: '其他' },
]

const SORTERS: Array<{ key: SortKey; label: string }> = [
  { key: 'name', label: '按名称' },
  { key: 'size', label: '按大小' },
  { key: 'time', label: '按时间' },
]

function errorMessage(error: unknown, fallback: string): string {
  return error instanceof BridgeRpcError ? error.message : fallback
}

export function createWorkspaceView(options: WorkspaceOptions): WorkspaceHandle {
  const { container } = options

  let vaultName = options.summary.name
  let index = options.index
  /** 列表范围：'all' = 全部文件；字符串 = 目录 id；null = 根级目录 */
  let activeFolder: 'all' | string | null = 'all'
  let typeFilter: FilterKey = 'all'
  let searchKeyword = ''
  let sortKey: SortKey = 'time'
  let selectedItem: VaultItem | null = null
  /** 目录树展开集合（默认全部展开，新建目录自动加入） */
  const expandedFolders = new Set<string>(options.index.folders.map((f) => f.id))
  let destroyed = false
  let dragDepth = 0

  // ---------- DOM 骨架（静态模板，不含任何用户数据）----------

  const root = el('section', 'workspace')
  root.dataset.testid = 'workspace-root'
  root.innerHTML = `
    <aside class="sidebar">
      <header class="sidebar-head">
        <div class="sidebar-head-row">
          <h1 class="sidebar-vault" data-testid="vault-title"></h1>
          <button type="button" class="icon-btn" data-testid="btn-collapse-sidebar" title="收起目录树" aria-label="收起目录树">⇤</button>
        </div>
        <p class="sidebar-stats" data-testid="sidebar-stats"></p>
        <button type="button" class="btn btn-small btn-block" data-testid="btn-new-folder">＋ 新建目录</button>
      </header>
      <nav class="folder-tree" data-testid="folder-tree" aria-label="目录树"></nav>
      <div class="side-section">
        <button type="button" class="section-toggle" data-testid="toggle-filters" aria-expanded="true">
          <span class="section-title">分类筛选</span><span class="section-caret" aria-hidden="true">▾</span>
        </button>
        <div class="filter-bar" data-testid="filter-bar"></div>
      </div>
      <div class="side-section">
        <button type="button" class="section-toggle" data-testid="toggle-actions" aria-expanded="true">
          <span class="section-title">功能操作</span><span class="section-caret" aria-hidden="true">▾</span>
        </button>
        <footer class="sidebar-foot">
          <button type="button" class="btn btn-small btn-block" data-testid="btn-switch-vault">切换保险箱</button>
          <button type="button" class="btn btn-small btn-block" data-testid="btn-settings">安全设置</button>
          <button type="button" class="btn btn-small btn-danger btn-block" data-testid="btn-lock">立即上锁</button>
        </footer>
      </div>
    </aside>
    <div class="resizer resizer-sidebar" data-testid="resizer-sidebar" role="separator"
         aria-orientation="vertical" title="拖拽调整目录树宽度"></div>
    <section class="file-list">
      <header class="list-toolbar">
        <button type="button" class="icon-btn" data-testid="btn-collapse-list" title="收起文件列表" aria-label="收起文件列表">⇤</button>
        <input class="input input-search" type="search" data-testid="search-input"
               placeholder="搜索文件名…" autocomplete="off" />
        <select class="input input-sort" data-testid="sort-select" aria-label="排序方式"></select>
        <button type="button" class="btn btn-primary btn-small" data-testid="btn-import">导入文件</button>
      </header>
      <p class="list-title">
        <span class="list-title-text" data-testid="list-title"></span>
        <span class="view-switch" role="group" aria-label="视图切换">
          <button type="button" class="view-btn" data-testid="btn-view-list" title="列表视图">☰ 列表</button>
          <button type="button" class="view-btn" data-testid="btn-view-grid" title="缩略图视图">▦ 缩略图</button>
        </span>
      </p>
      <ul class="file-rows" data-testid="file-list"></ul>
      <p class="list-empty" data-testid="list-empty" hidden></p>
    </section>
    <div class="resizer resizer-list" data-testid="resizer-list" role="separator"
         aria-orientation="vertical" title="拖拽调整文件列表宽度"></div>
    <div class="preview-zone">
      <div class="expand-bar" data-testid="expand-bar" hidden>
        <button type="button" class="btn btn-small btn-primary" data-testid="btn-expand-sidebar" title="展开目录树">❮ 目录</button>
        <button type="button" class="btn btn-small btn-primary" data-testid="btn-expand-list" title="展开文件列表">❮ 列表</button>
      </div>
      <section class="preview-pane" data-testid="preview-pane" aria-label="预览器"></section>
    </div>
    <div class="drop-overlay" data-testid="drop-overlay" hidden>
      <div class="drop-card">释放以加密导入当前目录 🔒</div>
    </div>
    <div class="toast-host" data-testid="toast-host"></div>
  `
  container.replaceChildren(root)

  const vaultTitleEl = must<HTMLElement>(root, '[data-testid=vault-title]')
  const statsEl = must<HTMLElement>(root, '[data-testid=sidebar-stats]')
  const newFolderBtn = must<HTMLButtonElement>(root, '[data-testid=btn-new-folder]')
  const treeEl = must<HTMLElement>(root, '[data-testid=folder-tree]')
  const filterBar = must<HTMLElement>(root, '[data-testid=filter-bar]')
  const toggleFiltersBtn = must<HTMLButtonElement>(root, '[data-testid=toggle-filters]')
  const toggleActionsBtn = must<HTMLButtonElement>(root, '[data-testid=toggle-actions]')
  const switchVaultBtn = must<HTMLButtonElement>(root, '[data-testid=btn-switch-vault]')
  const settingsBtn = must<HTMLButtonElement>(root, '[data-testid=btn-settings]')
  const lockBtn = must<HTMLButtonElement>(root, '[data-testid=btn-lock]')
  const collapseSidebarBtn = must<HTMLButtonElement>(root, '[data-testid=btn-collapse-sidebar]')
  const resizerSidebar = must<HTMLElement>(root, '[data-testid=resizer-sidebar]')
  const sidebarEl = must<HTMLElement>(root, '.sidebar')
  const collapseListBtn = must<HTMLButtonElement>(root, '[data-testid=btn-collapse-list]')
  const viewListBtn = must<HTMLButtonElement>(root, '[data-testid=btn-view-list]')
  const viewGridBtn = must<HTMLButtonElement>(root, '[data-testid=btn-view-grid]')
  const resizerList = must<HTMLElement>(root, '[data-testid=resizer-list]')
  const listEl = must<HTMLElement>(root, '.file-list')
  const expandBar = must<HTMLElement>(root, '[data-testid=expand-bar]')
  const expandSidebarBtn = must<HTMLButtonElement>(root, '[data-testid=btn-expand-sidebar]')
  const expandListBtn = must<HTMLButtonElement>(root, '[data-testid=btn-expand-list]')
  const searchInput = must<HTMLInputElement>(root, '[data-testid=search-input]')
  const sortSelect = must<HTMLSelectElement>(root, '[data-testid=sort-select]')
  const importBtn = must<HTMLButtonElement>(root, '[data-testid=btn-import]')
  const listTitleText = must<HTMLElement>(root, '[data-testid=list-title]')
  const rowsEl = must<HTMLUListElement>(root, '[data-testid=file-list]')
  const listEmpty = must<HTMLElement>(root, '[data-testid=list-empty]')
  const previewHost = must<HTMLElement>(root, '[data-testid=preview-pane]')
  const dropOverlay = must<HTMLElement>(root, '[data-testid=drop-overlay]')
  const toastHost = must<HTMLElement>(root, '[data-testid=toast-host]')

  // ---------- 布局状态：视图模式 / 双栏折叠 / 拖拽宽度 ----------

  type ViewMode = 'list' | 'grid'
  let viewMode: ViewMode = 'list'
  let sidebarCollapsed = false
  let listCollapsed = false
  /** 折叠前的实际像素宽：展开时原样恢复 */
  let lastSidebarW = 0
  let lastListW = 0
  /** 图片小缩略图加载成功的条目缓存：列表重渲染免重复发起解密请求 */
  const thumbLoadedSrcs = new Map<string, string>()

  const SIDEBAR_MIN = 160
  const SIDEBAR_MAX = 380
  const LIST_MIN = 220
  const LIST_MAX = 560
  const SIDEBAR_W_KEY = 'vaultlite.sidebar-w'
  const LIST_W_KEY = 'vaultlite.list-w'
  /** 左栏折叠区块状态键：仅存 "0"/"1" 布尔，零隐私信息 */
  const FILTERS_COLLAPSED_KEY = 'vaultlite.filters-collapsed'
  const ACTIONS_COLLAPSED_KEY = 'vaultlite.actions-collapsed'

  /** 从 localStorage 恢复折叠标志（仅 "1" 视为收起，其余一律展开） */
  function readCollapsedFlag(key: string): boolean {
    return window.localStorage.getItem(key) === '1'
  }

  /** 同步单个折叠区块的 class / aria-expanded / 箭头方向（▾ 展开 / ▸ 收起） */
  function applySectionCollapsed(toggle: HTMLButtonElement, collapsed: boolean): void {
    toggle.parentElement?.classList.toggle('is-collapsed', collapsed)
    toggle.setAttribute('aria-expanded', String(!collapsed))
    const caret = toggle.querySelector('.section-caret')
    if (caret) caret.textContent = collapsed ? '▸' : '▾'
  }

  let filtersCollapsed = readCollapsedFlag(FILTERS_COLLAPSED_KEY)
  let actionsCollapsed = readCollapsedFlag(ACTIONS_COLLAPSED_KEY)

  toggleFiltersBtn.addEventListener('click', () => {
    filtersCollapsed = !filtersCollapsed
    applySectionCollapsed(toggleFiltersBtn, filtersCollapsed)
    window.localStorage.setItem(FILTERS_COLLAPSED_KEY, filtersCollapsed ? '1' : '0')
  })
  toggleActionsBtn.addEventListener('click', () => {
    actionsCollapsed = !actionsCollapsed
    applySectionCollapsed(toggleActionsBtn, actionsCollapsed)
    window.localStorage.setItem(ACTIONS_COLLAPSED_KEY, actionsCollapsed ? '1' : '0')
  })
  applySectionCollapsed(toggleFiltersBtn, filtersCollapsed)
  applySectionCollapsed(toggleActionsBtn, actionsCollapsed)

  function clampWidth(px: number, min: number, max: number): number {
    return Math.min(max, Math.max(min, Math.round(px)))
  }

  /** 从 localStorage 恢复已存栏宽（仅接受纯数字像素，不含任何路径或隐私信息） */
  function restoreWidth(key: string, cssVar: string, min: number, max: number): void {
    const raw = window.localStorage.getItem(key)
    if (raw === null || !/^\d+(\.\d+)?$/.test(raw)) return
    root.style.setProperty(cssVar, `${clampWidth(Number.parseFloat(raw), min, max)}px`)
  }

  restoreWidth(SIDEBAR_W_KEY, '--sidebar-w', SIDEBAR_MIN, SIDEBAR_MAX)
  restoreWidth(LIST_W_KEY, '--list-w', LIST_MIN, LIST_MAX)

  /** 折叠 / 展开后同步 class 与恢复按钮显隐（预览区顶部最左） */
  function applyCollapsed(): void {
    root.classList.toggle('is-sidebar-collapsed', sidebarCollapsed)
    root.classList.toggle('is-list-collapsed', listCollapsed)
    expandSidebarBtn.hidden = !sidebarCollapsed
    expandListBtn.hidden = !listCollapsed
    expandBar.hidden = !sidebarCollapsed && !listCollapsed
  }

  function collapseSidebar(): void {
    if (sidebarCollapsed) return
    lastSidebarW = sidebarEl.getBoundingClientRect().width
    sidebarCollapsed = true
    root.style.setProperty('--sidebar-w', '0px')
    applyCollapsed()
  }

  function expandSidebar(): void {
    if (!sidebarCollapsed) return
    sidebarCollapsed = false
    root.style.setProperty('--sidebar-w', `${Math.round(lastSidebarW)}px`)
    applyCollapsed()
  }

  function collapseList(): void {
    if (listCollapsed) return
    lastListW = listEl.getBoundingClientRect().width
    listCollapsed = true
    root.style.setProperty('--list-w', '0px')
    applyCollapsed()
  }

  function expandList(): void {
    if (!listCollapsed) return
    listCollapsed = false
    root.style.setProperty('--list-w', `${Math.round(lastListW)}px`)
    applyCollapsed()
  }

  /**
   * 拖拽手柄：pointer 捕获实时改 CSS 变量，结束后把纯数字像素写入 localStorage。
   * computeWidth 把鼠标 clientX 换算成目标栏宽（由调用方决定基准偏移）。
   */
  function attachResizer(
    handle: HTMLElement,
    cssVar: string,
    storageKey: string,
    min: number,
    max: number,
    computeWidth: (clientX: number) => number,
  ): void {
    handle.addEventListener('pointerdown', (event) => {
      if (event.button !== 0) return
      event.preventDefault()
      handle.setPointerCapture(event.pointerId)
      handle.classList.add('is-active')
      document.body.classList.add('is-resizing')
      let lastPx = clampWidth(computeWidth(event.clientX), min, max)
      const onMove = (move: PointerEvent): void => {
        lastPx = clampWidth(computeWidth(move.clientX), min, max)
        root.style.setProperty(cssVar, `${lastPx}px`)
      }
      const onFinish = (finish: PointerEvent): void => {
        handle.removeEventListener('pointermove', onMove)
        handle.removeEventListener('pointerup', onFinish)
        handle.removeEventListener('pointercancel', onFinish)
        handle.classList.remove('is-active')
        document.body.classList.remove('is-resizing')
        if (handle.hasPointerCapture(finish.pointerId)) handle.releasePointerCapture(finish.pointerId)
        window.localStorage.setItem(storageKey, String(lastPx))
      }
      handle.addEventListener('pointermove', onMove)
      handle.addEventListener('pointerup', onFinish)
      handle.addEventListener('pointercancel', onFinish)
    })
  }

  // 左栏宽 = 鼠标 X - 工作区左缘；中栏宽 = 鼠标 X - 左缘 - 左栏 - 左手柄 5px
  attachResizer(resizerSidebar, '--sidebar-w', SIDEBAR_W_KEY, SIDEBAR_MIN, SIDEBAR_MAX, (clientX) => {
    return clientX - root.getBoundingClientRect().left
  })
  attachResizer(resizerList, '--list-w', LIST_W_KEY, LIST_MIN, LIST_MAX, (clientX) => {
    const rootLeft = root.getBoundingClientRect().left
    const sidebarW = sidebarCollapsed ? 0 : sidebarEl.getBoundingClientRect().width
    return clientX - rootLeft - sidebarW - resizerSidebar.getBoundingClientRect().width
  })

  // ---------- 预览器 ----------

  const preview = createPreviewPane(previewHost, {
    onExport: (item) => {
      void exportItem(item)
    },
    onRename: (item) => openRenameItemDialog(item),
    onDelete: (item) => openDeleteItemDialog(item),
    onRestore: (item) => openRestoreItemDialog(item),
    onNavigateImage: (direction) => navigateImage(direction),
    // 表格编辑加密写回成功：同步最新索引（中栏大小 / 时间刷新，预览从新密文重读）并提示
    onItemUpdated: (nextIndex, item) => {
      applyIndex(nextIndex)
      showToast(`「${item.name}」表格已加密保存`, 'ok')
    },
  })

  // ---------- 数据辅助 ----------

  function childrenOf(parentId: string | null): VaultFolder[] {
    return index.folders.filter((f) => (f.parentId ?? null) === parentId)
  }

  function folderById(id: string): VaultFolder | undefined {
    return index.folders.find((f) => f.id === id)
  }

  /** 目录全路径名（祖先链拼接，用于移动对话框） */
  function folderPathName(folder: VaultFolder): string {
    const parts = [folder.name]
    const seen = new Set<string>([folder.id])
    let cursor = folder.parentId
    while (cursor !== null && !seen.has(cursor)) {
      const parent = folderById(cursor)
      if (!parent) break
      seen.add(parent.id)
      parts.unshift(parent.name)
      cursor = parent.parentId
    }
    return parts.join(' / ')
  }

  function directItemCount(folderId: string): number {
    return index.items.filter((it) => it.folderId === folderId).length
  }

  function scopeName(): string {
    if (activeFolder === 'all') return '全部文件'
    if (activeFolder === null) return '根目录'
    return folderById(activeFolder)?.name ?? '未知目录'
  }

  /** 导入 / 新建目录的目标：选中具体目录用其 id，「全部文件」与根级落在根 */
  function targetFolderId(): string | undefined {
    return typeof activeFolder === 'string' && activeFolder !== 'all' ? activeFolder : undefined
  }

  function itemsInScope(): VaultItem[] {
    if (activeFolder === 'all') return index.items
    return index.items.filter((it) => it.folderId === activeFolder)
  }

  function visibleItems(): VaultItem[] {
    const keyword = searchKeyword.trim().toLowerCase()
    const items = itemsInScope()
      .filter((it) => matchesFilter(kindOf(it.mimeType, it.name), typeFilter))
      .filter((it) => keyword === '' || it.name.toLowerCase().includes(keyword))
    items.sort((a, b) => {
      if (sortKey === 'name') return a.name.localeCompare(b.name, 'zh-Hans-CN', { numeric: true })
      if (sortKey === 'size') return b.size - a.size
      return b.updatedAt.localeCompare(a.updatedAt) // ISO8601 字典序即时间序
    })
    return items
  }

  // ---------- 渲染 ----------

  /** 当前过滤排序后可见列表中的全部图片条目（图片左右切换的导航范围） */
  function visibleImages(): VaultItem[] {
    return visibleItems().filter((it) => kindOf(it.mimeType, it.name) === 'image')
  }

  /** 图片条目的预览导航信息（序号 + 总数 + 循环相邻 id）；非图片或仅一张时不展示切换 */
  function navForItem(item: VaultItem): { index: number; total: number; prevId?: string; nextId?: string } | undefined {
    const images = visibleImages()
    if (images.length <= 1) return undefined
    const index = images.findIndex((it) => it.id === item.id)
    if (index < 0) return undefined
    return {
      index,
      total: images.length,
      prevId: images[(index - 1 + images.length) % images.length].id,
      nextId: images[(index + 1) % images.length].id,
    }
  }

  /** 原地同步选中高亮：只 toggle is-selected 类，绝不重建列表与缩略图 DOM（防整屏闪烁）；
   *  scrollTo = true 时（键盘切图）把新选中行滚入可见区。 */
  function syncSelectedHighlight(scrollTo: boolean): void {
    for (const row of rowsEl.querySelectorAll<HTMLElement>('[data-testid=file-item]')) {
      const selected = row.dataset.itemId === selectedItem?.id
      row.classList.toggle('is-selected', selected)
      if (selected && scrollTo) row.scrollIntoView({ block: 'nearest' })
    }
  }

  /** 图片预览左右切换（循环取模）：原地同步列表高亮 → 重渲染预览（列表 DOM 不重建） */
  function navigateImage(direction: -1 | 1): void {
    const current = selectedItem
    if (!current) return
    const images = visibleImages()
    const currentIndex = images.findIndex((it) => it.id === current.id)
    if (currentIndex < 0 || images.length < 2) return
    const nextItem = images[(currentIndex + direction + images.length) % images.length]
    if (!nextItem || nextItem.id === current.id) return
    selectedItem = nextItem
    closeItemMenu()
    syncSelectedHighlight(true)
    preview.show(nextItem, navForItem(nextItem))
  }

  function renderSidebarStats(): void {
    vaultTitleEl.textContent = vaultName
    vaultTitleEl.title = vaultName
    statsEl.textContent = `${index.items.length} 个文件 · ${index.folders.length} 个目录`
  }

  function renderTree(): void {
    treeEl.replaceChildren()

    // 「全部文件」入口
    const allRow = el('button', 'tree-row' + (activeFolder === 'all' ? ' is-active' : ''))
    allRow.type = 'button'
    allRow.dataset.testid = 'folder-item'
    allRow.dataset.folderId = 'all'
    allRow.style.setProperty('--depth', '0')
    const allIcon = el('span', 'tree-icon')
    allIcon.textContent = '🗂'
    const allName = el('span', 'tree-name')
    allName.textContent = '全部文件'
    const allCount = el('span', 'tree-count')
    allCount.textContent = String(index.items.length)
    allRow.append(allIcon, allName, allCount)
    allRow.addEventListener('click', () => {
      activeFolder = 'all'
      refreshScope()
    })
    treeEl.appendChild(allRow)

    if (index.folders.length === 0) {
      const empty = el('p', 'tree-empty')
      empty.textContent = '暂无目录，点击上方「新建目录」创建'
      treeEl.appendChild(empty)
      return
    }

    const rootList = el('ul', 'tree-children tree-root')
    for (const folder of childrenOf(null)) appendFolderNode(rootList, folder, 1)
    treeEl.appendChild(rootList)
  }

  function appendFolderNode(list: HTMLUListElement, folder: VaultFolder, depth: number): void {
    const li = el('li', 'tree-node')
    const row = el('div', 'tree-row' + (activeFolder === folder.id ? ' is-active' : ''))
    row.dataset.testid = 'folder-item'
    row.dataset.folderId = folder.id
    row.style.setProperty('--depth', String(depth))

    const children = childrenOf(folder.id)
    const toggle = el('button', 'tree-toggle')
    toggle.type = 'button'
    toggle.textContent = children.length > 0 ? (expandedFolders.has(folder.id) ? '▾' : '▸') : '·'
    toggle.disabled = children.length === 0
    toggle.title = expandedFolders.has(folder.id) ? '收起' : '展开'
    toggle.addEventListener('click', (event) => {
      event.stopPropagation()
      if (expandedFolders.has(folder.id)) expandedFolders.delete(folder.id)
      else expandedFolders.add(folder.id)
      renderTree()
    })

    const icon = el('span', 'tree-icon')
    icon.textContent = '📁'
    const name = el('span', 'tree-name')
    name.textContent = folder.name
    name.title = folder.name
    const count = el('span', 'tree-count')
    count.textContent = String(directItemCount(folder.id))
    const ops = el('span', 'tree-ops')
    ops.append(
      iconOpButton('btn-folder-new-child', '＋', '新建子目录', () => openNewFolderDialog(folder.id)),
      iconOpButton('btn-folder-rename', '✎', '重命名目录', () => openRenameFolderDialog(folder)),
      iconOpButton('btn-folder-delete', '✕', '删除目录', () => openDeleteFolderDialog(folder)),
    )
    row.append(toggle, icon, name, count, ops)
    row.addEventListener('click', () => {
      activeFolder = folder.id
      refreshScope()
    })
    li.appendChild(row)

    if (expandedFolders.has(folder.id)) {
      const childList = el('ul', 'tree-children')
      for (const child of children) appendFolderNode(childList, child, depth + 1)
      li.appendChild(childList)
    }
    list.appendChild(li)
  }

  function renderFilters(): void {
    filterBar.replaceChildren()
    const scoped = itemsInScope()
    for (const filter of FILTERS) {
      const count = scoped.filter((it) => matchesFilter(kindOf(it.mimeType, it.name), filter.key)).length
      const chip = el('button', 'filter-chip' + (typeFilter === filter.key ? ' is-active' : ''))
      chip.type = 'button'
      chip.dataset.testid = 'filter-btn'
      chip.dataset.filter = filter.key
      const labelSpan = el('span')
      labelSpan.textContent = filter.label
      const countSpan = el('span', 'filter-count')
      countSpan.textContent = String(count)
      chip.append(labelSpan, countSpan)
      chip.addEventListener('click', () => {
        typeFilter = filter.key
        renderFilters()
        renderList()
      })
      filterBar.appendChild(chip)
    }
  }

  function renderList(): void {
    closeItemMenu() // 行节点将整体重建：先收起菜单防触发按钮悬空
    const items = visibleItems()
    listTitleText.textContent = `${scopeName()} · ${items.length} 个条目`
    rowsEl.classList.toggle('is-grid', viewMode === 'grid')
    rowsEl.replaceChildren()
    for (const item of items) rowsEl.appendChild(viewMode === 'grid' ? buildCard(item) : buildRow(item))
    listEmpty.hidden = items.length > 0
    listEmpty.textContent =
      itemsInScope().length === 0
        ? '此范围为空：拖入文件或点击「导入文件」加密导入'
        : '没有匹配的文件（调整搜索关键词或类型筛选）'
  }

  /** 列表视图行：图片条目以 32x32 内存解密小缩略图替代 emoji（加载失败优雅回退）。
   *  缩略图走 thumbUrl（原生 ImageIO 内存缩略通道，≤320px 轻量 JPEG，不占主预览带宽）；
   *  刻意不用 <img> 元素而用背景图 + 预加载探测：列表 DOM 保持零 img，
   *  与「文件名一律 textContent、不产生额外元素」的防注入语义互不干扰。 */
  function buildRow(item: VaultItem): HTMLLIElement {
    const li = el('li', 'file-row' + (selectedItem?.id === item.id ? ' is-selected' : ''))
    li.dataset.testid = 'file-item'
    li.dataset.itemId = item.id
    li.tabIndex = 0
    const kind = kindOf(item.mimeType, item.name)
    const icon = el('span', kind === 'image' ? 'file-thumb' : 'file-icon')
    if (kind === 'image') {
      const fallback = el('span', 'file-thumb-fallback')
      fallback.textContent = iconForKind(kind)
      icon.appendChild(fallback)
      const cached = thumbLoadedSrcs.get(item.id)
      if (cached) {
        icon.style.backgroundImage = `url("${cached}")`
        icon.classList.add('is-loaded')
      } else {
        const probe = new Image()
        probe.onload = () => {
          thumbLoadedSrcs.set(item.id, probe.src)
          icon.style.backgroundImage = `url("${probe.src}")`
          icon.classList.add('is-loaded')
        }
        // onerror 静默保留 emoji 回退（解密失败 / 格式不支持时不露裂图）
        probe.src = thumbUrl(item.id)
      }
    } else {
      icon.textContent = iconForKind(kind)
    }
    const name = el('span', 'file-name')
    name.textContent = item.name
    name.title = item.name
    const size = el('span', 'file-size')
    size.textContent = formatBytes(item.size)
    const time = el('span', 'file-time')
    time.textContent = formatDateTime(item.updatedAt)
    const ops = el('span', 'file-ops')
    ops.appendChild(itemMenuTrigger(item))
    li.append(icon, name, size, time, ops)
    li.addEventListener('click', () => selectItem(item.id))
    return li
  }

  /** 缩略图视图卡片：图片经 thumbUrl 内存缩略通道直接渲染（object-fit: cover），
   *  非图片为居中大号类型图标 + 文件名 + 大小；保留选中高亮与点击预览。 */
  function buildCard(item: VaultItem): HTMLLIElement {
    const li = el('li', 'file-row file-card' + (selectedItem?.id === item.id ? ' is-selected' : ''))
    li.dataset.testid = 'file-item'
    li.dataset.itemId = item.id
    li.tabIndex = 0
    const kind = kindOf(item.mimeType, item.name)
    const thumb = el('div', 'card-thumb')
    if (kind === 'image') {
      const img = el('img', 'thumb-img')
      img.loading = 'lazy'
      img.alt = item.name
      img.src = thumbUrl(item.id)
      thumb.appendChild(img)
    } else {
      const glyph = el('span', 'card-glyph')
      glyph.textContent = iconForKind(kind)
      thumb.appendChild(glyph)
    }
    const name = el('span', 'card-name')
    name.textContent = item.name
    name.title = item.name
    const ops = el('span', 'file-ops')
    ops.appendChild(itemMenuTrigger(item))
    li.append(thumb, name)
    if (kind !== 'image') {
      const size = el('span', 'card-size')
      size.textContent = formatBytes(item.size)
      li.appendChild(size)
    }
    li.appendChild(ops)
    li.addEventListener('click', () => selectItem(item.id))
    return li
  }

  function selectItem(id: string): void {
    const item = index.items.find((it) => it.id === id)
    if (!item || item === selectedItem) {
      if (item) preview.show(item, navForItem(item)) // 重复点击也强制刷新预览（内容可能已变化）
      return
    }
    selectedItem = item
    preview.show(item, navForItem(item))
    closeItemMenu()
    syncSelectedHighlight(false) // 点击选中无需滚动（行本来就在视口内），且不重建缩略图
  }

  function refreshScope(): void {
    renderTree()
    renderFilters()
    renderList()
  }

  function renderAll(): void {
    renderSidebarStats()
    refreshScope()
  }

  /** 索引更新统一入口：同步选中项预览、修正失效的目录选中态并整树刷新 */
  function applyIndex(next: VaultIndex): void {
    index = next
    if (selectedItem) {
      const updated = next.items.find((it) => it.id === selectedItem!.id)
      if (!updated) {
        selectedItem = null
        preview.clear()
      } else if (updated !== selectedItem) {
        selectedItem = updated
        preview.show(updated, navForItem(updated))
      }
    }
    if (typeof activeFolder === 'string' && activeFolder !== 'all' && !next.folders.some((f) => f.id === activeFolder)) {
      activeFolder = 'all' // 选中的目录被删除：回到全部文件
    }
    renderAll()
  }

  // ---------- Toast ----------

  function showToast(message: string, kind: 'ok' | 'error' = 'ok'): void {
    const toast = el('div', `toast toast-${kind}`)
    toast.dataset.testid = 'toast'
    toast.dataset.kind = kind
    toast.textContent = message
    toastHost.appendChild(toast)
    window.setTimeout(() => {
      toast.remove()
    }, 3200)
  }

  // ---------- 通用小控件 ----------

  function iconOpButton(testid: string, glyph: string, title: string, onClick: () => void): HTMLButtonElement {
    const btn = el('button', 'icon-btn')
    btn.type = 'button'
    btn.dataset.testid = testid
    btn.textContent = glyph
    btn.title = title
    btn.addEventListener('click', (event) => {
      event.stopPropagation()
      onClick()
    })
    return btn
  }

  // ---------- 行内操作悬浮菜单（单触发按钮 + 固定浮层，同一时刻最多一个）----------

  let openMenu: HTMLElement | null = null
  let openTrigger: HTMLButtonElement | null = null
  /** 菜单打开期间注册的外部监听解绑器，关闭时统一执行防泄漏 */
  let menuDismissOffs: Array<() => void> = []

  /** 收起菜单：复位触发按钮旋转态并解绑全部外部监听 */
  function closeItemMenu(): void {
    if (!openMenu) return
    openTrigger?.classList.remove('is-open')
    openTrigger?.setAttribute('aria-expanded', 'false')
    for (const off of menuDismissOffs) off()
    menuDismissOffs = []
    openMenu.remove()
    openMenu = null
    openTrigger = null
  }

  /**
   * 圆形触发按钮（＋ 旋转 45° 变 ×）：点击只展开菜单，stopPropagation
   * 不触发行选中，当前预览不被打断。
   */
  function itemMenuTrigger(item: VaultItem): HTMLButtonElement {
    const trigger = el('button', 'item-menu-trigger')
    trigger.type = 'button'
    trigger.dataset.testid = 'btn-item-menu'
    trigger.setAttribute('aria-label', '文件操作')
    trigger.setAttribute('aria-expanded', 'false')
    trigger.textContent = '＋'
    trigger.addEventListener('click', (event) => {
      event.stopPropagation()
      if (openTrigger === trigger) closeItemMenu()
      else openItemMenu(trigger, item)
    })
    return trigger
  }

  /**
   * 在工作区根节点的固定浮层中渲染操作菜单：根据触发按钮 getBoundingClientRect()
   * 智能定位（右缘对齐触发按钮、不溢出视口；近底部自动向上展开）。
   * 浮层挂在 root 而非列表滚动区内，窄栏收窄或列表滚动都不会裁切菜单。
   */
  function openItemMenu(trigger: HTMLButtonElement, item: VaultItem): void {
    closeItemMenu()
    const menu = el('div', 'item-action-menu')
    menu.dataset.testid = 'item-action-menu'
    const actions: Array<{ testid: string; label: string; danger?: boolean; run: () => void }> = [
      { testid: 'btn-item-rename', label: '✎ 重命名', run: () => openRenameItemDialog(item) },
      { testid: 'btn-item-move', label: '⇄ 移动到目录', run: () => openMoveItemDialog(item) },
      {
        testid: 'btn-item-export',
        label: '⬆ 导出解密副本',
        run: () => {
          void exportItem(item)
        },
      },
      { testid: 'btn-item-delete', label: '✕ 删除', danger: true, run: () => openDeleteItemDialog(item) },
    ]
    actions.forEach((action, i) => {
      const btn = el('button', 'item-action-btn' + (action.danger ? ' is-danger' : ''))
      btn.type = 'button'
      btn.dataset.testid = action.testid
      btn.textContent = action.label
      btn.style.setProperty('--menu-delay', `${i * 35}ms`) // 4 项依次交错旋出
      btn.addEventListener('click', (event) => {
        event.stopPropagation()
        closeItemMenu()
        action.run()
      })
      menu.appendChild(btn)
    })

    // 先隐藏挂载量尺寸，再按视口边界夹紧定位，最后展示
    menu.style.visibility = 'hidden'
    root.appendChild(menu)
    const rect = trigger.getBoundingClientRect()
    const menuRect = menu.getBoundingClientRect()
    const margin = 8
    const gap = 6
    let left = rect.right - menuRect.width
    left = Math.max(margin, Math.min(left, window.innerWidth - menuRect.width - margin))
    let top = rect.bottom + gap
    if (top + menuRect.height > window.innerHeight - margin) top = rect.top - menuRect.height - gap
    menu.style.left = `${Math.round(Math.max(margin, left))}px`
    menu.style.top = `${Math.round(Math.max(margin, top))}px`
    menu.style.visibility = ''

    openMenu = menu
    openTrigger = trigger
    trigger.classList.add('is-open')
    trigger.setAttribute('aria-expanded', 'true')

    // 外部点击 / Escape / 列表滚动 → 收起（点击触发按钮自身已 stopPropagation 不会冒泡到 document）
    const onDocClick = (event: MouseEvent): void => {
      const target = event.target as Node
      if (menu.contains(target) || trigger.contains(target)) return
      closeItemMenu()
    }
    const onKeydown = (event: KeyboardEvent): void => {
      if (event.key === 'Escape') closeItemMenu()
    }
    const onScroll = (): void => closeItemMenu()
    document.addEventListener('click', onDocClick)
    document.addEventListener('keydown', onKeydown)
    rowsEl.addEventListener('scroll', onScroll)
    menuDismissOffs.push(
      () => document.removeEventListener('click', onDocClick),
      () => document.removeEventListener('keydown', onKeydown),
      () => rowsEl.removeEventListener('scroll', onScroll),
    )
  }

  // ---------- 对话框 ----------

  interface InputDialogOptions {
    title: string
    placeholder?: string
    initialValue?: string
    confirmLabel?: string
    /** 返回错误文案表示校验失败；null / undefined 表示通过 */
    validate?: (value: string) => string | null
    onConfirm: (value: string) => Promise<void>
  }

  function openInputDialog(dialog: InputDialogOptions): void {
    const overlay = el('div', 'modal-overlay')
    overlay.dataset.testid = 'dialog-overlay'
    const card = el('div', 'modal-card modal-card-small')
    const title = el('h2', 'modal-title')
    title.textContent = dialog.title
    const input = el('input', 'input')
    input.type = 'text'
    input.dataset.testid = 'dialog-input'
    input.placeholder = dialog.placeholder ?? ''
    input.value = dialog.initialValue ?? ''
    const error = el('p', 'error-message')
    error.dataset.testid = 'dialog-error'
    error.hidden = true
    const actionsRow = el('div', 'modal-actions')
    const cancel = el('button', 'btn')
    cancel.type = 'button'
    cancel.dataset.testid = 'dialog-cancel'
    cancel.textContent = '取消'
    const confirm = el('button', 'btn btn-primary')
    confirm.type = 'button'
    confirm.dataset.testid = 'dialog-confirm'
    confirm.textContent = dialog.confirmLabel ?? '确定'
    actionsRow.append(cancel, confirm)
    card.append(title, input, error, actionsRow)
    overlay.appendChild(card)
    root.appendChild(overlay)

    function close(): void {
      document.removeEventListener('keydown', onKeydown)
      overlay.remove()
    }
    function onKeydown(event: KeyboardEvent): void {
      if (event.key === 'Escape') close()
    }
    document.addEventListener('keydown', onKeydown)
    overlay.addEventListener('click', (event) => {
      if (event.target === overlay) close()
    })
    cancel.addEventListener('click', close)

    async function submit(): Promise<void> {
      const value = input.value
      const invalid = dialog.validate?.(value) ?? null
      if (invalid !== null) {
        error.textContent = invalid
        error.hidden = false
        return
      }
      confirm.disabled = true
      error.hidden = true
      try {
        await dialog.onConfirm(value)
        close()
      } catch (err) {
        error.textContent = errorMessage(err, '操作失败，请重试')
        error.hidden = false
      } finally {
        confirm.disabled = false
      }
    }
    confirm.addEventListener('click', () => {
      void submit()
    })
    input.addEventListener('keydown', (event) => {
      if (event.key === 'Enter') void submit()
    })
    input.focus()
    input.select()
  }

  function openConfirmDialog(confirmOptions: {
    title: string
    message: string
    confirmLabel?: string
    danger?: boolean
    onConfirm: () => Promise<void>
  }): void {
    const overlay = el('div', 'modal-overlay')
    overlay.dataset.testid = 'confirm-overlay'
    const card = el('div', 'modal-card modal-card-small')
    const title = el('h2', 'modal-title')
    title.textContent = confirmOptions.title
    const message = el('p', 'confirm-message')
    message.textContent = confirmOptions.message
    const actionsRow = el('div', 'modal-actions')
    const cancel = el('button', 'btn')
    cancel.type = 'button'
    cancel.dataset.testid = 'confirm-cancel'
    cancel.textContent = '取消'
    const confirmBtn = el('button', 'btn ' + (confirmOptions.danger ? 'btn-danger' : 'btn-primary'))
    confirmBtn.type = 'button'
    confirmBtn.dataset.testid = 'confirm-ok'
    confirmBtn.textContent = confirmOptions.confirmLabel ?? '确定'
    actionsRow.append(cancel, confirmBtn)
    card.append(title, message, actionsRow)
    overlay.appendChild(card)
    root.appendChild(overlay)

    function close(): void {
      document.removeEventListener('keydown', onKeydown)
      overlay.remove()
    }
    function onKeydown(event: KeyboardEvent): void {
      if (event.key === 'Escape') close()
    }
    document.addEventListener('keydown', onKeydown)
    overlay.addEventListener('click', (event) => {
      if (event.target === overlay) close()
    })
    cancel.addEventListener('click', close)

    confirmBtn.addEventListener('click', () => {
      void (async () => {
        confirmBtn.disabled = true
        try {
          await confirmOptions.onConfirm()
          close()
        } catch (error) {
          showToast(errorMessage(error, '操作失败，请重试'), 'error')
        } finally {
          confirmBtn.disabled = false
        }
      })()
    })
  }

  function openMoveItemDialog(item: VaultItem): void {
    const overlay = el('div', 'modal-overlay')
    overlay.dataset.testid = 'dialog-overlay'
    const card = el('div', 'modal-card modal-card-small')
    const title = el('h2', 'modal-title')
    title.textContent = `移动「${item.name}」`
    const select = el('select', 'input')
    select.dataset.testid = 'move-select'
    const rootOption = el('option')
    rootOption.value = ''
    rootOption.textContent = '根目录'
    select.appendChild(rootOption)
    for (const folder of index.folders) {
      const option = el('option')
      option.value = folder.id
      option.textContent = folderPathName(folder)
      if (item.folderId === folder.id) option.selected = true
      select.appendChild(option)
    }
    const actionsRow = el('div', 'modal-actions')
    const cancel = el('button', 'btn')
    cancel.type = 'button'
    cancel.dataset.testid = 'dialog-cancel'
    cancel.textContent = '取消'
    const confirmBtn = el('button', 'btn btn-primary')
    confirmBtn.type = 'button'
    confirmBtn.dataset.testid = 'dialog-confirm'
    confirmBtn.textContent = '移动'
    actionsRow.append(cancel, confirmBtn)
    card.append(title, select, actionsRow)
    overlay.appendChild(card)
    root.appendChild(overlay)

    function close(): void {
      document.removeEventListener('keydown', onKeydown)
      overlay.remove()
    }
    function onKeydown(event: KeyboardEvent): void {
      if (event.key === 'Escape') close()
    }
    document.addEventListener('keydown', onKeydown)
    overlay.addEventListener('click', (event) => {
      if (event.target === overlay) close()
    })
    cancel.addEventListener('click', close)

    confirmBtn.addEventListener('click', () => {
      void (async () => {
        confirmBtn.disabled = true
        try {
          const toFolderId = select.value === '' ? null : select.value
          const result = await invoke('item.move', { id: item.id, toFolderId })
          applyIndex(result.index)
          close()
          showToast(`已移动「${item.name}」`, 'ok')
        } catch (error) {
          showToast(errorMessage(error, '移动失败'), 'error')
        } finally {
          confirmBtn.disabled = false
        }
      })()
    })
  }

  // ---------- 目录 / 条目操作 ----------

  function openNewFolderDialog(parentId: string | null): void {
    const parentName = parentId === null ? null : folderById(parentId)?.name ?? null
    openInputDialog({
      title: parentName ? `在「${parentName}」下新建目录` : '新建目录',
      placeholder: '目录名称',
      confirmLabel: '创建',
      validate: (value) => (value.trim() === '' ? '名称不能为空' : null),
      onConfirm: async (value) => {
        const result = await invoke('folder.create', { name: value.trim(), parentId: parentId ?? undefined })
        expandedFolders.add(result.folder.id)
        applyIndex(result.index)
        showToast(`已创建目录「${result.folder.name}」`, 'ok')
      },
    })
  }

  function openRenameFolderDialog(folder: VaultFolder): void {
    openInputDialog({
      title: '重命名目录',
      initialValue: folder.name,
      confirmLabel: '重命名',
      validate: (value) => (value.trim() === '' ? '名称不能为空' : null),
      onConfirm: async (value) => {
        const result = await invoke('folder.rename', { id: folder.id, newName: value.trim() })
        applyIndex(result.index)
        showToast('目录已重命名', 'ok')
      },
    })
  }

  function openDeleteFolderDialog(folder: VaultFolder): void {
    openConfirmDialog({
      title: `删除目录「${folder.name}」？`,
      message: '其中全部子目录与加密文件将被永久移除，且无法恢复。',
      confirmLabel: '删除目录',
      danger: true,
      onConfirm: async () => {
        const result = await invoke('folder.delete', { id: folder.id })
        applyIndex(result.index)
        showToast(`已删除目录「${folder.name}」`, 'ok')
      },
    })
  }

  function openRenameItemDialog(item: VaultItem): void {
    openInputDialog({
      title: '重命名文件',
      initialValue: item.name,
      confirmLabel: '重命名',
      validate: (value) => (value.trim() === '' ? '名称不能为空' : null),
      onConfirm: async (value) => {
        const result = await invoke('item.rename', { id: item.id, newName: value.trim() })
        applyIndex(result.index)
        showToast('文件已重命名', 'ok')
      },
    })
  }

  function openDeleteItemDialog(item: VaultItem): void {
    openConfirmDialog({
      title: `删除文件「${item.name}」？`,
      message: '该加密条目将从保险箱永久移除，且无法恢复。',
      confirmLabel: '删除文件',
      danger: true,
      onConfirm: async () => {
        const result = await invoke('item.delete', { id: item.id })
        applyIndex(result.index)
        showToast(`已删除「${item.name}」`, 'ok')
      },
    })
  }

  async function exportItem(item: VaultItem): Promise<void> {
    try {
      const result = await invoke('item.export', { id: item.id })
      if (result) showToast(`已导出解密副本：${result.path}`, 'ok')
      // 返回 null 表示用户在保存面板取消，不提示
    } catch (error) {
      showToast(errorMessage(error, '导出失败'), 'error')
    }
  }

  /** 恢复原位确认框：展示加密记录的原路径 + 「恢复后从保险箱移除」复选框（默认勾选） */
  function openRestoreItemDialog(item: VaultItem): void {
    const overlay = el('div', 'modal-overlay')
    overlay.dataset.testid = 'confirm-overlay'
    const card = el('div', 'modal-card modal-card-small')
    const title = el('h2', 'modal-title')
    title.textContent = `恢复「${item.name}」到原位置`
    const message = el('p', 'confirm-message')
    message.dataset.testid = 'restore-path'
    message.textContent = `将解密写回原路径：${item.originalPath}`
    const checkRow = el('label', 'restore-check-row')
    const check = el('input')
    check.type = 'checkbox'
    check.dataset.testid = 'restore-remove-check'
    check.checked = true
    const checkText = el('span')
    checkText.textContent = '恢复后从保险箱移除'
    checkRow.append(check, checkText)
    const actionsRow = el('div', 'modal-actions')
    const cancel = el('button', 'btn')
    cancel.type = 'button'
    cancel.dataset.testid = 'confirm-cancel'
    cancel.textContent = '取消'
    const confirmBtn = el('button', 'btn btn-primary')
    confirmBtn.type = 'button'
    confirmBtn.dataset.testid = 'confirm-ok'
    confirmBtn.textContent = '恢复原位'
    actionsRow.append(cancel, confirmBtn)
    card.append(title, message, checkRow, actionsRow)
    overlay.appendChild(card)
    root.appendChild(overlay)

    function close(): void {
      document.removeEventListener('keydown', onKeydown)
      overlay.remove()
    }
    function onKeydown(event: KeyboardEvent): void {
      if (event.key === 'Escape') close()
    }
    document.addEventListener('keydown', onKeydown)
    overlay.addEventListener('click', (event) => {
      if (event.target === overlay) close()
    })
    cancel.addEventListener('click', close)

    confirmBtn.addEventListener('click', () => {
      void (async () => {
        confirmBtn.disabled = true
        try {
          const result = await invoke('item.restore', { id: item.id, removeFromVault: check.checked })
          applyIndex(result.index)
          close()
          showToast(`已恢复到：${result.path}`, 'ok')
        } catch (error) {
          showToast(errorMessage(error, '恢复失败'), 'error')
        } finally {
          confirmBtn.disabled = false
        }
      })()
    })
  }

  async function importDroppedPaths(paths: string[]): Promise<void> {
    try {
      const result = await invoke('item.importPaths', { paths, folderId: targetFolderId() })
      applyIndex(result.index)
      showToast(`已加密导入 ${result.imported} 个文件（校验通过，原文件已安全移入废纸篓）`, 'ok')
    } catch (error) {
      showToast(errorMessage(error, '导入失败'), 'error')
    }
  }

  // ---------- 工具栏 / 侧栏事件 ----------

  /** 视图切换按钮组高亮同步 */
  function updateViewSwitch(): void {
    viewListBtn.classList.toggle('is-active', viewMode === 'list')
    viewGridBtn.classList.toggle('is-active', viewMode === 'grid')
  }

  viewListBtn.addEventListener('click', () => {
    if (viewMode === 'list') return
    viewMode = 'list'
    updateViewSwitch()
    renderList()
  })

  viewGridBtn.addEventListener('click', () => {
    if (viewMode === 'grid') return
    viewMode = 'grid'
    updateViewSwitch()
    renderList()
  })

  collapseSidebarBtn.addEventListener('click', collapseSidebar)
  collapseListBtn.addEventListener('click', collapseList)
  expandSidebarBtn.addEventListener('click', expandSidebar)
  expandListBtn.addEventListener('click', expandList)
  applyCollapsed()
  updateViewSwitch()

  searchInput.addEventListener('input', () => {
    searchKeyword = searchInput.value
    renderList()
  })

  for (const sorter of SORTERS) {
    const option = el('option')
    option.value = sorter.key
    option.textContent = sorter.label
    sortSelect.appendChild(option)
  }
  sortSelect.value = sortKey
  sortSelect.addEventListener('change', () => {
    sortKey = sortSelect.value as SortKey
    renderList()
  })

  importBtn.addEventListener('click', () => {
    void (async () => {
      importBtn.disabled = true
      try {
        const result = await invoke('item.pickAndImport', { folderId: targetFolderId() })
        if (result) {
          applyIndex(result.index)
          showToast(`已加密导入 ${result.imported} 个文件（校验通过，原文件已安全移入废纸篓）`, 'ok')
        }
      } catch (error) {
        showToast(errorMessage(error, '导入失败'), 'error')
      } finally {
        importBtn.disabled = false
      }
    })()
  })

  newFolderBtn.addEventListener('click', () => {
    openNewFolderDialog(targetFolderId() ?? null)
  })

  // 锁定当前库回到锁屏（锁屏可再选任意库解锁，即「切换保险箱」入口）
  function lockNow(): void {
    void invoke('vault.lock').catch((error: unknown) => {
      showToast(errorMessage(error, '上锁失败'), 'error')
    })
  }
  lockBtn.addEventListener('click', lockNow)
  switchVaultBtn.addEventListener('click', lockNow)

  settingsBtn.addEventListener('click', () => {
    void (async () => {
      try {
        const state = await invoke('app.getState')
        openSettingsModal({
          container: root,
          config: state.config,
          onConfigSaved: () => showToast('安全偏好已保存', 'ok'),
        })
      } catch (error) {
        showToast(errorMessage(error, '打开设置失败'), 'error')
      }
    })()
  })

  // ---------- 拖拽导入 ----------

  // 原生层把窗口拖拽转为 filesDropped 事件送达路径；DOM 拖拽仅负责高亮反馈
  const offFilesDropped = on('filesDropped', (detail) => {
    dragDepth = 0
    dropOverlay.hidden = true
    void importDroppedPaths(detail.paths)
  })

  root.addEventListener('dragenter', (event) => {
    if (!event.dataTransfer?.types.includes('Files')) return
    event.preventDefault()
    dragDepth += 1
    dropOverlay.hidden = false
  })
  root.addEventListener('dragover', (event) => {
    if (event.dataTransfer?.types.includes('Files')) event.preventDefault()
  })
  root.addEventListener('dragleave', () => {
    dragDepth = Math.max(0, dragDepth - 1)
    if (dragDepth === 0) dropOverlay.hidden = true
  })
  root.addEventListener('drop', (event) => {
    event.preventDefault()
    dragDepth = 0
    dropOverlay.hidden = true
    // 浏览器 File 对象不暴露本地路径，真正导入由 filesDropped 事件完成
  })

  // ---------- 初始渲染与销毁 ----------

  renderAll()

  function destroy(): void {
    if (destroyed) return
    destroyed = true
    closeItemMenu() // 收起悬浮菜单并解绑 document / 滚动监听，防泄漏
    offFilesDropped()
    preview.clear() // 暂停媒体并撤销 src，防解密数据驻留
    // 缩略图视图的卡片图同样撤销 src，防解密数据驻留（对齐预览器清场语义）
    for (const node of root.querySelectorAll('img.thumb-img')) node.removeAttribute('src')
    root.remove()
  }

  return { destroy }
}
