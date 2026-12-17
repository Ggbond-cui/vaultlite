#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "🔍 [1/4] 隐私与敏感信息扫描..."
SCAN_TARGETS=("native" "web/src" "web/e2e" "web/playwright.config.ts" "scripts/build_app.sh" "README.md" "AGENTS.md")
SECRET_PATTERN='(sk-[A-Za-z0-9]{20,}|ghp_[A-Za-z0-9]{20,}|gho_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY|/Users/[a-zA-Z0-9._-]+/)'
if grep -rnE "$SECRET_PATTERN" "${SCAN_TARGETS[@]}" --exclude="precommit_check.sh" 2>/dev/null; then
  echo "❌ 拦截：检测到疑似密钥、私钥或本机绝对路径，请清理后再提交！"
  exit 1
fi
echo "   ✓ 未发现密钥或个人路径泄漏"

echo "📜 [2/4] 开源合规性检查..."
if [ ! -f "$ROOT/LICENSE" ]; then
  echo "❌ 拦截：根目录缺少 LICENSE 文件！"
  exit 1
fi
echo "   ✓ LICENSE 合规检查通过"

echo "📘 [3/4] Web 前端类型检查与单元测试..."
(cd "$ROOT/web" && npx tsc --noEmit)
echo "   ✓ TypeScript 类型检查通过"
(cd "$ROOT/web" && npm test)
echo "   ✓ 单元测试全部通过"

echo "🦅 [4/4] Swift 原生层联合语法校验..."
if command -v swiftc >/dev/null 2>&1; then
  MIN_MACOS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$ROOT/native/Info.plist" 2>/dev/null || echo '13.0')"
  SWIFT_SOURCES=("$ROOT"/native/Sources/VaultLite/*.swift)
  swiftc -typecheck -parse-as-library \
    -target "arm64-apple-macos${MIN_MACOS}" \
    -framework AppKit \
    -framework WebKit \
    -framework Foundation \
    -framework CryptoKit \
    -framework UniformTypeIdentifiers \
    -framework LocalAuthentication \
    -framework ImageIO \
    -framework CoreGraphics \
    "${SWIFT_SOURCES[@]}"
  echo "   ✓ Swift 语法检查通过 (7 个源文件联合 typecheck, macOS ${MIN_MACOS}+)"
else
  echo "   ⚠ 非 macOS 环境，跳过 swiftc 检查"
fi

echo "✅ 全部提交前检查通过！"
