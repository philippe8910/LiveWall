#!/bin/bash
# Builds LiveWall and packages it as a menu bar .app bundle.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP="build/LiveWall.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/LiveWall "$APP/Contents/MacOS/LiveWall"
cp Icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" 2>/dev/null || true

echo "Built $APP"
echo "Run it with: open $APP"