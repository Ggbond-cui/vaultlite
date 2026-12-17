// LockScreen — 解锁加密库 / 新建加密库 双标签锁屏
// 解锁严格两关：第一关系统认证（Touch ID / 系统密码，签发一次性 step1Token），
// 通过后第二关输入主密码才能提交 vault.unlock；未过第一关时第二关始终禁用。

import { BridgeRpcError, invoke } from '../bridge'
import type { AppState, BiometricInfo, VaultIndex, VaultSummary } from '../types'

/** step1Token 有效期（秒），与 Mock 后端 TTL 一致 */
const STEP1_TTL_SECONDS = 120

export interface LockScreenOptions {
  container: HTMLElement
  /** 启动时 app.getState 的结果 */
  state: AppState
  /** 解锁 / 新建成功（均进入已解锁态）后回调 */
  onUnlocked: (payload: { summary: VaultSummary; index: VaultIndex }) => void
}

function must<T extends Element>(root: ParentNode, selector: string): T {
  const el = root.querySelector(selector)
  if (!el) throw new Error(`LockScreen: 未找到元素 ${selector}`)
  return el as T
}

/** 第一关按钮文案：按生物识别能力降级为系统密码验证 */
function step1ButtonLabel(biometric: BiometricInfo): string {
  if (!biometric.available) return '系统密码验证'
  const labelByType: Record<string, string> = {
    touchID: 'Touch ID 指纹验证',
    faceID: '面容 ID 验证',
    opticID: 'Optic ID 验证',
  }
  return labelByType[biometric.biometryType] ?? '系统密码验证'
}

/** 密码强度：0 太短 / 1 偏弱 / 2 较强 / 3 极强 */
function passwordStrength(pwd: string): 0 | 1 | 2 | 3 {
  if (pwd.length < 8) return 0
  let classes = 0
  if (/[a-z]/.test(pwd)) classes += 1
  if (/[A-Z]/.test(pwd)) classes += 1
  if (/[0-9]/.test(pwd)) classes += 1
  if (/[^a-zA-Z0-9]/.test(pwd)) classes += 1
  if (pwd.length >= 12 && classes >= 3) return 3
  if (classes >= 2) return 2
  return 1
}

const STRENGTH_LABELS = ['太短', '偏弱', '较强', '极强'] as const

