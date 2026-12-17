import { defineConfig } from '@playwright/test'

// 真机 E2E：channel 'chrome' 使用本机真实 Chrome（对齐 MarkLite 约定，
// 避免缺 chromium_headless_shell）；webServer 由 Vite 起 dev 站点。
export default defineConfig({
  testDir: './e2e',
  timeout: 60_000,
  retries: 0,
  workers: 1,
  reporter: [['list']],
  use: {
    channel: 'chrome',
    baseURL: 'http://localhost:4173',
    headless: true,
    trace: 'off',
  },
  webServer: {
    command: 'npx vite --port 4173 --strictPort',
    url: 'http://localhost:4173',
    reuseExistingServer: true,
    timeout: 60_000,
  },
})
