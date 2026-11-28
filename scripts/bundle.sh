#!/usr/bin/env bash
# Build DeskNotes.app (release) with Info.plist so macOS grants camera access to the app itself.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
swift build -c "$CONFIG" --product DeskNotesApp
BIN="$(swift build -c "$CONFIG" --show-bin-path)/DeskNotesApp"
APP="dist/DeskNotes.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/DeskNotes"
cp Resources/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - --entitlements Resources/DeskNotes.entitlements "$APP" >/dev/null
echo "Built $APP — open with: open $APP"
