#!/bin/bash
# Builds a universal (Apple silicon + Intel) Kinder.app for a GitHub release and zips it to
# .build/dist/Kinder-<version>.zip. The version comes from Resources/Info.plist.
# The app is signed ad hoc: a local certificate means nothing on other Macs.
set -euo pipefail
cd "$(dirname "$0")/.."
CACHE="$HOME/may/app/swift-module-cache"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)

for arch in arm64 x86_64; do
    swift build -c release --triple "$arch-apple-macosx14.0" -Xswiftc -module-cache-path -Xswiftc "$CACHE"
done

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Kinder.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create .build/arm64-apple-macosx/release/Kinder .build/x86_64-apple-macosx/release/Kinder \
     -output "$APP/Contents/MacOS/Kinder"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"

mkdir -p .build/dist
ZIP=".build/dist/Kinder-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --norsrc --noextattr --noacl --keepParent "$APP" "$ZIP"
echo "Built $ZIP ($(lipo -archs "$APP/Contents/MacOS/Kinder"))"
