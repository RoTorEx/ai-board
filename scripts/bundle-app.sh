#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
IDENTITY_FILE="$ROOT_DIR/Config/AppIdentity.xcconfig"
BUNDLE_ID="$(awk -F'=' '/^APP_BUNDLE_ID/{gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2}' "$IDENTITY_FILE")"
BUNDLE_ID="${BUNDLE_ID:-com.rotorex.aiboard.desktop}"
DEFAULT_VERSION="$(awk -F'=' '/^APP_VERSION/{gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2}' "$IDENTITY_FILE")"
VERSION="${VERSION:-${DEFAULT_VERSION:-0.4.0}}"
BUILD="${BUILD:-1}"
SIGN_IDENTITY="${DEVELOPER_ID:--}"
BUILD_DIR="${BUILD_DIR:-$ROOT_DIR/.build}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/dist}"
APP_BUNDLE="$OUT_DIR/AI Board.app"

echo "==> Building AI Board v${VERSION} (build ${BUILD})..."
SWIFT_FLAGS=()
if [[ -n "${SWIFT_EXTRA_FLAGS:-}" ]]; then
  read -r -a SWIFT_FLAGS <<< "${SWIFT_EXTRA_FLAGS}"
fi

swift build \
  --package-path "$ROOT_DIR" \
  --scratch-path "$BUILD_DIR" \
  ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} \
  -c release \
  --product AIBoardApp

swift build \
  --package-path "$ROOT_DIR" \
  --scratch-path "$BUILD_DIR" \
  ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} \
  -c release \
  --product ai-board

BIN_DIR="$(swift build --package-path "$ROOT_DIR" --scratch-path "$BUILD_DIR" ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} -c release --show-bin-path)"

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

cp "$BIN_DIR/AIBoardApp" "$APP_BUNDLE/Contents/MacOS/AI Board"
cp "$BIN_DIR/ai-board" "$APP_BUNDLE/Contents/MacOS/ai-board"
chmod +x "$APP_BUNDLE/Contents/MacOS/AI Board" "$APP_BUNDLE/Contents/MacOS/ai-board"

if [[ -f "$ROOT_DIR/packaging/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/packaging/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

sed \
  -e "s/__VERSION__/${VERSION}/g" \
  -e "s/__BUILD__/${BUILD}/g" \
  -e "s/__BUNDLE_ID__/${BUNDLE_ID}/g" \
  "$ROOT_DIR/packaging/Info.plist.template" > "$APP_BUNDLE/Contents/Info.plist"

echo "==> Code signing with identity: $SIGN_IDENTITY"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  codesign --force --deep --sign - "$APP_BUNDLE"
else
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_BUNDLE/Contents/MacOS/ai-board"
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
fi

codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
echo "==> Done: $APP_BUNDLE"
