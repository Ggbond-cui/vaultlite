import { defineConfig } from 'vitest/config'

// WKWebView 通过 loadFileURL 直接加载 dist/index.html（非 http 服务），
// 资源引用必须是相对路径，否则 file:// 协议下会整包 404
export default defineConfig({
  base: './',
  test: {
    environment: 'jsdom',
    include: ['src/**/__tests__/**/*.test.ts'],
  },
})
