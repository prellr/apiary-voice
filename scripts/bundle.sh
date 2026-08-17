#!/bin/sh
# Build a runnable .app: SwiftPM binary + Info.plist (usage strings for the
# mic prompt, LSUIElement for a menu-bar-only app), ad-hoc signed.
set -e
cd "$(dirname "$0")/.."
swift build -c release
APP="build/Apiary Voice.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/ApiaryVoice "$APP/Contents/MacOS/apiary-voice"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Apiary Voice</string>
  <key>CFBundleDisplayName</key><string>Apiary Voice</string>
  <key>CFBundleIdentifier</key><string>wine.wisco.apiary-voice</string>
  <key>CFBundleVersion</key><string>0.1.0</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleExecutable</key><string>apiary-voice</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Apiary Voice records while you hold the talk key. Audio is transcribed on this Mac and never sent anywhere.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Apiary Voice transcribes your speech on-device.</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
# Sign with a STABLE identity when one exists so TCC grants (mic,
# Accessibility) survive rebuilds — an ad-hoc signature changes every build
# and macOS treats each as a new app. Developer ID > Apple Development > ad-hoc.
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep -v REVOKED | grep -oE '"Developer ID Application: [^"]+"' | head -1 | tr -d '"')
[ -z "$IDENTITY" ] && IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep -v REVOKED | grep -oE '"Apple Development: [^"]+"' | head -1 | tr -d '"')
if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" --identifier wine.wisco.apiary-voice "$APP" >/dev/null 2>&1 && echo "signed: $IDENTITY" || codesign --force --sign - "$APP" >/dev/null 2>&1
else
  codesign --force --sign - "$APP" >/dev/null 2>&1 || true
fi
echo "built $APP"
