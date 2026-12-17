// PreviewPane — 右侧零落盘媒体预览器
// 图片/视频/音频/PDF 经 mediaUrl()（原生 vaultmedia:// 分块流式解密 / Mock data: URL）直接渲染；
// 文本走 item.readText、表格走 item.readBase64 均在内存渲染；全程不产生任何明文临时文件（隐私红线）。
// 上锁前由外部调用 clear()：暂停媒体并撤销 src，防止解密数据驻留内存。

import * as XLSX from 'xlsx'
import { invoke, mediaUrl } from '../bridge'
import { el } from '../lib/dom'
import { formatBytes, formatDateTime, iconForKind, kindOf } from '../lib/format'
import type { VaultIndex, VaultItem } from '../types'

export interface PreviewPaneActions {
  onExport: (item: VaultItem) => void
  onRename: (item: VaultItem) => void
  onDelete: (item: VaultItem) => void
  onRestore: (item: VaultItem) => void
  /** 图片预览左右切换（循环）；仅在当前可见图片多于一张时由预览器触发 */
  onNavigateImage?: (direction: -1 | 1) => void
  /** 表格编辑加密写回成功：同步最新索引与条目（中栏大小 / 时间随之刷新） */
  onItemUpdated?: (index: VaultIndex, item: VaultItem) => void
}

/** 图片导航信息：当前图片在可见图片列表中的序号（0 起）与总数，附相邻图片 id 供预加载 */
export interface ImageNav {
  index: number
  total: number
  /** 上一张图片条目 id（循环序列；show 时静默预加载，切图秒开） */
  prevId?: string
  /** 下一张图片条目 id */
  nextId?: string
}

export interface PreviewPaneHandle {
  show(item: VaultItem, nav?: ImageNav): void
  clear(): void
}

/** 文本预览的内存上限（超过部分由后端截断并提示） */
const MAX_TEXT_BYTES = 512 * 1024
/** 表格预览的内存上限（超过部分由后端截断并提示） */
const MAX_SHEET_BYTES = 20 * 1024 * 1024
/** 单个 Sheet 最大渲染行数（超过截断提示，防 DOM 卡顿） */
const MAX_SHEET_ROWS = 2000
/** 图片缩放范围与步进 */
const IMG_SCALE_STEP = 0.25
const IMG_SCALE_MIN = 0.25
const IMG_SCALE_MAX = 5
/** img-stage 内边距（px，与 .img-stage 的 padding 保持一致），旋转限宽时据此计算可用高度 */
const IMG_STAGE_PADDING = 16

