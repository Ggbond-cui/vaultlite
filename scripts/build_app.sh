#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/build/VaultLite.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"
MIN_MACOS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$ROOT/native/Info.plist" 2>/dev/null || echo '13.0')"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "[1/3] 构建 Web 前端资源..."
(cd "$ROOT/web" && npm run build)

echo "[2/3] 编译 macOS 原生 Swift 通用二进制 (arm64 + x86_64, macOS ${MIN_MACOS}+)..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR/web"

SWIFT_SOURCES=("$ROOT"/native/Sources/VaultLite/*.swift)

for ARCH in arm64 x86_64; do
  swiftc -O -parse-as-library \
    -target "${ARCH}-apple-macos${MIN_MACOS}" \
    -framework AppKit \
    -framework WebKit \
    -framework Foundation \
    -framework CryptoKit \
    -framework UniformTypeIdentifiers \
    -framework LocalAuthentication \
    -framework ImageIO \
    -framework CoreGraphics \
    "${SWIFT_SOURCES[@]}" \
    -o "$TMP_DIR/VaultLite-${ARCH}"
done

lipo -create \
  "$TMP_DIR/VaultLite-arm64" \
  "$TMP_DIR/VaultLite-x86_64" \
  -output "$MACOS_DIR/VaultLite"

echo "[3/3] 打包 VaultLite.app..."
cp "$ROOT/native/Info.plist" "$CONTENTS/Info.plist"
if [ -f "$ROOT/native/Resources/AppIcon.icns" ]; then
  cp "$ROOT/native/Resources/AppIcon.icns" "$RES_DIR/AppIcon.icns"
fi
cp -R "$ROOT/web/dist/." "$RES_DIR/web/"

# Ad-hoc 签名：让 Gatekeeper / LaunchServices 顺利放行本地构建
codesign --force --deep --sign - "$APP_DIR"

ARCHS="$(lipo -archs "$MACOS_DIR/VaultLite")"
SIZE=$(du -sh "$APP_DIR" | awk '{print $1}')
echo "✅ 构建完成：$APP_DIR (架构: $ARCHS, 最低系统: macOS ${MIN_MACOS}+, 体积: $SIZE)"
echo "   启动命令：open \"$APP_DIR\""
echo "   安装到应用程序：cp -R \"$APP_DIR\" /Applications/"
