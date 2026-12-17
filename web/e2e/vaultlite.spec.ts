import { expect, test, type Page } from '@playwright/test'

// VaultLite 真机 E2E — 浏览器 Mock 通道完整实测（bridge 无 window.webkit 时自动启用）：
//   1. 锁屏分步向导：未过第一关时第二关（主密码输入 / 解锁按钮）整块隐藏，通过后显示且可用；
//      图片预览旋转（左旋 / 右旋）与重置（缩放 + 旋转同时归零）；
//   2. 新建加密库 → 上锁 → 双认证解锁（第一关徽章 → 第二关主密码 → 三栏工作区）；
//   3. 工作区操作：新建目录、导入、搜索过滤、点击文件预览、安全设置弹窗、上锁清场。
// 全程监听 console error 与 pageerror，任何一条出现即判失败（退出码非 0）。

const MASTER_PASSWORD = 'e2e-Strong-Pass-1'

/** 收集 console error 与页面未捕获异常，供 test 末尾零异常断言 */
function attachErrorCollectors(page: Page): string[] {
  const errors: string[] = []
  page.on('console', (msg) => {
    if (msg.type() === 'error') errors.push(`console.error: ${msg.text()}`)
  })
  page.on('pageerror', (err) => errors.push(`pageerror: ${err.message}`))
  return errors
}

/** 走「新建加密库」标签建成一个库并进入工作区（Mock pickDirectory 固定返回 demo-vault 作为存放位置，
 *  实际库创建在其下的 <库名> 专属子目录中） */
async function createVaultAndEnterWorkspace(page: Page): Promise<void> {
  await page.getByTestId('tab-create').click()
  await page.getByTestId('create-pick-directory').click()
  await expect(page.getByTestId('create-selected-path')).toHaveText('/mock-vaults/demo-vault')
  await page.getByTestId('create-name').fill('E2E 演示库')
  // 输入库名后实时展示最终完整创建路径（父目录 + 专属子目录）
  await expect(page.getByTestId('create-final-path')).toHaveText('将创建于：/mock-vaults/demo-vault/E2E 演示库')
  await page.getByTestId('create-password').fill(MASTER_PASSWORD)
  await page.getByTestId('create-confirm').fill(MASTER_PASSWORD)
  await page.getByTestId('create-button').click()
  await expect(page.getByTestId('workspace-root')).toBeVisible()
  await expect(page.getByTestId('lock-screen')).toHaveCount(0)
}

/** 模拟原生层拖拽送达：走 window.__vlEvent 广播 filesDropped，触发 item.importPaths 加密导入 */
async function dropMockFiles(page: Page, paths: string[]): Promise<void> {
  await page.evaluate((payload) => {
    ;(window as unknown as { __vlEvent?: (name: string, detailJson: string) => void }).__vlEvent?.(
      'filesDropped',
      JSON.stringify(payload),
    )
  }, { paths })
}

