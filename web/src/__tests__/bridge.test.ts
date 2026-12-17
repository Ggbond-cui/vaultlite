// bridge.test.ts — Vitest 单元测试（jsdom 环境下自动启用 Mock 通道）
// 覆盖：严格两步双认证、token 一次性、过期作废、建库、目录/条目 CRUD、上锁清空状态。
// 测试口令一律随机生成，不硬编码任何密码（隐私红线）。

import { beforeEach, describe, expect, it, vi } from 'vitest'
import {
  BridgeRpcError,
  getBridgeMode,
  invoke,
  mediaUrl,
  on,
  resetMockState,
  setMockPickDirectoryResult,
} from '../bridge'

/** 随机生成测试口令（每次运行不同，夹具零硬编码） */
function randomPassword(): string {
  return `Pw-${Math.random().toString(36).slice(2, 12)}-A1`
}

/** 建一个测试库（create 后即处于解锁态），返回路径与口令 */
async function createTestVault(path = '/mock-vaults/demo-vault'): Promise<{
  path: string
  name: string
  password: string
}> {
  const password = randomPassword()
  const { summary } = await invoke('vault.create', { path, name: '测试库', password })
  expect(summary.isUnlocked).toBe(true)
  return { path, name: '测试库', password }
}

beforeEach(() => {
  resetMockState()
})

describe('bridge 通道', () => {
  it('无 window.webkit 时自动启用 Mock 模式', () => {
    expect(getBridgeMode()).toBe('mock')
  })

  it('__vlCallback / __vlEvent 全局回调已挂载', () => {
    expect(typeof window.__vlCallback).toBe('function')
    expect(typeof window.__vlEvent).toBe('function')
  })
})

describe('严格两步双认证', () => {
  it('未通过 auth.step1 直接调 vault.unlock 被拒', async () => {
    const vault = await createTestVault()
    await invoke('vault.lock')
    await expect(
      invoke('vault.unlock', { path: vault.path, password: vault.password, step1Token: 'no-such-token' }),
    ).rejects.toMatchObject({ code: 'step1TokenInvalid' })
  })

  it('伪造 token 调 vault.unlock 被拒', async () => {
    const vault = await createTestVault()
    await invoke('vault.lock')
    await expect(
      invoke('vault.unlock', { path: vault.path, password: vault.password, step1Token: 'forged-token-123' }),
    ).rejects.toMatchObject({ code: 'step1TokenInvalid' })
  })

  it('auth.step1 拿到 token 后解锁成功，且解锁态写入 app.getState', async () => {
    const vault = await createTestVault()
    await invoke('vault.lock')

    const { token, method } = await invoke('auth.step1', { reason: '测试' })
    expect(typeof token).toBe('string')
    expect(method).toBe('touchID')

    const result = await invoke('vault.unlock', { path: vault.path, password: vault.password, step1Token: token })
    expect(result.summary.isUnlocked).toBe(true)
    expect(result.summary.name).toBe(vault.name)

    const state = await invoke('app.getState')
    expect(state.isUnlocked).toBe(true)
    expect(state.summary?.path).toBe(vault.path)
  })

  it('step1Token 一次性：解锁成功后同一 token 不可二次复用', async () => {
    const vault = await createTestVault()
    await invoke('vault.lock')

    const { token } = await invoke('auth.step1')
    await invoke('vault.unlock', { path: vault.path, password: vault.password, step1Token: token })
    await invoke('vault.lock')

    // 复用已消费的 token：即使密码正确也必须被拒
    await expect(
      invoke('vault.unlock', { path: vault.path, password: vault.password, step1Token: token }),
    ).rejects.toMatchObject({ code: 'step1TokenInvalid' })
  })

  it('token 超过 120 秒过期后失效', async () => {
    const vault = await createTestVault()
    await invoke('vault.lock')

    vi.useFakeTimers()
    try {
      const now = Date.now()
      vi.setSystemTime(now)
      const { token } = await invoke('auth.step1')
      vi.setSystemTime(now + 120_500) // 前进 120.5 秒
      await expect(
        invoke('vault.unlock', { path: vault.path, password: vault.password, step1Token: token }),
      ).rejects.toMatchObject({ code: 'step1TokenInvalid' })
    } finally {
      vi.useRealTimers()
    }
  })

  it('密码错误时报 invalidPassword，且 token 已随本次提交消费', async () => {
    const vault = await createTestVault()
    await invoke('vault.lock')

    const { token } = await invoke('auth.step1')
    await expect(
      invoke('vault.unlock', { path: vault.path, password: '错误口令', step1Token: token }),
    ).rejects.toMatchObject({ code: 'invalidPassword' })
    // 密码错误后 token 已被消费：改正密码重试也必须先重新过第一关
    await expect(
      invoke('vault.unlock', { path: vault.path, password: vault.password, step1Token: token }),
    ).rejects.toMatchObject({ code: 'step1TokenInvalid' })
  })

  it('解锁不存在的路径报 vaultNotFound', async () => {
    const { token } = await invoke('auth.step1')
    await expect(
      invoke('vault.unlock', { path: '/mock-vaults/不存在', password: randomPassword(), step1Token: token }),
    ).rejects.toMatchObject({ code: 'vaultNotFound' })
  })

  it('vault.create 在已存在路径上重复创建报 vaultAlreadyExists', async () => {
    await createTestVault()
    await invoke('vault.lock')
    await expect(
      invoke('vault.create', { path: '/mock-vaults/demo-vault', name: '重复库', password: randomPassword() }),
    ).rejects.toMatchObject({ code: 'vaultAlreadyExists' })
  })
})

