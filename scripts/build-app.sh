#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="release"
VERSION_OVERRIDE=""
BUILD_NUMBER_OVERRIDE=""
CREATE_ZIP=false
CREATE_DMG=false
CREATE_CHECKSUMS=false
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

usage() {
  cat <<'EOF'
Usage: ./scripts/build-app.sh [debug|release] [options]

Options:
  debug | release       Swift build configuration (default: release)
  --version <semver>    Override CFBundleShortVersionString in built Cue.app
                        without mutating Resources/Info.plist
  --build-number <n>    Override CFBundleVersion in built Cue.app
                        without mutating Resources/Info.plist
  --zip                 Package build/Cue-<version>-macOS.zip via ditto
  --dmg                 Package build/Cue-<version>-macOS.dmg via hdiutil
                        with an /Applications symlink
  --checksums           Write build/SHA256SUMS.txt covering generated archives
                        using relative basenames
  -h, --help            Show this help text

Environment:
  SIGN_IDENTITY         Code-signing identity (default: "-" for ad-hoc signing).
                        When set to a Developer ID identity, Hardened Runtime
                        (--options runtime --timestamp) is enabled automatically.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    debug|release)
      CONFIG="$1"
      shift
      ;;
    --version)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --version requires a value (e.g. 1.0.0)" >&2
        exit 1
      fi
      VERSION_OVERRIDE="${2#v}"
      shift 2
      ;;
    --build-number)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --build-number requires a value (e.g. 42)" >&2
        exit 1
      fi
      BUILD_NUMBER_OVERRIDE="$2"
      shift 2
      ;;
    --zip)
      CREATE_ZIP=true
      shift
      ;;
    --dmg)
      CREATE_DMG=true
      shift
      ;;
    --checksums)
      CREATE_CHECKSUMS=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown argument '$1'" >&2
      usage >&2
      exit 1
      ;;
  esac
done

BUILD_DIR="$ROOT/build"
APP_DIR="$BUILD_DIR/Cue.app"
INFO_PLIST="$ROOT/Resources/Info.plist"
ENTITLEMENTS="$ROOT/Resources/Cue.entitlements"
APP_ICON="$ROOT/Resources/AppIcon.icns"

if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$INFO_PLIST" >/dev/null
  plutil -lint "$ENTITLEMENTS" >/dev/null
fi

if [[ ! -f "$APP_ICON" ]]; then
  echo "Error: Missing app icon at $APP_ICON (run: swift scripts/generate-app-icon.swift)" >&2
  exit 1
fi

DEFAULT_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$INFO_PLIST" 2>/dev/null || echo "1.0.0")"
DEFAULT_BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$INFO_PLIST" 2>/dev/null || echo "1")"
VERSION="${VERSION_OVERRIDE:-$DEFAULT_VERSION}"
BUILD_NUMBER="${BUILD_NUMBER_OVERRIDE:-$DEFAULT_BUILD_NUMBER}"

echo "Building Cue v${VERSION} (build ${BUILD_NUMBER}, ${CONFIG})..."
swift build --package-path "$ROOT" -c "$CONFIG"

BIN_PATH="$(swift build --package-path "$ROOT" -c "$CONFIG" --show-bin-path)/Cue"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "Error: Binary not found at $BIN_PATH" >&2
  exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$APP_DIR/Contents/Frameworks"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/Cue"
FRAMEWORK="CTranscribe.framework"
ditto "$(dirname "$BIN_PATH")/$FRAMEWORK" "$APP_DIR/Contents/Frameworks/$FRAMEWORK"
install_name_tool -change "@rpath/$FRAMEWORK/Versions/Current/CTranscribe" \
  "@executable_path/../Frameworks/$FRAMEWORK/Versions/Current/CTranscribe" "$APP_DIR/Contents/MacOS/Cue"
cp "$INFO_PLIST" "$APP_DIR/Contents/Info.plist"
cp "$APP_ICON" "$APP_DIR/Contents/Resources/AppIcon.icns"
cp -R "$ROOT/Resources/Licenses" "$APP_DIR/Contents/Resources/"

