#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Applications}"
APP_DIR="$INSTALL_DIR/BloodCast.app"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$LAUNCH_AGENTS_DIR/com.bloodcast.launcher.plist"
ENABLE_LAUNCH_AGENT=1
OPEN_NOW=1

for arg in "$@"; do
  case "$arg" in
    --no-launch-agent) ENABLE_LAUNCH_AGENT=0 ;;
    --no-open) OPEN_NOW=0 ;;
    --help|-h)
      echo "Usage: ./install-app.sh [--no-launch-agent] [--no-open]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

bash "$ROOT_DIR/build.sh"

mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$ROOT_DIR/blood/bloodcast" "$APP_DIR/Contents/MacOS/bloodcast"
chmod 755 "$APP_DIR/Contents/MacOS/bloodcast"

ICONSET_DIR="$(mktemp -d)/BloodCast.iconset"
mkdir -p "$ICONSET_DIR"
swift - "$ICONSET_DIR" <<'SWIFT'
import AppKit

let outDir = CommandLine.arguments[1]
let sizes: [(String, CGFloat)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in sizes {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(px),
        pixelsHigh: Int(px),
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

    let rect = NSRect(x: 0, y: 0, width: px, height: px)
    let inset = px * 0.08
    let card = rect.insetBy(dx: inset, dy: inset)
    let corner = card.width * 0.23
    let bg = NSBezierPath(roundedRect: card, xRadius: corner, yRadius: corner)
    let grad = NSGradient(colors: [
        NSColor(srgbRed: 46/255, green: 14/255, blue: 18/255, alpha: 1.0),
        NSColor(srgbRed: 18/255, green: 8/255, blue: 10/255, alpha: 1.0),
    ])!
    grad.draw(in: bg, angle: -90)

    NSColor(srgbRed: 224/255, green: 68/255, blue: 82/255, alpha: 0.55).setStroke()
    bg.lineWidth = max(1.0, px * 0.018)
    bg.stroke()

    let cx = px * 0.5
    let topY = px * 0.78
    let botY = px * 0.22
    let midY = px * 0.41
    let rx = px * 0.21
    let drop = NSBezierPath()
    drop.move(to: NSPoint(x: cx, y: topY))
    drop.curve(to: NSPoint(x: cx + rx, y: midY), controlPoint1: NSPoint(x: cx + rx * 0.42, y: px * 0.62), controlPoint2: NSPoint(x: cx + rx, y: px * 0.52))
    drop.curve(to: NSPoint(x: cx, y: botY), controlPoint1: NSPoint(x: cx + rx, y: botY + px * 0.04), controlPoint2: NSPoint(x: cx + rx * 0.52, y: botY))
    drop.curve(to: NSPoint(x: cx - rx, y: midY), controlPoint1: NSPoint(x: cx - rx * 0.52, y: botY), controlPoint2: NSPoint(x: cx - rx, y: botY + px * 0.04))
    drop.curve(to: NSPoint(x: cx, y: topY), controlPoint1: NSPoint(x: cx - rx, y: px * 0.52), controlPoint2: NSPoint(x: cx - rx * 0.42, y: px * 0.62))
    drop.close()

    let dgrad = NSGradient(colors: [
        NSColor(srgbRed: 238/255, green: 84/255, blue: 98/255, alpha: 1.0),
        NSColor(srgbRed: 174/255, green: 30/255, blue: 44/255, alpha: 1.0),
    ])!
    dgrad.draw(in: drop, angle: -90)

    let glint = NSBezierPath(ovalIn: NSRect(x: cx - rx * 0.48, y: midY + px * 0.02, width: px * 0.075, height: px * 0.14))
    NSColor(srgbRed: 1.0, green: 0.85, blue: 0.87, alpha: 0.32).setFill()
    glint.fill()

    NSGraphicsContext.restoreGraphicsState()
    let data = rep.representation(using: .png, properties: [:])!
    try data.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(name))
}
SWIFT
iconutil -c icns "$ICONSET_DIR" -o "$APP_DIR/Contents/Resources/BloodCast.icns"
rm -rf "$(dirname "$ICONSET_DIR")"

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>BloodCast</string>
    <key>CFBundleDisplayName</key>
    <string>BloodCast</string>
    <key>CFBundleIdentifier</key>
    <string>com.bloodcast.launcher</string>
    <key>CFBundleExecutable</key>
    <string>bloodcast</string>
    <key>CFBundleIconFile</key>
    <string>BloodCast</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - --identifier com.bloodcast.launcher "$APP_DIR" 2>/dev/null

if [[ "$ENABLE_LAUNCH_AGENT" == "1" ]]; then
  mkdir -p "$LAUNCH_AGENTS_DIR" "$HOME/Library/Logs"
  cat > "$PLIST_PATH" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.bloodcast.launcher</string>
    <key>ProgramArguments</key>
    <array>
        <string>$APP_DIR/Contents/MacOS/bloodcast</string>
        <string>--ui</string>
        <string>--background</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$HOME/Library/Logs/bloodcast.log</string>
    <key>StandardErrorPath</key>
    <string>$HOME/Library/Logs/bloodcast.log</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$HOME</string>
    </dict>
</dict>
</plist>
PLIST
  launchctl bootout "gui/$(id -u)/com.bloodcast.launcher" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    launchctl print "gui/$(id -u)/com.bloodcast.launcher" >/dev/null 2>&1 || break
    sleep 0.2
  done
  launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"
  launchctl kickstart -k "gui/$(id -u)/com.bloodcast.launcher"
elif [[ "$OPEN_NOW" == "1" ]]; then
  open "$APP_DIR"
fi

echo "Installed $APP_DIR"
