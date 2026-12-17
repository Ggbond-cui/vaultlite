// SettingsModal — 安全设置与修改主密码弹窗
// 偏好保存走 app.updateConfig；改密走 vault.changePassword（旧密码校验 + 新密码≥8 位 + 二次确认）。

import { BridgeRpcError, invoke } from '../bridge'
import { el, must } from '../lib/dom'
import type { AppConfig } from '../types'

export interface SettingsModalOptions {
  /** 弹窗挂载父级（工作区根节点，销毁工作区时一并移除） */
  container: HTMLElement
  config: AppConfig
  /** 偏好保存成功回调（用于调用方同步本地状态 / Toast） */
  onConfigSaved?: (config: AppConfig) => void
}

/** 自动锁定选项（分钟，0 = 关闭） */
const AUTO_LOCK_OPTIONS: Array<{ value: number; label: string }> = [
  { value: 1, label: '1 分钟' },
  { value: 3, label: '3 分钟' },
  { value: 5, label: '5 分钟' },
  { value: 15, label: '15 分钟' },
  { value: 30, label: '30 分钟' },
  { value: 0, label: '关闭' },
]

export function openSettingsModal(options: SettingsModalOptions): void {
  const { container, config, onConfigSaved } = options

  const overlay = el('div', 'modal-overlay')
  overlay.dataset.testid = 'settings-modal'
  overlay.innerHTML = `
    <div class="modal-card" role="dialog" aria-modal="true" aria-label="安全设置">
      <header class="modal-head">
        <h2 class="modal-title">安全设置</h2>
        <button type="button" class="modal-close" data-testid="btn-close-settings" aria-label="关闭设置">✕</button>
      </header>
      <section class="modal-section">
        <h3 class="block-title">安全偏好</h3>
        <label class="form-row">
          <span>无操作自动锁定</span>
          <select class="input input-select" data-testid="autolock-select"></select>
        </label>
        <label class="switch-row">
          <input type="checkbox" data-testid="blur-toggle" />
          <span>切到后台时模糊界面（防偷窥）</span>
        </label>
        <div class="field-row">
          <button type="button" class="btn btn-primary btn-small" data-testid="btn-save-config">保存偏好</button>
          <span class="status-tip" data-testid="config-status" hidden></span>
        </div>
      </section>
      <section class="modal-section">
        <h3 class="block-title">修改主密码</h3>
        <input class="input" type="password" data-testid="old-password"
               placeholder="当前主密码" autocomplete="current-password" />
        <input class="input" type="password" data-testid="new-password"
               placeholder="新主密码（至少 8 位）" autocomplete="new-password" />
        <input class="input" type="password" data-testid="confirm-password"
               placeholder="确认新主密码" autocomplete="new-password" />
        <div class="field-row">
          <button type="button" class="btn btn-small" data-testid="btn-change-password">修改主密码</button>
          <span class="status-tip" data-testid="password-status" hidden></span>
        </div>
      </section>
    </div>
  `
  container.appendChild(overlay)

  const closeBtn = must<HTMLButtonElement>(overlay, '[data-testid=btn-close-settings]')
  const selectEl = must<HTMLSelectElement>(overlay, '[data-testid=autolock-select]')
  const blurToggle = must<HTMLInputElement>(overlay, '[data-testid=blur-toggle]')
  const saveBtn = must<HTMLButtonElement>(overlay, '[data-testid=btn-save-config]')
  const configStatus = must<HTMLSpanElement>(overlay, '[data-testid=config-status]')
  const oldInput = must<HTMLInputElement>(overlay, '[data-testid=old-password]')
  const newInput = must<HTMLInputElement>(overlay, '[data-testid=new-password]')
  const confirmInput = must<HTMLInputElement>(overlay, '[data-testid=confirm-password]')
  const changeBtn = must<HTMLButtonElement>(overlay, '[data-testid=btn-change-password]')
  const passwordStatus = must<HTMLSpanElement>(overlay, '[data-testid=password-status]')

  // 自动锁定选项填充并回显当前值
  for (const entry of AUTO_LOCK_OPTIONS) {
    const option = el('option')
    option.value = String(entry.value)
    option.textContent = entry.label
    if (config.autoLockMinutes === entry.value) option.selected = true
    selectEl.appendChild(option)
  }
  blurToggle.checked = config.blurOnResignActive

  function onKeydown(event: KeyboardEvent): void {
    if (event.key === 'Escape') close()
  }
  function close(): void {
    document.removeEventListener('keydown', onKeydown)
    overlay.remove()
  }
  document.addEventListener('keydown', onKeydown)
  overlay.addEventListener('click', (event) => {
    if (event.target === overlay) close()
  })
  closeBtn.addEventListener('click', close)

  function showStatus(tip: HTMLElement, message: string, ok: boolean): void {
    tip.textContent = message
    tip.classList.toggle('is-ok', ok)
    tip.classList.toggle('is-error', !ok)
    tip.hidden = false
    window.setTimeout(() => {
      tip.hidden = true
    }, 2600)
  }

  saveBtn.addEventListener('click', () => {
    void (async () => {
      saveBtn.disabled = true
      try {
        const updated = await invoke('app.updateConfig', {
          autoLockMinutes: Number(selectEl.value),
          blurOnResignActive: blurToggle.checked,
        })
        onConfigSaved?.(updated)
        showStatus(configStatus, '安全偏好已保存 ✔', true)
      } catch (error) {
        showStatus(configStatus, error instanceof BridgeRpcError ? error.message : '保存失败，请重试', false)
      } finally {
        saveBtn.disabled = false
      }
    })()
  })

  changeBtn.addEventListener('click', () => {
    const oldPassword = oldInput.value
    const newPassword = newInput.value
    if (!oldPassword) {
      showStatus(passwordStatus, '请输入当前主密码', false)
      return
    }
    if (newPassword.length < 8) {
      showStatus(passwordStatus, '新主密码至少需要 8 位', false)
      return
    }
    if (newPassword !== confirmInput.value) {
      showStatus(passwordStatus, '两次输入的新密码不一致', false)
      return
    }
    void (async () => {
      changeBtn.disabled = true
      try {
        await invoke('vault.changePassword', { oldPassword, newPassword })
        oldInput.value = ''
        newInput.value = ''
        confirmInput.value = ''
        showStatus(passwordStatus, '主密码已更新 ✔', true)
      } catch (error) {
        const message =
          error instanceof BridgeRpcError
            ? error.code === 'invalidPassword'
              ? '当前主密码不正确'
              : error.message
            : '修改失败，请重试'
        showStatus(passwordStatus, message, false)
      } finally {
        changeBtn.disabled = false
      }
    })()
  })
}
