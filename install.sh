#!/bin/bash
set -euo pipefail

REPO="randomGear/StageBar"
APP_NAME="StageBar"
INSTALL_DIR="/Applications"
TARGET_APP="$INSTALL_DIR/$APP_NAME.app"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: StageBar only supports macOS."
  exit 1
fi

if [[ "$(uname -m)" != "arm64" ]]; then
  echo "Warning: Prebuilt packages target Apple Silicon (arm64). On Intel Macs, please build from source."
fi

VERSION="${1:-}"
if [[ -z "$VERSION" ]]; then
  echo "==> Fetching latest release version from github.com/$REPO..."
  VERSION="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" \
    | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
    | head -n 1)"
fi

if [[ -z "$VERSION" ]]; then
  echo "Error: Could not determine latest release version."
  exit 1
fi

ZIP_NAME="${APP_NAME}-${VERSION}-macos-arm64.zip"
BASE_URL="https://github.com/$REPO/releases/download/$VERSION"
TMP_DIR="$(mktemp -d /tmp/stagebar-install.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> Downloading $ZIP_NAME ($VERSION)..."
curl -fL --progress-bar "$BASE_URL/$ZIP_NAME" -o "$TMP_DIR/$ZIP_NAME"

if curl -fsSL "$BASE_URL/SHA256SUMS.txt" -o "$TMP_DIR/SHA256SUMS.txt" 2>/dev/null; then
  echo "==> Verifying SHA-256 checksum..."
  EXPECTED="$(grep "  $ZIP_NAME\$" "$TMP_DIR/SHA256SUMS.txt" | awk '{print $1}' || true)"
  if [[ -n "$EXPECTED" ]]; then
    ACTUAL="$(shasum -a 256 "$TMP_DIR/$ZIP_NAME" | awk '{print $1}')"
    if [[ "$EXPECTED" != "$ACTUAL" ]]; then
      echo "Error: Checksum mismatch! Expected $EXPECTED, got $ACTUAL"
      exit 1
    fi
    echo "    Checksum OK ($ACTUAL)"
  fi
fi

echo "==> Extracting $APP_NAME.app..."
ditto -x -k "$TMP_DIR/$ZIP_NAME" "$TMP_DIR/extracted"

if [[ ! -d "$TMP_DIR/extracted/$APP_NAME.app" ]]; then
  echo "Error: $APP_NAME.app not found inside archive."
  exit 1
fi

echo "==> Stopping existing $APP_NAME (if running)..."
killall "$APP_NAME" 2>/dev/null || true
sleep 0.4

echo "==> Installing to $TARGET_APP..."
if [[ -w "$INSTALL_DIR" ]]; then
  rm -rf "$TARGET_APP"
  cp -R "$TMP_DIR/extracted/$APP_NAME.app" "$TARGET_APP"
else
  sudo rm -rf "$TARGET_APP"
  sudo cp -R "$TMP_DIR/extracted/$APP_NAME.app" "$TARGET_APP"
fi

echo "==> Clearing Gatekeeper quarantine flag..."
xattr -cr "$TARGET_APP" 2>/dev/null || true

echo "==> Launching $APP_NAME..."
open "$TARGET_APP"

echo ""
echo "✓ StageBar $VERSION installed at $TARGET_APP"
echo "  Tip: To enable automatic window fitting (non-overlap), allow StageBar in:"
echo "  System Settings -> Privacy & Security -> Accessibility"
