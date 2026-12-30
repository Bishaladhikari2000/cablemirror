#!/bin/zsh
# Package dist/CableMirror.app as a drag-to-Applications DMG plus a ZIP.
set -euo pipefail

cd "$(dirname "$0")/.."
APP_NAME="CableMirror"
VERSION="${VERSION:-1.0.0}"
DIST_DIR="$(pwd)/dist"
APP_DIR="$DIST_DIR/$APP_NAME.app"
DMG_PATH="$DIST_DIR/$APP_NAME-$VERSION.dmg"
ZIP_PATH="$DIST_DIR/$APP_NAME-$VERSION.zip"
STAGE_DIR="$DIST_DIR/dmg-stage"

if [ ! -d "$APP_DIR" ]; then
  echo "Missing $APP_DIR. Run scripts/build-app.sh first." >&2
  exit 1
fi

rm -rf "$STAGE_DIR" "$DMG_PATH" "$ZIP_PATH"
mkdir -p "$STAGE_DIR"
ditto "$APP_DIR" "$STAGE_DIR/$APP_NAME.app"
ln -s /Applications "$STAGE_DIR/Applications"

hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE_DIR" \
  -ov -format UDZO "$DMG_PATH"
ditto -c -k --keepParent "$APP_DIR" "$ZIP_PATH"

echo "Packaged:"
ls -lh "$DMG_PATH" "$ZIP_PATH"
