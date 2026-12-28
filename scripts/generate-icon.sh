#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT_ICNS="${ROOT}/Resources/AppIcon.icns"
SOURCE_PNG=""
KEEP_PNG=""

usage() {
  cat <<'EOF'
Usage: scripts/generate-icon.sh [options]

Generate macOS AppIcon.icns from either the built-in vector icon renderer
or a supplied 1024x1024 PNG image.

Options:
  --source <path>      Use an existing PNG (recommended 1024x1024) as source
  --output <path>      Output .icns path (default: Resources/AppIcon.icns)
  --save-png <path>    Also save the 1024x1024 master PNG to this path
  -h, --help           Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --source)
      SOURCE_PNG="${2:?--source requires a path}"
      shift 2
      ;;
    --output)
      OUTPUT_ICNS="${2:?--output requires a path}"
      shift 2
      ;;
    --save-png)
      KEEP_PNG="${2:?--save-png requires a path}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

MASTER_PNG="$TMP_DIR/AppIcon-1024.png"

if [ -n "$SOURCE_PNG" ]; then
  if [ ! -f "$SOURCE_PNG" ]; then
    echo "Error: source PNG not found: $SOURCE_PNG" >&2
    exit 1
  fi
  cp "$SOURCE_PNG" "$MASTER_PNG"
else
  echo "==> Rendering 1024x1024 BeanMic icon..."
  swift - "$MASTER_PNG" <<'SWIFT'
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Missing output path\n", stderr)
    exit(1)
}
let outPath = CommandLine.arguments[1]
let size = 1024
let cgSize = CGFloat(size)

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: size,
    pixelsHigh: size,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    fputs("Failed to create bitmap\n", stderr)
    exit(1)
}

NSGraphicsContext.saveGraphicsState()
guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
    fputs("Failed to create graphics context\n", stderr)
    exit(1)
}
NSGraphicsContext.current = nsCtx
let ctx = nsCtx.cgContext
ctx.setShouldAntialias(true)
ctx.setAllowsAntialiasing(true)
ctx.interpolationQuality = .high

// macOS HIG icon canvas: 824x824 squircle centered in 1024x1024 with subtle drop shadow
let inset: CGFloat = 100.0
let iconRect = CGRect(x: inset, y: inset, width: cgSize - inset * 2, height: cgSize - inset * 2)
let cornerRadius: CGFloat = 186.0

func squirclePath(in rect: CGRect, radius: CGFloat) -> CGPath {
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).cgPath
}

let basePath = squirclePath(in: iconRect, radius: cornerRadius)

// Soft macOS drop shadow
ctx.saveGState()
ctx.setShadow(
    offset: CGSize(width: 0, height: -18),
    blur: 36,
    color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42)
)
ctx.addPath(basePath)
ctx.setFillColor(CGColor(red: 0.08, green: 0.10, blue: 0.16, alpha: 1.0))
ctx.fillPath()
ctx.restoreGState()

// Clip to squircle for background & inner accents
ctx.saveGState()
ctx.addPath(basePath)
ctx.clip()

let colorSpace = CGColorSpaceCreateDeviceRGB()

// Deep obsidian-slate gradient background
let bgColors = [
    CGColor(red: 0.16, green: 0.20, blue: 0.30, alpha: 1.0), // top
    CGColor(red: 0.09, green: 0.11, blue: 0.18, alpha: 1.0), // mid
    CGColor(red: 0.05, green: 0.06, blue: 0.11, alpha: 1.0), // bottom
] as CFArray
if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: cgSize / 2, y: iconRect.maxY),
        end: CGPoint(x: cgSize / 2, y: iconRect.minY),
        options: []
    )
}

// Subtle cool-indigo ambient glow behind the center bean/mic
let glowColors = [
    CGColor(red: 0.30, green: 0.54, blue: 0.96, alpha: 0.24),
    CGColor(red: 0.20, green: 0.36, blue: 0.78, alpha: 0.08),
    CGColor(red: 0.05, green: 0.06, blue: 0.11, alpha: 0.0),
] as CFArray
if let glowGrad = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 0.55, 1.0]) {
    let center = CGPoint(x: cgSize * 0.5, y: cgSize * 0.52)
    ctx.drawRadialGradient(
        glowGrad,
        startCenter: center,
        startRadius: 20,
        endCenter: center,
        endRadius: 370,
        options: []
    )
}

