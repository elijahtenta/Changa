#!/bin/sh
# Builds Changa.app and dist/Changa.dmg. The app is signed "ad hoc" (no Apple Developer ID).
set -e
cd "$(dirname "$0")/.."
swift build -c release
APP=dist/Changa.app
rm -rf dist/stage "$APP" dist/Changa.dmg
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" dist/stage
cp .build/release/Changa "$APP/Contents/MacOS/Changa"
[ -f assets/Changa.icns ] && cp assets/Changa.icns "$APP/Contents/Resources/Changa.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Changa</string>
  <key>CFBundleDisplayName</key><string>Changa</string>
  <key>CFBundleIdentifier</key><string>local.changa.app</string>
  <key>CFBundleExecutable</key><string>Changa</string>
  <key>CFBundleIconFile</key><string>Changa</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2</string>
  <key>NSAppleEventsUsageDescription</key><string>Changa asks Logic Pro which project is open, so it only ever works on the project you chose.</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
cp -R "$APP" dist/stage/
ln -s /Applications dist/stage/Applications
hdiutil create -quiet -volname Changa -srcfolder dist/stage -ov -format UDZO dist/Changa.dmg
rm -rf dist/stage
echo "built dist/Changa.app and dist/Changa.dmg"
