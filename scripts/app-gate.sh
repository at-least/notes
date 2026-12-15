#!/bin/bash
# The app's gate. Its checks end the run where one fails; then its test steps run, each to its end, and the run's
# last line names every one that failed (scripts/gate-lib.sh). `--checks` runs the checks alone: what a builder
# beside others runs, leaving the test steps to the gate.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/gate-lib.sh
GATE_NAME=app
TEST_LOG=""
finish() {
    local status=$?
    if [ -n "$TEST_LOG" ]; then rm -f "$TEST_LOG"; fi
    gate_finish "$status"
}
trap finish EXIT

case "${1:-}" in
    "") ;;
    --checks) GATE_CHECKS_ONLY=1 ;;
    *) echo "usage: scripts/app-gate.sh [--checks]" >&2; exit 2 ;;
esac

rule_checks() {
    if grep -rn '@testable' app/NotesCore/Tests/NotesSyncAcceptanceTests/; then
        echo "NotesSyncAcceptanceTests reaches past the entry points" >&2
        return 1
    fi

    if grep -rln --include='*.swift' --exclude-dir=.build --exclude-dir=SourcePackages 'import SQLite3' app; then
        echo "a target imports the system's SQLite: the store's file is reached through OneDB alone" >&2
        return 1
    fi

    # Each test's files are in the one folder that goes when the test ends, its stores closed first. The folders no test
    # removed had come to 151,082 on the gate's simulator (2026-12-15). UITests makes and removes its own. An `.open(`
    # after an M is AES.GCM's.
    if grep -rnE --include='*.swift' --exclude-dir=.build --exclude=TemporaryFolder.swift 'emporaryDirectory|itemReplacementDirectory|mkdtemp|mkstemp|(^|[^M])\.open\((path:|$)' app/NotesTests app/NotesCore/Tests; then
        echo "a test makes a temporary file or opens a store that nothing removes or closes: write @Test(.temporaryFolder), then tempStoreURL(_:) and openStore(at:), in an exit test openStoreInExitTest(at:) (NotesSyncTestSupport/TemporaryFolder.swift)" >&2
        return 1
    fi

    # A view that starts a Task for an act sends it to the store in no set order: model.act { await model.… }, or
    # model.editTyped for an edit (PLAN.md, Order).
    if grep -rnE --include='*.swift' --exclude=AppModel.swift 'Task \{ await model\.(select|delete|openNewNote|undoDelete|saveEdit)\(' app/Notes; then
        echo "a view starts a Task for an act: it goes through model.act, an edit through model.editTyped" >&2
        return 1
    fi

    if grep -rn 'ProcessInfo' app/Notes --include='*.swift' | grep -v '^app/Notes/NotesApp.swift:'; then
        echo "the launch arguments are read in NotesApp alone and handed down" >&2
        return 1
    fi

    if grep -rnE 'iterations: [0-9]' app/Notes app/NotesCore/Sources --include='*.swift'; then
        echo "a production caller pins a KDF work factor" >&2
        return 1
    fi

    if grep -rnIE --exclude-dir=Notes.xcodeproj --exclude-dir=.build '[(]user 20|[(]user$|[(]audit 20' app scripts PLAN.md AGENTS.md README.md .swift-format; then
        echo "a dated record of a decision stands where a test should hold it" >&2
        return 1
    fi

    # An edit to this script once took a test step out with it, and the gate passed while holding nothing of it
    # (2026-12-13).
    for step in 'swift test (NotesCore)' 'xcodebuild test, simulator'; do
        if ! grep -q "^gate_test \"$step" "$0"; then
            echo "the app gate lost its test step \"$step\"" >&2
            return 1
        fi
    done
}

gate_check "the gate's own test" scripts/gate-lib-test.sh
gate_check "swift-format lint" scripts/swift-format.sh lint
gate_check "the rule checks" rule_checks

gate_check "xcodegen generate" bash -c 'cd app && xcodegen generate'

# ~/bin/xcodebuild is the wrapper that runs one macOS UI test run at a time.
if [ "$(command -v xcodebuild)" != "$HOME/bin/xcodebuild" ]; then
    export PATH="$HOME/bin:$PATH"
fi

gate_check "xcodebuild build, macOS" xcodebuild -project app/Notes.xcodeproj -scheme Notes-macOS -destination 'platform=macOS' build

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

gate_check "xcodebuild build, simulator $SIM_NAME ($DEVICE_ID)" \
    xcodebuild -project app/Notes.xcodeproj -scheme Notes-iOS -destination "id=$DEVICE_ID" build

if [ "${GATE_CHECKS_ONLY:-}" = 1 ]; then gate_checks_done; fi

gate_test "swift test (NotesCore)" bash -c 'cd app/NotesCore && swift test'

TEST_LOG="$(mktemp -t notes-app-gate.XXXXXX)"
# xcodebuild restarts the bundle after a crash, and the restart lines are the only place the crash is named: a
# restarted run is a failed one, whatever its tests then said.
simulator_tests() {
    xcodebuild -project app/Notes.xcodeproj -scheme Notes-iOS -destination "id=$DEVICE_ID" test | tee "$TEST_LOG"
    local status=${PIPESTATUS[0]}
    if grep -q 'Restarting after unexpected exit' "$TEST_LOG"; then
        echo "a test process crashed and xcodebuild restarted it" >&2
        return 1
    fi
    return "$status"
}

gate_test "xcodebuild test, simulator $SIM_NAME ($DEVICE_ID)" simulator_tests

# macOS UI tests stay out: on macOS 27.2 beta the launch attaches no window scene and the runner crashes
# (Runner._applyScopingTraits).
