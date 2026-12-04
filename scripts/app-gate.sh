#!/bin/bash
# App gate, on the mini.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== swift-format lint"
scripts/swift-format.sh lint app

echo "== swift test (NotesCore)"
( cd app/NotesCore && swift test )

# The acceptance tests enter and read back through the entry points alone:
# no @testable import, no store-file access. A hit here means a test that
# asserts how the store is made moved into the wrong package.
if grep -rnE '@testable|import SQLite3' app/NotesCore/Tests/NotesSyncAcceptanceTests/; then
    echo "NotesSyncAcceptanceTests reaches past the entry points" >&2
    exit 1
fi

# The KDF's work factor is not a caller's choice: the public API takes no
# iteration count and the defaults seal at 600,000, so production passes
# none anywhere; a low count lives in the crypto tests and the sync test
# fixtures only.
if grep -rnE 'iterations: [0-9]' app/Notes app/NotesCore/Sources --include='*.swift'; then
    echo "a production caller pins a KDF work factor" >&2
    exit 1
fi

# A behavior the user chose is held by a test named for it, never by a
# dated sentence, who decided, or an audit's item number (global CLAUDE.md,
# "The user").
if grep -rnIE --exclude-dir=Notes.xcodeproj --exclude-dir=.build '[(]user 20|[(]user$|6b-[0-9]|[(]audit 20' app scripts PLAN.md CLAUDE.md; then
    echo "a dated record of a decision stands where a test should hold it" >&2
    exit 1
fi

echo "== xcodegen generate"
( cd app && xcodegen generate )

# PATH must prefer ~/bin/xcodebuild (the wrapper that serializes macOS UI
# test runs); /usr/bin/xcodebuild is never called directly.
if [ "$(command -v xcodebuild)" != "$HOME/bin/xcodebuild" ]; then
    export PATH="$HOME/bin:$PATH"
fi

echo "== xcodebuild build, macOS"
xcodebuild -project app/Notes.xcodeproj -scheme Notes-macOS -destination 'platform=macOS' build

# The clone's own simulator device, created once, passed by id. The name is
# the repo directory's, so two clones on this machine never share a device
# (global CLAUDE.md, iOS simulators) — two clones sharing the name "notes"
# grabbed one device and their UI test runs killed each other's runner.
SIM_NAME="notes-$(basename "$(cd "$(dirname "$0")/.." && pwd)")"
DEVICE_ID=$(xcrun simctl list devices | sed -n "s/^ *$SIM_NAME (\([0-9A-F-]*\)).*/\1/p" | head -1)
if [ -z "$DEVICE_ID" ]; then
    RUNTIME=$(xcrun simctl list runtimes | sed -n 's/^iOS \([0-9.]*\).*/iOS\1/p' | sort -V | tail -1)
    DEVICE_ID=$(xcrun simctl create "$SIM_NAME" "iPhone 17 Pro" "$RUNTIME")
    echo "== created simulator $SIM_NAME ($DEVICE_ID, $RUNTIME)"
fi

# The markdown toolbar sits on the software keyboard; a connected hardware
# keyboard hides the keyboard and the toolbar with it.
defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool false

echo "== xcodebuild build, simulator $SIM_NAME ($DEVICE_ID)"
xcodebuild -project app/Notes.xcodeproj -scheme Notes-iOS -destination "id=$DEVICE_ID" build

echo "== xcodebuild test, simulator $SIM_NAME ($DEVICE_ID)"
xcodebuild -project app/Notes.xcodeproj -scheme Notes-iOS -destination "id=$DEVICE_ID" test

# macOS UI tests stay out of the gate: the tests pass (setup reaches the note
# list), but this machine's macOS 27.2 beta XCUITest infrastructure is not
# reliable enough to gate on — the launch path does not attach a window scene,
# and the runner itself crashes (Runner._applyScopingTraits). Revisit on a
# non-beta macOS or Xcode.
# echo "== xcodebuild test, macOS (UI tests; the wrapper holds the screen lock)"
# xcodebuild -project app/Notes.xcodeproj -scheme Notes-macOS -destination 'platform=macOS' test

echo "app gate: OK"
