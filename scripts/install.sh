#!/usr/bin/env bash
set -euo pipefail

REPO="${MACSCP_REPO:-cpfaffinger/MacSCP}"
INSTALL_DIR="${MACSCP_INSTALL_DIR:-/Applications}"
APP_PATH="$INSTALL_DIR/MacSCP.app"
ARCH="$(uname -m)"

echo "==> Checking latest MacSCP release from github.com/${REPO}..."
RELEASE_JSON="$(curl -fsSL -H "Accept: application/vnd.github+json" "https://api.github.com/repos/${REPO}/releases/latest")"

TAG="$(printf '%s' "$RELEASE_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])')"
ZIP_URL="$(printf '%s' "$RELEASE_JSON" | python3 -c '
import json, sys
data = json.load(sys.stdin)
arch = sys.argv[1]
assets = data.get("assets", [])
for a in assets:
    if a["name"].endswith(f"-{arch}.zip"):
        print(a["browser_download_url"])
        sys.exit(0)
for a in assets:
    if a["name"].endswith(".zip"):
        print(a["browser_download_url"])
        sys.exit(0)
sys.exit(1)
' "$ARCH")"
SUMS_URL="$(printf '%s' "$RELEASE_JSON" | python3 -c '
import json, sys
for a in json.load(sys.stdin).get("assets", []):
    if a["name"] == "SHA256SUMS.txt":
        print(a["browser_download_url"])
        sys.exit(0)
print("")
')"

TMP_DIR="$(mktemp -d /tmp/macscp-install.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

ZIP_NAME="$(basename "$ZIP_URL")"
echo "==> Downloading ${ZIP_NAME} (${TAG})..."
curl -fL --progress-bar "$ZIP_URL" -o "$TMP_DIR/$ZIP_NAME"

if [ -n "$SUMS_URL" ]; then
    echo "==> Verifying SHA-256 checksum..."
    curl -fsSL "$SUMS_URL" -o "$TMP_DIR/SHA256SUMS.txt"
    EXPECTED="$(grep "$ZIP_NAME" "$TMP_DIR/SHA256SUMS.txt" | awk '{print $1}')"
    ACTUAL="$(shasum -a 256 "$TMP_DIR/$ZIP_NAME" | awk '{print $1}')"
    if [ -n "$EXPECTED" ] && [ "$EXPECTED" != "$ACTUAL" ]; then
        echo "Error: SHA-256 checksum mismatch! Expected $EXPECTED, got $ACTUAL" >&2
        exit 1
    fi
    echo "    SHA-256 verified: $ACTUAL"
fi

echo "==> Extracting MacSCP.app..."
ditto -xk "$TMP_DIR/$ZIP_NAME" "$TMP_DIR/extracted"

if pgrep -x "MacSCP" >/dev/null 2>&1; then
    echo "==> Closing running MacSCP instance..."
    osascript -e 'quit app "MacSCP"' 2>/dev/null || killall MacSCP 2>/dev/null || true
    sleep 1
fi

echo "==> Installing to ${APP_PATH}..."
if [ -w "$INSTALL_DIR" ]; then
    rm -rf "$APP_PATH"
    mv "$TMP_DIR/extracted/MacSCP.app" "$APP_PATH"
else
    sudo rm -rf "$APP_PATH"
    sudo mv "$TMP_DIR/extracted/MacSCP.app" "$APP_PATH"
fi

xattr -dr com.apple.quarantine "$APP_PATH" 2>/dev/null || true

echo "==> MacSCP ${TAG} installed successfully at ${APP_PATH}!"
echo "    Launch with: open \"${APP_PATH}\""