describe('目录 / 条目 CRUD 与上锁清空', () => {
  it('未解锁时 vault.getIndex 报 vaultLocked', async () => {
    await createTestVault()
    await invoke('vault.lock')
    await expect(invoke('vault.getIndex')).rejects.toMatchObject({ code: 'vaultLocked' })
  })

  it('folder.create 建目录并出现在索引中', async () => {
    await createTestVault()
    const { folder, index } = await invoke('folder.create', { name: '照片' })
    expect(folder.name).toBe('照片')
    expect(folder.parentId).toBeNull()
    expect(index.folders).toHaveLength(1)

    // 嵌套子目录
    const child = await invoke('folder.create', { name: '2026', parentId: folder.id })
    expect(child.folder.parentId).toBe(folder.id)
    expect((await invoke('vault.getIndex')).folders).toHaveLength(2)
  })

  it('folder.rename 与 folder.delete 生效，且删除级联清理子孙目录与条目', async () => {
    await createTestVault()
    const { folder } = await invoke('folder.create', { name: '相册' })
    const { folder: child } = await invoke('folder.create', { name: '子相册', parentId: folder.id })
    const imported = await invoke('item.importPaths', {
      paths: ['/tmp/照片1.png', '/tmp/照片2.jpg'],
      folderId: child.id,
    })
    expect(imported.imported).toBe(2)

    const renamed = await invoke('folder.rename', { id: folder.id, newName: '相册归档' })
    expect(renamed.index.folders.find((f) => f.id === folder.id)?.name).toBe('相册归档')

    const afterDelete = await invoke('folder.delete', { id: folder.id })
    expect(afterDelete.index.folders).toHaveLength(0)
    expect(afterDelete.index.items).toHaveLength(0) // 子孙目录中的条目一并级联删除
  })

  it('item.importPaths / item.rename / item.delete 全链路', async () => {
    await createTestVault()
    const { imported, index } = await invoke('item.importPaths', {
      paths: ['/tmp/笔记.txt', '/tmp/说明.md', '/tmp/图.png'],
    })
    expect(imported).toBe(3)
    expect(index.items).toHaveLength(3)
    expect(index.items[0].name).toBe('笔记.txt')

    const target = index.items[0]
    const renamed = await invoke('item.rename', { id: target.id, newName: '日记.txt' })
    expect(renamed.index.items.find((it) => it.id === target.id)?.name).toBe('日记.txt')

    const moved = await invoke('item.move', { id: target.id, toFolderId: null })
    expect(moved.index.items.find((it) => it.id === target.id)?.folderId).toBeNull()

    const deleted = await invoke('item.delete', { id: target.id })
    expect(deleted.index.items).toHaveLength(2)
    await expect(invoke('item.readText', { id: target.id })).rejects.toMatchObject({ code: 'itemNotFound' })
  })

  it('item.readText 返回文本，二进制条目报 notUtf8Text', async () => {
    await createTestVault()
    const { index } = await invoke('item.importPaths', { paths: ['/tmp/a.txt', '/tmp/b.mp4'] })
    const textItem = index.items.find((it) => it.name === 'a.txt')!
    const binItem = index.items.find((it) => it.name === 'b.mp4')!

    const text = await invoke('item.readText', { id: textItem.id })
    expect(text.text).toContain('VaultLite Mock')
    expect(text.size).toBeGreaterThan(0)

    await expect(invoke('item.readText', { id: binItem.id })).rejects.toMatchObject({ code: 'notUtf8Text' })
  })

  it('mediaUrl：文本与图片条目返回 data: URL', async () => {
    await createTestVault()
    const { index } = await invoke('item.importPaths', { paths: ['/tmp/a.txt', '/tmp/p.png'] })
    for (const item of index.items) {
      expect(mediaUrl(item.id)).toMatch(/^data:/)
    }
  })

  it('vault.lock 后状态全部清空：解锁态、token、再操作全部拒绝', async () => {
    const vault = await createTestVault()
    const { folder } = await invoke('folder.create', { name: '目录' })
    const staleToken = (await invoke('auth.step1')).token

    let lockedReason = ''
    const off = on('locked', (detail) => {
      lockedReason = detail.reason
    })
    const lockResult = await invoke('vault.lock')
    expect(lockResult.ok).toBe(true)

    // locked 事件广播
    expect(lockedReason).toBe('manual')
    off()

    // 解锁态清空
    const state = await invoke('app.getState')
    expect(state.isUnlocked).toBe(false)
    expect(state.summary).toBeNull()

    // 全部 token 作废（上锁前签发的也一并失效）
    await expect(
      invoke('vault.unlock', { path: vault.path, password: vault.password, step1Token: staleToken }),
    ).rejects.toMatchObject({ code: 'step1TokenInvalid' })
    await expect(invoke('vault.getIndex')).rejects.toMatchObject({ code: 'vaultLocked' })
    await expect(invoke('folder.rename', { id: folder.id, newName: '改名' })).rejects.toMatchObject({
      code: 'vaultLocked',
    })
  })

  it('locked 事件可通过 on 订阅并取消', async () => {
    await createTestVault()
    const reasons: string[] = []
    const off = on('locked', (detail) => reasons.push(detail.reason))
    await invoke('vault.lock')
    off()
    await invoke('vault.lock') // 取消订阅后不再收到
    expect(reasons).toEqual(['manual'])
  })

  it('vault.pickDirectory：默认返回路径，注入 null 模拟用户取消', async () => {
    const picked = await invoke('vault.pickDirectory', { mode: 'create' })
    expect(picked?.path).toBe('/mock-vaults/demo-vault')

    setMockPickDirectoryResult(null)
    const cancelled = await invoke('vault.pickDirectory', { mode: 'open' })
    expect(cancelled).toBeNull()
  })

  it('app.updateConfig 修改自动上锁分钟数', async () => {
    const updated = await invoke('app.updateConfig', { autoLockMinutes: 15 })
    expect(updated.autoLockMinutes).toBe(15)
    const state = await invoke('app.getState')
    expect(state.config.autoLockMinutes).toBe(15)
  })

  it('未知方法报 unknownMethod', async () => {
    // 类型上不存在的 method，通过 as any 绕过编译检查验证运行时防护
    await expect(invoke('vault.notExist' as never, {} as never)).rejects.toMatchObject({
      code: 'unknownMethod',
    })
  })

  it('BridgeRpcError 携带 code 与 message', async () => {
    await createTestVault()
    await invoke('vault.lock')
    const error = await invoke('vault.getIndex').catch((e: unknown) => e)
    expect(error).toBeInstanceOf(BridgeRpcError)
    expect((error as BridgeRpcError).code).toBe('vaultLocked')
    expect((error as BridgeRpcError).message).toContain('锁定')
  })
})
