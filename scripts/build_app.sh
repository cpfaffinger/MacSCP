#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH_DIR="${MACSCP_SCRATCH_DIR:-/tmp/MacSCP-build}"
DIST_DIR="${MACSCP_DIST_DIR:-$ROOT_DIR/dist}"
APP_BUNDLE="$DIST_DIR/MacSCP.app"
CONFIG="${1:-release}"

echo "==> Building MacSCP ($CONFIG) using scratch dir $SCRATCH_DIR..."
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/tmp/swift-module-cache \
swift build \
    --build-system native \
    --configuration "$CONFIG" \
    --scratch-path "$SCRATCH_DIR" \
    --disable-sandbox

BIN_PATH="$SCRATCH_DIR/arm64-apple-macosx/$CONFIG/MacSCP"
if [ ! -f "$BIN_PATH" ]; then
    BIN_PATH="$(find "$SCRATCH_DIR" -maxdepth 4 -type f -name MacSCP -perm +111 | head -n 1)"
fi

if [ ! -f "$BIN_PATH" ]; then
    echo "Error: compiled MacSCP binary not found under $SCRATCH_DIR" >&2
    exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/MacSCP"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

# Generate clean vector AppIcon.icns using Swift + AppKit + iconutil
ICONSET_DIR="/tmp/MacSCP.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

swift - "$ICONSET_DIR" << 'SWIFT'
import AppKit
import Foundation

let outDir = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

for (px, filename) in sizes {
    let size = NSSize(width: px, height: px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let rect = NSRect(origin: .zero, size: size)
    let inset = CGFloat(px) * 0.08
    let bgRect = rect.insetBy(dx: inset, dy: inset)
    let radius = CGFloat(px) * 0.21
    let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: radius, yRadius: radius)

    let gradient = NSGradient(
        starting: NSColor(srgbRed: 0.10, green: 0.32, blue: 0.68, alpha: 1.0),
        ending: NSColor(srgbRed: 0.05, green: 0.14, blue: 0.34, alpha: 1.0)
    )!
    gradient.draw(in: bgPath, angle: -90)

    // Subtle Commander split-pane accent + terminal chevron
    NSColor.white.withAlphaComponent(0.18).setFill()
    let paneInset = CGFloat(px) * 0.17
    let paneW = (CGFloat(px) - paneInset * 2 - CGFloat(px) * 0.04) / 2
    let paneH = CGFloat(px) * 0.38
    let paneY = CGFloat(px) * 0.44
    NSBezierPath(roundedRect: NSRect(x: paneInset, y: paneY, width: paneW, height: paneH), xRadius: CGFloat(px) * 0.04, yRadius: CGFloat(px) * 0.04).fill()
    NSBezierPath(roundedRect: NSRect(x: paneInset + paneW + CGFloat(px) * 0.04, y: paneY, width: paneW, height: paneH), xRadius: CGFloat(px) * 0.04, yRadius: CGFloat(px) * 0.04).fill()

    // Terminal bar at bottom
    NSColor(srgbRed: 0.04, green: 0.08, blue: 0.14, alpha: 0.88).setFill()
    NSBezierPath(roundedRect: NSRect(x: paneInset, y: CGFloat(px) * 0.16, width: CGFloat(px) - paneInset * 2, height: CGFloat(px) * 0.23), xRadius: CGFloat(px) * 0.04, yRadius: CGFloat(px) * 0.04).fill()

    // Green terminal prompt ">_"
    let font = NSFont.monospacedSystemFont(ofSize: CGFloat(px) * 0.15, weight: .bold)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor(srgbRed: 0.35, green: 0.95, blue: 0.55, alpha: 1.0)
    ]
    let prompt = NSAttributedString(string: ">_ SCP", attributes: attrs)
    prompt.draw(at: NSPoint(x: paneInset + CGFloat(px) * 0.05, y: CGFloat(px) * 0.185))

    NSGraphicsContext.restoreGraphicsState()

    if let png = rep.representation(using: .png, properties: [:]) {
        try png.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(filename))
    }
}
SWIFT

if command -v iconutil >/dev/null 2>&1; then
    iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi
rm -rf "$ICONSET_DIR"

echo "==> Ad-hoc signing $APP_BUNDLE..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "==> Done! Launch with:"
echo "    open \"$APP_BUNDLE\""
