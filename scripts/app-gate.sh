#!/bin/bash
# App gate, on the mini (PLAN.md stage 5): NotesCore tests, then the app
# target builds for macOS and for the project's own simulator, then the UI
# tests run on both.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== swift test (NotesCore)"
( cd app/NotesCore && swift test )

echo "== xcodegen generate"
( cd app && xcodegen generate )

# PATH must prefer ~/bin/xcodebuild (the wrapper that serializes macOS UI
# test runs); /usr/bin/xcodebuild is never called directly.
if [ "$(command -v xcodebuild)" != "$HOME/bin/xcodebuild" ]; then
    export PATH="$HOME/bin:$PATH"
fi

echo "== xcodebuild build, macOS"
xcodebuild -project app/Notes.xcodeproj -scheme Notes-macOS -destination 'platform=macOS' build

# The project's own simulator device, created once, passed by id.
DEVICE_ID=$(xcrun simctl list devices | sed -n 's/^ *notes (\([0-9A-F-]*\)).*/\1/p' | head -1)
if [ -z "$DEVICE_ID" ]; then
    RUNTIME=$(xcrun simctl list runtimes | sed -n 's/^iOS \([0-9.]*\).*/iOS\1/p' | sort -V | tail -1)
    DEVICE_ID=$(xcrun simctl create notes "iPhone 17 Pro" "$RUNTIME")
    echo "== created simulator notes ($DEVICE_ID, $RUNTIME)"
fi

echo "== xcodebuild build, simulator notes ($DEVICE_ID)"
xcodebuild -project app/Notes.xcodeproj -scheme Notes-iOS -destination "id=$DEVICE_ID" build

echo "== xcodebuild test, simulator notes ($DEVICE_ID)"
xcodebuild -project app/Notes.xcodeproj -scheme Notes-iOS -destination "id=$DEVICE_ID" test

echo "== xcodebuild test, macOS (UI tests; the wrapper holds the screen lock)"
xcodebuild -project app/Notes.xcodeproj -scheme Notes-macOS -destination 'platform=macOS' test

echo "app gate: OK"
