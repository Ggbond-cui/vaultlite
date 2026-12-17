# VaultLite

本地优先的 macOS 加密媒体库：纯 Swift 原生端（零第三方依赖）+ Web 前端，密钥与明文永不离开本机。

## 定位

一台完全离线的私人保险箱。照片、视频、文档拖进去即加密落盘（`.vlt` 格式），打开时在内存中解密预览，全程不产生任何明文临时文件，也不访问网络。

## 加密与双认证设计

- **AES-256-GCM 分块加密**：文件按 1 MiB 分块逐块加解密，磁盘上只存密文；大视频 / 音频通过 `vaultmedia://` 自定义协议按需读取随机区间（HTTP 206）流式解密播放，零落盘。
- **PBKDF2-HMAC-SHA256 600k 迭代**：主密码派生密钥，盐随机生成，主密码本身永不存储、永不外出。
- **严格双认证解锁**：
  - 第一关：Touch ID / 系统密码（LocalAuthentication），通过后签发 **120 秒一次性 step1Token**；
  - 第二关：输入主密码才能提交解锁，token 消费即作废、过期作废；
  - 未过第一关时，主密码输入框与解锁按钮始终禁用。
- **防偷窥与自动锁定**：切后台毛玻璃遮罩、无操作自动锁定，上锁即清空工作区与预览器（暂停媒体并撤销 src）。

## 构建与安装

前置要求：macOS 13+、Xcode Command Line Tools（swiftc）、Node.js 18+。

```bash
# 安装前端依赖并构建 .app（产出 build/VaultLite.app，通用二进制 arm64 + x86_64）
cd web && npm install && cd ..
./scripts/build_app.sh

# 启动 / 安装
open "build/VaultLite.app"
cp -R "build/VaultLite.app" /Applications/
```

## 测试

```bash
# 提交前门禁：隐私扫描（禁硬编码密钥与个人路径）+ LICENSE + TS 类型 + 单测 + Swift 联合 typecheck
./scripts/precommit_check.sh

# 真机 E2E（真实 Chrome 跑完整解锁与工作区流程，console error / pageerror 必须为 0）
cd web && npm run test:e2e
```

## 目录结构

```
native/   Swift 原生端（AppKit + WebKit + CryptoKit，7 个源文件）
web/      TypeScript 前端（Vite + Vitest + Playwright，浏览器 Mock 通道与原生语义严格一致）
scripts/  build_app.sh 构建打包 / precommit_check.sh 提交前门禁
build/    构建产物（VaultLite.app）
```
