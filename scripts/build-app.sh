#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/build/Glider.app"
BUNDLE_ID="dev.rohit.Glider"

cd "$ROOT"

BUILD_LOG="$(mktemp)"
trap 'rm -f "$BUILD_LOG"' EXIT

echo "Building Glider (release)..."
swift build -c release 2>&1 | tee "$BUILD_LOG"
if /usr/bin/grep -q "nearly matches" "$BUILD_LOG"; then
  echo "Build stopped: delegate signature nearly matches protocol." >&2
  /usr/bin/grep "nearly matches" "$BUILD_LOG" >&2
  exit 1
fi

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN="$BIN_DIR/Glider"
if [[ ! -x "$BIN" ]]; then
  echo "Missing release binary at $BIN" >&2
  exit 1
fi

if [[ ! -f "$ROOT/Resources/AppIcon.icns" || "$ROOT/scripts/make-icon.swift" -nt "$ROOT/Resources/AppIcon.icns" ]]; then
  swift "$ROOT/scripts/make-icon.swift"
fi

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$ROOT/Info.plist" "$APP_DIR/Contents/Info.plist"
cp "$BIN" "$APP_DIR/Contents/MacOS/Glider"
chmod +x "$APP_DIR/Contents/MacOS/Glider"
if [[ -f "$ROOT/Resources/AppIcon.icns" ]]; then
  cp "$ROOT/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi
shopt -s nullglob
for bundle in "$BIN_DIR"/*.bundle; do
  cp -R "$bundle" "$APP_DIR/Contents/Resources/"
  ln -s "Contents/Resources/$(basename "$bundle")" "$APP_DIR/$(basename "$bundle")"
done
shopt -u nullglob

# Local development builds default to ad-hoc signing (-). Set SIGN_IDENTITY and SIGN_TIMESTAMP=1 for distribution builds.
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
SIGN_TIMESTAMP="${SIGN_TIMESTAMP:-0}"
SIGN_LABEL="$SIGN_IDENTITY"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  SIGN_LABEL="ad-hoc (-)"
fi

sign_args=(--force --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID")
if [[ "$SIGN_IDENTITY" != "-" ]]; then
  sign_args+=(--options runtime)
fi
if [[ -f "$ROOT/Resources/Glider.entitlements" ]]; then
  sign_args+=(--entitlements "$ROOT/Resources/Glider.entitlements")
fi
if [[ "$SIGN_TIMESTAMP" == "1" ]]; then
  sign_args+=(--timestamp)
fi

/usr/bin/codesign "${sign_args[@]}" "$APP_DIR"
/usr/bin/codesign --verify --strict --deep "$APP_DIR"

echo "Built and signed: $APP_DIR (identity: $SIGN_LABEL)"
ls -lh "$APP_DIR/Contents/MacOS/Glider"
