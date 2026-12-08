#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="OneWindow"
APP_BUNDLE="$ROOT_DIR/build/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"

echo "Compiling ${APP_NAME}..."
swiftc \
    -O \
    -target "$(uname -m)-apple-macos13.0" \
    -framework Cocoa \
    -framework ApplicationServices \
    -framework ServiceManagement \
    "$ROOT_DIR"/Sources/*.swift \
    -o "$MACOS_DIR/$APP_NAME"

SIGN_IDENTITY="-"
if security find-identity -p codesigning ~/Library/Keychains/login.keychain-db 2>/dev/null | grep -q "OneWindow Local Dev"; then
    SIGN_IDENTITY="OneWindow Local Dev"
fi

echo "Signing ${APP_BUNDLE} with '${SIGN_IDENTITY}'..."
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"

echo "Built: $APP_BUNDLE"

if [[ "${1:-}" == "--install" ]]; then
    DEST="/Applications/${APP_NAME}.app"
    echo "Installing to $DEST..."
    pkill -x "$APP_NAME" 2>/dev/null || true
    rm -rf "$DEST"
    cp -R "$APP_BUNDLE" "$DEST"
    echo "Installed: $DEST"
fi
