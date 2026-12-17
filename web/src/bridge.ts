// VaultLite 桥接层 — 与 WebBridge.swift 1:1 的前端 RPC 通道
//
// 原生模式（WKWebView）：
//   发送  window.webkit.messageHandlers.vaultlite.postMessage({ id, method, params })
//   回包  window.__vlCallback(id, resultJson)   resultJson 为 JSON 文本，前端自行解析
//   事件  window.__vlEvent(name, detailJson)
// 浏览器 Mock 模式：
//   window.webkit.messageHandlers.vaultlite 不存在时自动启用 src/mock/backend.ts，
//   行为与原生语义严格一致，供 Vitest / Playwright 无头实测。

import type { EventMap, EventName, RpcMap, RpcMethod } from './types'
import {
  MockRpcFailure,
  handleMockRpc,
  mockMediaUrl,
  setMockEventSink,
} from './mock/backend'

export { resetMockState, setMockPickDirectoryResult } from './mock/backend'

/** RPC 统一错误（code + 人类可读 message），code 与 WebBridge.swift 的 bridgeError 映射一致 */
export class BridgeRpcError extends Error {
  readonly code: string
  constructor(code: string, message: string) {
    super(message)
    this.name = 'BridgeRpcError'
    this.code = code
  }
}

export type BridgeMode = 'native' | 'mock'

// ============ window 全局声明 ============

interface WebKitMessageHandler {
  postMessage(body: unknown): void
}

declare global {
  interface Window {
    webkit?: {
      messageHandlers: Record<string, WebKitMessageHandler>
    }
    __vlCallback?: (id: string, resultJson: string) => void
    __vlEvent?: (name: string, detailJson: string) => void
  }
}

// ============ 模式检测 ============

/** 每次调用实时检测：WKWebView 注入在页面加载前完成，浏览器/无头环境恒为 mock */
function detectMode(): BridgeMode {
  return window.webkit?.messageHandlers?.vaultlite ? 'native' : 'mock'
}

export function getBridgeMode(): BridgeMode {
  return detectMode()
}

// ============ 原生模式：pending 调用表 ============

interface PendingCall {
  resolve: (value: unknown) => void
  reject: (error: unknown) => void
}

const pending = new Map<string, PendingCall>()
let rpcSeq = 0

function invokeNative(method: string, params: Record<string, unknown>): Promise<unknown> {
  return new Promise((resolve, reject) => {
    rpcSeq += 1
    const id = `rpc-${rpcSeq}`
    pending.set(id, { resolve, reject })
    window.webkit!.messageHandlers.vaultlite.postMessage({ id, method, params })
  })
}

// ============ 事件订阅 ============

const listeners: { [K in EventName]: Set<(detail: EventMap[K]) => void> } = {
  locked: new Set(),
  privacyBlur: new Set(),
  filesDropped: new Set(),
}

/** 订阅原生事件，返回取消订阅函数 */
export function on<K extends EventName>(name: K, handler: (detail: EventMap[K]) => void): () => void {
  listeners[name].add(handler)
  return () => {
    listeners[name].delete(handler)
  }
}

function dispatchEvent<K extends EventName>(name: K, detail: EventMap[K]): void {
  for (const handler of [...listeners[name]]) handler(detail)
}

/** 事件统一入口：name 合法才分发（原生与 Mock 共用） */
function dispatchRawEvent(name: string, detail: unknown): void {
  if (name !== 'locked' && name !== 'privacyBlur' && name !== 'filesDropped') return
  dispatchEvent(name, detail as EventMap[EventName])
}

// ============ 全局回调挂载（原生端 evaluateJavaScript 调用）============

function installGlobals(): void {
  // 回包：resultJson 为 JSON 文本信封 { ok, data | error }
  window.__vlCallback = (id: string, resultJson: string): void => {
    const entry = pending.get(id)
    if (!entry) return
    pending.delete(id)
    let envelope: { ok: boolean; data?: unknown; error?: { code: string; message: string } }
    try {
      envelope = JSON.parse(resultJson) as typeof envelope
    } catch {
      entry.reject(new BridgeRpcError('internalError', '回包不是合法 JSON'))
      return
    }
    if (envelope.ok) entry.resolve(envelope.data ?? null)
    else {
      const err = envelope.error ?? { code: 'internalError', message: '未知错误' }
      entry.reject(new BridgeRpcError(err.code, err.message))
    }
  }
  // 事件：detailJson 为 JSON 文本
  window.__vlEvent = (name: string, detailJson: string): void => {
    try {
      dispatchRawEvent(name, JSON.parse(detailJson))
    } catch {
      // detail 解析失败时丢弃事件，不影响主流程
    }
  }
}

installGlobals()
setMockEventSink(dispatchRawEvent)

// ============ invoke：对外唯一 RPC 入口 ============

async function rawInvoke(method: string, params: Record<string, unknown>): Promise<unknown> {
  if (detectMode() === 'native') return invokeNative(method, params)
  try {
    return await handleMockRpc(method, params)
  } catch (error) {
    if (error instanceof MockRpcFailure) throw new BridgeRpcError(error.code, error.message)
    throw error
  }
}

export function invoke<K extends RpcMethod>(
  method: K,
  params: RpcMap[K]['params'],
): Promise<RpcMap[K]['result']>
export function invoke<K extends Exclude<RpcMethod, keyof NonVoidMethods>>(
  method: K,
): Promise<RpcMap[K]['result']>
export function invoke(method: string, params?: unknown): Promise<unknown> {
  return rawInvoke(method, (params ?? {}) as Record<string, unknown>)
}

/** 带参数的方法集合（用于重载签名收窄） */
type NonVoidMethods = {
  [K in RpcMethod]: RpcMap[K]['params'] extends void ? never : K
}[RpcMethod]

// ============ mediaUrl / thumbUrl ============

/**
 * 条目媒体播放地址：
 * - 原生模式返回 vaultmedia://blob/<itemId>，由 VaultSchemeHandler 分块流式解密（HTTP 206）；
 * - Mock 模式返回对应条目的 data: URL（文本/图片预览数据）。
 */
export function mediaUrl(itemId: string): string {
  if (detectMode() === 'native') return `vaultmedia://blob/${itemId}`
  return mockMediaUrl(itemId)
}

/**
 * 条目缩略图地址（列表小图 / 缩略图网格专用）：
 * - 原生模式返回 vaultmedia://thumb/<itemId>，由 VaultSchemeHandler 用 ImageIO
 *   在内存生成 ≤320px 轻量 JPEG（带 NSCache 缓存，上锁即清空）；
 * - Mock 模式与 mediaUrl 一致，返回对应条目的 data: URL。
 */
export function thumbUrl(itemId: string): string {
  if (detectMode() === 'native') return `vaultmedia://thumb/${itemId}`
  return mockMediaUrl(itemId)
}
