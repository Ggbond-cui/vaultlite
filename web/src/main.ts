// VaultLite 前端入口 — 启动时拉取状态：未解锁渲染锁屏，已解锁挂载三栏工作区；
// 监听 locked（手动 / 自动上锁：先销毁工作区清空预览器，再回锁屏）与 privacyBlur 原生事件。

import './styles/main.css'
import { invoke, on } from './bridge'
import { renderLockScreen } from './views/LockScreen'
import type { WorkspaceHandle } from './views/WorkspaceView'
import { createWorkspaceView } from './views/WorkspaceView'
import type { VaultIndex, VaultSummary } from './types'

const root = document.querySelector<HTMLElement>('#app')
const blurOverlay = document.querySelector<HTMLElement>('#privacy-blur-overlay')
if (!root || !blurOverlay) throw new Error('index.html 缺少 #app 或 #privacy-blur-overlay 挂载点')

let workspace: WorkspaceHandle | null = null

/** 挂载三栏工作区（重复调用时先销毁旧实例，幂等）；const 箭头以保留 root 的非空窄化 */
const mountWorkspace = (summary: VaultSummary, index: VaultIndex): void => {
  unmountWorkspace()
  workspace = createWorkspaceView({ container: root, summary, index })
}

/** 上锁清场：清空预览器（暂停媒体并撤销 src）、解绑 filesDropped 监听并移除整棵 DOM */
function unmountWorkspace(): void {
  workspace?.destroy()
  workspace = null
}

/** 按当前状态渲染锁屏或工作区 */
const refresh = async (): Promise<void> => {
  const state = await invoke('app.getState')
  if (state.isUnlocked && state.summary) {
    try {
      const index = await invoke('vault.getIndex')
      mountWorkspace(state.summary, index)
      return
    } catch {
      // 拉取索引的瞬间被锁：回落锁屏
    }
  }
  unmountWorkspace()
  renderLockScreen({
    container: root,
    state,
    onUnlocked: (result) => mountWorkspace(result.summary, result.index),
  })
}

// 上锁广播（手动 / 自动锁定）：先清场再回锁屏
on('locked', () => {
  unmountWorkspace()
  void refresh()
})

// 失焦防偷窥：毛玻璃遮罩显隐
on('privacyBlur', (detail) => {
  blurOverlay.hidden = !detail.on
})

void refresh().catch((error: unknown) => {
  console.error('启动状态刷新失败', error)
})
