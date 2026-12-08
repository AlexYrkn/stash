#!/bin/sh
# Собирает build/stash.app из SPM: release-бинарь + Info.plist + ad-hoc подпись (решение Р1).
# Нужен Xcode (Swift ≥ 6.2). DEVELOPER_DIR можно задать снаружи.
# FLAVOR=dev → build/stash-dev.app: свой ID, папка данных stash-dev и команда stash-dev, настоящие сейфы не видны.
set -eu
cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"
swift build -c "$CONFIG" --product StashApp
swift build -c "$CONFIG" --product stash
BIN="$(swift build -c "$CONFIG" --show-bin-path)/StashApp"
VERSION="0.1.1"
case "${FLAVOR:-release}" in
  release) APP="build/stash.app"; ID="tech.alexyrkn.stash"; NAME="stash"; DATA="stash" ;;
  dev) APP="build/stash-dev.app"; ID="tech.alexyrkn.stash.dev"; NAME="stash dev"; DATA="stash-dev" ;;
  *) echo "FLAVOR: release или dev" >&2; exit 1 ;;
esac
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks" "$APP/Contents/Helpers"
cp "$BIN" "$APP/Contents/MacOS/stash"
cp brand/app-icon/stash.icns "$APP/Contents/Resources/stash.icns"
# CLI агента (Д9): ссылку в PATH ставит Настройки → «Команда stash» (CLIInstall) или ln -s вручную
cp "$(dirname "$BIN")/stash" "$APP/Contents/Helpers/stash"
# SQLCipher.framework (vendored xcframework) — внутрь бандла; бинарь ищет его через @rpath
cp -R "$(dirname "$BIN")/SQLCipher.framework" "$APP/Contents/Frameworks/"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/stash"
# ресурсы SPM-таргетов (бандлы *.bundle), если появятся
for b in "$(dirname "$BIN")"/*.bundle; do [ -e "$b" ] && cp -R "$b" "$APP/Contents/Resources/"; done
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$ID</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>StashDataFolder</key><string>$DATA</string>
  <key>CFBundleExecutable</key><string>stash</string>
  <key>CFBundleIconFile</key><string>stash.icns</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleDevelopmentRegion</key><string>ru</string>
  <key>CFBundleLocalizations</key><array><string>ru</string></array>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSFaceIDUsageDescription</key><string>Открывать сейф по отпечатку</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP/Contents/Frameworks/SQLCipher.framework"
codesign --force --sign - "$APP/Contents/Helpers/stash"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
echo "готово: $APP"
