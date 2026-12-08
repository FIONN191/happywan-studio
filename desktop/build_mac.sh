#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
APP_NAME="Qianwen Multimodal Studio"
APP_BUNDLE="$DIST/$APP_NAME.app"
DMG_PATH="$DIST/Qianwen-Multimodal-Studio-macOS.dmg"
ICONSET="$ROOT/desktop/AppIcon.iconset"

rm -rf "$APP_BUNDLE" "$DMG_PATH" "$ICONSET"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources" "$ICONSET"

# Generate app icon PNGs and .icns using Swift CoreGraphics
swift - "$ICONSET" <<'SWIFT'
import Cocoa
let outDir = CommandLine.arguments[1]
let sizes = [16, 32, 64, 128, 256, 512, 1024]
func renderIcon(px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let rect = NSRect(x: 0, y: 0, width: s, height: s)
    let bgPath = NSBezierPath(roundedRect: rect.insetBy(dx: s * 0.04, dy: s * 0.04), xRadius: s * 0.22, yRadius: s * 0.22)
    NSColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 1).setFill()
    bgPath.fill()
    NSColor(red: 0.85, green: 1.0, blue: 0.0, alpha: 0.45).setStroke()
    bgPath.lineWidth = max(1.0, s * 0.025)
    bgPath.stroke()

    let pill = NSBezierPath(roundedRect: rect.insetBy(dx: s * 0.20, dy: s * 0.20), xRadius: s * 0.18, yRadius: s * 0.18)
    NSColor(red: 0.85, green: 1.0, blue: 0.0, alpha: 1).setFill()
    pill.fill()

    let para = NSMutableParagraphStyle()
    para.alignment = .center
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: s * 0.42, weight: .black),
        .foregroundColor: NSColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1),
        .paragraphStyle: para
    ]
    let str = NSString(string: "Q")
    let strSize = str.size(withAttributes: attrs)
    str.draw(in: NSRect(x: 0, y: (s - strSize.height) / 2 - s * 0.02, width: s, height: strSize.height), withAttributes: attrs)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for sz in sizes {
    let data = renderIcon(px: sz)
    if sz <= 512 { try! data.write(to: URL(fileURLWithPath: "\(outDir)/icon_\(sz)x\(sz).png")) }
    if sz >= 32 { let h = sz / 2; try! data.write(to: URL(fileURLWithPath: "\(outDir)/icon_\(h)x\(h)@2x.png")) }
}
SWIFT

iconutil -c icns "$ICONSET" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

cp "$ROOT/desktop/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$ROOT/public/index.html" "$APP_BUNDLE/Contents/Resources/index.html"
cp "$ROOT/public/qrcode.min.js" "$APP_BUNDLE/Contents/Resources/qrcode.min.js"

swiftc -O -target arm64-apple-macosx13.0 \
  "$ROOT/desktop/HappyWanStudio.swift" \
  -framework Cocoa -framework WebKit \
  -o "$APP_BUNDLE/Contents/MacOS/HappyWanStudio"

codesign --force --deep --sign - "$APP_BUNDLE"

STAGE="$DIST/dmg_stage"
rm -rf "$STAGE"
mkdir -p "$STAGE"
cp -R "$APP_BUNDLE" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG_PATH"
rm -rf "$STAGE"

ls -lh "$APP_BUNDLE/Contents/MacOS/HappyWanStudio" "$DMG_PATH"
echo "BUILD_OK: $APP_BUNDLE"
echo "DMG_OK: $DMG_PATH"
