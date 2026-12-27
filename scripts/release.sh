#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-$(grep -oE 'current = "[0-9]+\.[0-9]+\.[0-9]+"' "$ROOT_DIR/Sources/MacSCPCore/Version.swift" | cut -d'"' -f2)}"
ARCH="$(uname -m)"
DIST_DIR="${MACSCP_DIST_DIR:-$ROOT_DIR/dist}"
RELEASE_DIR="$DIST_DIR/release"
APP_BUNDLE="$DIST_DIR/MacSCP.app"

DMG_NAME="MacSCP-${VERSION}-${ARCH}.dmg"
PKG_NAME="MacSCP-${VERSION}-${ARCH}.pkg"
ZIP_NAME="MacSCP-${VERSION}-${ARCH}.zip"

echo "==> Building MacSCP v${VERSION} (${ARCH})..."
MACSCP_DIST_DIR="$DIST_DIR" "$ROOT_DIR/scripts/build_app.sh" release

# Ensure Info.plist version matches release version
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION}" "$APP_BUNDLE/Contents/Info.plist"

if [ -n "${DEVELOPER_ID_APP:-}" ]; then
    echo "==> Signing MacSCP.app with Developer ID Application (${DEVELOPER_ID_APP})..."
    codesign --force --deep --options runtime --timestamp --sign "$DEVELOPER_ID_APP" "$APP_BUNDLE"
else
    codesign --force --deep --sign - "$APP_BUNDLE"
fi

rm -rf "$RELEASE_DIR"
mkdir -p "$RELEASE_DIR"

# 1. ZIP archive (for in-app self-updater & install.sh)
echo "==> Packaging ${ZIP_NAME}..."
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$RELEASE_DIR/$ZIP_NAME"

# 2. Drag-and-Drop DMG installer with Applications symlink
echo "==> Packaging ${DMG_NAME}..."
DMG_STAGING="/tmp/MacSCP-dmg-staging"
rm -rf "$DMG_STAGING"
mkdir -p "$DMG_STAGING"
cp -R "$APP_BUNDLE" "$DMG_STAGING/MacSCP.app"
ln -s /Applications "$DMG_STAGING/Applications"

hdiutil create \
    -volname "MacSCP ${VERSION}" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDZO \
    "$RELEASE_DIR/$DMG_NAME"
rm -rf "$DMG_STAGING"

# 3. Native macOS .pkg installer (installs/upgrades directly to /Applications/MacSCP.app)
echo "==> Packaging ${PKG_NAME}..."
PKG_ROOT="/tmp/MacSCP-pkg-root"
rm -rf "$PKG_ROOT"
mkdir -p "$PKG_ROOT"
cp -R "$APP_BUNDLE" "$PKG_ROOT/MacSCP.app"
if [ -n "${DEVELOPER_ID_INSTALLER:-}" ]; then
    pkgbuild \
        --root "$PKG_ROOT" \
        --install-location /Applications \
        --identifier "com.cpfaffinger.MacSCP" \
        --version "$VERSION" \
        --sign "$DEVELOPER_ID_INSTALLER" \
        "$RELEASE_DIR/$PKG_NAME"
else
    pkgbuild \
        --root "$PKG_ROOT" \
        --install-location /Applications \
        --identifier "com.cpfaffinger.MacSCP" \
        --version "$VERSION" \
        "$RELEASE_DIR/$PKG_NAME"
fi
rm -rf "$PKG_ROOT"

if [ -n "${DEVELOPER_ID_APP:-}" ]; then
    echo "==> Signing ${DMG_NAME}..."
    codesign --force --timestamp --sign "$DEVELOPER_ID_APP" "$RELEASE_DIR/$DMG_NAME"
fi

# 4. SHA-256 Checksums
echo "==> Generating SHA256SUMS.txt..."
(
    cd "$RELEASE_DIR"
    shasum -a 256 "$DMG_NAME" "$PKG_NAME" "$ZIP_NAME" > SHA256SUMS.txt
)

echo "==> Release artifacts created in $RELEASE_DIR:"
ls -lh "$RELEASE_DIR"
cat "$RELEASE_DIR/SHA256SUMS.txt"
