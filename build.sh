#!/bin/bash
# Builds Kinder, installs it to /Applications (quitting the running copy) and launches it.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release -Xswiftc -module-cache-path -Xswiftc "$HOME/may/app/swift-module-cache"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Kinder.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Kinder "$APP/Contents/MacOS/Kinder"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# A stable identity keeps macOS's folder-access and Full Disk Access permissions across rebuilds
# (ad hoc signatures change every build). Uses the first local signing certificate found in the
# login keychain ("Explorer Local Signing" is the one made under the app's earlier name);
# falls back to ad hoc.
IDENTITY=""
for name in "Kinder Local Signing" "Explorer Local Signing"; do
    if security find-identity -p codesigning | grep -q "\"$name\""; then IDENTITY="$name"; break; fi
done
if [ -n "$IDENTITY" ]; then
    codesign --force --sign "$IDENTITY" "$APP"
else
    echo "warning: no local signing certificate; signing ad hoc (permissions reset each build)"
    codesign --force --sign - "$APP"
fi

pkill -x Kinder 2>/dev/null || true
sleep 0.5
rm -rf /Applications/Kinder.app
cp -R "$APP" /Applications/Kinder.app
echo "Installed /Applications/Kinder.app"
open /Applications/Kinder.app
