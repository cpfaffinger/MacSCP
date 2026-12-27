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
cp "$ROOT_DIR/Resources/PrivacyInfo.xcprivacy" "$APP_BUNDLE/Contents/Resources/PrivacyInfo.xcprivacy"

# Generate vector AppIcon.icns directly using CoreGraphics + CoreText (no iconutil dependency)
cat > /tmp/macscp_gen_icon.swift << 'SWIFT'
import Foundation
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

let outICNS = CommandLine.arguments[1]
let entries: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("icp6", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024),
    ("ic11", 32),
    ("ic12", 64),
    ("ic13", 256),
    ("ic14", 512)
]

let cs = CGColorSpace(name: CGColorSpace.sRGB)!
var pngCache: [Int: Data] = [:]

func renderPNG(px: Int) -> Data {
    if let cached = pngCache[px] { return cached }
    let w = CGFloat(px)
    let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: px * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    let inset = w * 0.08
    let bgRect = CGRect(x: inset, y: inset, width: w - inset * 2, height: w - inset * 2)
    let bgPath = CGPath(roundedRect: bgRect, cornerWidth: w * 0.21, cornerHeight: w * 0.21, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let colors = [
        CGColor(colorSpace: cs, components: [0.10, 0.36, 0.74, 1.0])!,
        CGColor(colorSpace: cs, components: [0.05, 0.14, 0.34, 1.0])!
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: w), end: CGPoint(x: 0, y: 0), options: [])
    }
    ctx.restoreGState()

    let paneInset = w * 0.17
    let gap = w * 0.04
    let paneW = (w - paneInset * 2 - gap) / 2
    let paneH = w * 0.38
    let paneY = w * 0.44
    ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22)
    ctx.addPath(CGPath(roundedRect: CGRect(x: paneInset, y: paneY, width: paneW, height: paneH), cornerWidth: w * 0.04, cornerHeight: w * 0.04, transform: nil))
    ctx.addPath(CGPath(roundedRect: CGRect(x: paneInset + paneW + gap, y: paneY, width: paneW, height: paneH), cornerWidth: w * 0.04, cornerHeight: w * 0.04, transform: nil))
    ctx.fillPath()

    let termRect = CGRect(x: paneInset, y: w * 0.16, width: w - paneInset * 2, height: w * 0.23)
    ctx.setFillColor(red: 0.04, green: 0.08, blue: 0.14, alpha: 0.90)
    ctx.addPath(CGPath(roundedRect: termRect, cornerWidth: w * 0.04, cornerHeight: w * 0.04, transform: nil))
    ctx.fillPath()

    if px >= 32 {
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, w * 0.14, nil)
        let textColor = CGColor(colorSpace: cs, components: [0.35, 0.95, 0.55, 1.0])!
        let attrStr = CFAttributedStringCreate(
            nil,
            ">_ SCP" as CFString,
            [kCTFontAttributeName: font, kCTForegroundColorAttributeName: textColor] as CFDictionary
        )!
        let line = CTLineCreateWithAttributedString(attrStr)
        ctx.textPosition = CGPoint(x: paneInset + w * 0.06, y: w * 0.22)
        CTLineDraw(line, ctx)
    }

    let cgImg = ctx.makeImage()!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImg, nil)
    CGImageDestinationFinalize(dest)
    let result = data as Data
    pngCache[px] = result
    return result
}

var body = Data()
for (tag, px) in entries {
    let png = renderPNG(px: px)
    body.append(contentsOf: tag.utf8)
    var chunkLen = UInt32(8 + png.count).bigEndian
    withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
    body.append(png)
}

var icns = Data("icns".utf8)
var totalLen = UInt32(8 + body.count).bigEndian
withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
icns.append(body)
try icns.write(to: URL(fileURLWithPath: outICNS))
SWIFT
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache swift -module-cache-path /tmp/swift-module-cache /tmp/macscp_gen_icon.swift "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -f /tmp/macscp_gen_icon.swift

echo "==> Ad-hoc signing $APP_BUNDLE..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "==> Done! Launch with:"
echo "    open \"$APP_BUNDLE\""
