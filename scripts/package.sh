#!/bin/zsh
# Builds dist/Roundtable.app
set -e
cd "${0:h}/.."
# Built outside the project, so a synced folder such as iCloud Documents doesn't upload it or tag files in ways that break signing.
OUT="$HOME/Library/Caches/Roundtable-build"
# "scripts/package.sh release" makes the download: both kinds of Mac, in a disk image.
ARCH=(); [[ $1 == release ]] && ARCH=(--arch arm64 --arch x86_64)
swift build --scratch-path "$OUT" -c release --product Roundtable $ARCH 2>&1 | grep -E 'error|warning:|Build' 
BIN=$(swift build --scratch-path "$OUT" -c release $ARCH --show-bin-path)
# Built beside the old one and swapped in at the end, so a running copy keeps working.
APP="$OUT/new/Roundtable.app"; rm -rf "$OUT/new"; mkdir -p dist; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Roundtable" "$APP/Contents/MacOS/"
# One icon with a light and a dark picture; macOS picks. Pictures are rendered by sketches/icons/3d.
I=$(mktemp -d); xcrun actool "$PWD/scripts/AppIcon.icon" --compile "$I" --app-icon AppIcon --platform macosx --minimum-deployment-target 14.0 --output-partial-info-plist "$I/p.plist" --errors > "$I/log" || { cat "$I/log"; exit 1 }
cp "$I/Assets.car" "$I/AppIcon.icns" "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Roundtable</string>
<key>CFBundleIdentifier</key><string>local.roundtable.app</string>
<key>CFBundleExecutable</key><string>Roundtable</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIconName</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSMicrophoneUsageDescription</key><string>So you can talk with your team out loud. It only listens while a spoken chat is open and it is your turn.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>To turn what you say into messages for your team.</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
P
xattr -cr "$APP"; codesign --force --sign - "$APP" && codesign --verify "$APP"
if [[ $1 == release ]]; then
  D="$OUT/dmg"; rm -rf "$D"; mkdir "$D"; cp -R "$APP" "$D/"; ln -s /Applications "$D/Applications"
  hdiutil create -quiet -volname Roundtable -srcfolder "$D" -format UDZO -ov dist/Roundtable.dmg && echo "Built dist/Roundtable.dmg"; exit
fi
rm -rf dist/Roundtable.app; mv "$APP" dist/; echo "Built dist/Roundtable.app"
