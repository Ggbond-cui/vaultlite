// DOM 快捷工具：元素创建与按选择器断言查找（找不到即抛错，尽早暴露模板问题）

export function el<K extends keyof HTMLElementTagNameMap>(tag: K, className?: string): HTMLElementTagNameMap[K] {
  const node = document.createElement(tag)
  if (className) node.className = className
  return node
}

export function must<T extends Element>(root: ParentNode, selector: string): T {
  const found = root.querySelector(selector)
  if (!found) throw new Error(`未找到元素：${selector}`)
  return found as T
}
