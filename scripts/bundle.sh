#!/bin/sh
# Build a runnable .app: SwiftPM binary + Info.plist (usage strings for the
# mic prompt, LSUIElement for a menu-bar-only app), ad-hoc signed.
set -e
cd "$(dirname "$0")/.."
swift build -c release
APP=build/apiary-voice.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/ApiaryVoice "$APP/Contents/MacOS/apiary-voice"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>apiary-voice</string>
  <key>CFBundleDisplayName</key><string>apiary-voice</string>
  <key>CFBundleIdentifier</key><string>wine.wisco.apiary-voice</string>
  <key>CFBundleVersion</key><string>0.1.0</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleExecutable</key><string>apiary-voice</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>apiary-voice records while you hold the talk key. Audio is transcribed on this Mac and never sent anywhere.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>apiary-voice transcribes your speech on-device.</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "built $APP"
