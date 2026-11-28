#!/bin/bash
# Builds PopChat.app (Apple Silicon, release) into ./build and signs it.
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
# Sign with the local "PopChat Local Signing" certificate when it exists. Its designated requirement
# (bundle id + certificate) stays the same across rebuilds, so the keychain's "Always Allow" for
# WebKit's WebCrypto key and macOS privacy grants persist. Without it, fall back to ad-hoc signing,
# which makes the keychain ask again after every build. See README for creating the certificate.
IDENTITY="PopChat Local Signing"
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$IDENTITY\""; then
  codesign --force --sign "$IDENTITY" --entitlements Resources/PopChat.entitlements "$APP"
else
  codesign --force --sign - --entitlements Resources/PopChat.entitlements \
    -r='designated => identifier "app.popchat.PopChat"' "$APP"
fi
echo "Built $APP"