// Subtle concentric "recording bean" disk ring
let discCenter = CGPoint(x: cgSize * 0.5, y: cgSize * 0.51)
let discRadius: CGFloat = 290
ctx.saveGState()
let discRect = CGRect(
    x: discCenter.x - discRadius,
    y: discCenter.y - discRadius,
    width: discRadius * 2,
    height: discRadius * 2
)
ctx.addEllipse(in: discRect)
ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.045))
ctx.fillPath()
ctx.addEllipse(in: discRect)
ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.10))
ctx.setLineWidth(3.0)
ctx.strokePath()
ctx.restoreGState()

// Symmetrical subtle audio waveform arcs flanking the microphone
func drawWaveArc(radius: CGFloat, alpha: CGFloat, lineWidth: CGFloat) {
    let arcCenter = CGPoint(x: cgSize * 0.5, y: cgSize * 0.56)
    ctx.saveGState()
    ctx.setStrokeColor(CGColor(red: 0.62, green: 0.80, blue: 1.0, alpha: alpha))
    ctx.setLineWidth(lineWidth)
    ctx.setLineCap(.round)
    // Right arc
    ctx.addArc(center: arcCenter, radius: radius, startAngle: -0.52, endAngle: 0.52, clockwise: false)
    ctx.strokePath()
    // Left arc
    ctx.addArc(center: arcCenter, radius: radius, startAngle: .pi - 0.52, endAngle: .pi + 0.52, clockwise: false)
    ctx.strokePath()
    ctx.restoreGState()
}

drawWaveArc(radius: 196, alpha: 0.34, lineWidth: 16)
drawWaveArc(radius: 252, alpha: 0.18, lineWidth: 14)

// Center microphone glyph (clean, bold white with soft depth)
ctx.saveGState()
ctx.setShadow(
    offset: CGSize(width: 0, height: -10),
    blur: 22,
    color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35)
)

// 1) Microphone capsule (pill)
let capWidth: CGFloat = 166
let capHeight: CGFloat = 264
let capRect = CGRect(
    x: cgSize * 0.5 - capWidth * 0.5,
    y: cgSize * 0.46,
    width: capWidth,
    height: capHeight
)
let capPath = NSBezierPath(roundedRect: capRect, xRadius: capWidth * 0.5, yRadius: capWidth * 0.5).cgPath

ctx.saveGState()
ctx.addPath(capPath)
ctx.clip()
let capColors = [
    CGColor(red: 1.00, green: 1.00, blue: 1.00, alpha: 1.0),
    CGColor(red: 0.88, green: 0.91, blue: 0.96, alpha: 1.0),
] as CFArray
if let capGrad = CGGradient(colorsSpace: colorSpace, colors: capColors, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(
        capGrad,
        start: CGPoint(x: capRect.midX, y: capRect.maxY),
        end: CGPoint(x: capRect.midX, y: capRect.minY),
        options: []
    )
}
ctx.restoreGState()

// Subtle grille lines on capsule for tactile mic detail
ctx.saveGState()
ctx.setStrokeColor(CGColor(red: 0.12, green: 0.16, blue: 0.26, alpha: 0.14))
ctx.setLineWidth(7.0)
ctx.setLineCap(.round)
for offset in [-26.0, 0.0, 26.0] as [CGFloat] {
    let y = capRect.midY + 24 + offset
    ctx.move(to: CGPoint(x: capRect.minX + 38, y: y))
    ctx.addLine(to: CGPoint(x: capRect.maxX - 38, y: y))
    ctx.strokePath()
}
ctx.restoreGState()

// 2) U-shaped cradle arc + stem + base (drawn in one transparency layer so joints are seamless)
let cradleStroke: CGFloat = 32.0
let cradleRadius: CGFloat = 132.0
let cradleCenter = CGPoint(x: cgSize * 0.5, y: capRect.minY + capWidth * 0.5)
let stemTop = cradleCenter.y - cradleRadius
let stemBottom = stemTop - 72

ctx.beginTransparencyLayer(auxiliaryInfo: nil)
ctx.setStrokeColor(CGColor(red: 0.96, green: 0.97, blue: 1.0, alpha: 1.0))
ctx.setLineWidth(cradleStroke)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)

