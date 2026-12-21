#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

BUNDLE_ID="${BEANMIC_BUNDLE_ID:-io.github.forrestchang.BeanMic}"
VERSION="${BEANMIC_VERSION:-}"
BUILD_NUMBER="${BEANMIC_BUILD_NUMBER:-}"
ARCH="${BEANMIC_ARCH:-arm64}"
OUTPUT_DIR="${BEANMIC_OUTPUT_DIR:-}"
INSTALL_DIR="${BEANMIC_INSTALL_DIR:-$HOME/Applications}"
ICON_PATH="${BEANMIC_ICON_PATH:-$ROOT/Resources/AppIcon.icns}"
SIGN_IDENTITY="${BEANMIC_SIGN_IDENTITY:-}"
HARDENED_RUNTIME="${BEANMIC_HARDENED_RUNTIME:-auto}"
ENTITLEMENTS="${BEANMIC_ENTITLEMENTS:-}"
FORCE_AD_HOC="0"
INSTALL_MODE=""

usage() {
  cat <<'EOF'
Usage: scripts/build-app.sh [options]

Build and sign BeanMic.app.
By default (no --output-dir / --no-install), installs to ~/Applications/BeanMic.app
for fast local development (preserving local Apple Development signing when available).
With --output-dir or --no-install, builds into the output directory (default: dist/)
using ad-hoc signing unless --sign-identity / BEANMIC_SIGN_IDENTITY is provided.

Options:
  -o, --output-dir <dir>     Build BeanMic.app into <dir>/BeanMic.app (does not install)
      --no-install           Build into dist/BeanMic.app without installing to ~/Applications
      --install              Install into ~/Applications (or --install-dir)
      --install-dir <dir>    Installation directory (default: ~/Applications)
      --version <ver>        CFBundleShortVersionString (env: BEANMIC_VERSION; default: git tag)
      --build-number <num>   CFBundleVersion (env: BEANMIC_BUILD_NUMBER; default: git commit count)
      --arch <arch>          Target arch: arm64 (default), x86_64, universal (env: BEANMIC_ARCH)
      --bundle-id <id>       CFBundleIdentifier (env: BEANMIC_BUNDLE_ID)
      --icon <path>          Path to AppIcon.icns (env: BEANMIC_ICON_PATH)
      --sign-identity <id>   Codesign identity, or "-" for ad-hoc (env: BEANMIC_SIGN_IDENTITY)
      --ad-hoc               Force ad-hoc signing ("-")
      --hardened-runtime     Enable --options runtime (auto-enabled for Developer ID certs)
      --no-hardened-runtime  Disable --options runtime
      --entitlements <path>  Optional entitlements plist for codesign (env: BEANMIC_ENTITLEMENTS)
  -h, --help                 Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -o|--output|--output-dir)
      OUTPUT_DIR="${2:?--output-dir requires a directory}"
      if [ -z "$INSTALL_MODE" ]; then
        INSTALL_MODE="0"
      fi
      shift 2
      ;;
    --no-install)
      INSTALL_MODE="0"
      shift
      ;;
    --install)
      INSTALL_MODE="1"
      shift
      ;;
    --install-dir)
      INSTALL_DIR="${2:?--install-dir requires a directory}"
      INSTALL_MODE="1"
      shift 2
      ;;
    --version)
      VERSION="${2:?--version requires a value}"
      shift 2
      ;;
    --build-number)
      BUILD_NUMBER="${2:?--build-number requires a value}"
      shift 2
      ;;
    --arch)
      ARCH="${2:?--arch requires a value}"
      shift 2
      ;;
    --bundle-id)
      BUNDLE_ID="${2:?--bundle-id requires a value}"
      shift 2
      ;;
    --icon)
      ICON_PATH="${2:?--icon requires a path}"
      shift 2
      ;;
    --sign-identity)
      SIGN_IDENTITY="${2:?--sign-identity requires a value}"
      shift 2
      ;;
    --ad-hoc)
      FORCE_AD_HOC="1"
      SIGN_IDENTITY="-"
      shift
      ;;
    --hardened-runtime)
      HARDENED_RUNTIME="1"
      shift
      ;;
    --no-hardened-runtime)
      HARDENED_RUNTIME="0"
      shift
      ;;
    --entitlements)
      ENTITLEMENTS="${2:?--entitlements requires a path}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

