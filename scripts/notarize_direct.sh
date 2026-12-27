#!/usr/bin/env bash
set -euo pipefail

# Signs, notarizes, and staples MacSCP Direct Distribution releases (.dmg, .pkg, .zip)
# using your Apple Developer ID certificates so macOS Gatekeeper shows ZERO warnings.
#
# One-time setup (store notarization credentials in macOS Keychain):
#   xcrun notarytool store-credentials "MacSCP-Notary" \
#       --apple-id "your@email.com" \
#       --team-id "YOUR_TEAM_ID" \
#       --password "xxxx-xxxx-xxxx-xxxx"   # App-Specific Password from appleid.apple.com
#
# Run:
#   DEVELOPER_ID_APP="Developer ID Application: Your Name (TEAMID)" \
#   DEVELOPER_ID_INSTALLER="Developer ID Installer: Your Name (TEAMID)" \
#   NOTARY_PROFILE="MacSCP-Notary" \
#   ./scripts/notarize_direct.sh

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="$(grep -oE 'current = "[0-9]+\.[0-9]+\.[0-9]+"' "$ROOT_DIR/Sources/MacSCPCore/Version.swift" | cut -d'"' -f2)"
ARCH="$(uname -m)"
NOTARY_PROFILE="${NOTARY_PROFILE:-MacSCP-Notary}"

if [ -z "${DEVELOPER_ID_APP:-}" ] || [ -z "${DEVELOPER_ID_INSTALLER:-}" ]; then
    echo "Error: Please set DEVELOPER_ID_APP and DEVELOPER_ID_INSTALLER environment variables." >&2
    exit 1
fi

OUT_DIST="/tmp/MacSCP-notarized-${VERSION}"
MACSCP_DIST_DIR="$OUT_DIST" "$ROOT_DIR/scripts/release.sh" "$VERSION"

REL_DIR="$OUT_DIST/release"
DMG="$REL_DIR/MacSCP-${VERSION}-${ARCH}.dmg"
PKG="$REL_DIR/MacSCP-${VERSION}-${ARCH}.pkg"
ZIP="$REL_DIR/MacSCP-${VERSION}-${ARCH}.zip"

echo "==> Submitting DMG for Apple Notarization..."
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"

echo "==> Submitting PKG for Apple Notarization..."
xcrun notarytool submit "$PKG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$PKG"

echo "==> Submitting ZIP for Apple Notarization..."
xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait

echo "==> Regenerating SHA256SUMS.txt after stapling..."
(
    cd "$REL_DIR"
    shasum -a 256 "MacSCP-${VERSION}-${ARCH}.dmg" "MacSCP-${VERSION}-${ARCH}.pkg" "MacSCP-${VERSION}-${ARCH}.zip" > SHA256SUMS.txt
)

echo "==> Verifying Gatekeeper acceptance..."
spctl --assess --type open --context context:primary-signature -vv "$DMG" || true
spctl --assess --type install -vv "$PKG" || true

echo "==> Notarized release artifacts ready in $REL_DIR:"
ls -lh "$REL_DIR"
cat "$REL_DIR/SHA256SUMS.txt"