export function renderLockScreen(options: LockScreenOptions): void {
  const { container, state, onUnlocked } = options

  container.replaceChildren()
  const section = document.createElement('section')
  section.className = 'lock-screen'
  section.dataset.testid = 'lock-screen'
  section.innerHTML = `
    <header class="lock-brand">
      <div class="lock-logo" aria-hidden="true">
        <svg width="30" height="30" viewBox="0 0 24 24" fill="none">
          <path d="M12 2.5 20 5.5v5.7c0 4.9-3.3 8.6-8 10.3-4.7-1.7-8-5.4-8-10.3V5.5l8-3Z"
                stroke="currentColor" stroke-width="1.7" stroke-linejoin="round"/>
          <path d="M8.7 12.1l2.4 2.4 4.4-4.6" stroke="currentColor" stroke-width="1.9"
                stroke-linecap="round" stroke-linejoin="round"/>
        </svg>
      </div>
      <h1>VaultLite</h1>
      <p class="lock-subtitle">本地加密媒体库 · 密钥与明文永不离开本机</p>
    </header>
    <nav class="lock-tabs" role="tablist">
      <button type="button" class="lock-tab is-active" data-testid="tab-unlock" role="tab">解锁加密库</button>
      <button type="button" class="lock-tab" data-testid="tab-create" role="tab">新建加密库</button>
    </nav>
    <section class="lock-panel" data-testid="panel-unlock">
      <nav class="lock-steps" data-testid="lock-steps" aria-label="解锁步骤">
        <span class="lock-step is-active" data-testid="lock-step-1">1. 指纹验证</span>
        <span class="lock-step-arrow" aria-hidden="true">→</span>
        <span class="lock-step" data-testid="lock-step-2">2. 主密码</span>
      </nav>
      <div class="recent-block">
        <h2 class="block-title">最近使用</h2>
        <ul class="recent-list" data-testid="recent-list"></ul>
        <p class="recent-empty" data-testid="recent-empty" hidden>暂无使用记录</p>
      </div>
      <div class="field-row">
        <button type="button" class="btn" data-testid="pick-directory">选择本地目录</button>
        <span class="selected-path" data-testid="selected-path">未选择保险箱目录</span>
      </div>
      <div class="step1-block">
        <h2 class="block-title">第一关 · 系统认证</h2>
        <div class="field-row">
          <button type="button" class="btn btn-primary" data-testid="step1-button"></button>
        </div>
        <p class="hint" data-testid="step1-hint">先完成指纹验证，才能输入主密码</p>
      </div>
      <div class="step2-block" data-testid="step2-block" hidden>
        <h2 class="block-title">第二关 · 主密码</h2>
        <div class="step2-status">
          <span class="badge badge-ok" data-testid="step1-badge" hidden></span>
          <button type="button" class="link-btn" data-testid="btn-reverify">重新验证</button>
        </div>
        <input class="input" type="password" data-testid="password-input"
               placeholder="主密码" autocomplete="off" disabled />
        <button type="button" class="btn btn-primary btn-block" data-testid="unlock-button" disabled>
          解锁保险箱
        </button>
        <p class="error-message" data-testid="unlock-error" hidden></p>
      </div>
    </section>
    <section class="lock-panel" data-testid="panel-create" hidden>
      <div class="field-row">
        <button type="button" class="btn" data-testid="create-pick-directory">选择存放位置</button>
        <span class="selected-path" data-testid="create-selected-path">未选择存放位置</span>
      </div>
      <div class="create-block">
        <input class="input" type="text" data-testid="create-name"
               placeholder="库名称（如：个人媒体库）" autocomplete="off" />
        <p class="hint" data-testid="create-final-path" hidden></p>
        <input class="input" type="password" data-testid="create-password"
               placeholder="主密码（至少 8 位）" autocomplete="new-password" />
        <div class="strength-wrap">
          <div class="strength-bar" data-testid="create-password-strength">
            <i class="strength-fill" data-level="0"></i>
          </div>
          <span class="strength-label" data-testid="strength-label">强度：未设置</span>
        </div>
        <input class="input" type="password" data-testid="create-confirm"
               placeholder="确认主密码" autocomplete="new-password" />
        <button type="button" class="btn btn-primary btn-block" data-testid="create-button">
          创建加密库
        </button>
        <p class="error-message" data-testid="create-error" hidden></p>
      </div>
    </section>
  `
  container.appendChild(section)

  // ---------- DOM 引用 ----------
  const tabUnlockBtn = must<HTMLButtonElement>(section, '[data-testid=tab-unlock]')
  const tabCreateBtn = must<HTMLButtonElement>(section, '[data-testid=tab-create]')
  const panelUnlock = must<HTMLElement>(section, '[data-testid=panel-unlock]')
  const panelCreate = must<HTMLElement>(section, '[data-testid=panel-create]')

  const recentList = must<HTMLUListElement>(section, '[data-testid=recent-list]')
  const recentEmpty = must<HTMLParagraphElement>(section, '[data-testid=recent-empty]')
  const pickDirectoryBtn = must<HTMLButtonElement>(section, '[data-testid=pick-directory]')
  const selectedPathEl = must<HTMLSpanElement>(section, '[data-testid=selected-path]')
  const step1Btn = must<HTMLButtonElement>(section, '[data-testid=step1-button]')
  const step1Block = must<HTMLElement>(section, '[data-testid=panel-unlock] .step1-block')
  const step2Block = must<HTMLElement>(section, '[data-testid=step2-block]')
  const stepIndicator1 = must<HTMLElement>(section, '[data-testid=lock-step-1]')
  const stepIndicator2 = must<HTMLElement>(section, '[data-testid=lock-step-2]')
  const step1Badge = must<HTMLSpanElement>(section, '[data-testid=step1-badge]')
  const reverifyBtn = must<HTMLButtonElement>(section, '[data-testid=btn-reverify]')
  const step1Hint = must<HTMLParagraphElement>(section, '[data-testid=step1-hint]')
  const passwordInput = must<HTMLInputElement>(section, '[data-testid=password-input]')
  const unlockBtn = must<HTMLButtonElement>(section, '[data-testid=unlock-button]')
  const unlockError = must<HTMLParagraphElement>(section, '[data-testid=unlock-error]')

  const createPickBtn = must<HTMLButtonElement>(section, '[data-testid=create-pick-directory]')
  const createPathEl = must<HTMLSpanElement>(section, '[data-testid=create-selected-path]')
  const createNameInput = must<HTMLInputElement>(section, '[data-testid=create-name]')
  const createFinalPathEl = must<HTMLParagraphElement>(section, '[data-testid=create-final-path]')
  const createPasswordInput = must<HTMLInputElement>(section, '[data-testid=create-password]')
  const strengthFill = must<HTMLElement>(section, '[data-testid=create-password-strength] .strength-fill')
  const strengthLabel = must<HTMLSpanElement>(section, '[data-testid=strength-label]')
  const createConfirmInput = must<HTMLInputElement>(section, '[data-testid=create-confirm]')
  const createBtn = must<HTMLButtonElement>(section, '[data-testid=create-button]')
  const createError = must<HTMLParagraphElement>(section, '[data-testid=create-error]')

  // ---------- 状态 ----------
  // 默认选中上次使用的保险箱（最近列表首位），锁屏打开即可直接进入第一关验证
  let selectedPath: string | null = state.config.recentVaults[0]?.path ?? null
  let createPath: string | null = null
  let step1Token: string | null = null
  let step1ExpiresAt = 0
  let countdownTimer = 0
  /** 第二关淡出→切回第一关的延迟句柄（快速连续切步时防抖） */
  let stepSwapTimer = 0
  let busy = false

  /** 徽章用词按生物识别能力降级：Touch ID → 指纹验证，否则系统验证 */
  const authWord = state.biometric.available ? '指纹验证' : '系统验证'

  step1Btn.textContent = step1ButtonLabel(state.biometric)

  // ---------- 标签切换 ----------
  function activateTab(tab: 'unlock' | 'create'): void {
    const unlockActive = tab === 'unlock'
    tabUnlockBtn.classList.toggle('is-active', unlockActive)
    tabCreateBtn.classList.toggle('is-active', !unlockActive)
    panelUnlock.hidden = !unlockActive
    panelCreate.hidden = unlockActive
  }
  tabUnlockBtn.addEventListener('click', () => activateTab('unlock'))
  tabCreateBtn.addEventListener('click', () => activateTab('create'))

  // ---------- 最近列表 ----------
  function renderRecentList(): void {
    recentList.replaceChildren()
    for (const entry of state.config.recentVaults) {
      const li = document.createElement('li')
      const btn = document.createElement('button')
      btn.type = 'button'
      btn.className = 'recent-item' + (entry.path === selectedPath ? ' is-active' : '')
      btn.dataset.testid = 'recent-item'
      const nameSpan = document.createElement('span')
      nameSpan.className = 'recent-name'
      nameSpan.textContent = entry.name
      const pathSpan = document.createElement('span')
      pathSpan.className = 'recent-path'
      pathSpan.textContent = entry.path
      btn.append(nameSpan, pathSpan)
      btn.addEventListener('click', () => {
        selectedPath = entry.path
        updateSelectedPath()
        renderRecentList()
      })
      li.appendChild(btn)
      recentList.appendChild(li)
    }
    recentEmpty.hidden = state.config.recentVaults.length > 0
  }
  // 挂载初始化：高亮最近列表首位并回显已选路径（默认选中上次使用的保险箱）
  updateSelectedPath()
  renderRecentList()

  function updateSelectedPath(): void {
    selectedPathEl.textContent = selectedPath ?? '未选择保险箱目录'
  }

  pickDirectoryBtn.addEventListener('click', () => {
    void (async () => {
      pickDirectoryBtn.disabled = true
      try {
        const picked = await invoke('vault.pickDirectory', { mode: 'open' })
        if (picked) {
          selectedPath = picked.path
          updateSelectedPath()
          renderRecentList()
          clearUnlockError()
          if (picked.existingMeta == null) {
            // 选到未初始化目录：立即提示并预填「新建加密库」路径，切标签即可直接建库无需重选
            showUnlockError('该目录尚未初始化为加密库，请切到「新建加密库」初始化')
            createPath = picked.path
            createPathEl.textContent = picked.path
          }
        }
      } catch (error) {
        showUnlockError(error instanceof BridgeRpcError ? error.message : '选择目录失败')
      } finally {
        pickDirectoryBtn.disabled = false
      }
    })()
  })

  // ---------- 第一关：系统认证 ----------
  function updateStep1Ui(): void {
    const verified = step1Token !== null
    step1Badge.hidden = !verified
    passwordInput.disabled = !verified
    unlockBtn.disabled = !verified || busy
    step1Hint.textContent = verified ? '已通过系统认证，请输入主密码' : '先完成指纹验证，才能输入主密码'
  }

  /** 分步切换：第 1 步仅展示系统认证块；第 2 步平滑隐藏第一关、淡入滑入主密码块并自动聚焦 */
  function showStep(target: 1 | 2): void {
    window.clearTimeout(stepSwapTimer)
    stepIndicator1.classList.toggle('is-active', target === 1)
    stepIndicator1.classList.toggle('is-done', target === 2)
    stepIndicator2.classList.toggle('is-active', target === 2)
    if (target === 2) {
      step1Block.hidden = true
      step2Block.classList.remove('is-leaving')
      step2Block.hidden = false
      passwordInput.focus()
      return
    }
    if (!step2Block.hidden) {
      // 平滑切回：第二关先播淡出动效，落定后再真正隐藏并显示第一关
      step2Block.classList.add('is-leaving')
      stepSwapTimer = window.setTimeout(() => {
        step2Block.classList.remove('is-leaving')
        step2Block.hidden = true
        step1Block.hidden = false
      }, 160)
    } else {
      step1Block.hidden = false
    }
  }

  function stopCountdown(): void {
    if (countdownTimer !== 0) {
      window.clearInterval(countdownTimer)
      countdownTimer = 0
    }
  }

  function resetStep1(hint: string): void {
    stopCountdown()
    step1Token = null
    step1ExpiresAt = 0
    step1Hint.textContent = hint
    passwordInput.value = ''
    showStep(1)
    updateStep1Ui()
  }

  function startCountdown(): void {
    stopCountdown()
    const tick = (): void => {
      const remain = Math.ceil((step1ExpiresAt - Date.now()) / 1000)
      if (remain <= 0) {
        resetStep1('安全验证已过期，请重新完成指纹验证')
        return
      }
      step1Badge.textContent = `✔ 已通过${authWord} · 剩余 ${remain} 秒`
    }
    tick()
    countdownTimer = window.setInterval(tick, 1000)
  }

  step1Btn.addEventListener('click', () => {
    if (busy) return
    busy = true
    step1Btn.disabled = true
    clearUnlockError()
    void (async () => {
      try {
        const { token } = await invoke('auth.step1', { reason: '解锁 VaultLite 加密保险箱' })
        step1Token = token
        step1ExpiresAt = Date.now() + STEP1_TTL_SECONDS * 1000
        step1Hint.textContent = '已通过系统认证，请输入主密码'
        updateStep1Ui()
        showStep(2)
        startCountdown()
      } catch (error) {
        const message =
          error instanceof BridgeRpcError ? error.message : '系统认证失败或被取消，请重试'
        step1Hint.textContent = message
      } finally {
        busy = false
        step1Btn.disabled = false
        updateStep1Ui()
      }
    })()
  })

  // 「重新验证」：主动放弃令牌，平滑切回第 1 步重新走系统认证
  reverifyBtn.addEventListener('click', () => {
    if (busy) return
    resetStep1('已要求重新验证，请再次完成系统认证')
  })

  // ---------- 第二关：主密码解锁 ----------
  function showUnlockError(message: string): void {
    unlockError.textContent = message
    unlockError.hidden = false
  }
  function clearUnlockError(): void {
    unlockError.hidden = true
    unlockError.textContent = ''
  }

  function submitUnlock(): void {
    if (busy) return
    if (!selectedPath) {
      showUnlockError('请先选择要解锁的保险箱目录')
      return
    }
    if (!step1Token) {
      showUnlockError('请先完成第一关指纹验证')
      return
    }
    const password = passwordInput.value
    if (!password) {
      showUnlockError('请输入主密码')
      return
    }
    busy = true
    unlockBtn.disabled = true
    clearUnlockError()
    void (async () => {
      try {
        const result = await invoke('vault.unlock', {
          path: selectedPath!,
          password,
          step1Token: step1Token!,
        })
        stopCountdown()
        onUnlocked(result)
      } catch (error) {
        if (error instanceof BridgeRpcError) {
          if (error.code === 'step1TokenInvalid') {
            // 令牌过期 / 已消费：整关重置回第一关
            resetStep1('安全验证已过期，请重新完成指纹验证')
            showUnlockError('安全验证已过期，请重新完成指纹验证')
          } else if (error.code === 'invalidPassword') {
            showUnlockError('主密码不正确，请重试')
          } else if (error.code === 'vaultNotFound') {
            showUnlockError('指定位置不是有效的保险箱')
          } else {
            showUnlockError(error.message)
          }
        } else {
          showUnlockError('解锁失败，请重试')
        }
      } finally {
        busy = false
        updateStep1Ui()
      }
    })()
  }

  unlockBtn.addEventListener('click', submitUnlock)
  passwordInput.addEventListener('keydown', (event) => {
    if (event.key === 'Enter' && !unlockBtn.disabled) submitUnlock()
  })

  // ---------- 新建加密库 ----------
  function showCreateError(message: string): void {
    createError.textContent = message
    createError.hidden = false
  }

  /** 库名称清理：去掉首尾空格与斜杠，作为自动创建的专属子目录名 */
  function sanitizeVaultName(raw: string): string {
    return raw.trim().replace(/^\/+|\/+$/g, '')
  }

  /** 实时展示最终完整创建路径：<存放位置>/<清理后的库名> */
  function updateCreateFinalPath(): void {
    const sanitizedName = sanitizeVaultName(createNameInput.value)
    if (!createPath || !sanitizedName) {
      createFinalPathEl.hidden = true
      createFinalPathEl.textContent = ''
      return
    }
    createFinalPathEl.textContent = `将创建于：${createPath}/${sanitizedName}`
    createFinalPathEl.hidden = false
  }
  createNameInput.addEventListener('input', updateCreateFinalPath)

  createPickBtn.addEventListener('click', () => {
    void (async () => {
      createPickBtn.disabled = true
      try {
        const picked = await invoke('vault.pickDirectory', { mode: 'create' })
        if (picked) {
          createPath = picked.path
          createPathEl.textContent = picked.path
          createError.hidden = true
          updateCreateFinalPath()
        }
      } catch (error) {
        showCreateError(error instanceof BridgeRpcError ? error.message : '选择目录失败')
      } finally {
        createPickBtn.disabled = false
      }
    })()
  })

  createPasswordInput.addEventListener('input', () => {
    const level = passwordStrength(createPasswordInput.value)
    strengthFill.dataset.level = String(level)
    strengthLabel.textContent = createPasswordInput.value
      ? `强度：${STRENGTH_LABELS[level]}`
      : '强度：未设置'
  })

  createBtn.addEventListener('click', () => {
    if (busy) return
    if (!createPath) {
      showCreateError('请先选择存放位置')
      return
    }
    const name = sanitizeVaultName(createNameInput.value)
    if (!name) {
      showCreateError('请输入库名称')
      return
    }
    const password = createPasswordInput.value
    if (password.length < 8) {
      showCreateError('主密码至少需要 8 位')
      return
    }
    if (password !== createConfirmInput.value) {
      showCreateError('两次输入的密码不一致')
      return
    }
    busy = true
    createBtn.disabled = true
    createError.hidden = true
    void (async () => {
      try {
        // 后端在完整子目录路径 <存放位置>/<库名> 下自动创建加密库
        const result = await invoke('vault.create', { path: `${createPath}/${name}`, name, password })
        stopCountdown()
        onUnlocked(result)
      } catch (error) {
        if (error instanceof BridgeRpcError && error.code === 'vaultAlreadyExists') {
          showCreateError('该位置已存在加密库，请换个目录')
        } else {
          showCreateError(error instanceof BridgeRpcError ? error.message : '创建失败，请重试')
        }
      } finally {
        busy = false
        createBtn.disabled = false
      }
    })()
  })
}
