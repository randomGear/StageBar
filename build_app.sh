#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="StageBar"
BUNDLE_ID="com.stagebar.app"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
CACHE_DIR="/tmp/stagebar-module-cache"
SDK_PATH="$(xcrun --show-sdk-path)"

mkdir -p "$CACHE_DIR" "$DIST_DIR"

echo "==> Packaging $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

echo "==> Compiling $APP_NAME (arm64 release)..."
TMPDIR=/tmp CLANG_MODULE_CACHE_PATH="$CACHE_DIR" swiftc \
  -O \
  -parse-as-library \
  -target arm64-apple-macosx14.0 \
  -sdk "$SDK_PATH" \
  -module-cache-path "$CACHE_DIR" \
  -framework AppKit \
  -framework SwiftUI \
  -framework ApplicationServices \
  -framework Carbon \
  -framework Combine \
  -framework CryptoKit \
  -framework ServiceManagement \
  -framework ScreenCaptureKit \
  -framework Network \
  -framework ImageIO \
  -framework Security \
  -lsqlite3 \
  -o "$APP_BUNDLE/Contents/MacOS/$APP_NAME" \
  "$ROOT_DIR"/Sources/StageBar/*.swift \
  "$ROOT_DIR"/Sources/StageBar/Views/*.swift

chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

if [[ -f "$ROOT_DIR/assets/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/assets/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi
if [[ -f "$ROOT_DIR/assets/MenuBarIcon.png" ]]; then
  cp "$ROOT_DIR/assets/MenuBarIcon.png" "$APP_BUNDLE/Contents/Resources/MenuBarIcon.png"
fi
for mascot_asset in "$ROOT_DIR"/assets/Mascot*.png; do
  if [[ -f "$mascot_asset" ]]; then
    cp "$mascot_asset" "$APP_BUNDLE/Contents/Resources/"
  fi
done

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.10.0</string>
    <key>CFBundleVersion</key>
    <string>18</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAccessibilityUsageDescription</key>
    <string>StageBar 在开启「同桌面伪全屏模式」时需要辅助功能权限，用于自动退出系统全屏并将窗口铺满当前桌面。</string>
</dict>
</plist>
EOF

# ── 签名身份 ──────────────────────────────────────────────────────────────
# 优先级：环境变量 STAGEBAR_SIGN_IDENTITY > 钥匙串里可用的「StageBar Dev Signer」> ad-hoc（-）。
# ad-hoc 签名每次重新编译后指定要求都会变，辅助功能 / 屏幕录制等授权会被系统重置；
# 固定自签名证书的指定要求保持不变，覆盖安装后权限得以保留（见 scripts/setup_signing_cert.sh）。
SIGN_IDENTITY="${STAGEBAR_SIGN_IDENTITY:-}"
SIGN_IDENTITY_SOURCE="STAGEBAR_SIGN_IDENTITY"
if [[ -z "$SIGN_IDENTITY" ]]; then
  # `-v` 只列出「受信任且可用于代码签名」的身份；证书没设代码签名信任时不会命中
  if security find-identity -v -p codesigning 2>/dev/null | grep -q '"StageBar Dev Signer"'; then
    SIGN_IDENTITY="StageBar Dev Signer"
    SIGN_IDENTITY_SOURCE="login keychain"
  fi
fi

if [[ -n "$SIGN_IDENTITY" && "$SIGN_IDENTITY" != "-" ]]; then
  echo "==> Signing $APP_BUNDLE..."
  echo "    identity: $SIGN_IDENTITY (from $SIGN_IDENTITY_SOURCE)"
  # 身份不可用时直接失败，绝不悄悄退回 ad-hoc：那会让 Release 的签名身份悄悄变化，更新后权限全部丢失
  if ! codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"; then
    echo "error: 无法使用签名身份「${SIGN_IDENTITY}」完成签名。" >&2
    echo "       请确认证书已导入钥匙串、私钥可用且已信任用于代码签名" >&2
    echo "       （运行 scripts/setup_signing_cert.sh 重新配置），" >&2
    echo "       或显式改用 ad-hoc 签名：STAGEBAR_SIGN_IDENTITY=- ./build_app.sh" >&2
    exit 1
  fi
else
  echo "==> Ad-hoc signing $APP_BUNDLE..."
  codesign --force --deep --sign - "$APP_BUNDLE"
  echo ""
  echo "==> [提示] 本次使用 ad-hoc 签名：每次重新编译后签名身份都会变化，"
  echo "           覆盖安装 / 应用内更新后，辅助功能、屏幕录制等权限需要重新授予。"
  echo "           运行 scripts/setup_signing_cert.sh 配置固定自签名证书「StageBar Dev Signer」，"
  echo "           之后 build_app.sh 会自动检测并使用它（也可用 STAGEBAR_SIGN_IDENTITY 指定其它身份）。"
  echo ""
fi

echo "==> Verifying signature..."
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Done! App bundle ready at:"
echo "    $APP_BUNDLE"
