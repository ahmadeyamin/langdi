#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT/dist"
APP_NAME="Langdi"
APP_DIR="$DIST_DIR/${APP_NAME}.app"

RAW_VERSION="${LANGDI_VERSION:-$(tr -d '[:space:]' < "$ROOT/VERSION")}"
APP_VERSION="${RAW_VERSION#v}"
ARCH="arm64"

export LANGDI_VERSION="$APP_VERSION"

echo "==> Building ${APP_NAME}.app v${APP_VERSION} (${ARCH})..."
"$ROOT/scripts/make_app.sh"

ZIP_NAME="${APP_NAME}-${APP_VERSION}-${ARCH}.app.zip"
DMG_NAME="${APP_NAME}-${APP_VERSION}-${ARCH}.dmg"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"
DMG_PATH="$DIST_DIR/$DMG_NAME"
CHECKSUMS_PATH="$DIST_DIR/checksums.txt"

rm -f "$ZIP_PATH" "$DMG_PATH" "$CHECKSUMS_PATH"

echo "==> Creating ZIP archive ($ZIP_NAME)..."
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ZIP_PATH"

# Optional Apple Notarization when credentials are provided and app is signed with Developer ID.
notarize_file() {
  local target_file="$1"
  if [ -n "${APPLE_NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$target_file" --keychain-profile "$APPLE_NOTARY_PROFILE" --wait
  elif [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ] && [ -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]; then
    xcrun notarytool submit "$target_file" \
      --apple-id "$APPLE_ID" \
      --team-id "$APPLE_TEAM_ID" \
      --password "$APPLE_APP_SPECIFIC_PASSWORD" \
      --wait
  else
    return 1
  fi
}

IS_NOTARIZED=false
if [ -n "${APPLE_NOTARY_PROFILE:-}" ] || { [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ] && [ -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]; }; then
  echo "==> Submitting ${ZIP_NAME} for Apple Notarization..."
  notarize_file "$ZIP_PATH"
  echo "==> Stapling notarization ticket to ${APP_NAME}.app..."
  xcrun stapler staple "$APP_DIR"
  xcrun stapler validate "$APP_DIR"
  rm -f "$ZIP_PATH"
  ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ZIP_PATH"
  IS_NOTARIZED=true
else
  echo "==> Skipping Apple Notarization (set APPLE_NOTARY_PROFILE or APPLE_ID/APPLE_TEAM_ID/APPLE_APP_SPECIFIC_PASSWORD to enable)."
fi

echo "==> Creating drag-to-install DMG ($DMG_NAME)..."
DMG_STAGING="$DIST_DIR/.dmg-staging.$$"
rm -rf "$DMG_STAGING"
mkdir -p "$DMG_STAGING"
trap 'rm -rf "$DMG_STAGING"' EXIT

ditto "$APP_DIR" "$DMG_STAGING/${APP_NAME}.app"
ln -s /Applications "$DMG_STAGING/Applications"

hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$DMG_STAGING" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

rm -rf "$DMG_STAGING"
trap - EXIT

if [ "$IS_NOTARIZED" = true ]; then
  if [ -n "${CODESIGN_IDENTITY:-}" ] && [ "$CODESIGN_IDENTITY" != "-" ]; then
    codesign --force --timestamp --sign "$CODESIGN_IDENTITY" "$DMG_PATH"
  fi
  echo "==> Submitting ${DMG_NAME} for Apple Notarization..."
  notarize_file "$DMG_PATH"
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
fi

echo "==> Generating SHA-256 checksums ($CHECKSUMS_PATH)..."
(
  cd "$DIST_DIR"
  shasum -a 256 "$ZIP_NAME" "$DMG_NAME" > checksums.txt
)

echo ""
echo "Release artifacts ready in $DIST_DIR:"
ls -lh "$ZIP_PATH" "$DMG_PATH" "$CHECKSUMS_PATH"
cat "$CHECKSUMS_PATH"