let standPath = CGMutablePath()
standPath.addArc(
    center: cradleCenter,
    radius: cradleRadius,
    startAngle: .pi,
    endAngle: 0,
    clockwise: false
)
standPath.move(to: CGPoint(x: cgSize * 0.5, y: stemTop))
standPath.addLine(to: CGPoint(x: cgSize * 0.5, y: stemBottom))
standPath.move(to: CGPoint(x: cgSize * 0.5 - 78, y: stemBottom))
standPath.addLine(to: CGPoint(x: cgSize * 0.5 + 78, y: stemBottom))
ctx.addPath(standPath)
ctx.strokePath()
ctx.endTransparencyLayer()

ctx.restoreGState() // end glyph shadow

// Live recording red indicator dot (top-right inside squircle, echoes menu bar active mic)
let dotCenter = CGPoint(x: iconRect.maxX - 134, y: iconRect.maxY - 134)
let dotRadius: CGFloat = 40
// Subtle red glow around dot
let dotGlowColors = [
    CGColor(red: 1.0, green: 0.27, blue: 0.23, alpha: 0.50),
    CGColor(red: 1.0, green: 0.27, blue: 0.23, alpha: 0.0),
] as CFArray
if let dotGlow = CGGradient(colorsSpace: colorSpace, colors: dotGlowColors, locations: [0.0, 1.0]) {
    ctx.drawRadialGradient(
        dotGlow,
        startCenter: dotCenter,
        startRadius: dotRadius * 0.4,
        endCenter: dotCenter,
        endRadius: dotRadius * 2.5,
        options: []
    )
}
let dotRect = CGRect(
    x: dotCenter.x - dotRadius,
    y: dotCenter.y - dotRadius,
    width: dotRadius * 2,
    height: dotRadius * 2
)
ctx.addEllipse(in: dotRect)
ctx.setFillColor(CGColor(red: 1.0, green: 0.27, blue: 0.23, alpha: 1.0)) // macOS systemRed
ctx.fillPath()

// Crisp inner glass rim highlight on squircle border
let innerRimRect = iconRect.insetBy(dx: 2.0, dy: 2.0)
ctx.addPath(squirclePath(in: innerRimRect, radius: cornerRadius - 2.0))
ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
ctx.setLineWidth(4.0)
ctx.strokePath()

ctx.restoreGState() // end squircle clip
NSGraphicsContext.restoreGraphicsState()

guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}
try pngData.write(to: URL(fileURLWithPath: outPath))
SWIFT
fi

if [ -n "$KEEP_PNG" ]; then
  mkdir -p "$(dirname "$KEEP_PNG")"
  cp "$MASTER_PNG" "$KEEP_PNG"
fi

ICONSET_DIR="$TMP_DIR/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"

echo "==> Generating iconset sizes..."
sips -z 16 16     "$MASTER_PNG" --out "$ICONSET_DIR/icon_16x16.png"      >/dev/null
sips -z 32 32     "$MASTER_PNG" --out "$ICONSET_DIR/icon_16x16@2x.png"   >/dev/null
sips -z 32 32     "$MASTER_PNG" --out "$ICONSET_DIR/icon_32x32.png"      >/dev/null
sips -z 64 64     "$MASTER_PNG" --out "$ICONSET_DIR/icon_32x32@2x.png"   >/dev/null
sips -z 128 128   "$MASTER_PNG" --out "$ICONSET_DIR/icon_128x128.png"    >/dev/null
sips -z 256 256   "$MASTER_PNG" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
sips -z 256 256   "$MASTER_PNG" --out "$ICONSET_DIR/icon_256x256.png"    >/dev/null
sips -z 512 512   "$MASTER_PNG" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
sips -z 512 512   "$MASTER_PNG" --out "$ICONSET_DIR/icon_512x512.png"    >/dev/null
sips -z 1024 1024 "$MASTER_PNG" --out "$ICONSET_DIR/icon_512x512@2x.png" >/dev/null

mkdir -p "$(dirname "$OUTPUT_ICNS")"
echo "==> Compiling $OUTPUT_ICNS..."
iconutil -c icns "$ICONSET_DIR" -o "$OUTPUT_ICNS"
echo "==> Done: $OUTPUT_ICNS"
