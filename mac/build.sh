#!/bin/bash
# Builds "PC Storage.app" from source.
#
#   ./build.sh            build into mac/build/
#   ./build.sh --install  build, copy to /Applications and open it
#
# Needs only Apple's Command Line Tools (xcode-select --install) or Xcode 15+.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="PC Storage"
APP="build/${APP_NAME}.app"

echo "==> Building (release)…"
swift build -c release --product PCStorage
BIN_DIR="$(swift build -c release --show-bin-path)"

echo "==> Assembling ${APP}…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/PCStorage" "$APP/Contents/MacOS/PCStorage"
cp Support/Info.plist "$APP/Contents/Info.plist"
cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> Signing (ad-hoc, for this Mac)…"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --verbose=1 "$APP"

echo "==> Built: $(pwd)/$APP"

if [[ "${1:-}" == "--install" ]]; then
  if pgrep -x PCStorage >/dev/null; then
    echo "==> Quitting the running copy…"
    pkill -x PCStorage || true
    sleep 1
  fi
  echo "==> Installing to /Applications…"
  rm -rf "/Applications/${APP_NAME}.app"
  cp -R "$APP" "/Applications/"
  touch "/Applications/${APP_NAME}.app"   # make Finder pick up the icon
  open "/Applications/${APP_NAME}.app"
  echo "==> Done. Look for the drive icon in the menu bar."
fi
