#!/bin/zsh

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIGURATION="${1:-debug}"
APP_NAME="HoverShot"
EXECUTABLE_NAME="HoverShotMac"
BUNDLE_ID="app.hovershot.mac"
VERSION="0.3.1"
ICON_SCRIPT="$ROOT_DIR/scripts/generate-app-icon.swift"
cd "$ROOT_DIR"
SWIFT_BUILD_OPTIONS=()
if [[ "${HOVERSHOT_DISABLE_SWIFTPM_SANDBOX:-0}" == "1" ]]; then
  SWIFT_BUILD_OPTIONS+=(--disable-sandbox)
fi
if [[ -n "${HOVERSHOT_BUILD_SYSTEM:-}" ]]; then
  SWIFT_BUILD_OPTIONS+=(--build-system "$HOVERSHOT_BUILD_SYSTEM")
fi
swift build "${SWIFT_BUILD_OPTIONS[@]}" -c "$CONFIGURATION" >/dev/null
BUILD_DIR="$(swift build "${SWIFT_BUILD_OPTIONS[@]}" -c "$CONFIGURATION" --show-bin-path)"
EXECUTABLE_PATH="$BUILD_DIR/$EXECUTABLE_NAME"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
INFO_PLIST="$CONTENTS_DIR/Info.plist"
GENERATED_RESOURCES_DIR="$ROOT_DIR/.build/generated-resources"
ICON_PATH="$GENERATED_RESOURCES_DIR/${APP_NAME}.icns"
ICON_PREVIEW_PATH="$GENERATED_RESOURCES_DIR/${APP_NAME}-icon-preview.png"
SIGN_IDENTITY="${HOVERSHOT_CODESIGN_IDENTITY:--}"

if [[ ! -x "$EXECUTABLE_PATH" ]]; then
  echo "Expected executable not found at $EXECUTABLE_PATH" >&2
  exit 1
fi

mkdir -p "$APP_BUNDLE"
rm -rf "$CONTENTS_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$EXECUTABLE_PATH" "$MACOS_DIR/$EXECUTABLE_NAME"
chmod +x "$MACOS_DIR/$EXECUTABLE_NAME"
if [[ "$CONFIGURATION" == "release" ]]; then
  # The linker debug map embeds absolute checkout paths. Strip it before signing.
  strip -S "$MACOS_DIR/$EXECUTABLE_NAME"
fi

mkdir -p "$GENERATED_RESOURCES_DIR"
swift "$ICON_SCRIPT" "$ICON_PATH" "$ICON_PREVIEW_PATH"
cp "$ICON_PATH" "$RESOURCES_DIR/${APP_NAME}.icns"

cat > "$INFO_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleExecutable</key>
  <string>${EXECUTABLE_NAME}</string>
  <key>CFBundleIconFile</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>7</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>HoverShot records microphone audio when microphone capture is enabled during screen recording.</string>
  <key>NSScreenCaptureUsageDescription</key>
  <string>HoverShot captures screenshots and screen recordings so you can keep floating reference shots on screen.</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
PLIST

SIGN_OPTIONS=()
if [[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]]; then
  SIGN_OPTIONS=(--options runtime --timestamp)
fi
codesign --force "${SIGN_OPTIONS[@]}" --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "App signed ad hoc. Public notarization requires an explicit personal Developer ID Application identity."
fi

codesign --verify --deep --strict "$APP_BUNDLE"

echo "Built app bundle:"
echo "$APP_BUNDLE"
echo "Icon preview:"
echo "$ICON_PREVIEW_PATH"
