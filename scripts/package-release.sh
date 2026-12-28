#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CALLER_PWD="$(pwd)"

OUTPUT_DIR="${BEANMIC_OUTPUT_DIR:-$ROOT/dist}"
VERSION="${BEANMIC_VERSION:-}"
BUILD_NUMBER="${BEANMIC_BUILD_NUMBER:-}"
ARCH="${BEANMIC_ARCH:-arm64}"
BUNDLE_ID="${BEANMIC_BUNDLE_ID:-io.github.forrestchang.BeanMic}"
ICON_PATH="${BEANMIC_ICON_PATH:-}"
SIGN_IDENTITY="${BEANMIC_SIGN_IDENTITY:--}"
HARDENED_RUNTIME="${BEANMIC_HARDENED_RUNTIME:-auto}"
ENTITLEMENTS="${BEANMIC_ENTITLEMENTS:-}"
NOTARIZE="${BEANMIC_NOTARIZE:-0}"
NOTARY_PROFILE="${BEANMIC_NOTARY_PROFILE:-}"
SKIP_DMG="0"
SKIP_ZIP="0"

usage() {
  cat <<'EOF'
Usage: scripts/package-release.sh [options]

Build and package distributable BeanMic macOS release artifacts into dist/ (or --output-dir):
  - BeanMic.app
  - BeanMic-<version>-<arch>.dmg  (with Applications symlink)
  - BeanMic-<version>-<arch>.zip
  - SHA256SUMS

By default uses ad-hoc signing ("-") and targets arm64.
Pre-wired hooks support Developer ID Application signing, Hardened Runtime,
and Apple notarization + stapling via xcrun notarytool / stapler.

Options:
  -o, --output-dir <dir>        Output directory (default: dist/, env: BEANMIC_OUTPUT_DIR)
      --version <ver>           CFBundleShortVersionString (env: BEANMIC_VERSION; default: git tag)
      --build-number <num>      CFBundleVersion (env: BEANMIC_BUILD_NUMBER; default: git commit count)
      --arch <arch>             Target arch: arm64 (default), x86_64, universal (env: BEANMIC_ARCH)
      --bundle-id <id>          CFBundleIdentifier (env: BEANMIC_BUNDLE_ID)
      --icon <path>             Path to AppIcon.icns (env: BEANMIC_ICON_PATH)
      --sign-identity <id>      Codesign identity (default: "-", env: BEANMIC_SIGN_IDENTITY)
      --hardened-runtime        Enable --options runtime (auto-enabled for Developer ID certs)
      --no-hardened-runtime     Disable --options runtime
      --entitlements <path>     Optional entitlements plist (env: BEANMIC_ENTITLEMENTS)
      --notarize                Notarize & staple .app and .dmg via xcrun notarytool (env: BEANMIC_NOTARIZE=1)
      --notary-profile <name>   Keychain profile for xcrun notarytool (env: BEANMIC_NOTARY_PROFILE)
      --skip-dmg                Skip .dmg generation
      --skip-zip                Skip .zip generation
  -h, --help                    Show this help message

Notarization credentials (when --notarize / BEANMIC_NOTARIZE=1 is enabled):
  1. Keychain profile:  BEANMIC_NOTARY_PROFILE (or --notary-profile)
  2. App Store Connect: APPLE_API_KEY + APPLE_API_KEY_ID + APPLE_API_ISSUER
  3. Apple ID:          APPLE_ID + APPLE_TEAM_ID + APPLE_APP_PASSWORD
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -o|--output|--output-dir)
      OUTPUT_DIR="${2:?--output-dir requires a directory}"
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
    --notarize)
      NOTARIZE="1"
      shift
      ;;
    --notary-profile)
      NOTARY_PROFILE="${2:?--notary-profile requires a value}"
      shift 2
      ;;
    --skip-dmg)
      SKIP_DMG="1"
      shift
      ;;
    --skip-zip)
      SKIP_ZIP="1"
      shift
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

