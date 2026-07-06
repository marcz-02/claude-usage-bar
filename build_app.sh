#!/bin/bash
# Claude Token Ring — build the native Swift .app bundle.
# Produces "Claude Token Ring.app" in the project root, ad-hoc code-signed.

set -e

DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="Claude Token Ring"
APP="$DIR/$APP_NAME.app"
BIN_NAME="ClaudeTokenRing"

echo "Building release binary..."
swift build -c release --package-path "$DIR"

BIN="$DIR/.build/release/$BIN_NAME"
if [ ! -f "$BIN" ]; then
  echo "Error: build did not produce $BIN"
  exit 1
fi

echo "Assembling $APP_NAME.app..."
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$BIN_NAME"

# Generate an .icns from the ring renderer (used in Activity Monitor etc.).
ICONSET="$DIR/.build/AppIcon.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
"$BIN" --dump-icons "$ICONSET" 1024 >/dev/null 2>&1 || true
if [ -f "$ICONSET/r100.png" ]; then
  # Use the full ring (100%) as the app icon; render the needed sizes.
  for sz in 16 32 64 128 256 512 1024; do
    "$BIN" --dump-icons "$DIR/.build/icontmp" "$sz" >/dev/null 2>&1 || true
  done
  # Simplest path: just provide a 512 + 1024 and let iconutil scale.
  cp "$DIR/.build/icontmp/r100.png" "$ICONSET/icon_512x512@2x.png" 2>/dev/null || true
  rm -f "$ICONSET"/r0*.png "$ICONSET"/r1*.png 2>/dev/null || true
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null || true
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>$APP_NAME</string>
  <key>CFBundleDisplayName</key>
  <string>$APP_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>com.marcz.claude-token-ring</string>
  <key>CFBundleExecutable</key>
  <string>$BIN_NAME</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>2.0</string>
  <key>CFBundleVersion</key>
  <string>2.0</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>LSMinimumSystemVersion</key>
  <string>12.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

echo "Ad-hoc code-signing..."
codesign --force --deep --sign - "$APP"

echo "Done: $APP"
