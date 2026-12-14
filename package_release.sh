#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="StageBar"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"

VERSION="${1:-}"
if [[ -z "$VERSION" ]]; then
  PLIST_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || echo "0.10.0")
  VERSION="v${PLIST_VER}"
fi

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "==> $APP_BUNDLE not found, running build_app.sh first..."
  "$ROOT_DIR/build_app.sh"
fi

ZIP_NAME="${APP_NAME}-${VERSION}-macos-arm64.zip"
DMG_NAME="${APP_NAME}-${VERSION}-macos-arm64.dmg"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"
DMG_PATH="$DIST_DIR/$DMG_NAME"
SUMS_PATH="$DIST_DIR/SHA256SUMS.txt"

echo "==> Creating ZIP archive: $ZIP_NAME..."
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "==> Creating DMG installer: $DMG_NAME..."
STAGE_DIR="$(mktemp -d /tmp/stagebar-dmg.XXXXXX)"
trap 'rm -rf "$STAGE_DIR"' EXIT

cp -R "$APP_BUNDLE" "$STAGE_DIR/$APP_NAME.app"
ln -s /Applications "$STAGE_DIR/Applications"

rm -f "$DMG_PATH"
hdiutil create \
  -volname "$APP_NAME $VERSION" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

echo "==> Generating SHA256SUMS.txt..."
(
  cd "$DIST_DIR"
  shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > "$SUMS_PATH"
)

echo "==> Release artifacts ready:"
ls -lh "$DMG_PATH" "$ZIP_PATH" "$SUMS_PATH"
cat "$SUMS_PATH"
