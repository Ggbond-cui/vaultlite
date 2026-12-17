// workspace.test.ts — 工作区与展示逻辑补充测试（jsdom + Mock 通道）
// 覆盖：纯格式化/分类函数、文件名 XSS 防护（textContent 渲染）、
// 三栏工作区渲染与搜索/选中、filesDropped 拖拽导入、PreviewPane 清场撤销 src。
// 测试口令一律随机生成，不硬编码任何密码（隐私红线）。

import { beforeEach, describe, expect, it, vi } from 'vitest'
import { invoke, resetMockState } from '../bridge'
import { formatBytes, formatDateTime, kindOf, matchesFilter } from '../lib/format'
import { createPreviewPane } from '../views/PreviewPane'
import { createWorkspaceView } from '../views/WorkspaceView'
import type { VaultIndex, VaultSummary } from '../types'

/** 建测试库并导入指定路径文件，返回挂载工作区所需材料 */
async function setupVaultWith(paths: string[]): Promise<{ summary: VaultSummary; index: VaultIndex }> {
  const password = `Pw-${Math.random().toString(36).slice(2, 12)}-A1`
  const { summary } = await invoke('vault.create', { path: '/mock-vaults/demo-vault', name: '测试库', password })
  const { index } = await invoke('item.importPaths', { paths })
  return { summary, index }
}

function mountHost(): HTMLElement {
  const host = document.createElement('div')
  document.body.appendChild(host)
  return host
}

beforeEach(() => {
  resetMockState()
  document.body.replaceChildren()
})

describe('纯展示逻辑', () => {
  it('formatBytes / formatDateTime / kindOf / matchesFilter', () => {
    expect(formatBytes(0)).toBe('0 B')
    expect(formatBytes(512)).toBe('512 B')
    expect(formatBytes(1024)).toBe('1 KB')
    expect(formatBytes(1536)).toBe('1.5 KB')
    expect(formatBytes(5 * 1024 * 1024)).toBe('5 MB')
    expect(formatBytes(-1)).toBe('—')

    expect(formatDateTime('不是时间')).toBe('—')
    expect(formatDateTime('2026-12-16T10:30:00Z')).toMatch(/^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$/)

    expect(kindOf('image/png', 'a.png')).toBe('image')
    expect(kindOf('video/mp4', 'a.mp4')).toBe('video')
    expect(kindOf('audio/mpeg', 'a.mp3')).toBe('audio')
    expect(kindOf('application/pdf', 'a.pdf')).toBe('pdf')
    expect(kindOf('text/plain', 'a.txt')).toBe('text')
    expect(kindOf('application/json', 'a.json')).toBe('text')
    expect(kindOf('application/octet-stream', 'main.rs')).toBe('text') // 源码后缀兜底
    expect(kindOf('application/octet-stream', 'data.bin')).toBe('other')
    expect(kindOf('application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', 'a.xlsx')).toBe('sheet')
    expect(kindOf('application/vnd.ms-excel', 'a.xls')).toBe('sheet')
    expect(kindOf('text/csv', 'a.csv')).toBe('sheet')
    expect(kindOf('application/octet-stream', 'a.xlsx')).toBe('sheet') // 表格后缀兜底

    expect(matchesFilter('pdf', 'doc')).toBe(true)
    expect(matchesFilter('text', 'doc')).toBe(true)
    expect(matchesFilter('sheet', 'doc')).toBe(true)
    expect(matchesFilter('sheet', 'image')).toBe(false)
    expect(matchesFilter('image', 'doc')).toBe(false)
    expect(matchesFilter('other', 'all')).toBe(true)
  })
})

