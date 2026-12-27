#!/usr/bin/env bash
set -euo pipefail

# Builds a 100% Mac App Store compliant, sandboxed MacSCP.app bundle and .pkg installer
# ready for upload to App Store Connect via Apple Transporter or xcrun altool.
#
# Local sandbox verification (ad-hoc signed):
#   ./scripts/build_appstore.sh
#
# Production Mac App Store build & .pkg packaging:
#   APPLE_DISTRIBUTION_CERT="Apple Distribution: Your Name (TEAMID)" \
#   MAC_INSTALLER_CERT="3rd Party Mac Developer Installer: Your Name (TEAMID)" \
#   PROVISIONING_PROFILE="/path/to/MacSCP_AppStore.provisionprofile" \
#   ./scripts/build_appstore.sh

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="$(grep -oE 'current = "[0-9]+\.[0-9]+\.[0-9]+"' "$ROOT_DIR/Sources/MacSCPCore/Version.swift" | cut -d'"' -f2)"
SCRATCH_DIR="${MACSCP_APPSTORE_SCRATCH:-/tmp/MacSCP-build}"
OUT_DIR="${MACSCP_APPSTORE_OUT:-/tmp/MacSCP-appstore-dist}"
APP_BUNDLE="$OUT_DIR/MacSCP.app"
PKG_PATH="$OUT_DIR/MacSCP-${VERSION}-AppStore.pkg"
ENTITLEMENTS="$ROOT_DIR/Resources/MacSCP-AppStore.entitlements"

echo "==> Building MacSCP v${VERSION} for Mac App Store (-DAPP_STORE, Sandboxed)..."
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/tmp/swift-module-cache \
swift build \
    --build-system native \
    --configuration release \
    --scratch-path "$SCRATCH_DIR" \
    --disable-sandbox \
    -Xswiftc -DAPP_STORE

BIN_PATH="$SCRATCH_DIR/arm64-apple-macosx/release/MacSCP"
if [ ! -f "$BIN_PATH" ]; then
    BIN_PATH="$(find "$SCRATCH_DIR" -maxdepth 4 -type f -name MacSCP -perm +111 | head -n 1)"
fi
if [ ! -f "$BIN_PATH" ]; then
    echo "Error: compiled MacSCP App Store binary not found under $SCRATCH_DIR" >&2
    exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/MacSCP"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$ROOT_DIR/Resources/PrivacyInfo.xcprivacy" "$APP_BUNDLE/Contents/Resources/PrivacyInfo.xcprivacy"

if [ -n "${PROVISIONING_PROFILE:-}" ] && [ -f "$PROVISIONING_PROFILE" ]; then
    echo "==> Embedding Mac App Store provisioning profile..."
    cp "$PROVISIONING_PROFILE" "$APP_BUNDLE/Contents/embedded.provisionprofile"
fi

# Reuse AppIcon.icns from dist if present or generate it cleanly
if [ -f "$ROOT_DIR/dist/MacSCP.app/Contents/Resources/AppIcon.icns" ]; then
    cp "$ROOT_DIR/dist/MacSCP.app/Contents/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
else
    MACSCP_DIST_DIR="/tmp/MacSCP-icon-tmp" "$ROOT_DIR/scripts/build_app.sh" release >/dev/null
    cp "/tmp/MacSCP-icon-tmp/MacSCP.app/Contents/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
    rm -rf "/tmp/MacSCP-icon-tmp"
fi

if [ -n "${APPLE_DISTRIBUTION_CERT:-}" ]; then
    echo "==> Signing $APP_BUNDLE with Apple Distribution + App Sandbox entitlements..."
    codesign --force --deep --options runtime --timestamp \
        --entitlements "$ENTITLEMENTS" \
        --sign "$APPLE_DISTRIBUTION_CERT" \
        "$APP_BUNDLE"
else
    echo "==> Signing $APP_BUNDLE ad-hoc with App Sandbox entitlements (for local sandbox testing)..."
    codesign --force --deep \
        --entitlements "$ENTITLEMENTS" \
        --sign - \
        "$APP_BUNDLE"
fi

echo "==> Verifying code signature & sandbox entitlements..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
codesign -d --entitlements :- "$APP_BUNDLE" 2>/dev/null | grep -E "app-sandbox|network\.|bookmarks|user-selected" || true

if [ -n "${MAC_INSTALLER_CERT:-}" ]; then
    echo "==> Creating Mac App Store installer package: $PKG_PATH"
    productbuild \
        --component "$APP_BUNDLE" /Applications \
        --sign "$MAC_INSTALLER_CERT" \
        "$PKG_PATH"
    echo ""
    echo "==> Ready for App Store Connect! Upload using Apple Transporter or:"
    echo "    xcrun altool --upload-package \"$PKG_PATH\" --type macos --apple-id YOUR_APPLE_ID --password @keychain:AC_PASSWORD"
else
    echo ""
    echo "==> Sandboxed test bundle ready at: $APP_BUNDLE"
    echo "    Set APPLE_DISTRIBUTION_CERT, MAC_INSTALLER_CERT, and PROVISIONING_PROFILE to build the App Store .pkg."
fi
