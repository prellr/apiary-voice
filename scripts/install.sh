#!/bin/sh
# Build, install, and launch the menu-bar companion as a normal macOS app.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
SOURCE="$ROOT/build/Apiary Voice.app"
APPS="$HOME/Applications"
TARGET="$APPS/Apiary Voice.app"

"$ROOT/scripts/bundle.sh"
mkdir -p "$APPS"

# Quit only this bundle before replacing it, so an installed executable is
# never changed underneath a running process.
osascript -e 'tell application id "wine.wisco.apiary-voice" to quit' >/dev/null 2>&1 || true
if [ -d "$TARGET" ]; then
  rm -rf "$TARGET"
fi
ditto "$SOURCE" "$TARGET"
codesign --verify --deep --strict "$TARGET"
open "$TARGET"

echo "installed and launched $TARGET"