BUILT_PLIST="$APP_DIR/Contents/Info.plist"
if [[ -n "$VERSION_OVERRIDE" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$BUILT_PLIST"
fi
if [[ -n "$BUILD_NUMBER_OVERRIDE" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$BUILT_PLIST"
fi

if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$BUILT_PLIST" >/dev/null
fi

SIGN_ARGS=(
  --force
  --deep
  --sign "$SIGN_IDENTITY"
  --entitlements "$ENTITLEMENTS"
)

if [[ "$SIGN_IDENTITY" == "-" ]]; then
  # Ad-hoc sign with a stable identifier so macOS privacy permissions persist across rebuilds.
  SIGN_ARGS+=(--identifier "com.cueapp.Cue")
  echo "Signing Cue.app (ad-hoc)..."
else
  # Real Developer ID identity: enable Hardened Runtime + secure timestamp for notarization.
  SIGN_ARGS+=(--options runtime --timestamp)
  echo "Signing Cue.app with identity '${SIGN_IDENTITY}' (Hardened Runtime)..."
fi

FRAMEWORK_SIGN_ARGS=(--force --sign "$SIGN_IDENTITY")
if [[ "$SIGN_IDENTITY" != "-" ]]; then
  FRAMEWORK_SIGN_ARGS+=(--options runtime --timestamp)
fi
codesign "${FRAMEWORK_SIGN_ARGS[@]}" "$APP_DIR/Contents/Frameworks/$FRAMEWORK"
codesign "${SIGN_ARGS[@]}" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
echo "Built and verified: $APP_DIR (v${VERSION}, build ${BUILD_NUMBER})"

GENERATED_ARCHIVES=()

if [[ "$CREATE_ZIP" == true ]]; then
  ZIP_NAME="Cue-${VERSION}-macOS.zip"
  ZIP_PATH="$BUILD_DIR/$ZIP_NAME"
  rm -f "$ZIP_PATH"
  ditto -c -k --keepParent "$APP_DIR" "$ZIP_PATH"
  GENERATED_ARCHIVES+=("$ZIP_NAME")
  echo "Packaged ZIP archive: $ZIP_PATH"
fi

if [[ "$CREATE_DMG" == true ]]; then
  DMG_NAME="Cue-${VERSION}-macOS.dmg"
  DMG_PATH="$BUILD_DIR/$DMG_NAME"
  DMG_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/cue-dmg-stage.XXXXXX")"
  trap 'rm -rf "$DMG_STAGE"' EXIT

  cp -R "$APP_DIR" "$DMG_STAGE/Cue.app"
  ln -s /Applications "$DMG_STAGE/Applications"

  rm -f "$DMG_PATH"
  hdiutil create \
    -volname "Cue ${VERSION}" \
    -srcfolder "$DMG_STAGE" \
    -ov \
    -format UDZO \
    "$DMG_PATH" >/dev/null

  rm -rf "$DMG_STAGE"
  trap - EXIT

  if [[ "$SIGN_IDENTITY" != "-" ]]; then
    codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG_PATH"
  fi

  GENERATED_ARCHIVES+=("$DMG_NAME")
  echo "Packaged DMG disk image: $DMG_PATH"
fi

if [[ "$CREATE_CHECKSUMS" == true ]]; then
  CHECKSUMS_PATH="$BUILD_DIR/SHA256SUMS.txt"
  if [[ ${#GENERATED_ARCHIVES[@]} -eq 0 ]]; then
    echo "Warning: --checksums requested without --zip or --dmg; skipping $CHECKSUMS_PATH" >&2
  else
    (
      cd "$BUILD_DIR"
      shasum -a 256 "${GENERATED_ARCHIVES[@]}" > "$CHECKSUMS_PATH"
    )
    echo "Wrote SHA-256 checksums: $CHECKSUMS_PATH"
  fi
fi
