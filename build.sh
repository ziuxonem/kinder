#!/bin/bash
# Builds build/Explorer.app.
#   --run      launch it afterwards
#   --install  copy it to /Applications and launch that copy
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release -Xswiftc -module-cache-path -Xswiftc "$HOME/may/app/swift-module-cache"
APP=build/Explorer.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Explorer "$APP/Contents/MacOS/Explorer"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# A stable identity keeps macOS's folder-access and Full Disk Access permissions across rebuilds
# (ad hoc signatures change every build). Created once in the login keychain; falls back to ad hoc.
IDENTITY="Explorer Local Signing"
if security find-identity -p codesigning | grep -q "\"$IDENTITY\""; then
    codesign --force --sign "$IDENTITY" "$APP"
else
    echo "warning: no \"$IDENTITY\" certificate; signing ad hoc (permissions reset each build)"
    codesign --force --sign - "$APP"
fi
echo "Built $APP"
case "${1:-}" in
    --run)
        pkill -x Explorer 2>/dev/null || true
        sleep 0.5
        open "$APP"
        ;;
    --install)
        pkill -x Explorer 2>/dev/null || true
        sleep 0.5
        rm -rf /Applications/Explorer.app
        cp -R "$APP" /Applications/Explorer.app
        echo "Installed /Applications/Explorer.app"
        open /Applications/Explorer.app
        ;;
esac
