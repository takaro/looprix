#!/bin/zsh
# Build Looprix and bundle into build/Looprix.app (menu-bar resident, hidden from Dock).
set -e
cd "${0:A:h}"
# Universal binary (Apple silicon + Intel)
swift build -c release --arch arm64 --arch x86_64
APP=build/Looprix.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
cp .build/out/Products/Release/Looprix "$APP/Contents/MacOS/Looprix"
mkdir -p "$APP/Contents/Resources" && cp -R Resources/*.lproj "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.g-yu.looprix</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>ja</string></array>
<key>CFBundleName</key><string>Looprix</string>
<key>CFBundleExecutable</key><string>Looprix</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.6.5</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Used to send your microphone and instruments to Zoom.</string>
<key>NSAudioCaptureUsageDescription</key><string>Used to send audio playing on your Mac to Zoom.</string>
</dict></plist>
PL
# Sign with 'Looprix Local Dev' certificate if available. This ensures it's seen as the same app
# even if content changes, avoiding repeated mic permission prompts (otherwise uses ad-hoc signing).
ID="Looprix Local Dev"
if security find-certificate -c "$ID" >/dev/null 2>&1; then
  codesign --force --sign "$ID" -r='designated => identifier "org.g-yu.looprix" and certificate leaf[subject.CN] = "Looprix Local Dev"' "$APP"
else
  codesign --force --sign - "$APP"
fi
echo "built: $PWD/$APP"