export function createPreviewPane(container: HTMLElement, actions: PreviewPaneActions): PreviewPaneHandle {
  let currentItem: VaultItem | null = null
  let imgScale = 1
  /** 当前图片旋转角度（度）：左旋 −90、右旋 +90，重置 / 切换图片时归 0 */
  let imgRotation = 0
  /** 当前图片导航信息（多于一张图时非空，驱动左右切换按钮 / 计数 / 键盘导航） */
  let currentNav: ImageNav | null = null
  /** readText / readBase64 异步竞态防护：每次 show / clear 自增，过期响应直接丢弃 */
  let textSeq = 0
  let sheetSeq = 0

  /** 键盘 ← / → 切换图片：焦点在输入控件或弹窗内时不劫持按键 */
  function onKeydown(event: KeyboardEvent): void {
    const target = event.target as HTMLElement | null
    if (target && target.closest('input, textarea, select, .modal-overlay')) return
    if (event.key === 'ArrowLeft') actions.onNavigateImage?.(-1)
    else if (event.key === 'ArrowRight') actions.onNavigateImage?.(1)
  }

  /** 空态：尚未选中任何条目 */
  function renderEmpty(): void {
    const empty = el('div', 'preview-empty')
    empty.dataset.testid = 'preview-empty'
    const glyph = el('div', 'preview-empty-glyph')
    glyph.textContent = '🔒'
    const text = el('p', 'preview-empty-text')
    text.textContent = '选择左侧文件，解密后在此预览'
    empty.append(glyph, text)
    container.replaceChildren(empty)
  }

  /** 停止媒体播放并撤销 src（防解密缓冲驻留），随后清空整块 DOM 回到空态 */
  function clear(): void {
    textSeq += 1
    sheetSeq += 1
    currentItem = null
    currentNav = null
    document.removeEventListener('keydown', onKeydown)
    for (const node of container.querySelectorAll('img, video, audio, iframe')) {
      node.removeAttribute('src')
      if (node instanceof HTMLMediaElement) {
        node.pause()
        node.load()
      }
    }
    renderEmpty()
  }

  function show(item: VaultItem, nav?: ImageNav): void {
    clear()
    currentItem = item
    currentNav = nav && nav.total > 1 ? nav : null
    if (currentNav) {
      document.addEventListener('keydown', onKeydown)
      // 相邻图片后台预加载：提前触发解密 + 解码链路，左右切换时秒开；
      // 空 URL（条目无预览数据）跳过，避免发起无意义请求
      for (const id of [currentNav.prevId, currentNav.nextId]) {
        if (!id) continue
        const url = mediaUrl(id)
        if (url) new Image().src = url
      }
    }
    imgScale = 1
    imgRotation = 0
    render(item)
  }

  // ---------- 各类型渲染器 ----------

  function renderImage(body: HTMLElement, item: VaultItem): void {
    const toolbar = el('div', 'img-toolbar')
    const zoomOut = el('button', 'btn btn-small')
    zoomOut.type = 'button'
    zoomOut.dataset.testid = 'btn-zoom-out'
    zoomOut.textContent = '−'
    zoomOut.title = '缩小'
    const zoomReset = el('button', 'btn btn-small')
    zoomReset.type = 'button'
    zoomReset.dataset.testid = 'btn-zoom-reset'
    zoomReset.textContent = '重置'
    const zoomIn = el('button', 'btn btn-small')
    zoomIn.type = 'button'
    zoomIn.dataset.testid = 'btn-zoom-in'
    zoomIn.textContent = '＋'
    zoomIn.title = '放大'
    const rotateLeft = el('button', 'btn btn-small')
    rotateLeft.type = 'button'
    rotateLeft.dataset.testid = 'btn-rotate-left'
    rotateLeft.textContent = '↺ 左旋'
    rotateLeft.title = '逆时针旋转 90°'
    const rotateRight = el('button', 'btn btn-small')
    rotateRight.type = 'button'
    rotateRight.dataset.testid = 'btn-rotate-right'
    rotateRight.textContent = '↻ 右旋'
    rotateRight.title = '顺时针旋转 90°'
    const zoomLabel = el('span', 'zoom-label')
    zoomLabel.dataset.testid = 'zoom-label'

    const stage = el('div', 'img-stage')
    const img = el('img', 'img-view')
    img.dataset.testid = 'media-image'
    img.alt = item.name
    img.src = mediaUrl(item.id)

    function applyTransform(): void {
      img.style.transform = `scale(${imgScale}) rotate(${imgRotation}deg)`
      zoomLabel.textContent = `${Math.round(imgScale * 100)}%`
      // 默认 100% 严格一屏适配（overflow: hidden）；放大后才允许滚动查看细节
      stage.classList.toggle('is-zoomed', imgScale > 1)
      // 旋转 ±90° 后视觉宽高互换：未缩放时把布局宽度限制到容器可视高度，
      // 保证旋转后的视觉高度仍在一屏内居中；放大态交给 is-zoomed 滚动查看
      const rotated = Math.abs(imgRotation) % 180 === 90 && imgScale === 1
      img.classList.toggle('is-rotated', rotated)
      if (rotated) {
        const availHeight = stage.clientHeight - IMG_STAGE_PADDING * 2
        if (availHeight > 0) img.style.maxWidth = `${availHeight}px`
      } else {
        img.style.maxWidth = ''
      }
    }

    zoomIn.addEventListener('click', () => {
      imgScale = Math.min(IMG_SCALE_MAX, imgScale + IMG_SCALE_STEP)
      applyTransform()
    })
    zoomOut.addEventListener('click', () => {
      imgScale = Math.max(IMG_SCALE_MIN, imgScale - IMG_SCALE_STEP)
      applyTransform()
    })
    zoomReset.addEventListener('click', () => {
      imgScale = 1
      imgRotation = 0
      applyTransform()
    })
    rotateLeft.addEventListener('click', () => {
      imgRotation -= 90
      applyTransform()
    })
    rotateRight.addEventListener('click', () => {
      imgRotation += 90
      applyTransform()
    })
    // 图片解码完成后再校准一次：旋转限宽依赖 stage 的实际尺寸（挂载前 clientHeight 为 0）
    img.addEventListener('load', applyTransform)
    // 解密失败 / 格式不受支持时给出明确提示而不是裂图
    img.addEventListener('error', () => {
      const errTip = el('p', 'media-error')
      errTip.textContent = '图片解密失败或格式不受支持'
      stage.replaceChildren(errTip)
    })

    applyTransform()
    toolbar.append(zoomOut, zoomReset, zoomIn, rotateLeft, rotateRight, zoomLabel)
    stage.appendChild(img)
    // 多于一张可见图片时：左右悬浮切换按钮（循环切换，按钮始终可用）+ X / N 计数
    if (currentNav) {
      const counter = el('span', 'img-counter')
      counter.dataset.testid = 'img-counter'
      counter.textContent = `${currentNav.index + 1} / ${currentNav.total}`
      const prevBtn = el('button', 'img-nav img-nav-prev')
      prevBtn.type = 'button'
      prevBtn.dataset.testid = 'btn-prev-image'
      prevBtn.textContent = '‹'
      prevBtn.setAttribute('aria-label', '上一张')
      prevBtn.title = '上一张（←）'
      prevBtn.addEventListener('click', () => actions.onNavigateImage?.(-1))
      const nextBtn = el('button', 'img-nav img-nav-next')
      nextBtn.type = 'button'
      nextBtn.dataset.testid = 'btn-next-image'
      nextBtn.textContent = '›'
      nextBtn.setAttribute('aria-label', '下一张')
      nextBtn.title = '下一张（→）'
      nextBtn.addEventListener('click', () => actions.onNavigateImage?.(1))
      toolbar.appendChild(counter)
      stage.append(prevBtn, nextBtn)
    }
    body.append(toolbar, stage)
  }

  function renderVideo(body: HTMLElement, item: VaultItem): void {
    const stage = el('div', 'video-stage')
    const video = el('video', 'video-view')
    video.dataset.testid = 'media-video'
    video.controls = true
    video.preload = 'metadata'
    video.src = mediaUrl(item.id)
    stage.appendChild(video)
    body.appendChild(stage)
  }

  function renderAudio(body: HTMLElement, item: VaultItem): void {
    const stage = el('div', 'audio-stage')
    const card = el('div', 'audio-card')
    card.dataset.testid = 'audio-card'
    const glyph = el('div', 'audio-glyph')
    glyph.textContent = '🎵'
    const name = el('h3', 'audio-name')
    name.textContent = item.name
    const meta = el('p', 'audio-meta')
    meta.textContent = `${formatBytes(item.size)} · ${item.mimeType}`
    const audio = el('audio', 'audio-view')
    audio.dataset.testid = 'media-audio'
    audio.controls = true
    audio.src = mediaUrl(item.id)
    card.append(glyph, name, meta, audio)
    stage.appendChild(card)
    body.appendChild(stage)
  }

  function renderPdf(body: HTMLElement, item: VaultItem): void {
    const frame = el('iframe', 'pdf-frame')
    frame.dataset.testid = 'media-pdf'
    frame.title = item.name
    frame.src = mediaUrl(item.id)
    body.appendChild(frame)
  }

  /** 二进制信息卡：元数据 + 醒目的「导出解密副本」按钮 */
  function renderFallbackCard(body: HTMLElement, item: VaultItem, note?: string): void {
    const card = el('div', 'binary-card')
    card.dataset.testid = 'binary-card'
    const glyph = el('div', 'binary-glyph')
    glyph.textContent = '🔐'
    const name = el('h3', 'binary-name')
    name.textContent = item.name
    const meta = el('dl', 'binary-meta')
    const rows: Array<[string, string]> = [
      ['大小', formatBytes(item.size)],
      ['MIME 类型', item.mimeType],
      ['SHA-256 前 16 位', item.sha256.slice(0, 16)],
      ['创建时间', formatDateTime(item.createdAt)],
    ]
    for (const [key, value] of rows) {
      const dt = el('dt')
      dt.textContent = key
      const dd = el('dd')
      dd.textContent = value
      meta.append(dt, dd)
    }
    const exportBtn = el('button', 'btn btn-primary btn-block')
    exportBtn.type = 'button'
    exportBtn.dataset.testid = 'btn-export-decrypt'
    exportBtn.textContent = '导出解密副本'
    exportBtn.addEventListener('click', () => actions.onExport(item))
    card.append(glyph, name, meta)
    if (note) {
      const noteEl = el('p', 'binary-note')
      noteEl.textContent = note
      card.appendChild(noteEl)
    }
    card.appendChild(exportBtn)
    body.appendChild(card)
  }

  /** 文本：内存解密渲染等宽内容，截断时提示 */
  async function renderText(body: HTMLElement, item: VaultItem): Promise<void> {
    const seq = textSeq
    const wrap = el('div', 'text-view')
    const loading = el('p', 'preview-loading')
    loading.textContent = '正在解密读取…'
    const pre = el('pre', 'text-pre')
    pre.dataset.testid = 'media-text'
    const truncTip = el('p', 'text-truncated')
    truncTip.dataset.testid = 'text-truncated'
    truncTip.textContent = `内容超过 ${formatBytes(MAX_TEXT_BYTES)}，已截断显示前半部分`
    truncTip.hidden = true
    wrap.append(loading, pre, truncTip)
    body.appendChild(wrap)
    try {
      const result = await invoke('item.readText', { id: item.id, maxBytes: MAX_TEXT_BYTES })
      if (seq !== textSeq || currentItem?.id !== item.id) return
      loading.remove()
      pre.textContent = result.text
      truncTip.hidden = !result.truncated
    } catch (error) {
      if (seq !== textSeq || currentItem?.id !== item.id) return
      wrap.remove()
      const code = error instanceof Error && 'code' in error ? (error as { code: string }).code : ''
      renderFallbackCard(body, item, code === 'itemNotFound' ? '该条目已被删除' : '该条目不是合法的 UTF-8 文本')
    }
  }

  /** 表格：内存解密 + XLSX 解析渲染，多 Sheet 切换、表头吸顶、容器独立滚动；
   *  支持双击单元格就地编辑与「＋ 加一行」，经「保存修改」整体加密写回（零明文落盘） */
  async function renderSpreadsheet(body: HTMLElement, item: VaultItem): Promise<void> {
    const seq = sheetSeq
    const view = el('div', 'sheet-view')
    const loading = el('p', 'preview-loading')
    loading.textContent = '正在解密读取表格…'
    view.appendChild(loading)
    body.appendChild(view)
    try {
      const result = await invoke('item.readBase64', { id: item.id, maxBytes: MAX_SHEET_BYTES })
      if (seq !== sheetSeq || currentItem?.id !== item.id) return
      const binary = atob(result.base64)
      const bytes = new Uint8Array(binary.length)
      for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i)
      const workbook = XLSX.read(bytes, { type: 'array' })
      if (seq !== sheetSeq || currentItem?.id !== item.id) return
      loading.remove()
      renderWorkbook(view, workbook, result.truncated, item)
    } catch {
      if (seq !== sheetSeq || currentItem?.id !== item.id) return
      view.remove()
      renderFallbackCard(body, item, '表格解密失败或不是受支持的表格格式')
    }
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

  /** 工作簿 → Sheet 切换栏 + 可编辑滚动表格；全部 textContent 填充，杜绝 XSS。
   *  编辑改动先落在内存 WorkBook 上（脏状态），点「保存修改」才按原后缀整体加密写回。 */
  function renderWorkbook(
    view: HTMLElement,
    workbook: XLSX.WorkBook,
    truncated: boolean,
    item: VaultItem,
  ): void {
    const names = workbook.SheetNames
    let activeSheet = 0
    /** 截断的表格写回会丢失未读取部分：置为只读，杜绝静默截数据 */
    const readonly = truncated
    let dirty = false
    let saving = false

    const bar = el('div', 'sheet-bar')
    const tabs = el('div', 'sheet-tabs')
    tabs.dataset.testid = 'sheet-tabs'
    for (const [index, name] of names.entries()) {
      const tab = el('button', 'sheet-tab' + (index === 0 ? ' is-active' : ''))
      tab.type = 'button'
      tab.dataset.testid = 'sheet-tab'
      tab.textContent = name
      tab.addEventListener('click', () => {
        if (activeSheet === index) return
        activeSheet = index
        Array.from(tabs.children).forEach((node, i) => {
          node.classList.toggle('is-active', i === index)
        })
        renderSheet()
      })
      tabs.appendChild(tab)
    }
    const info = el('span', 'sheet-info')
    const truncTip = el('p', 'sheet-truncated')
    truncTip.dataset.testid = 'sheet-truncated'
    truncTip.textContent = '文件超过内存预览上限已截断，完整内容请导出解密副本后查看'
    truncTip.hidden = !truncated

    // 编辑操作区：加一行 + 保存修改（有未保存改动时高亮并亮出「未保存」圆点）
    const actionsBar = el('div', 'sheet-actions')
    const addRowBtn = el('button', 'btn btn-small')
    addRowBtn.type = 'button'
    addRowBtn.dataset.testid = 'btn-sheet-add-row'
    addRowBtn.textContent = '＋ 加一行'
    addRowBtn.addEventListener('click', () => {
      const sheet = workbook.Sheets[names[activeSheet]]
      if (!sheet) return
      const range = XLSX.utils.decode_range(sheet['!ref'] ?? 'A1:A1')
      setCell(sheet, range.e.r + 1, 0, '')
      markDirty()
      renderSheet()
    })
    const saveBtn = el('button', 'btn btn-small btn-sheet-save')
    saveBtn.type = 'button'
    saveBtn.dataset.testid = 'btn-sheet-save'
    const saveDot = el('span', 'sheet-save-dot')
    saveDot.dataset.testid = 'sheet-save-dot'
    saveDot.hidden = true
    const saveLabel = el('span')
    saveLabel.textContent = '保存修改'
    saveBtn.append(saveDot, saveLabel)
    saveBtn.addEventListener('click', () => {
      void save()
    })
    actionsBar.append(addRowBtn, saveBtn)
    bar.append(tabs, info, actionsBar)
    view.append(bar, truncTip)

    const errorTip = el('p', 'sheet-error')
    errorTip.dataset.testid = 'sheet-error'
    errorTip.hidden = true
    view.appendChild(errorTip)

    const scroll = el('div', 'sheet-scroll')
    scroll.dataset.testid = 'sheet-table'
    view.appendChild(scroll)

    function setCell(sheet: XLSX.WorkSheet, row: number, col: number, value: string): void {
      sheet[XLSX.utils.encode_cell({ r: row, c: col })] = { t: 's', v: value }
      const range = XLSX.utils.decode_range(sheet['!ref'] ?? 'A1:A1')
      if (row < range.s.r) range.s.r = row
      if (row > range.e.r) range.e.r = row
      if (col < range.s.c) range.s.c = col
      if (col > range.e.c) range.e.c = col
      sheet['!ref'] = XLSX.utils.encode_range(range)
    }

    function markDirty(): void {
      dirty = true
      updateSaveState()
    }

    function updateSaveState(): void {
      addRowBtn.disabled = readonly || saving
      saveBtn.disabled = readonly || saving || !dirty
      saveBtn.classList.toggle('is-dirty', dirty && !readonly)
      saveDot.hidden = !(dirty && !readonly)
      addRowBtn.title = readonly ? '文件已截断，编辑保存会丢失未读取部分' : '在当前 Sheet 末尾追加一行'
      saveBtn.title = readonly
        ? '文件已截断，不支持在线保存'
        : dirty
          ? '有未保存改动，点击加密写回保险箱'
          : '暂无未保存改动'
    }

    /** 加密写回：按原后缀序列化内存 WorkBook → base64 → item.updateBase64（原生层零明文落盘） */
    async function save(): Promise<void> {
      if (!dirty || saving || readonly) return
      saving = true
      errorTip.hidden = true
      updateSaveState()
      try {
        const ext = item.name.includes('.') ? item.name.split('.').pop()!.toLowerCase() : ''
        const buffer = XLSX.write(workbook, {
          type: 'array',
          bookType: ext === 'csv' ? 'csv' : 'xlsx',
        }) as ArrayBuffer
        const result = await invoke('item.updateBase64', {
          id: item.id,
          base64: bytesToBase64(new Uint8Array(buffer)),
        })
        dirty = false
        saving = false
        updateSaveState()
        // 写回已生效：无条件同步索引（保存期间预览被切走时由外部按需重渲染）
        actions.onItemUpdated?.(result.index, result.item)
      } catch (error) {
        saving = false
        updateSaveState()
        const message = error instanceof Error && error.message ? error.message : ''
        errorTip.textContent = `保存失败：${message || '加密写回未完成，改动仍保留在内存中，可重试'}`
        errorTip.hidden = false
      }
    }

    /** 双击数据单元格就地编辑：Enter / 失焦提交到内存 WorkBook，Esc 取消 */
    function beginEdit(td: HTMLTableCellElement, row: number, col: number): void {
      if (readonly || saving) return
      if (scroll.querySelector('.sheet-editor')) return // 同时只保留一个编辑框
      const sheet = workbook.Sheets[names[activeSheet]]
      if (!sheet) return
      const input = el('input', 'sheet-editor')
      input.dataset.testid = 'sheet-cell-editor'
      input.value = td.textContent ?? ''
      td.textContent = ''
      td.classList.add('is-editing')
      td.appendChild(input)
      input.focus()
      input.select()
      let finished = false
      const finish = (commit: boolean): void => {
        if (finished) return
        finished = true
        if (commit) {
          setCell(sheet, row, col, input.value)
          markDirty()
        }
        renderSheet() // 提交后渲染新值；取消则恢复原文本
      }
      input.addEventListener('keydown', (event) => {
        if (event.key === 'Enter') {
          event.preventDefault()
          finish(true)
        } else if (event.key === 'Escape') {
          event.preventDefault()
          finish(false)
        }
      })
      input.addEventListener('blur', () => finish(true))
    }

    function renderSheet(): void {
      const sheet = workbook.Sheets[names[activeSheet]]
      // header:1 取二维数组；raw:false 统一格式化文本，避免日期/浮点展示不一致
      const rows = XLSX.utils.sheet_to_json<unknown[]>(sheet, { header: 1, raw: false, defval: '' })
      const totalRows = rows.length
      const visible = rows.slice(0, MAX_SHEET_ROWS)
      const columns = visible.reduce((max, row) => Math.max(max, row.length), 0)
      info.textContent = `${totalRows} 行 × ${columns} 列 · ${names[activeSheet]}`

      const table = el('table', 'sheet-table')
      const thead = el('thead')
      const headRow = el('tr')
      const corner = el('th', 'row-num')
      corner.textContent = '#'
      headRow.appendChild(corner)
      const headerCells = visible[0] ?? []
      for (let c = 0; c < columns; c += 1) {
        const th = el('th')
        th.textContent = String(headerCells[c] ?? '')
        headRow.appendChild(th)
      }
      thead.appendChild(headRow)
      table.appendChild(thead)

      const tbody = el('tbody')
      const bodyRows = visible.length > 0 ? visible.slice(1) : []
      for (const [index, row] of bodyRows.entries()) {
        const tr = el('tr')
        const rowNumber = el('td', 'row-num')
        rowNumber.textContent = String(index + 1)
        tr.appendChild(rowNumber)
        for (let c = 0; c < columns; c += 1) {
          const td = el('td')
          td.textContent = String(row[c] ?? '')
          // 数据单元格（第 index 行数据 → WorkBook 第 index+1 行，第 0 行是表头）
          td.addEventListener('dblclick', () => beginEdit(td, index + 1, c))
          tr.appendChild(td)
        }
        tbody.appendChild(tr)
      }
      table.appendChild(tbody)
      scroll.replaceChildren(table)

      if (totalRows > MAX_SHEET_ROWS) {
        const tip = el('p', 'sheet-truncated sheet-truncated-inline')
        tip.dataset.testid = 'sheet-row-truncated'
        tip.textContent = `该 Sheet 共 ${totalRows} 行，为避免卡顿已截断显示前 ${MAX_SHEET_ROWS} 行`
        scroll.appendChild(tip)
      }
    }

    updateSaveState()
    renderSheet()
  }

  // ---------- 整体渲染 ----------

  function render(item: VaultItem): void {
    const kind = kindOf(item.mimeType, item.name)

    const header = el('header', 'preview-header')
    const titleWrap = el('div', 'preview-title-wrap')
    const titleRow = el('div', 'preview-title-row')
    const kindIcon = el('span', 'preview-kind-icon')
    kindIcon.textContent = iconForKind(kind)
    const title = el('h2', 'preview-title')
    title.dataset.testid = 'preview-title'
    title.textContent = item.name
    title.title = item.name
    const meta = el('p', 'preview-meta')
    meta.textContent = `${formatBytes(item.size)} · ${item.mimeType} · 更新于 ${formatDateTime(item.updatedAt)}`
    titleRow.append(kindIcon, title)
    titleWrap.append(titleRow, meta)

    const ops = el('div', 'preview-ops')
    // 「恢复原位」仅在条目记录了导入原路径（originalPath 存在于加密索引）时展示
    const restoreBtn = el('button', 'btn btn-small')
    restoreBtn.type = 'button'
    restoreBtn.dataset.testid = 'btn-restore'
    restoreBtn.textContent = '恢复原位'
    restoreBtn.addEventListener('click', () => actions.onRestore(item))
    const exportBtn = el('button', 'btn btn-small')
    exportBtn.type = 'button'
    exportBtn.dataset.testid = 'btn-export'
    exportBtn.textContent = '导出'
    exportBtn.addEventListener('click', () => actions.onExport(item))
    const renameBtn = el('button', 'btn btn-small')
    renameBtn.type = 'button'
    renameBtn.dataset.testid = 'btn-rename'
    renameBtn.textContent = '重命名'
    renameBtn.addEventListener('click', () => actions.onRename(item))
    const deleteBtn = el('button', 'btn btn-small btn-danger')
    deleteBtn.type = 'button'
    deleteBtn.dataset.testid = 'btn-delete'
    deleteBtn.textContent = '删除'
    deleteBtn.addEventListener('click', () => actions.onDelete(item))
    if (item.originalPath) ops.appendChild(restoreBtn)
    ops.append(exportBtn, renameBtn, deleteBtn)
    header.append(titleWrap, ops)

    const body = el('div', 'preview-body')
    switch (kind) {
      case 'image':
        renderImage(body, item)
        break
      case 'video':
        renderVideo(body, item)
        break
      case 'audio':
        renderAudio(body, item)
        break
      case 'pdf':
        renderPdf(body, item)
        break
      case 'text':
        void renderText(body, item)
        break
      case 'sheet':
        void renderSpreadsheet(body, item)
        break
      default:
        renderFallbackCard(body, item)
    }

    // replaceChildren 而非 append：show() 先经 clear() 渲染过空态，追加会让空态锁残留
    container.replaceChildren(header, body)
  }

  renderEmpty()
  return { show, clear }
}
