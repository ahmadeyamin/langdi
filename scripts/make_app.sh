#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Langdi"
APP_DIR="$ROOT/dist/${APP_NAME}.app"
CONTENTS="$APP_DIR/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
ENTITLEMENTS="$ROOT/Resources/Langdi.entitlements"

# Resolve version from LANGDI_VERSION or VERSION file.
RAW_VERSION="${LANGDI_VERSION:-$(tr -d '[:space:]' < "$ROOT/VERSION")}"
APP_VERSION="${RAW_VERSION#v}"
if [ -z "$APP_VERSION" ]; then
  echo "ERROR: Could not determine Langdi version." >&2
  exit 1
fi

if [ -n "${LANGDI_BUILD_NUMBER:-}" ]; then
  BUILD_NUMBER="$LANGDI_BUILD_NUMBER"
elif git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  BUILD_NUMBER="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"
else
  BUILD_NUMBER="1"
fi

# GitHub repository (owner/repo) for native in-app auto-updater.
# Defaults to upstream ahmadeyamin/langdi; override for forks via LANGDI_GITHUB_REPO.
GITHUB_REPO="${LANGDI_GITHUB_REPO:-ahmadeyamin/langdi}"
if [ -n "$GITHUB_REPO" ]; then
  if ! printf '%s' "$GITHUB_REPO" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'; then
    echo "ERROR: LANGDI_GITHUB_REPO must be formatted as owner/repo (got: '$GITHUB_REPO')." >&2
    exit 1
  fi
fi

if [ ! -f "$ROOT/vendor/tinyasr/target/release/libtinyasr.a" ]; then
  echo "libtinyasr.a missing; building portable Apple Silicon static library..."
  "$ROOT/scripts/build_tinyasr.sh"
fi

REQUIRED_HELPERS=(silero_vad.onnx tinylid.bin tinypar.tpar)
MISSING_HELPER=false
for helper in "${REQUIRED_HELPERS[@]}"; do
  if [ ! -f "$ROOT/models/$helper" ]; then
    MISSING_HELPER=true
  fi
done
if [ "$MISSING_HELPER" = true ]; then
  echo "Core helper models missing; downloading and verifying them..."
  "$ROOT/scripts/download_models.sh" --helpers-only
fi
for helper in "${REQUIRED_HELPERS[@]}"; do
  if [ ! -f "$ROOT/models/$helper" ]; then
    echo "ERROR: Required core helper model missing: $ROOT/models/$helper" >&2
    exit 1
  fi
done

echo "Building ${APP_NAME} v${APP_VERSION} (build ${BUILD_NUMBER}) release binary..."
cd "$ROOT"
swift build -c release --product "$APP_NAME"
BIN_PATH="$(swift build -c release --product "$APP_NAME" --show-bin-path)/$APP_NAME"

echo "Assembling minimal $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS" "$RESOURCES/models"

cp "$BIN_PATH" "$MACOS/$APP_NAME"
strip -x "$MACOS/$APP_NAME" || true
chmod +x "$MACOS/$APP_NAME"

# Bundle ONLY the tiny core helper models (Silero VAD + TinyLID + TinyPar ~7.1 MB).
# Language ASR packs (*.tzf) are downloaded on-demand into ~/Library/Application Support/Langdi/models.
for helper in "${REQUIRED_HELPERS[@]}"; do
  cp "$ROOT/models/$helper" "$RESOURCES/models/$helper"
done

# Bundle GPL-3.0-or-later license, app-store exception, and attribution notices from repo root.
cp "$ROOT/LICENSE" "$RESOURCES/LICENSE"
cp "$ROOT/LICENSE-EXCEPTION.md" "$RESOURCES/LICENSE-EXCEPTION.md"
cp "$ROOT/NOTICE.md" "$RESOURCES/NOTICE.md"

# Render app icon.
ICONSET_TMP="$ROOT/dist/AppIcon.iconset"
swift "$ROOT/scripts/make_icon.swift" "$ICONSET_TMP"
iconutil -c icns "$ICONSET_TMP" -o "$RESOURCES/AppIcon.icns"
rm -rf "$ICONSET_TMP"

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Langdi</string>
    <key>CFBundleDisplayName</key>
    <string>Langdi</string>
    <key>CFBundleIdentifier</key>
    <string>com.langdi.app</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleExecutable</key>
    <string>Langdi</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSSupportsSuddenTermination</key>
    <false/>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Langdi Contributors. Licensed under GNU GPL v3.0 or later.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Langdi uses your microphone to transcribe your speech locally on your Mac. Audio never leaves your device.</string>
    <key>LangdiGitHubRepository</key>
    <string>${GITHUB_REPO}</string>
</dict>
</plist>
PLIST

plutil -lint "$CONTENTS/Info.plist"

# Remove Finder metadata / quarantine xattrs before signing.
find "$APP_DIR" -name '.DS_Store' -delete
xattr -cr "$APP_DIR" 2>/dev/null || true

# Resolve signing identity: explicit CODESIGN_IDENTITY > Developer ID > Apple Development > ad-hoc (-).
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
  IDENTITY="$CODESIGN_IDENTITY"
else
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application/{print $2; exit}' || true)"
  if [ -z "$IDENTITY" ]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}' || true)"
  fi
fi

if [ -n "${IDENTITY:-}" ] && [ "$IDENTITY" != "-" ]; then
  echo "Signing with identity: $IDENTITY (Hardened Runtime + entitlements + timestamp)"
  codesign --force --options runtime --timestamp \
    --entitlements "$ENTITLEMENTS" \
    --sign "$IDENTITY" \
    "$APP_DIR"
else
  echo "Signing ad-hoc (-) with entitlements..."
  codesign --force \
    --entitlements "$ENTITLEMENTS" \
    --sign - \
    "$APP_DIR"
fi

codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo "Done! Bundle summary:"
du -sh "$APP_DIR"
du -sh "$RESOURCES/models"
ls -lh "$MACOS/$APP_NAME"
