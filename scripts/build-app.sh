#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID="${BEANMIC_BUNDLE_ID:-io.github.forrestchang.BeanMic}"
INSTALL_DIR="${BEANMIC_INSTALL_DIR:-$HOME/Applications}"
APP="$INSTALL_DIR/BeanMic.app"

echo "==> Building BeanMic (release)..."
cd "$ROOT"
swift build -c release

echo "==> Packaging $APP..."
if [[ "${BEANMIC_SKIP_RESTART:-0}" != "1" ]]; then
  pkill -x BeanMic 2>/dev/null || true
  sleep 0.3
fi

mkdir -p "$APP/Contents/MacOS"
cp "$ROOT/.build/release/BeanMic" "$APP/Contents/MacOS/BeanMic"

cat > "$APP/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>BeanMic</string>
    <key>CFBundleExecutable</key>
    <string>BeanMic</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>BeanMic</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>录音豆停录时，使用本机内置麦克风进行听写。Use the built-in microphone for dictation when the recorder is off.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>在局域网发现配对的 Mac，让录音豆跟随最近操作的电脑进行语音输入。</string>
    <key>NSBonjourServices</key>
    <array><string>_beanmic._tcp</string></array>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>BeanMic needs Bluetooth access to connect to your soundcore Work (D3200) recorder and stream live audio.</string>
    <key>NSBluetoothPeripheralUsageDescription</key>
    <string>BeanMic needs Bluetooth access to connect to your soundcore Work (D3200) recorder and stream live audio.</string>
</dict>
</plist>
EOF

# Prefer a local Apple Development signing identity if present (preserves TCC permissions across rebuilds);
# otherwise fall back to ad-hoc signing.
SIGN_ID="${BEANMIC_SIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/{print $2; exit}' || true)"
fi

if [ -n "$SIGN_ID" ]; then
  echo "==> Signing with: $SIGN_ID"
  codesign --force --deep --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$APP"
else
  echo "==> Signing ad-hoc (no local Apple Development certificate found)"
  codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP"
fi

echo "==> Done! Launch with:"
echo "    open \"$APP\""