# Default mode: install to ~/Applications unless BEANMIC_OUTPUT_DIR or --output-dir / --no-install was specified.
if [ -z "$INSTALL_MODE" ]; then
  if [ -n "$OUTPUT_DIR" ]; then
    INSTALL_MODE="0"
  else
    INSTALL_MODE="1"
  fi
fi

if [ "$INSTALL_MODE" = "1" ]; then
  TARGET_DIR="$INSTALL_DIR"
else
  TARGET_DIR="${OUTPUT_DIR:-$ROOT/dist}"
fi

# Resolve caller-relative paths before changing directory to $ROOT.
CALLER_PWD="$(pwd)"
resolve_path() {
  local p="$1"
  if [[ "$p" = /* ]]; then
    echo "$p"
  else
    echo "$CALLER_PWD/$p"
  fi
}

TARGET_DIR="$(resolve_path "$TARGET_DIR")"
ICON_PATH="$(resolve_path "$ICON_PATH")"
if [ -n "$ENTITLEMENTS" ]; then
  ENTITLEMENTS="$(resolve_path "$ENTITLEMENTS")"
fi

normalize_version() {
  local raw="$1"
  if [[ "$raw" =~ ^v[0-9] ]]; then
    echo "${raw#v}"
  else
    echo "$raw"
  fi
}

resolve_version() {
  local candidate=""
  if [ -n "$VERSION" ]; then
    candidate="$VERSION"
  elif candidate="$(git -C "$ROOT" describe --tags --exact-match 2>/dev/null)" && [ -n "$candidate" ]; then
    :
  elif [ "${GITHUB_REF_TYPE:-}" = "tag" ] && [ -n "${GITHUB_REF_NAME:-}" ]; then
    candidate="$GITHUB_REF_NAME"
  elif candidate="$(git -C "$ROOT" describe --tags --abbrev=7 2>/dev/null)" && [ -n "$candidate" ]; then
    :
  elif candidate="$(git -C "$ROOT" rev-parse --short=7 HEAD 2>/dev/null)" && [ -n "$candidate" ]; then
    candidate="0.0.0-dev.${candidate}"
  else
    candidate="0.0.0-dev"
  fi
  normalize_version "$candidate"
}

resolve_build_number() {
  if [ -n "$BUILD_NUMBER" ]; then
    echo "$BUILD_NUMBER"
  elif [ -n "${GITHUB_RUN_NUMBER:-}" ]; then
    echo "$GITHUB_RUN_NUMBER"
  elif count="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null)" && [ -n "$count" ]; then
    echo "$count"
  else
    echo "1"
  fi
}

VERSION="$(resolve_version)"
BUILD_NUMBER="$(resolve_build_number)"

if [ -z "$VERSION" ] || [ -z "$BUILD_NUMBER" ]; then
  echo "Error: failed to resolve version ($VERSION) or build number ($BUILD_NUMBER)" >&2
  exit 1
fi

case "$ARCH" in
  arm64)
    SWIFT_ARCH_ARGS=(--arch arm64)
    EXPECTED_ARCHS=("arm64")
    ;;
  x86_64)
    SWIFT_ARCH_ARGS=(--arch x86_64)
    EXPECTED_ARCHS=("x86_64")
    ;;
  universal)
    SWIFT_ARCH_ARGS=(--arch arm64 --arch x86_64)
    EXPECTED_ARCHS=("arm64" "x86_64")
    ;;
  *)
    echo "Error: unsupported --arch '$ARCH' (expected: arm64, x86_64, universal)" >&2
    exit 1
    ;;
esac

echo "==> Building BeanMic v${VERSION} (build ${BUILD_NUMBER}, arch: ${ARCH})..."
cd "$ROOT"
swift build -c release "${SWIFT_ARCH_ARGS[@]}"

BIN_DIR="$(swift build -c release "${SWIFT_ARCH_ARGS[@]}" --show-bin-path)"
BIN_PATH="$BIN_DIR/BeanMic"
if [ ! -x "$BIN_PATH" ]; then
  echo "Error: built binary not found at $BIN_PATH" >&2
  exit 1
fi

BUILT_ARCHS="$(lipo -archs "$BIN_PATH")"
for req_arch in "${EXPECTED_ARCHS[@]}"; do
  if ! grep -qw "$req_arch" <<<"$BUILT_ARCHS"; then
    echo "Error: binary $BIN_PATH missing expected arch '$req_arch' (found: $BUILT_ARCHS)" >&2
    exit 1
  fi
done
echo "==> Verified binary architecture(s): $BUILT_ARCHS"

mkdir -p "$TARGET_DIR"
APP="$TARGET_DIR/BeanMic.app"

echo "==> Assembling $APP..."
if [ "$INSTALL_MODE" = "1" ]; then
  pkill -x BeanMic 2>/dev/null || true
  sleep 0.3
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_PATH" "$APP/Contents/MacOS/BeanMic"
chmod 755 "$APP/Contents/MacOS/BeanMic"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Bundle AppIcon.icns
if [ -f "$ICON_PATH" ]; then
  cp "$ICON_PATH" "$APP/Contents/Resources/AppIcon.icns"
elif [ "$ICON_PATH" = "$ROOT/Resources/AppIcon.icns" ] && [ -x "$ROOT/scripts/generate-icon.sh" ]; then
  echo "==> AppIcon.icns missing; generating with scripts/generate-icon.sh..."
  "$ROOT/scripts/generate-icon.sh" --output "$APP/Contents/Resources/AppIcon.icns"
else
  echo "Error: icon file not found: $ICON_PATH" >&2
  exit 1
fi

PLIST="$APP/Contents/Info.plist"
cat > "$PLIST" <<'EOF'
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
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string></string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>BeanMic</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string></string>
    <key>CFBundleVersion</key>
    <string></string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>BeanMic needs Bluetooth access to connect to your soundcore Work (D3200) recorder and stream live audio.</string>
    <key>NSBluetoothPeripheralUsageDescription</key>
    <string>BeanMic needs Bluetooth access to connect to your soundcore Work (D3200) recorder and stream live audio.</string>
</dict>
</plist>
EOF

/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$PLIST"
plutil -lint "$PLIST" >/dev/null

# Determine signing identity:
# - Explicit --sign-identity / BEANMIC_SIGN_IDENTITY / --ad-hoc always wins.
# - Local quick-install mode prefers a local Apple Development cert (preserves TCC permissions),
#   falling back to ad-hoc.
# - Distributable (--output-dir / --no-install) defaults to ad-hoc ("-") to stay deterministic.
if [ "$FORCE_AD_HOC" = "1" ]; then
  SIGN_ID="-"
elif [ -n "$SIGN_IDENTITY" ]; then
  SIGN_ID="$SIGN_IDENTITY"
elif [ "$INSTALL_MODE" = "1" ]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/{print $2; exit}' || true)"
  if [ -z "$SIGN_ID" ]; then
    SIGN_ID="-"
  fi
else
  SIGN_ID="-"
fi

USE_HARDENED="0"
case "$HARDENED_RUNTIME" in
  1|true|TRUE|yes|YES)
    USE_HARDENED="1"
    ;;
  0|false|FALSE|no|NO)
    USE_HARDENED="0"
    ;;
  auto|"")
    if [[ "$SIGN_ID" == Developer\ ID\ Application:* ]]; then
      USE_HARDENED="1"
    fi
    ;;
  *)
    echo "Error: invalid BEANMIC_HARDENED_RUNTIME value '$HARDENED_RUNTIME' (expected: auto, 0, 1)" >&2
    exit 1
    ;;
esac

CODESIGN_ARGS=(--force --deep --sign "$SIGN_ID" --identifier "$BUNDLE_ID")
if [ "$USE_HARDENED" = "1" ]; then
  CODESIGN_ARGS+=(--options runtime)
fi
if [ "$SIGN_ID" != "-" ]; then
  if [ "$USE_HARDENED" = "1" ] || [[ "$SIGN_ID" == Developer\ ID\ Application:* ]]; then
    CODESIGN_ARGS+=(--timestamp)
  fi
fi
if [ -n "$ENTITLEMENTS" ]; then
  if [ ! -f "$ENTITLEMENTS" ]; then
    echo "Error: entitlements file not found: $ENTITLEMENTS" >&2
    exit 1
  fi
  CODESIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
fi

if [ "$SIGN_ID" = "-" ]; then
  echo "==> Signing ad-hoc (hardened runtime: ${USE_HARDENED})"
else
  echo "==> Signing with: $SIGN_ID (hardened runtime: ${USE_HARDENED})"
fi

codesign "${CODESIGN_ARGS[@]}" "$APP"

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> Done: $APP (v${VERSION}, build ${BUILD_NUMBER}, arch: ${ARCH})"
if [ "$INSTALL_MODE" = "1" ]; then
  echo "    Launch with: open \"$APP\""
fi
