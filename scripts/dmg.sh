#!/bin/sh
# Собирает build/stash-<версия>.dmg: stash.app (ad-hoc подпись, без нотаризации) и ярлык на /Applications.
set -eu
cd "$(dirname "$0")/.."
FLAVOR=release scripts/bundle.sh
APP="build/stash.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="build/stash-$VERSION.dmg"
STAGE="build/dmg"
rm -rf "$STAGE" "$DMG" && mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "stash $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf "$STAGE"
hdiutil verify "$DMG" >/dev/null
echo "готово: $DMG"