test.describe('VaultLite 真机 E2E（Chrome + Mock 通道）', () => {
  test('锁屏分步向导与图片旋转：未过第一关第二关隐藏，通过后可用；旋转 / 重置归零', async ({ page }) => {
    const errors = attachErrorCollectors(page)

    await page.goto('/')
    await expect(page.getByTestId('lock-screen')).toBeVisible()

    // 步骤指示：初始第 1 步（指纹验证）高亮
    await expect(page.getByTestId('lock-step-1')).toHaveClass(/is-active/)
    await expect(page.getByTestId('lock-step-2')).not.toHaveClass(/is-active/)

    // 第一关未通过：第二关（主密码输入 / 解锁按钮）整块彻底隐藏
    await expect(page.getByTestId('step2-block')).toBeHidden()
    await expect(page.getByTestId('step1-badge')).toBeHidden()
    await expect(page.getByTestId('password-input')).toBeHidden()
    await expect(page.getByTestId('unlock-button')).toBeHidden()

    // 通过第一关：绿色徽章亮出剩余秒数，第二关淡入显示且输入 / 按钮可用
    await page.getByTestId('step1-button').click()
    await expect(page.getByTestId('step1-badge')).toBeVisible()
    await expect(page.getByTestId('step1-badge')).toContainText('已通过指纹验证')
    await expect(page.getByTestId('step1-badge')).toContainText(/剩余 \d+ 秒/)
    await expect(page.getByTestId('password-input')).toBeVisible()
    await expect(page.getByTestId('password-input')).toBeEnabled()
    await expect(page.getByTestId('unlock-button')).toBeVisible()
    await expect(page.getByTestId('unlock-button')).toBeEnabled()
    await expect(page.getByTestId('lock-step-2')).toHaveClass(/is-active/)

    // 点「重新验证」：平滑切回第 1 步，第二关再次隐藏
    await page.getByTestId('btn-reverify').click()
    await expect(page.getByTestId('password-input')).toBeHidden()
    await expect(page.getByTestId('unlock-button')).toBeHidden()
    await expect(page.getByTestId('lock-step-1')).toHaveClass(/is-active/)

    // —— 建库进入工作区，补图片预览旋转断言 ——
    await createVaultAndEnterWorkspace(page)
    await dropMockFiles(page, ['/mock-drive/封面图.png'])
    await expect(page.getByTestId('file-item')).toHaveCount(1)
    await page.getByTestId('file-item').click()
    const img = page.getByTestId('media-image')
    await expect(img).toBeVisible()
    await page.waitForFunction(() => {
      const image = document.querySelector('[data-testid=media-image]') as HTMLImageElement | null
      return image !== null && image.complete && image.naturalWidth > 0
    })

    // 右旋 90°：transform 变为 rotate(90deg)
    await page.getByTestId('btn-rotate-right').click()
    expect(await img.evaluate((node) => (node as HTMLElement).style.transform)).toBe(
      'scale(1) rotate(90deg)',
    )
    // 旋转 90° 后宽高互换，仍严格一屏适配不溢出预览器
    await page.waitForTimeout(300) // 等 0.2s 平滑过渡落定
    const paneBox = await page.getByTestId('preview-pane').boundingBox()
    const rotBox = await img.boundingBox()
    expect(paneBox).toBeTruthy()
    expect(rotBox).toBeTruthy()
    expect(rotBox!.height).toBeLessThanOrEqual(paneBox!.height)
    expect(rotBox!.width).toBeLessThanOrEqual(paneBox!.width)
    expect(rotBox!.y).toBeGreaterThanOrEqual(paneBox!.y)
    expect(rotBox!.y + rotBox!.height).toBeLessThanOrEqual(paneBox!.y + paneBox!.height)

    // 左旋 90°：回到 rotate(0deg)
    await page.getByTestId('btn-rotate-left').click()
    expect(await img.evaluate((node) => (node as HTMLElement).style.transform)).toBe(
      'scale(1) rotate(0deg)',
    )

    // 放大后点「重置」：缩放与旋转同时归零
    await page.getByTestId('btn-zoom-in').click()
    expect(await img.evaluate((node) => (node as HTMLElement).style.transform)).toBe(
      'scale(1.25) rotate(0deg)',
    )
    await page.getByTestId('btn-zoom-reset').click()
    expect(await img.evaluate((node) => (node as HTMLElement).style.transform)).toBe(
      'scale(1) rotate(0deg)',
    )

    expect(errors, `页面出现异常：\n${errors.join('\n')}`).toEqual([])
  })

  test('新建加密库 → 上锁 → 双认证解锁进入工作区', async ({ page }) => {
    const errors = attachErrorCollectors(page)

    // 建库即解锁进入工作区，随后手动上锁回到锁屏（Mock 状态保留在同一页面内存中）
    await page.goto('/')
    await createVaultAndEnterWorkspace(page)
    await page.getByTestId('btn-lock').click()
    await expect(page.getByTestId('lock-screen')).toBeVisible()
    await expect(page.getByTestId('workspace-root')).toHaveCount(0)

    // 上锁后第一关重新锁死
    await expect(page.getByTestId('step1-badge')).toBeHidden()
    await expect(page.getByTestId('password-input')).toBeDisabled()
    await expect(page.getByTestId('unlock-button')).toBeDisabled()

    // 选中最近列表中的保险箱目录（建库时记录的是 <存放位置>/<库名> 专属子目录路径）
    await page.getByTestId('recent-item').first().click()
    await expect(page.getByTestId('selected-path')).toHaveText('/mock-vaults/demo-vault/E2E 演示库')

    // 第一关：系统认证 → 出现已验证徽章，第二关解禁
    await page.getByTestId('step1-button').click()
    await expect(page.getByTestId('step1-badge')).toBeVisible()
    await expect(page.getByTestId('step1-badge')).toContainText('已通过指纹验证')
    await expect(page.getByTestId('password-input')).toBeEnabled()
    await expect(page.getByTestId('unlock-button')).toBeEnabled()

    // 第二关：主密码 → 解锁进入三栏工作区
    await page.getByTestId('password-input').fill(MASTER_PASSWORD)
    await page.getByTestId('unlock-button').click()
    await expect(page.getByTestId('workspace-root')).toBeVisible()
    await expect(page.getByTestId('lock-screen')).toHaveCount(0)
    await expect(page.getByTestId('vault-title')).toHaveText('E2E 演示库')

    expect(errors, `页面出现异常：\n${errors.join('\n')}`).toEqual([])
  })

  test('工作区操作：目录 / 导入 / 搜索 / 预览 / 设置 / 上锁清场', async ({ page }) => {
    const errors = attachErrorCollectors(page)

    await page.goto('/')
    await createVaultAndEnterWorkspace(page)

    // 新建目录：对话框输入名称 → 目录树出现新节点
    await page.getByTestId('btn-new-folder').click()
    await page.getByTestId('dialog-input').fill('旅行照片')
    await page.getByTestId('dialog-confirm').click()
    const newFolder = page
      .getByTestId('folder-item')
      .filter({ hasText: '旅行照片' })
      .first()
    await expect(newFolder).toBeVisible()

    // 拖拽导入两个文件（文本 + 图片），文件列表出现 2 个条目
    await dropMockFiles(page, ['/mock-drive/阅读笔记.txt', '/mock-drive/封面图.png'])
    await expect(page.getByTestId('file-item')).toHaveCount(2)

    // 「导入文件」按钮单行完整展示：高度 ≤36px（折行会超出）且完全落在工具栏矩形内
    const importBox = await page.getByTestId('btn-import').boundingBox()
    const toolbarBox = await page.locator('.list-toolbar').boundingBox()
    expect(importBox).toBeTruthy()
    expect(toolbarBox).toBeTruthy()
    expect(importBox!.height).toBeLessThanOrEqual(36)
    expect(importBox!.x).toBeGreaterThanOrEqual(toolbarBox!.x)
    expect(importBox!.y).toBeGreaterThanOrEqual(toolbarBox!.y)
    expect(importBox!.x + importBox!.width).toBeLessThanOrEqual(toolbarBox!.x + toolbarBox!.width + 1)
    expect(importBox!.y + importBox!.height).toBeLessThanOrEqual(toolbarBox!.y + toolbarBox!.height + 1)

    // 搜索过滤：命中 1 个 → 无命中显示空态 → 清空恢复
    await page.getByTestId('search-input').fill('阅读笔记')
    await expect(page.getByTestId('file-item')).toHaveCount(1)
    await page.getByTestId('search-input').fill('不存在的关键字')
    await expect(page.getByTestId('file-item')).toHaveCount(0)
    await expect(page.getByTestId('list-empty')).toBeVisible()
    await page.getByTestId('search-input').fill('')
    await expect(page.getByTestId('file-item')).toHaveCount(2)

    // 点击文本文件 → 右栏 preview-pane 内存解密预览（空态锁不得残留）
    const noteRow = page.getByTestId('file-item').filter({ hasText: '阅读笔记.txt' })
    await noteRow.click()
    await expect(page.getByTestId('preview-title')).toHaveText('阅读笔记.txt')
    await expect(page.getByTestId('preview-empty')).toHaveCount(0)
    await expect(page.getByTestId('media-text')).toContainText('VaultLite Mock 通道生成的示例文本')

    // 点击图片文件 → 预览器切换为图片视图；仅一张图片时无左右切换按钮与计数
    const imageRow = page.getByTestId('file-item').filter({ hasText: '封面图.png' })
    await imageRow.click()
    await expect(page.getByTestId('preview-title')).toHaveText('封面图.png')
    await expect(page.getByTestId('media-image')).toBeVisible()
    await expect(page.getByTestId('btn-prev-image')).toHaveCount(0)
    await expect(page.getByTestId('img-counter')).toHaveCount(0)

    // 导入第 2 张图片 → 两张图构成可循环切换序列（默认按时间倒序：后导入的在列表前）
    await dropMockFiles(page, ['/mock-drive/旅行照.png'])
    await expect(page.getByTestId('file-item')).toHaveCount(3)

    // 再次选中封面图（第 2 张）→ 左右悬浮按钮 + X / N 计数出现
    await page.getByTestId('file-item').filter({ hasText: '封面图.png' }).click()
    await expect(page.getByTestId('btn-prev-image')).toBeVisible()
    await expect(page.getByTestId('btn-next-image')).toBeVisible()
    await expect(page.getByTestId('img-counter')).toHaveText('2 / 2')

    // 点「下一张」→ 循环到列表第 1 张旅行照；中栏列表高亮同步跟随
    await page.getByTestId('btn-next-image').click()
    await expect(page.getByTestId('preview-title')).toHaveText('旅行照.png')
    await expect(page.getByTestId('img-counter')).toHaveText('1 / 2')
    await expect(page.getByTestId('file-item').filter({ hasText: '旅行照.png' })).toHaveClass(/is-selected/)

    // 键盘 → ：从旅行照循环回封面图
    await page.keyboard.press('ArrowRight')
    await expect(page.getByTestId('preview-title')).toHaveText('封面图.png')
    await expect(page.getByTestId('img-counter')).toHaveText('2 / 2')
    await expect(page.getByTestId('file-item').filter({ hasText: '封面图.png' })).toHaveClass(/is-selected/)

    // 点「上一张」→ 回到旅行照
    await page.getByTestId('btn-prev-image').click()
    await expect(page.getByTestId('preview-title')).toHaveText('旅行照.png')
    await expect(page.getByTestId('img-counter')).toHaveText('1 / 2')

    // —— 行内操作菜单：4 个平铺按钮收纳为单个圆形触发按钮 ——
    const opsRow = page.getByTestId('file-item').filter({ hasText: '阅读笔记.txt' })
    await opsRow.hover()
    // 每个文件行恰好 1 个触发按钮（不再有平铺的 btn-item-rename 等行内按钮）
    await expect(page.getByTestId('btn-item-menu')).toHaveCount(3)
    await expect(page.getByTestId('btn-item-rename')).toHaveCount(0)
    // 触发按钮完整落在列表容器内（窄栏不溢出右边界）
    const listBox = await page.locator('.file-list').boundingBox()
    const triggerBox = await opsRow.getByTestId('btn-item-menu').boundingBox()
    expect(listBox).toBeTruthy()
    expect(triggerBox).toBeTruthy()
    expect(triggerBox!.x).toBeGreaterThanOrEqual(listBox!.x)
    expect(triggerBox!.x + triggerBox!.width).toBeLessThanOrEqual(listBox!.x + listBox!.width + 1)

    // 点击触发按钮 → 悬浮操作菜单旋出，包含 4 个操作项，且不溢出视口
    await opsRow.getByTestId('btn-item-menu').click()
    const actionMenu = page.getByTestId('item-action-menu')
    await expect(actionMenu).toBeVisible()
    await expect(actionMenu.getByTestId('btn-item-rename')).toHaveText('✎ 重命名')
    await expect(actionMenu.getByTestId('btn-item-move')).toHaveText('⇄ 移动到目录')
    await expect(actionMenu.getByTestId('btn-item-export')).toHaveText('⬆ 导出解密副本')
    await expect(actionMenu.getByTestId('btn-item-delete')).toHaveText('✕ 删除')
    const viewport = page.viewportSize()!
    const menuBox = await actionMenu.boundingBox()
    expect(menuBox).toBeTruthy()
    expect(menuBox!.x).toBeGreaterThanOrEqual(0)
    expect(menuBox!.x + menuBox!.width).toBeLessThanOrEqual(viewport.width)
    expect(menuBox!.y + menuBox!.height).toBeLessThanOrEqual(viewport.height)
    // 触发按钮进入旋转高亮态
    await expect(opsRow.getByTestId('btn-item-menu')).toHaveClass(/is-open/)

    // Escape 直接收起菜单（触发按钮复位）
    await page.keyboard.press('Escape')
    await expect(page.getByTestId('item-action-menu')).toHaveCount(0)

    // 重新 hover 打开菜单 → 点击「重命名」→ 菜单收起并弹出重命名框
    await opsRow.hover()
    await opsRow.getByTestId('btn-item-menu').click()
    await expect(page.getByTestId('item-action-menu')).toBeVisible()
    await page.getByTestId('item-action-menu').getByTestId('btn-item-rename').click()
    await expect(page.getByTestId('item-action-menu')).toHaveCount(0)
    await expect(page.getByTestId('dialog-overlay')).toBeVisible()
    await expect(page.getByTestId('dialog-input')).toHaveValue('阅读笔记.txt')
    await page.keyboard.press('Escape')
    await expect(page.getByTestId('dialog-overlay')).toHaveCount(0)

    // 安全设置弹窗：打开 → 关闭
    await page.getByTestId('btn-settings').click()
    await expect(page.getByTestId('settings-modal')).toBeVisible()
    await page.getByTestId('btn-close-settings').click()
    await expect(page.getByTestId('settings-modal')).toHaveCount(0)

    // 上锁：回锁屏，工作区与预览器整体清空
    await page.getByTestId('btn-lock').click()
    await expect(page.getByTestId('lock-screen')).toBeVisible()
    await expect(page.getByTestId('workspace-root')).toHaveCount(0)
    await expect(page.getByTestId('preview-pane')).toHaveCount(0)
    await expect(page.getByTestId('preview-title')).toHaveCount(0)

    expect(errors, `页面出现异常：\n${errors.join('\n')}`).toEqual([])
  })

  test('表格与图片预览：xlsx 多 Sheet 切换 + 图片严格一屏适配不溢出', async ({ page }) => {
    const errors = attachErrorCollectors(page)

    await page.goto('/')
    await createVaultAndEnterWorkspace(page)

    // 拖入 xlsx 示例表格与图片各一个
    await dropMockFiles(page, ['/mock-drive/季度资产表.xlsx', '/mock-drive/封面图.png'])
    await expect(page.getByTestId('file-item')).toHaveCount(2)

    // 点击 xlsx → 零落盘内存渲染表格：Sheet 切换栏 + 可滚动表格容器
    await page.getByTestId('file-item').filter({ hasText: '季度资产表.xlsx' }).click()
    await expect(page.getByTestId('preview-title')).toHaveText('季度资产表.xlsx')
    await expect(page.getByTestId('sheet-table')).toBeVisible()
    await expect(page.getByTestId('sheet-tabs')).toBeVisible()
    await expect(page.getByTestId('sheet-tab')).toHaveCount(2)
    await expect(page.locator('.sheet-table thead')).toContainText('设备')
    await expect(page.locator('.sheet-table tbody')).toContainText('加密硬盘')

    // 切换到第二个 Sheet：表头与内容随之更新
    await page.getByTestId('sheet-tab').nth(1).click()
    await expect(page.locator('.sheet-table thead')).toContainText('月份')
    await expect(page.locator('.sheet-table tbody')).toContainText('一月')

    // 点击图片 → 真实 Chrome 中校验 boundingBox 完全落在 preview-pane 可视范围内
    await page.getByTestId('file-item').filter({ hasText: '封面图.png' }).click()
    const img = page.getByTestId('media-image')
    await expect(img).toBeVisible()
    await page.waitForFunction(() => {
      const image = document.querySelector('[data-testid=media-image]') as HTMLImageElement | null
      return image !== null && image.complete && image.naturalWidth > 0
    })
    const imgBox = await img.boundingBox()
    const paneBox = await page.getByTestId('preview-pane').boundingBox()
    expect(imgBox).toBeTruthy()
    expect(paneBox).toBeTruthy()
    // 尺寸不超出预览器（一屏完整适配不溢出）
    expect(imgBox!.height).toBeLessThanOrEqual(paneBox!.height)
    expect(imgBox!.width).toBeLessThanOrEqual(paneBox!.width)
    // 位置也完全落在预览器矩形内
    expect(imgBox!.x).toBeGreaterThanOrEqual(paneBox!.x)
    expect(imgBox!.y).toBeGreaterThanOrEqual(paneBox!.y)
    expect(imgBox!.x + imgBox!.width).toBeLessThanOrEqual(paneBox!.x + paneBox!.width)
    expect(imgBox!.y + imgBox!.height).toBeLessThanOrEqual(paneBox!.y + paneBox!.height)

    expect(errors, `页面出现异常：\n${errors.join('\n')}`).toEqual([])
  })

  test('左栏折叠区块：分类筛选与功能操作一键收起/展开', async ({ page }) => {
    const errors = attachErrorCollectors(page)

    await page.goto('/')
    await createVaultAndEnterWorkspace(page)

    // 初始展开：筛选条与功能操作按钮组全部可见，箭头为 ▾
    await expect(page.getByTestId('filter-bar')).toBeVisible()
    await expect(page.getByTestId('btn-switch-vault')).toBeVisible()
    await expect(page.getByTestId('btn-settings')).toBeVisible()
    await expect(page.getByTestId('btn-lock')).toBeVisible()
    await expect(page.getByTestId('toggle-filters')).toContainText('▾')

    // 收起分类筛选：filter-bar 隐藏、箭头变 ▸，localStorage 记 "1"（仅布尔，零隐私）
    await page.getByTestId('toggle-filters').click()
    await expect(page.getByTestId('filter-bar')).toBeHidden()
    await expect(page.getByTestId('toggle-filters')).toContainText('▸')
    expect(await page.evaluate(() => window.localStorage.getItem('vaultlite.filters-collapsed'))).toBe('1')

    // 收起功能操作：三个操作按钮全部隐藏
    await page.getByTestId('toggle-actions').click()
    await expect(page.getByTestId('btn-switch-vault')).toBeHidden()
    await expect(page.getByTestId('btn-settings')).toBeHidden()
    await expect(page.getByTestId('btn-lock')).toBeHidden()
    await expect(page.getByTestId('toggle-actions')).toContainText('▸')

    // 再点一次展开：两块区域恢复可见，箭头回 ▾，localStorage 记回 "0"
    await page.getByTestId('toggle-filters').click()
    await expect(page.getByTestId('filter-bar')).toBeVisible()
    await expect(page.getByTestId('toggle-filters')).toContainText('▾')
    expect(await page.evaluate(() => window.localStorage.getItem('vaultlite.filters-collapsed'))).toBe('0')
    await page.getByTestId('toggle-actions').click()
    await expect(page.getByTestId('btn-switch-vault')).toBeVisible()
    await expect(page.getByTestId('btn-settings')).toBeVisible()
    await expect(page.getByTestId('btn-lock')).toBeVisible()
    await expect(page.getByTestId('toggle-actions')).toContainText('▾')

    expect(errors, `页面出现异常：\n${errors.join('\n')}`).toEqual([])
  })

  test('表格在线编辑：双击改单元格 → 加一行 → 加密保存 → 切换再切回持久生效', async ({ page }) => {
    const errors = attachErrorCollectors(page)

    await page.goto('/')
    await createVaultAndEnterWorkspace(page)

    // 拖入 xlsx 表格与图片各一个
    await dropMockFiles(page, ['/mock-drive/季度资产表.xlsx', '/mock-drive/封面图.png'])
    await expect(page.getByTestId('file-item')).toHaveCount(2)

    // 打开表格预览：初始无未保存改动，保存按钮禁用、圆点隐藏
    await page.getByTestId('file-item').filter({ hasText: '季度资产表.xlsx' }).click()
    await expect(page.getByTestId('sheet-table')).toBeVisible()
    await expect(page.locator('.sheet-table tbody')).toContainText('加密硬盘')
    await expect(page.getByTestId('btn-sheet-save')).toBeDisabled()
    await expect(page.getByTestId('sheet-save-dot')).toBeHidden()

    // 双击「加密硬盘」单元格 → 就地输入框 → 修改文本 → Enter 提交
    const cell = page.locator('.sheet-table tbody tr').filter({ hasText: '加密硬盘' }).locator('td').nth(1)
    await cell.dblclick()
    const editor = page.getByTestId('sheet-cell-editor')
    await expect(editor).toBeVisible()
    await editor.fill('加密硬盘Pro')
    await editor.press('Enter')
    await expect(page.getByTestId('sheet-cell-editor')).toHaveCount(0)
    await expect(page.locator('.sheet-table tbody')).toContainText('加密硬盘Pro')

    // 有未保存改动：保存按钮解禁、高亮并亮出「未保存」圆点
    await expect(page.getByTestId('btn-sheet-save')).toBeEnabled()
    await expect(page.getByTestId('btn-sheet-save')).toHaveClass(/is-dirty/)
    await expect(page.getByTestId('sheet-save-dot')).toBeVisible()

    // 「＋ 加一行」：tbody 追加一个空行，仍处未保存态
    await expect(page.locator('.sheet-table tbody tr')).toHaveCount(3)
    await page.getByTestId('btn-sheet-add-row').click()
    await expect(page.locator('.sheet-table tbody tr')).toHaveCount(4)
    await expect(page.getByTestId('btn-sheet-save')).toBeEnabled()

    // 点「保存修改」→ 加密写回 → toast 提示 + 预览从新密文重读
    await page.getByTestId('btn-sheet-save').click()
    await expect(page.getByTestId('toast').filter({ hasText: '表格已加密保存' })).toBeVisible()
    await expect(page.locator('.sheet-table tbody')).toContainText('加密硬盘Pro')
    await expect(page.locator('.sheet-table tbody tr')).toHaveCount(4)

    // 保存后回到干净态：圆点隐藏、按钮恢复禁用
    await expect(page.getByTestId('sheet-save-dot')).toBeHidden()
    await expect(page.getByTestId('btn-sheet-save')).toBeDisabled()

    // 切换到图片再切回该 xlsx：修改后的单元格与新增行均已持久保存
    await page.getByTestId('file-item').filter({ hasText: '封面图.png' }).click()
    await expect(page.getByTestId('media-image')).toBeVisible()
    await page.getByTestId('file-item').filter({ hasText: '季度资产表.xlsx' }).click()
    await expect(page.getByTestId('sheet-table')).toBeVisible()
    await expect(page.locator('.sheet-table tbody')).toContainText('加密硬盘Pro')
    await expect(page.locator('.sheet-table tbody tr')).toHaveCount(4)

    expect(errors, `页面出现异常：\n${errors.join('\n')}`).toEqual([])
  })

  test('布局升级：缩略图视图 / 双栏折叠展开 / 拖拽调宽', async ({ page }) => {
    const errors = attachErrorCollectors(page)

    await page.goto('/')
    await createVaultAndEnterWorkspace(page)
    await dropMockFiles(page, ['/mock-drive/封面图.png', '/mock-drive/阅读笔记.txt'])
    await expect(page.getByTestId('file-item')).toHaveCount(2)

    // —— 缩略图视图：默认列表高亮 → 切换后网格卡片，图片条目渲染 thumb-img ——
    await expect(page.getByTestId('btn-view-list')).toHaveClass(/is-active/)
    await page.getByTestId('btn-view-grid').click()
    await expect(page.getByTestId('btn-view-list')).not.toHaveClass(/is-active/)
    await expect(page.getByTestId('btn-view-grid')).toHaveClass(/is-active/)
    await expect(page.getByTestId('file-list')).toHaveClass(/is-grid/)
    // 仅图片条目有缩略图 img（文本条目是大图标卡片）
    await expect(page.locator('.thumb-img')).toHaveCount(1)
    // 卡片右上角同样只有一个圆形触发按钮，hover 后可见且点击旋出操作菜单
    const card = page.getByTestId('file-item').filter({ hasText: '阅读笔记.txt' })
    await card.hover()
    await expect(page.getByTestId('btn-item-menu')).toHaveCount(2)
    await card.getByTestId('btn-item-menu').click()
    await expect(page.getByTestId('item-action-menu')).toBeVisible()
    await page.keyboard.press('Escape')
    await expect(page.getByTestId('item-action-menu')).toHaveCount(0)
    // 卡片点击仍在右栏预览（图片同样走内存解密）
    await page.getByTestId('file-item').filter({ hasText: '封面图.png' }).click()
    await expect(page.getByTestId('media-image')).toBeVisible()
    // 切回列表视图：thumb-img 消失
    await page.getByTestId('btn-view-list').click()
    await expect(page.getByTestId('file-list')).not.toHaveClass(/is-grid/)
    await expect(page.locator('.thumb-img')).toHaveCount(0)

    // —— 折叠左栏：宽度归 0、手柄隐藏、预览区变宽、恢复按钮出现 ——
    const paneBefore = await page.getByTestId('preview-pane').boundingBox()
    expect(paneBefore).toBeTruthy()
    await page.getByTestId('btn-collapse-sidebar').click()
    expect((await page.locator('.sidebar').boundingBox())!.width).toBeLessThanOrEqual(1)
    await expect(page.getByTestId('resizer-sidebar')).toBeHidden()
    await expect(page.getByTestId('btn-expand-sidebar')).toBeVisible()
    const paneMid = await page.getByTestId('preview-pane').boundingBox()
    expect(paneMid!.width).toBeGreaterThan(paneBefore!.width)

    // —— 再折叠中栏：同样归 0；两栏全收时预览区铺满整屏宽度 ——
    await page.getByTestId('btn-collapse-list').click()
    expect((await page.locator('.file-list').boundingBox())!.width).toBeLessThanOrEqual(1)
    await expect(page.getByTestId('resizer-list')).toBeHidden()
    await expect(page.getByTestId('btn-expand-list')).toBeVisible()
    const paneFull = await page.getByTestId('preview-pane').boundingBox()
    const viewport = page.viewportSize()!
    expect(paneFull!.width).toBeGreaterThanOrEqual(viewport.width - 2)

    // —— 点击恢复按钮：两栏回到记忆宽度，恢复按钮与折叠态消失 ——
    await page.getByTestId('btn-expand-sidebar').click()
    expect((await page.locator('.sidebar').boundingBox())!.width).toBeGreaterThanOrEqual(160)
    await expect(page.getByTestId('btn-expand-sidebar')).toBeHidden()
    await page.getByTestId('btn-expand-list').click()
    const listW1 = (await page.locator('.file-list').boundingBox())!.width
    expect(listW1).toBeGreaterThanOrEqual(220)
    await expect(page.getByTestId('btn-expand-list')).toBeHidden()

    // —— 拖拽 resizer-list：中栏实际宽度实时变化，localStorage 记纯数字像素 ——
    const handleBox = await page.getByTestId('resizer-list').boundingBox()
    expect(handleBox).toBeTruthy()
    await page.mouse.move(handleBox!.x + handleBox!.width / 2, handleBox!.y + 100)
    await page.mouse.down()
    await page.mouse.move(handleBox!.x + handleBox!.width / 2 + 90, handleBox!.y + 100, { steps: 6 })
    await page.mouse.up()
    const listW2 = (await page.locator('.file-list').boundingBox())!.width
    expect(listW2).toBeGreaterThan(listW1 + 50)
    const storedListW = await page.evaluate(() => window.localStorage.getItem('vaultlite.list-w'))
    expect(storedListW).toMatch(/^\d+$/)

    expect(errors, `页面出现异常：\n${errors.join('\n')}`).toEqual([])
  })
})
