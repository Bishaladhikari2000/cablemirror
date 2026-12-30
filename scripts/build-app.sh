#!/bin/zsh
# Build CableMirror.app (universal: Apple silicon + Intel) into dist/.
# Used by GitHub Actions so users can download a ready app from Releases
# and never need Terminal. Also works locally on any Mac with Xcode tools.
set -euo pipefail

cd "$(dirname "$0")/.."
APP_NAME="CableMirror"
DIST_DIR="$(pwd)/dist"
APP_DIR="$DIST_DIR/$APP_NAME.app"
VERSION="${VERSION:-1.0.0}"

echo "Building $APP_NAME $VERSION..."
rm -rf "$DIST_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "Info.plist" "$APP_DIR/Contents/Info.plist"

# Stamp the release version into the bundle.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP_DIR/Contents/Info.plist" || true

# App icon: repo ships icon.svg (text), convert it to an .icns here.
if [ ! -f "icon.png" ] && [ -f "icon.svg" ]; then
  sips -s format png -z 1024 1024 icon.svg --out "$DIST_DIR/icon.png" >/dev/null
  ICON_PNG="$DIST_DIR/icon.png"
else
  ICON_PNG="icon.png"
fi
if [ -f "$ICON_PNG" ]; then
  ICONSET="$DIST_DIR/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for size in 16 32 128 256 512; do
    sips -z $size $size "$ICON_PNG" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z $double $double "$ICON_PNG" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

FRAMEWORKS=(-framework AppKit -framework AVFoundation -framework CoreMediaIO -framework IOKit)
SOURCE="Sources/main.swift"

echo "Compiling arm64..."
swiftc -O -whole-module-optimization -target arm64-apple-macos12.0 \
  "${FRAMEWORKS[@]}" "$SOURCE" -o "$DIST_DIR/$APP_NAME-arm64"
echo "Compiling x86_64..."
swiftc -O -whole-module-optimization -target x86_64-apple-macos12.0 \
  "${FRAMEWORKS[@]}" "$SOURCE" -o "$DIST_DIR/$APP_NAME-x86_64"
lipo -create "$DIST_DIR/$APP_NAME-arm64" "$DIST_DIR/$APP_NAME-x86_64" \
  -output "$APP_DIR/Contents/MacOS/$APP_NAME"
chmod +x "$APP_DIR/Contents/MacOS/$APP_NAME"

# Ad-hoc signature. Without a paid Apple Developer account the app cannot
# be notarized, so first launch needs right-click > Open (see README).
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "Built: $APP_DIR"
lipo -info "$APP_DIR/Contents/MacOS/$APP_NAME"
