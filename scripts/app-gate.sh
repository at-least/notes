#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

RUNS="$HOME/.cache/notes-gate/runs.tsv"
mkdir -p "$(dirname "$RUNS")"
LAST_STEP=start
TEST_LOG=""
record() {
    local tree=clean
    if [ -n "$(git status --porcelain)" ]; then tree=dirty; fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(git rev-parse --short HEAD)" "$tree" "$PWD" "$1" >> "$RUNS"
}
step() {
    echo "== $1"
    LAST_STEP="$1"
    record "$1"
}
finish() {
    local status=$?
    record "exit $status after $LAST_STEP"
    if [ -n "$TEST_LOG" ]; then rm -f "$TEST_LOG"; fi
}
trap finish EXIT

step "swift-format lint"
scripts/swift-format.sh lint

step "swift test (NotesCore)"
( cd app/NotesCore && swift test )

step "grep refusals"
if grep -rn '@testable' app/NotesCore/Tests/NotesSyncAcceptanceTests/; then
    echo "NotesSyncAcceptanceTests reaches past the entry points" >&2
    exit 1
fi

if grep -rln --include='*.swift' --exclude-dir=.build --exclude-dir=SourcePackages 'import SQLite3' app; then
    echo "a target imports the system's SQLite: the store's file is reached through OneDB alone" >&2
    exit 1
fi

# A view that starts a Task for an act sends it to the store in no set order: model.act { await model.… }, or
# model.editTyped for an edit (PLAN.md, Order).
if grep -rnE --include='*.swift' --exclude=AppModel.swift 'Task \{ await model\.(select|delete|openNewNote|undoDelete|saveEdit)\(' app/Notes; then
    echo "a view starts a Task for an act: it goes through model.act, an edit through model.editTyped" >&2
    exit 1
fi

if grep -rn 'ProcessInfo' app/Notes --include='*.swift' | grep -v '^app/Notes/NotesApp.swift:'; then
    echo "the launch arguments are read in NotesApp alone and handed down" >&2
    exit 1
fi

if grep -rnE 'iterations: [0-9]' app/Notes app/NotesCore/Sources --include='*.swift'; then
    echo "a production caller pins a KDF work factor" >&2
    exit 1
fi

if grep -rnIE --exclude-dir=Notes.xcodeproj --exclude-dir=.build '[(]user 20|[(]user$|[(]audit 20' app scripts PLAN.md CLAUDE.md README.md .swift-format; then
    echo "a dated record of a decision stands where a test should hold it" >&2
    exit 1
fi

step "xcodegen generate"
( cd app && xcodegen generate )

# ~/bin/xcodebuild is the wrapper that runs one macOS UI test run at a time.
if [ "$(command -v xcodebuild)" != "$HOME/bin/xcodebuild" ]; then
    export PATH="$HOME/bin:$PATH"
fi

step "xcodebuild build, macOS"
xcodebuild -project app/Notes.xcodeproj -scheme Notes-macOS -destination 'platform=macOS' build

# Named for the checkout's folder: two checkouts on one device killed each other's UI test runner.
SIM_NAME="notes-$(basename "$(cd "$(dirname "$0")/.." && pwd)")"
DEVICE_ID=$(xcrun simctl list devices | sed -n "s/^ *$SIM_NAME (\([0-9A-F-]*\)).*/\1/p" | head -1)
if [ -z "$DEVICE_ID" ]; then
    RUNTIME=$(xcrun simctl list runtimes | sed -n 's/^iOS \([0-9.]*\).*/iOS\1/p' | sort -V | tail -1)
    DEVICE_ID=$(xcrun simctl create "$SIM_NAME" "iPhone 17 Pro" "$RUNTIME")
    echo "== created simulator $SIM_NAME ($DEVICE_ID, $RUNTIME)"
fi

# A connected hardware keyboard hides the software keyboard, and the markdown toolbar sits on it.
defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool false

step "xcodebuild build, simulator $SIM_NAME ($DEVICE_ID)"
xcodebuild -project app/Notes.xcodeproj -scheme Notes-iOS -destination "id=$DEVICE_ID" build

step "xcodebuild test, simulator $SIM_NAME ($DEVICE_ID)"
TEST_LOG="$(mktemp -t notes-app-gate)"
xcodebuild -project app/Notes.xcodeproj -scheme Notes-iOS -destination "id=$DEVICE_ID" test | tee "$TEST_LOG"
# xcodebuild restarts the bundle after a crash, and the restart lines are the only place the crash is named.
if grep -q 'Restarting after unexpected exit' "$TEST_LOG"; then
    echo "a test process crashed and xcodebuild restarted it" >&2
    exit 1
fi

# macOS UI tests stay out: on macOS 27.2 beta the launch attaches no window scene and the runner crashes (Runner._applyScopingTraits).

echo "app gate: OK"
