#!/bin/zsh
# CableMirror one-click build and install.
# Double-click this file. It builds the app from the Swift source in this
# folder, installs it in ~/Applications, and opens it.
set -e

cd "$(dirname "$0")"
APP_NAME="CableMirror"
BUILD_DIR="$(pwd)/build"
APP_DIR="$BUILD_DIR/$APP_NAME.app"
INSTALL_DIR="$HOME/Applications"
INSTALLED_APP="$INSTALL_DIR/$APP_NAME.app"

echo "Building CableMirror..."
echo

if ! xcode-select -p >/dev/null 2>&1 || ! command -v swiftc >/dev/null 2>&1; then
  echo "Apple Command Line Tools are not installed yet."
  echo "macOS will now ask to install them. Finish that install,"
  echo "then double-click this file again."
  xcode-select --install || true
  echo
  echo "Press Return to close."
  read
  exit 1
fi

rm -rf "$BUILD_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "Info.plist" "$APP_DIR/Contents/Info.plist"

# App icon from icon.png, when the tools are present.
# The GitHub copy ships icon.svg instead, so make the png from it first.
if [ ! -f "icon.png" ] && [ -f "icon.svg" ] && command -v sips >/dev/null 2>&1; then
  sips -s format png -z 1024 1024 icon.svg --out icon.png >/dev/null 2>&1 || true
fi
if [ -f "icon.png" ] && command -v sips >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
  ICONSET="$BUILD_DIR/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for size in 16 32 128 256 512; do
    sips -z $size $size icon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z $double $double icon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP_DIR/Contents/Resources/AppIcon.icns" || true
fi

FRAMEWORKS=(-framework AppKit -framework AVFoundation -framework CoreMediaIO -framework IOKit)
SOURCE="Sources/main.swift"

echo "Compiling for Apple silicon and Intel..."
if swiftc -O -whole-module-optimization -target arm64-apple-macos12.0 \
      "${FRAMEWORKS[@]}" "$SOURCE" -o "$BUILD_DIR/CableMirror-arm64" 2>"$BUILD_DIR/arm64.log" \
   && swiftc -O -whole-module-optimization -target x86_64-apple-macos12.0 \
      "${FRAMEWORKS[@]}" "$SOURCE" -o "$BUILD_DIR/CableMirror-x86_64" 2>"$BUILD_DIR/x86_64.log" \
   && lipo -create "$BUILD_DIR/CableMirror-arm64" "$BUILD_DIR/CableMirror-x86_64" \
      -output "$APP_DIR/Contents/MacOS/CableMirror"; then
  echo "Universal build done."
else
  echo "Universal build did not work on this Mac, building for this Mac only..."
  cat "$BUILD_DIR/arm64.log" "$BUILD_DIR/x86_64.log" 2>/dev/null || true
  swiftc -O -whole-module-optimization "${FRAMEWORKS[@]}" "$SOURCE" \
    -o "$APP_DIR/Contents/MacOS/CableMirror"
fi

chmod +x "$APP_DIR/Contents/MacOS/CableMirror"
codesign --force --deep --sign - "$APP_DIR"

mkdir -p "$INSTALL_DIR"
rm -rf "$INSTALLED_APP"
ditto "$APP_DIR" "$INSTALLED_APP"
xattr -dr com.apple.quarantine "$INSTALLED_APP" 2>/dev/null || true

echo
echo "Done. CableMirror is installed in:"
echo "$INSTALLED_APP"
echo
echo "Opening it now. Plug in your iPhone with a cable,"
echo "unlock it, tap Trust if it asks, and allow"
echo "Camera and Microphone when macOS asks."
echo
open "$INSTALLED_APP"