describe('工作区（WorkspaceView）', () => {
  it('恶意文件名仅按文本渲染，不产生注入元素', async () => {
    const evil = '<img src=x onerror=window.__pwned=1>.png'
    const { summary, index } = await setupVaultWith([`/tmp/${evil}`, '/tmp/正常.png'])
    const host = mountHost()
    const handle = createWorkspaceView({ container: host, summary, index })
    try {
      const rows = host.querySelectorAll('[data-testid=file-item]')
      expect(rows).toHaveLength(2)
      // 文件名以 textContent 呈现（源字符保留），但没有任何注入的 img 元素
      // 注：同批导入的两个条目时间戳仅差毫秒，列表按时间降序排列时顺序不保证，按内容定位
      const evilRow = Array.from(rows).find((r) => r.textContent!.includes(evil)) as HTMLElement
      expect(evilRow.textContent).toContain(evil)
      expect(host.querySelectorAll('img')).toHaveLength(0)
      expect((window as unknown as Record<string, unknown>).__pwned).toBeUndefined()

      // 选中恶意文件：预览器出现的是受控的 media-image，src 来自 mediaUrl 而非文件名
      evilRow.click()
      const imgs = host.querySelectorAll('img')
      expect(imgs).toHaveLength(1)
      expect(imgs[0].dataset.testid).toBe('media-image')
      const src = imgs[0].getAttribute('src')!
      expect(src).toMatch(/^data:image\//)
      expect(src).not.toContain('<') // 结构性字符一律经 XML 转义 + URL 编码，无裸标签
      expect((window as unknown as Record<string, unknown>).__pwned).toBeUndefined()
    } finally {
      handle.destroy()
    }
  })

  it('渲染三栏结构，搜索实时过滤，点击选中后预览器出现操作按钮', async () => {
    const { summary, index } = await setupVaultWith(['/tmp/a.png', '/tmp/b.mp4', '/tmp/c.txt'])
    const host = mountHost()
    const handle = createWorkspaceView({ container: host, summary, index })
    try {
      expect(host.querySelector('[data-testid=workspace-root]')).toBeTruthy()
      expect(host.querySelector('[data-testid=vault-title]')?.textContent).toBe('测试库')
      expect(host.querySelectorAll('[data-testid=file-item]')).toHaveLength(3)

      // 搜索过滤
      const search = host.querySelector<HTMLInputElement>('[data-testid=search-input]')!
      search.value = 'b.mp4'
      search.dispatchEvent(new Event('input'))
      expect(host.querySelectorAll('[data-testid=file-item]')).toHaveLength(1)

      // 清空搜索 → 选中第一条 → 预览器出现
      search.value = ''
      search.dispatchEvent(new Event('input'))
      host.querySelector<HTMLElement>('[data-testid=file-item]')!.click()
      expect(host.querySelector('[data-testid=preview-pane]')).toBeTruthy()
      expect(host.querySelector('[data-testid=btn-export]')).toBeTruthy()
      expect(host.querySelector('[data-testid=btn-rename]')).toBeTruthy()
      expect(host.querySelector('[data-testid=btn-delete]')).toBeTruthy()
    } finally {
      handle.destroy()
    }
  })

  it('filesDropped 事件导入当前目录并 Toast 提示；destroy 后不再响应', async () => {
    const { summary, index } = await setupVaultWith(['/tmp/a.txt'])
    const host = mountHost()
    const handle = createWorkspaceView({ container: host, summary, index })
    try {
      const beforeCount = host.querySelectorAll('[data-testid=file-item]').length
      expect(beforeCount).toBe(1)

      // 原生拖拽事件送达两条路径 → 导入 + Toast（按相对增量断言）
      window.__vlEvent!('filesDropped', JSON.stringify({ paths: ['/tmp/拖入图.png', '/tmp/拖入笔记.md'] }))
      await vi.waitFor(() => {
        expect(host.querySelectorAll('[data-testid=file-item]')).toHaveLength(beforeCount + 2)
      })
      expect(host.querySelector('[data-testid=toast]')?.textContent).toContain('已加密导入 2 个文件')
      // 新 Toast 文案明确告知校验与废纸篓去向（三层防丢语义）
      expect(host.querySelector('[data-testid=toast]')?.textContent).toContain('校验通过，原文件已安全移入废纸篓')

      // 销毁后解绑监听：同一事件不再触发导入
      handle.destroy()
      window.__vlEvent!('filesDropped', JSON.stringify({ paths: ['/tmp/late.txt'] }))
      await new Promise((resolve) => setTimeout(resolve, 30))
      expect(host.querySelector('[data-testid=workspace-root]')).toBeNull()
    } finally {
      handle.destroy()
    }
  })

  it('恢复原位：按钮触发确认框（原路径 + 默认勾选移除），确认后 Toast 提示恢复路径', async () => {
    const { summary, index } = await setupVaultWith(['/原位置/机密文档.txt'])
    const host = mountHost()
    const handle = createWorkspaceView({ container: host, summary, index })
    try {
      // 选中文件 → 预览器出现「恢复原位」按钮（条目带 originalPath 时展示）
      host.querySelector<HTMLElement>('[data-testid=file-item]')!.click()
      const restoreBtn = host.querySelector<HTMLButtonElement>('[data-testid=btn-restore]')
      expect(restoreBtn).toBeTruthy()
      restoreBtn!.click()

      // 确认框展示加密记录的原路径，复选框默认勾选「恢复后从保险箱移除」
      expect(host.querySelector('[data-testid=restore-path]')?.textContent).toContain('/原位置/机密文档.txt')
      const removeCheck = host.querySelector<HTMLInputElement>('[data-testid=restore-remove-check]')!
      expect(removeCheck.checked).toBe(true)

      // 确认恢复 → Toast 提示恢复路径，条目默认从保险箱移除
      host.querySelector<HTMLButtonElement>('[data-testid=confirm-ok]')!.click()
      await vi.waitFor(() => {
        expect(host.querySelector('[data-testid=toast]')?.textContent).toContain('已恢复到：/原位置/机密文档.txt')
      })
      await vi.waitFor(() => {
        expect(host.querySelectorAll('[data-testid=file-item]')).toHaveLength(0)
      })
    } finally {
      handle.destroy()
    }
  })
})

describe('预览器（PreviewPane）', () => {
  it('按类型渲染媒体，clear() 清空 DOM 并撤销 src；文本走 readText 内存渲染', async () => {
    const { index } = await setupVaultWith(['/tmp/图.png', '/tmp/片.mp4', '/tmp/记.md'])
    const host = mountHost()
    const pane = createPreviewPane(host, {
      onExport: () => {},
      onRename: () => {},
      onDelete: () => {},
      onRestore: () => {},
    })
    expect(host.querySelector('[data-testid=preview-empty]')).toBeTruthy()

    const [image, video, text] = index.items
    pane.show(image)
    const img = host.querySelector<HTMLImageElement>('[data-testid=media-image]')
    expect(img).toBeTruthy()
    expect(img!.getAttribute('src')).toMatch(/^data:/)

    pane.show(video)
    expect(host.querySelector<HTMLVideoElement>('[data-testid=media-video]')).toBeTruthy()

    pane.show(text)
    await vi.waitFor(() => {
      expect(host.querySelector('[data-testid=media-text]')?.textContent).toContain('VaultLite Mock')
    })

    pane.clear()
    expect(host.querySelector('[data-testid=media-image]')).toBeNull()
    expect(host.querySelector('[data-testid=media-video]')).toBeNull()
    expect(host.querySelector('[data-testid=media-text]')).toBeNull()
  })

  it('xlsx 零落盘表格预览：readBase64 内存渲染 sheet-table 并支持 Sheet 切换', async () => {
    const { index } = await setupVaultWith(['/tmp/资产报表.xlsx'])
    const host = mountHost()
    const pane = createPreviewPane(host, {
      onExport: () => {},
      onRename: () => {},
      onDelete: () => {},
      onRestore: () => {},
    })

    const [sheet] = index.items
    expect(kindOf(sheet.mimeType, sheet.name)).toBe('sheet')

    // Mock 层 readBase64 返回的 base64 可直接被 XLSX 解析（真实工作簿字节）
    const raw = await invoke('item.readBase64', { id: sheet.id })
    expect(raw.truncated).toBe(false)
    expect(raw.size).toBe(sheet.size)
    const binary = atob(raw.base64)
    const bytes = new Uint8Array(binary.length)
    for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i)
    const parsed = new TextDecoder().decode(bytes.slice(0, 2))
    expect(parsed).toBe('PK') // xlsx 即 ZIP 容器，魔数 PK

    pane.show(sheet)
    await vi.waitFor(() => {
      expect(host.querySelector('[data-testid=sheet-table]')).toBeTruthy()
    })

    // 两张 Sheet 的切换标签 + 表头吸顶结构（行号列 + 首行作表头）
    const tabs = host.querySelectorAll('[data-testid=sheet-tab]')
    expect(tabs).toHaveLength(2)
    expect(tabs[0].textContent).toBe('设备清单')
    expect(tabs[1].textContent).toBe('安全统计')
    const headCells = host.querySelectorAll('.sheet-table thead th')
    expect(headCells[0].textContent).toBe('#')
    expect(headCells[1].textContent).toBe('设备')
    expect(host.querySelector('.sheet-table tbody td')?.textContent).toBe('1')
    expect(host.querySelector('.sheet-table tbody')!.textContent).toContain('加密硬盘')
    // 未截断时提示隐藏（hidden 控制而非移除）
    expect(host.querySelector('[data-testid=sheet-truncated]')?.hasAttribute('hidden')).toBe(true)

    // 切换到第二个 Sheet：表头与内容随之更新
    ;(tabs[1] as HTMLElement).click()
    const headCells2 = host.querySelectorAll('.sheet-table thead th')
    expect(headCells2[1].textContent).toBe('月份')
    expect(host.querySelector('.sheet-table tbody')!.textContent).toContain('一月')

    // 切回第一个 Sheet 仍可恢复
    ;(tabs[0] as HTMLElement).click()
    expect(host.querySelectorAll('.sheet-table thead th')[1].textContent).toBe('设备')

    pane.clear()
    expect(host.querySelector('[data-testid=sheet-table]')).toBeNull()
  })
})