resolve_path() {
  local p="$1"
  if [[ "$p" = /* ]]; then
    echo "$p"
  else
    echo "$CALLER_PWD/$p"
  fi
}

OUTPUT_DIR="$(resolve_path "$OUTPUT_DIR")"
if [ -n "$ICON_PATH" ]; then
  ICON_PATH="$(resolve_path "$ICON_PATH")"
fi
if [ -n "$ENTITLEMENTS" ]; then
  ENTITLEMENTS="$(resolve_path "$ENTITLEMENTS")"
fi

SHOULD_NOTARIZE="0"
case "$NOTARIZE" in
  1|true|TRUE|yes|YES)
    SHOULD_NOTARIZE="1"
    ;;
  0|false|FALSE|no|NO|"")
    SHOULD_NOTARIZE="0"
    ;;
  *)
    echo "Error: invalid BEANMIC_NOTARIZE value '$NOTARIZE' (expected: 0 or 1)" >&2
    exit 1
    ;;
esac

NOTARY_ARGS=()
if [ "$SHOULD_NOTARIZE" = "1" ]; then
  if [ -z "$SIGN_IDENTITY" ] || [ "$SIGN_IDENTITY" = "-" ]; then
    echo "Error: --notarize requires a Developer ID Application signing identity (--sign-identity / BEANMIC_SIGN_IDENTITY), not ad-hoc." >&2
    exit 1
  fi
  if [ "$HARDENED_RUNTIME" = "0" ] || [ "$HARDENED_RUNTIME" = "false" ]; then
    echo "Error: --notarize requires Hardened Runtime (--options runtime)." >&2
    exit 1
  fi
  HARDENED_RUNTIME="1"

  if [ -n "$NOTARY_PROFILE" ]; then
    NOTARY_ARGS=(--keychain-profile "$NOTARY_PROFILE")
  elif [ -n "${APPLE_API_KEY:-}" ] && [ -n "${APPLE_API_KEY_ID:-}" ] && [ -n "${APPLE_API_ISSUER:-}" ]; then
    NOTARY_ARGS=(--key "$APPLE_API_KEY" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER")
  elif [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ] && [ -n "${APPLE_APP_PASSWORD:-}" ]; then
    NOTARY_ARGS=(--apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD")
  else
    echo "Error: --notarize enabled, but no notarytool credentials were provided." >&2
    echo "Provide one of:" >&2
    echo "  - BEANMIC_NOTARY_PROFILE (or --notary-profile)" >&2
    echo "  - APPLE_API_KEY + APPLE_API_KEY_ID + APPLE_API_ISSUER" >&2
    echo "  - APPLE_ID + APPLE_TEAM_ID + APPLE_APP_PASSWORD" >&2
    exit 1
  fi
fi

mkdir -p "$OUTPUT_DIR"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# 1. Build and sign BeanMic.app into $OUTPUT_DIR/BeanMic.app
BUILD_ARGS=(
  --output-dir "$OUTPUT_DIR"
  --arch "$ARCH"
  --bundle-id "$BUNDLE_ID"
  --sign-identity "$SIGN_IDENTITY"
)
if [ -n "$VERSION" ]; then
  BUILD_ARGS+=(--version "$VERSION")
fi
if [ -n "$BUILD_NUMBER" ]; then
  BUILD_ARGS+=(--build-number "$BUILD_NUMBER")
fi
if [ -n "$ICON_PATH" ]; then
  BUILD_ARGS+=(--icon "$ICON_PATH")
fi
if [ "$HARDENED_RUNTIME" = "1" ] || [ "$HARDENED_RUNTIME" = "true" ]; then
  BUILD_ARGS+=(--hardened-runtime)
elif [ "$HARDENED_RUNTIME" = "0" ] || [ "$HARDENED_RUNTIME" = "false" ]; then
  BUILD_ARGS+=(--no-hardened-runtime)
fi
if [ -n "$ENTITLEMENTS" ]; then
  BUILD_ARGS+=(--entitlements "$ENTITLEMENTS")
fi

"$ROOT/scripts/build-app.sh" "${BUILD_ARGS[@]}"

APP="$OUTPUT_DIR/BeanMic.app"
PLIST="$APP/Contents/Info.plist"

RESOLVED_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")"
RESOLVED_BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST")"
ARTIFACT_PREFIX="BeanMic-${RESOLVED_VERSION}-${ARCH}"
ZIP_NAME="${ARTIFACT_PREFIX}.zip"
DMG_NAME="${ARTIFACT_PREFIX}.dmg"
ZIP_PATH="$OUTPUT_DIR/$ZIP_NAME"
DMG_PATH="$OUTPUT_DIR/$DMG_NAME"

notarize_and_staple() {
  local submit_path="$1"
  local staple_target="$2"
  echo "==> Submitting $(basename "$submit_path") to Apple notary service..."
  xcrun notarytool submit "$submit_path" "${NOTARY_ARGS[@]}" --wait
  echo "==> Stapling notarization ticket to $(basename "$staple_target")..."
  xcrun stapler staple "$staple_target"
  xcrun stapler validate "$staple_target"
}

# 2. Optional notarization & stapling of BeanMic.app (before creating final ZIP/DMG)
if [ "$SHOULD_NOTARIZE" = "1" ]; then
  NOTARY_APP_ZIP="$TMP_DIR/BeanMic-notary.zip"
  echo "==> Archiving BeanMic.app for notarization..."
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$NOTARY_APP_ZIP"
  notarize_and_staple "$NOTARY_APP_ZIP" "$APP"
else
  echo "==> Skipping notarization (ad-hoc/local build; set BEANMIC_SIGN_IDENTITY and BEANMIC_NOTARIZE=1 to notarize)"
fi

CHECKSUM_FILES=()

# 3. Create distributable .zip
if [ "$SKIP_ZIP" = "0" ]; then
  rm -f "$ZIP_PATH"
  echo "==> Creating $ZIP_NAME..."
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_PATH"
  CHECKSUM_FILES+=("$ZIP_NAME")
fi

# 4. Create distributable .dmg (with Applications symlink)
if [ "$SKIP_DMG" = "0" ]; then
  rm -f "$DMG_PATH"
  DMG_STAGE="$TMP_DIR/dmg-stage"
  mkdir -p "$DMG_STAGE"
  ditto "$APP" "$DMG_STAGE/BeanMic.app"
  ln -s /Applications "$DMG_STAGE/Applications"

  echo "==> Creating $DMG_NAME..."
  DMG_CREATED="0"
  for attempt in 1 2 3; do
    if hdiutil create \
      -volname "BeanMic ${RESOLVED_VERSION}" \
      -srcfolder "$DMG_STAGE" \
      -ov \
      -format UDZO \
      -imagekey zlib-level=9 \
      "$DMG_PATH"; then
      DMG_CREATED="1"
      break
    fi
    echo "Warning: hdiutil create failed (attempt ${attempt}/3), retrying in 2s..." >&2
    rm -f "$DMG_PATH"
    sleep 2
  done

  if [ "$DMG_CREATED" != "1" ]; then
    echo "Error: failed to create $DMG_PATH after 3 attempts" >&2
    exit 1
  fi

  # Sign DMG when using a real Developer ID certificate
  if [ "$SIGN_IDENTITY" != "-" ] && [ -n "$SIGN_IDENTITY" ]; then
    echo "==> Signing $DMG_NAME with: $SIGN_IDENTITY"
    codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG_PATH"
    codesign --verify --verbose=2 "$DMG_PATH"
  fi

  # Optional notarization & stapling of DMG
  if [ "$SHOULD_NOTARIZE" = "1" ]; then
    notarize_and_staple "$DMG_PATH" "$DMG_PATH"
  fi

  echo "==> Verifying DMG integrity..."
  hdiutil verify "$DMG_PATH" >/dev/null
  CHECKSUM_FILES+=("$DMG_NAME")
fi

# 5. Generate and verify SHA256SUMS
if [ "${#CHECKSUM_FILES[@]}" -gt 0 ]; then
  echo "==> Generating SHA256SUMS..."
  (
    cd "$OUTPUT_DIR"
    shasum -a 256 "${CHECKSUM_FILES[@]}" > SHA256SUMS
    shasum -a 256 -c SHA256SUMS
  )
fi

echo ""
echo "==> Release packaging complete (v${RESOLVED_VERSION}, build ${RESOLVED_BUILD}, arch: ${ARCH}):"
echo "    App:  $APP"
if [ "$SKIP_DMG" = "0" ]; then
  echo "    DMG:  $DMG_PATH"
fi
if [ "$SKIP_ZIP" = "0" ]; then
  echo "    ZIP:  $ZIP_PATH"
fi
if [ "${#CHECKSUM_FILES[@]}" -gt 0 ]; then
  echo "    Sums: $OUTPUT_DIR/SHA256SUMS"
fi
