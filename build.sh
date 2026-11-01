#!/bin/bash
# Builds PopChat.app (Apple Silicon, release) into ./build and ad-hoc signs it.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release --arch arm64
APP=build/PopChat.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
BIN="$(swift build -c release --arch arm64 --show-bin-path)"
cp "$BIN/PopChat" "$APP/Contents/MacOS/PopChat"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp Resources/logos/chatgpt.png "$APP/Contents/Resources/quickchat-logo.png"
# Stable designated requirement (bundle id) so macOS privacy grants (microphone/camera) survive rebuilds.
# Note: without a Developer ID, the keychain still asks once per new build for WebKit's WebCrypto key.
codesign --force --sign - --entitlements Resources/PopChat.entitlements \
  -r='designated => identifier "app.popchat.PopChat"' "$APP"
echo "Built $APP"
